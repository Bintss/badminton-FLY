-- 20261208010000_session_roster.sql 되돌리기 (앱 커밋을 먼저 revert하고 배포한 뒤)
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
  if s.kind = 'normal' then
    raise exception 'not_tournament' using errcode = 'P0001';
  end if;
  if s.tournament_state = 'finished' then
    raise exception 'tournament_locked' using errcode = 'P0001';
  end if;
  return s;
end;
$$;
