-- =====================================================================
-- 운영진용 참석 기록 (노쇼·당일 취소 파악)
--   신청 기록은 이미 registrations에 한 줄씩 남는다 (취소해도 지우지 않고, 다시 신청하면 새 줄).
--   그 줄들과 활동 기록(누가 취소했는지)을 합쳐 운영진에게만 보여준다.
--   1) session_attendance_log(운동): 신청·고정 신청·게스트 추가·대기→확정·취소(당일/시작 후 표시)·도착·퇴근·도착 기록 없음
--   2) member_attendance(동아리, 기간): 회원별 신청·참석·취소·당일 취소·도착 기록 없음
--   3) member_attendance_detail(동아리, 회원, 기간): 그 회원의 운동별 기록
--   당일 = 동아리 시간대 기준 운동 날짜와 같은 날. '도착 기록 없음'은 그 운동에서 도착 처리를 쓴 경우에만 센다
--   (아무도 도착을 안 눌렀으면 도착 기록이 없는 게 당연하므로)
-- 되돌리기: supabase/rollback/20261208000000_attendance_log_down.sql
-- =====================================================================

-- 내부: 취소가 운동 시작 기준 언제였는지 ('after_start' / 'same_day' / null)
create or replace function public.cancel_timing(p_canceled timestamptz, p_starts timestamptz, p_tz text)
returns text
language sql immutable set search_path = ''
as $$
  select case
    when p_canceled is null then null
    when p_canceled >= p_starts then 'after_start'
    when (p_canceled at time zone p_tz)::date = (p_starts at time zone p_tz)::date then 'same_day'
    else null
  end
$$;
revoke execute on function public.cancel_timing(timestamptz, timestamptz, text) from public, anon, authenticated;

-- 1) 운동 하나의 참석 기록 (운영진. 교류전 상대 운영진은 자기 편만)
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

-- 2) 회원별 최근 기록 요약 (그 동아리 운영진)
create or replace function public.member_attendance(p_club uuid, p_days int default 90)
returns table (
  user_id uuid, name text, applied int, attended int, canceled int,
  same_day_canceled int, no_arrival int, last_at timestamptz
)
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_tz text;
begin
  if not public.is_club_admin(p_club) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select timezone into v_tz from public.clubs where id = p_club;
  return query
  with sess as (
    select s.*, exists (select 1 from public.registrations x where x.session_id = s.id and x.checked_in_at is not null) as used_checkin
      from public.sessions s
     where s.canceled_at is null
       and s.starts_at > now() - make_interval(days => greatest(1, least(coalesce(p_days, 90), 365)))
       and (s.club_id = p_club or (s.kind = 'exchange' and s.partner_club_id = p_club and s.partner_status = 'accepted'))
  ),
  regs as (
    select r.user_id, r.status, r.checked_in_at, r.left_at, r.canceled_at, r.created_at,
           sess.starts_at, sess.ends_at, sess.used_checkin
      from public.registrations r
      join sess on sess.id = r.session_id
     where r.kind = 'member'
       and coalesce(r.side_club_id, sess.club_id) = p_club
  )
  select m.user_id, p.display_name,
         count(g.user_id)::int,
         count(*) filter (where g.status = 'confirmed' and g.checked_in_at is not null)::int,
         count(*) filter (where g.status = 'canceled')::int,
         count(*) filter (where g.status = 'canceled' and public.cancel_timing(g.canceled_at, g.starts_at, v_tz) is not null)::int,
         count(*) filter (where g.status = 'confirmed' and g.used_checkin and g.ends_at < now()
                             and g.checked_in_at is null and g.left_at is null)::int,
         max(greatest(g.created_at, g.canceled_at))
    from public.club_members m
    join public.profiles p on p.id = m.user_id
    left join regs g on g.user_id = m.user_id
   where m.club_id = p_club and m.status = 'approved'
   group by m.user_id, p.display_name;
end;
$$;

-- 3) 회원 한 명의 운동별 기록
create or replace function public.member_attendance_detail(p_club uuid, p_user uuid, p_days int default 90)
returns table (
  session_id uuid, title text, starts_at timestamptz, status text, is_fixed boolean,
  registered_at timestamptz, canceled_at timestamptz, timing text, by_other boolean,
  checked_in boolean, left_early boolean, no_arrival boolean
)
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_tz text;
begin
  if not public.is_club_admin(p_club) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select timezone into v_tz from public.clubs where id = p_club;
  return query
  select s.id, s.title, s.starts_at, r.status::text, r.is_fixed, r.created_at, r.canceled_at,
         public.cancel_timing(r.canceled_at, s.starts_at, v_tz),
         case when r.status = 'canceled' then
           coalesce((select l.actor_id is distinct from p_user from public.activity_log l
                      where l.session_id = s.id and l.action in ('registration.cancel', 'roster.remove')
                        and l.payload->>'registration_id' = r.id::text
                      order by l.created_at desc limit 1), true)
         end,
         r.checked_in_at is not null,
         r.left_at is not null,
         r.status = 'confirmed' and s.ends_at < now() and r.checked_in_at is null and r.left_at is null
           and exists (select 1 from public.registrations x where x.session_id = s.id and x.checked_in_at is not null)
    from public.registrations r
    join public.sessions s on s.id = r.session_id
   where r.user_id = p_user and r.kind = 'member'
     and s.canceled_at is null
     and s.starts_at > now() - make_interval(days => greatest(1, least(coalesce(p_days, 90), 365)))
     and (s.club_id = p_club or (s.kind = 'exchange' and s.partner_club_id = p_club and coalesce(r.side_club_id, s.club_id) = p_club))
   order by s.starts_at desc, r.created_at desc;
end;
$$;

revoke execute on function public.session_attendance_log(uuid)                 from public, anon;
revoke execute on function public.member_attendance(uuid, int)                 from public, anon;
revoke execute on function public.member_attendance_detail(uuid, uuid, int)    from public, anon;
grant execute on function public.session_attendance_log(uuid)                  to authenticated;
grant execute on function public.member_attendance(uuid, int)                  to authenticated;
grant execute on function public.member_attendance_detail(uuid, uuid, int)     to authenticated;
