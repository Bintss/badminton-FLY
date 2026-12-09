-- 20261209000000_rest_temp_guest.sql 되돌리기 (앱 커밋을 먼저 revert하고 배포한 뒤)
-- 1회 게스트 신청 행은 지우지 않고 일반 게스트로 남는다 (지난 경기 기록이 그 행을 가리킨다)
create or replace function public.session_attendance_log(p_session uuid)
returns table (
  at timestamptz, event text, registration_id uuid, user_id uuid, name text,
  actor_name text, by_other boolean, timing text, minutes_before int
)
language plpgsql stable security definer set search_path = ''
as $$
declare
  s      public.sessions%rowtype;
  v_tz   text;
  v_all  boolean;
  v_side uuid;
  v_used_checkin boolean;
begin
  select * into s from public.sessions where id = p_session;
  if not found then
    raise exception 'session_not_found' using errcode = 'P0002';
  end if;
  v_all := public.is_club_admin(s.club_id);
  if not v_all then
    if s.kind = 'exchange' and s.partner_club_id is not null and public.is_side_admin(p_session, s.partner_club_id) then
      v_side := s.partner_club_id;
    else
      raise exception 'forbidden' using errcode = '42501';
    end if;
  end if;
  select timezone into v_tz from public.clubs where id = s.club_id;
  v_used_checkin := exists (select 1 from public.registrations x where x.session_id = p_session and x.checked_in_at is not null);

  return query
  with r as (
    select x.*, coalesce(p.display_name, x.guest_name) as who, ad.display_name as adder
      from public.registrations x
      left join public.profiles p on p.id = x.user_id
      left join public.profiles ad on ad.id = x.added_by
     where x.session_id = p_session
       and (v_all or x.side_club_id = v_side)
  ),
  cancel_actor as (
    select distinct on ((l.payload->>'registration_id')::uuid)
           (l.payload->>'registration_id')::uuid as reg_id, l.actor_id, l.payload->>'was' as was
      from public.activity_log l
     where l.session_id = p_session and l.action in ('registration.cancel', 'roster.remove')
       and l.payload ? 'registration_id'
     order by (l.payload->>'registration_id')::uuid, l.created_at desc
  ),
  ev as (
    -- 신청 (처음 상태: 고정 / 대기 / 확정)
    select r.created_at as at,
           case when r.kind = 'guest' then 'guest'
                when r.is_fixed then 'fixed'
                when r.promoted_at is not null or r.status = 'waitlisted'
                     or (r.status = 'canceled' and ca.was = 'waitlisted') then 'waitlist'
                else 'register' end as event,
           r.id, r.user_id, r.who, case when r.kind = 'guest' then r.adder end as actor, false as other,
           null::text as timing, null::int as mins
      from r left join cancel_actor ca on ca.reg_id = r.id
    union all
    select r.promoted_at, 'promoted', r.id, r.user_id, r.who, null, false, null, null
      from r where r.promoted_at is not null
    union all
    select r.canceled_at, 'cancel', r.id, r.user_id, r.who,
           ap.display_name,
           -- 본인(게스트면 데려온 사람)이 아닌 사람이 취소. 기록이 없으면(탈퇴·내보내기) 본인 아님
           ca.actor_id is null or ca.actor_id is distinct from coalesce(r.user_id, r.added_by),
           public.cancel_timing(r.canceled_at, s.starts_at, v_tz),
           greatest(0, floor(extract(epoch from (s.starts_at - r.canceled_at)) / 60))::int
      from r
      left join cancel_actor ca on ca.reg_id = r.id
      left join public.profiles ap on ap.id = ca.actor_id
     where r.status = 'canceled' and r.canceled_at is not null
    union all
    select r.checked_in_at, 'checkin', r.id, r.user_id, r.who, null, false, null, null
      from r where r.checked_in_at is not null
    union all
    select r.left_at, 'left', r.id, r.user_id, r.who, null, false, null, null
      from r where r.left_at is not null
    union all
    -- 끝난 운동: 확정인데 도착 기록이 없는 사람 (도착 처리를 쓴 운동만)
    select s.ends_at, 'no_arrival', r.id, r.user_id, r.who, null, false, null, null
      from r
     where v_used_checkin and s.ends_at < now() and r.status = 'confirmed'
       and r.checked_in_at is null and r.left_at is null
  )
  select ev.at, ev.event, ev.id, ev.user_id, ev.who, ev.actor, ev.other, ev.timing, ev.mins
    from ev
   order by ev.at desc, ev.event;
