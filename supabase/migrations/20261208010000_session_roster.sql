-- =====================================================================
-- 일반 운동(정기·번개)에서도 운영진이 참석 명단을 직접 관리
--   대회용 명단 관리(roster_add_member / roster_remove / roster_add_guest)를 일반 운동에도 연다.
--   예: 고정 레슨자가 못 온다고 하면 운영진이 불참(참석 취소) 처리 → 대기 1번 자동 확정
--       단톡방으로 참석 의사를 밝힌 회원을 운영진이 대신 확정 (정원이 차 있으면 정원을 1 늘린다)
--   권한은 그대로: 운영진(교류전은 자기 편 운영진)만. 취소된 운동·끝난 대회는 불가
--   참석 기록에는 'OO님이 취소'로 남는다
-- 되돌리기: supabase/rollback/20261208010000_session_roster_down.sql
-- =====================================================================

create or replace function public.lock_roster_side(p_session uuid, p_side uuid)
returns public.sessions
language plpgsql security definer set search_path = ''
as $$
declare
  s public.sessions%rowtype;
begin
  select * into s from public.sessions where id = p_session for update;
  if not found then
    raise exception 'session_not_found' using errcode = 'P0002';
  end if;
  if not public.is_side_admin(p_session, coalesce(p_side, s.club_id)) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if s.canceled_at is not null then
    raise exception 'session_canceled' using errcode = 'P0001';
  end if;
  if s.tournament_state = 'finished' then
    raise exception 'tournament_locked' using errcode = 'P0001';
  end if;
  return s;
end;
$$;
