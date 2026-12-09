-- =====================================================================
-- 휴식 + 1회 게스트
--   휴식: 레슨 받으러 가거나 잠깐 쉬는 사람. 퇴근과 달리 대기 경기는 그대로 두고,
--         그 사람이 든 대기 경기는 코트가 비어도 건너뛴다 (뒤 경기가 먼저 들어감). 복귀하면 원래 순서대로.
--         경기 중에 눌러도 된다 (이번 경기 끝나고 휴식). 대진판 조작 권한이 있으면 누구나 바꿀 수 있다.
--         퇴근·도착 취소·참석 취소가 되면 휴식 표시는 저절로 지워진다.
--   1회 게스트: 체육관에서 만나 한두 게임만 치는 사람. 이름 없이 '게스트 N'으로 경기 하나에만 들어간다.
--         create_match_with_temp: 빈 자리(null)마다 1회 게스트를 만들고 경기를 만든다 (한 번에, 실패하면 아무것도 안 남음)
--         그 경기가 끝나거나 취소되면 명단에서 빠진다 (status = canceled). 경기 종료 되돌리기면 다시 들어온다.
--         참석 명단·참석 기록·정원에는 나오지 않는다 (경기 중 잠깐 '게스트 정원 포함' 설정이면 정원에 셀 수 있음)
-- 되돌리기: supabase/rollback/20261209000000_rest_temp_guest_down.sql
-- =====================================================================

alter table public.registrations
  add column rest_at timestamptz,
  add column temp_guest boolean not null default false,
  add constraint registrations_temp_guest_kind check (not temp_guest or kind = 'guest');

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
  r.left_at,
  r.rest_at,
  r.temp_guest
from public.registrations r
join public.sessions s on s.id = r.session_id
left join public.match_players mp on mp.registration_id = r.id
left join public.matches m on m.id = mp.match_id
where r.status = 'confirmed'
group by r.id;

-- 퇴근·도착 취소·참석 취소면 휴식 표시도 지운다
create or replace function public.registrations_clear_rest()
returns trigger
language plpgsql set search_path = ''
as $$
begin
  if new.rest_at is not null
     and (new.left_at is not null or new.checked_in_at is null or new.status <> 'confirmed') then
    new.rest_at := null;
  end if;
  return new;
end;
$$;
create trigger registrations_clear_rest
  before update on public.registrations
  for each row execute function public.registrations_clear_rest();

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
         -- 휴식 중인 사람이 든 경기는 건너뛰고 다음 경기를 넣는다 (복귀하면 원래 순서대로)
         and not exists (select 1 from public.match_players mp
                           join public.registrations r on r.id = mp.registration_id
                          where mp.match_id = m.id and r.rest_at is not null)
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

create or replace function public.set_resting(p_registration uuid, p_rest boolean)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  r      public.registrations%rowtype;
  v_club uuid;
begin
  select * into r from public.registrations where id = p_registration;
  if not found then
    raise exception 'registration_not_found' using errcode = 'P0002';
  end if;
  v_club := public.lock_board(r.session_id);            -- 대진판 조작 권한
  if r.status <> 'confirmed' then
    raise exception 'not_confirmed' using errcode = 'P0001';
  end if;
  if p_rest and (r.left_at is not null or r.checked_in_at is null) then
    raise exception 'not_here' using errcode = 'P0001';
  end if;
  if (r.rest_at is not null) = p_rest then
    return;                                             -- 이미 그 상태 (다른 폰에서 먼저 누름)
  end if;
  update public.registrations set rest_at = case when p_rest then now() end where id = p_registration;
  if not p_rest then
    perform public.fill_courts(r.session_id);           -- 건너뛰던 경기가 빈 코트에 들어갈 수 있다
  end if;
  perform public.log_activity(v_club, r.session_id, case when p_rest then 'board.rest' else 'board.rest_end' end,
    jsonb_build_object('registration_id', p_registration));
end;
$$;

-- 1회 게스트를 넣어 경기 만들기. p_slots 4칸 중 null 자리가 1회 게스트 (고른 순서 = 팀 순서)
create or replace function public.create_match_with_temp(p_session uuid, p_slots uuid[])
returns table (match_id uuid, status public.match_status, court_no int, warnings uuid[])
language plpgsql security definer set search_path = ''
as $$
declare
  v_club uuid;
  v_kind text;
  v_side uuid;
  v_n    int;
  v_regs uuid[] := '{}';
  v_id   uuid;
  x      uuid;
  v_i    int;
begin
  if coalesce(array_length(p_slots, 1), 0) <> 4 then
    raise exception 'need_four_players' using errcode = '22023';
  end if;
  v_club := public.lock_board(p_session);
  select kind into v_kind from public.sessions where id = p_session;
  v_side := coalesce(public.side_of_user(p_session, auth.uid()), v_club);
  -- 번호는 이 운동에서 만든 1회 게스트 수 다음부터 (게스트 1, 게스트 2, …)
  select count(*) into v_n from public.registrations r where r.session_id = p_session and r.temp_guest;

  for v_i in 1..4 loop
    x := p_slots[v_i];
    if x is null then
      v_n := v_n + 1;
      insert into public.registrations (session_id, kind, guest_name, added_by, status, checked_in_at, side_club_id, temp_guest)
      values (p_session, 'guest', '게스트 ' || v_n, auth.uid(), 'confirmed', now(),
              case when v_kind = 'exchange' then v_side end, true)
      returning id into v_id;
      v_regs := v_regs || v_id;
    else
      v_regs := v_regs || x;
    end if;
  end loop;

  return query select * from public.create_match(p_session, v_regs);
end;
$$;

-- 1회 게스트: 경기가 끝나거나 취소되면 명단에서 빼고, 종료를 되돌리면 다시 넣는다
create or replace function public.matches_temp_guests()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if new.status in ('finished', 'canceled') and old.status in ('queued', 'playing') then
    update public.registrations r
       set status = 'canceled', canceled_at = now(), checked_in_at = null
      from public.match_players mp
     where mp.match_id = new.id and r.id = mp.registration_id
       and r.temp_guest and r.status = 'confirmed'
       and not exists (select 1 from public.match_players o
                         join public.matches om on om.id = o.match_id
                        where o.registration_id = r.id and om.id <> new.id and om.status in ('queued', 'playing'));
  elsif new.status = 'playing' and old.status = 'finished' then
    update public.registrations r
       set status = 'confirmed', canceled_at = null, checked_in_at = now()
      from public.match_players mp
     where mp.match_id = new.id and r.id = mp.registration_id
       and r.temp_guest and r.status = 'canceled';
  end if;
  return null;
end;
$$;
create trigger matches_temp_guests
  after update of status on public.matches
  for each row execute function public.matches_temp_guests();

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
       and not x.temp_guest                         -- 1회 게스트는 참석 기록에 남기지 않는다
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

revoke execute on function public.registrations_clear_rest()                from public, anon, authenticated;
revoke execute on function public.matches_temp_guests()                     from public, anon, authenticated;
revoke execute on function public.set_resting(uuid, boolean)                from public, anon;
revoke execute on function public.create_match_with_temp(uuid, uuid[])      from public, anon;
grant execute on function public.set_resting(uuid, boolean)                 to authenticated;
grant execute on function public.create_match_with_temp(uuid, uuid[])       to authenticated;