end;
$$;
drop trigger matches_temp_guests on public.matches;
drop function public.matches_temp_guests();
drop function public.create_match_with_temp(uuid, uuid[]);
drop function public.set_resting(uuid, boolean);
create or replace function public.fill_courts(p_session uuid)
returns int
language plpgsql security definer set search_path = ''
as $$
declare
  v_courts  int;
  v_state   text;
  v_club    uuid;
  v_active  boolean;
  v_court   int;
  v_match   uuid;
  v_started int := 0;
  v_closed  smallint[];
begin
  select court_count, tournament_state, club_id, closed_courts into v_courts, v_state, v_club, v_closed
    from public.sessions where id = p_session;
  v_active := v_state in ('published', 'in_progress');

  for v_court in 1..v_courts loop
    continue when v_court = any (v_closed);          -- 운영진이 닫은 코트에는 넣지 않는다
    continue when exists (
      select 1 from public.matches
       where session_id = p_session and status = 'playing' and court_no = v_court
    );

    if v_active then
      -- 이 코트의 바로 다음 경기(매치 순)만. 그 경기 선수가 안 왔거나 다른 코트에서 경기 중이면
      -- 뒤 경기를 당겨오지 않고 이 코트는 기다린다 (매치·코트 순서를 지킨다)
      select m.id into v_match from public.matches m
       where m.session_id = p_session and m.status = 'queued' and m.phase = 'scheduled'
         and public.scheduled_court(m.order_no, v_courts) = v_court
       order by m.round_no, m.order_no, m.created_at
       limit 1;
      continue when v_match is null;
      if not public.match_ready(v_match) then
        v_match := null;
        continue;
      end if;
    else
      select m.id into v_match from public.matches m
       where m.session_id = p_session and m.status = 'queued' and m.phase = 'free'
       order by m.queue_pos, m.created_at
       limit 1;
      exit when v_match is null;
    end if;

    update public.matches
       set status = 'playing', court_no = v_court, queue_pos = null, started_at = now()
     where id = v_match;
    v_started := v_started + 1;
    v_match := null;
  end loop;

  if v_active then
    if v_state = 'published' and exists (
         select 1 from public.matches
          where session_id = p_session and phase = 'scheduled' and status in ('playing', 'finished')) then
      update public.sessions set tournament_state = 'in_progress' where id = p_session;
      perform public.log_activity(v_club, p_session, 'tournament.start', '{}'::jsonb);
    end if;
    if not exists (
         select 1 from public.matches
          where session_id = p_session and phase = 'scheduled' and status in ('queued', 'playing')) then
      update public.sessions set tournament_state = 'finished' where id = p_session;
      perform public.log_activity(v_club, p_session, 'tournament.finish', jsonb_build_object('auto', true));
    end if;
    -- 코트를 다 채운 뒤에 "다음 차례"를 정해야 정확하다
    perform public.notify_court_next(p_session);
  end if;

  return v_started;
end;
$$;
drop trigger registrations_clear_rest on public.registrations;
drop function public.registrations_clear_rest();

drop view public.session_player_stats;
create or replace view public.session_player_stats
with (security_invoker = true)
as
select
  r.id            as registration_id,
  r.session_id,
  r.kind,
  r.user_id,
  r.guest_name,
  r.seq,
  r.late_eta,
  r.checked_in_at,
  (count(m.id) filter (where m.status = 'finished' and m.started_at is not null))::int  as games,
  max(m.finished_at) filter (where m.status = 'finished' and m.started_at is not null)  as last_finished_at,
  coalesce(bool_or(m.status = 'playing'), false)           as is_playing,
  (count(m.id) filter (where m.status = 'queued'
     and (m.phase = 'free' or s.tournament_state in ('published', 'in_progress'))))::int as queued_count,
  r.left_at
from public.registrations r
join public.sessions s on s.id = r.session_id
left join public.match_players mp on mp.registration_id = r.id
left join public.matches m on m.id = mp.match_id
where r.status = 'confirmed'
group by r.id;
revoke all on public.session_player_stats from anon, authenticated;
grant select on public.session_player_stats to authenticated;

alter table public.registrations
  drop constraint registrations_temp_guest_kind,
  drop column temp_guest,
  drop column rest_at;
