-- =====================================================================
-- 알림 보강 + 경기 종료 되돌리기
--   1) promoted: 대기에서 확정되면 본인에게 (취소자 생김·정원 늘림·운영진 확정 모두)
--      promoted_late: 운동 시작 3시간 안에 확정되면 그 편 운영진에게도 (못 올 수 있으니)
--   2) session_changed: 운동 시간·장소가 바뀌거나 취소되면 신청자(확정·대기) 모두에게. 바꾼 사람은 제외
--      트리거로 걸어서 운동 관리·정원 변경 등 어디서 바꿔도 같이 동작
--   3) undo_finish_match: 자율 경기 종료를 2분 안에 되돌린다. 그 사이 그 코트에 들어간 경기는 대기 맨 앞으로
--      되돌린 경기는 코트 배정 알림을 다시 보내지 않는다 (app.quiet_court)
--   세 알림 모두 내 정보 > 알림에서 끌 수 있다
-- 되돌리기: supabase/rollback/20261208020000_notify_undo_down.sql
-- =====================================================================

alter table public.notifications drop constraint notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check
  check (kind in ('join_request', 'join_approved', 'vote_created', 'vote_soon', 'court_assigned', 'court_next',
                  'club_request', 'club_decided', 'club_deleted', 'exchange_invite', 'exchange_reply',
                  'promoted', 'promoted_late', 'session_changed'));
alter table public.notification_mutes drop constraint notification_mutes_kind_check;
alter table public.notification_mutes add constraint notification_mutes_kind_check
  check (kind in ('join_request', 'join_approved', 'vote_created', 'vote_soon', 'court_assigned', 'court_next',
                  'promoted', 'promoted_late', 'session_changed'));

create or replace function public.set_notification_pref(p_kind text, p_enabled boolean)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if auth.uid() is null then
    raise exception 'not_authenticated' using errcode = '28000';
  end if;
  if p_kind not in ('join_request', 'join_approved', 'vote_created', 'vote_soon', 'court_assigned', 'court_next',
                    'promoted', 'promoted_late', 'session_changed') then
    raise exception 'invalid_kind' using errcode = '22023';
  end if;
  if p_enabled then
    delete from public.notification_mutes where user_id = auth.uid() and kind = p_kind;
  else
    insert into public.notification_mutes (user_id, kind) values (auth.uid(), p_kind) on conflict do nothing;
  end if;
end;
$$;

-- 1) 대기 → 확정
create or replace function public.registrations_notify_promoted()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  s      public.sessions%rowtype;
  v_tz   text;
  v_side uuid;
  v_name text;
  v_url  text;
begin
  begin
    select * into s from public.sessions where id = new.session_id;
    if s.canceled_at is not null or s.ends_at <= now() then
      return null;
    end if;
    select timezone into v_tz from public.clubs where id = s.club_id;
    v_side := coalesce(new.side_club_id, s.club_id);
    v_url := '/c/' || v_side || '/s/' || s.id;

    perform public.notify(new.user_id, v_side, s.id, 'promoted', '참석 확정됐어요',
      s.title || ', ' || public.fmt_when(s.starts_at, v_tz) || '. 대기에서 확정됐어요. 못 오면 꼭 취소해 주세요', v_url);

    -- 시작 3시간 안(또는 시작 후) 확정: 운영진에게도
    if s.starts_at - now() < interval '3 hours' then
      select display_name into v_name from public.profiles where id = new.user_id;
      insert into public.notifications (user_id, club_id, session_id, kind, title, body, url)
      select a.user_id, v_side, s.id, 'promoted_late', '직전 확정',
             coalesce(v_name, '누군가') || '님이 ' || s.title || ' 시작 ' ||
             case when s.starts_at <= now() then '후에'
                  else greatest(1, ceil(extract(epoch from (s.starts_at - now())) / 3600))::int || '시간 전에' end ||
             ' 대기에서 확정됐어요. 못 올 수도 있어요',
             v_url
        from public.club_members a
       where a.club_id = v_side and a.role = 'admin' and a.status = 'approved'
         and a.user_id is distinct from new.user_id
         and a.user_id is distinct from auth.uid()     -- 직접 확정한 운영진은 이미 안다
         and not exists (select 1 from public.notification_mutes x where x.user_id = a.user_id and x.kind = 'promoted_late');
    end if;
  exception when others then
    raise warning 'registrations_notify_promoted failed: %', sqlerrm;
  end;
  return null;
end;
$$;
create trigger registrations_notify_promoted
  after update of status on public.registrations
  for each row
  when (old.status = 'waitlisted' and new.status = 'confirmed' and new.kind = 'member')
  execute function public.registrations_notify_promoted();

-- 2) 운동 변경·취소
create or replace function public.sessions_notify_changed()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_tz    text;
  v_title text;
  v_body  text;
  v_parts text[] := '{}';
begin
  begin
    if old.canceled_at is not null then
      return null;                                   -- 이미 취소된 운동
    end if;
    select timezone into v_tz from public.clubs where id = new.club_id;

    if new.canceled_at is not null then
      if old.ends_at <= now() then return null; end if;
      v_title := '운동이 취소됐어요';
      v_body := new.title || ', ' || public.fmt_when(old.starts_at, v_tz) || ' 운동이 취소됐어요';
    else
      if new.ends_at <= now() then return null; end if;
      if new.starts_at is distinct from old.starts_at or new.ends_at is distinct from old.ends_at then
        v_parts := v_parts || ('시간 ' || public.fmt_when(old.starts_at, v_tz) || ' → ' ||
                               public.fmt_when(new.starts_at, v_tz) || '~' || to_char(new.ends_at at time zone v_tz, 'HH24:MI'));
      end if;
      if coalesce(new.place, '') is distinct from coalesce(old.place, '') then
        v_parts := v_parts || ('장소 ' || coalesce(nullif(old.place, ''), '미정') || ' → ' || coalesce(nullif(new.place, ''), '미정'));
      end if;
      if cardinality(v_parts) = 0 then return null; end if;
      v_title := '운동 일정이 바뀌었어요';
      v_body := new.title || '. ' || array_to_string(v_parts, ', ');
    end if;

    insert into public.notifications (user_id, club_id, session_id, kind, title, body, url)
    select distinct on (r.user_id) r.user_id, coalesce(r.side_club_id, new.club_id), new.id, 'session_changed', v_title, v_body,
           '/c/' || coalesce(r.side_club_id, new.club_id) || '/s/' || new.id
      from public.registrations r
     where r.session_id = new.id and r.kind = 'member' and r.status in ('confirmed', 'waitlisted')
       and r.user_id is distinct from auth.uid()
       and not exists (select 1 from public.notification_mutes x where x.user_id = r.user_id and x.kind = 'session_changed');
  exception when others then
    raise warning 'sessions_notify_changed failed: %', sqlerrm;
  end;
  return null;
end;
$$;
create trigger sessions_notify_changed
  after update of canceled_at, starts_at, ends_at, place on public.sessions
  for each row execute function public.sessions_notify_changed();

-- 3) 경기 종료 되돌리기
CREATE OR REPLACE FUNCTION public.matches_notify_court()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  p       record;
  v_club  uuid;
  v_title text;
  v_teams boolean;
begin
  begin
    if new.status <> 'playing' or (tg_op = 'UPDATE' and old.status = 'playing') then
      return null;
    end if;
    -- 경기 종료 되돌리기로 다시 '경기 중'이 된 경우는 알리지 않는다 (이미 받은 알림)
    if current_setting('app.quiet_court', true) = '1' then
      return null;
    end if;
    select club_id into v_club from public.sessions where id = new.session_id;
    v_title := '코트 ' || new.court_no || '에서 경기 시작' ||
               case when new.phase = 'scheduled' then ' (매치 ' || new.round_no || ')' else '' end;
    select bool_and(team is not null) into v_teams from public.match_players where match_id = new.id;

    for p in
      select mp.registration_id, mp.team, r.user_id, r.side_club_id
        from public.match_players mp join public.registrations r on r.id = mp.registration_id
       where mp.match_id = new.id and r.kind = 'member'
    loop
      perform public.notify(p.user_id, v_club, new.session_id, 'court_assigned', v_title,
        case when coalesce(v_teams, false) then
          '파트너 ' || coalesce((select string_agg(coalesce(r2.guest_name, pr.display_name), ', ')
                                  from public.match_players mp2 join public.registrations r2 on r2.id = mp2.registration_id
                                  left join public.profiles pr on pr.id = r2.user_id
                                 where mp2.match_id = new.id and mp2.team = p.team and mp2.registration_id <> p.registration_id), '-') ||
          ', 상대 ' || coalesce((select string_agg(coalesce(r2.guest_name, pr.display_name), ', ')
                                from public.match_players mp2 join public.registrations r2 on r2.id = mp2.registration_id
                                left join public.profiles pr on pr.id = r2.user_id
                               where mp2.match_id = new.id and mp2.team <> p.team), '-')
        else
          '함께: ' || coalesce((select string_agg(coalesce(r2.guest_name, pr.display_name), ', ')
                               from public.match_players mp2 join public.registrations r2 on r2.id = mp2.registration_id
                               left join public.profiles pr on pr.id = r2.user_id
                              where mp2.match_id = new.id and mp2.registration_id <> p.registration_id), '-')
        end,
        '/c/' || coalesce(p.side_club_id, v_club) || '/s/' || new.session_id || '/board');
    end loop;
  exception when others then
    raise warning 'matches_notify_court failed: %', sqlerrm;
  end;
  return null;
end;
$function$;

create or replace function public.undo_finish_match(p_match uuid)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  m      public.matches%rowtype;
  v_club uuid;
  v_next uuid;
begin
  select * into m from public.matches where id = p_match;
  if not found then
    raise exception 'match_not_found' using errcode = 'P0002';
  end if;
  v_club := public.lock_board(m.session_id);
  select * into m from public.matches where id = p_match for update;
  if m.status <> 'finished' or m.phase <> 'free' then
    raise exception 'cannot_undo' using errcode = 'P0001';
  end if;
  if m.finished_at < now() - interval '2 minutes' then
    raise exception 'undo_expired' using errcode = 'P0001';
  end if;

  -- 그 사이 이 코트에 들어간 경기 → 대기 맨 앞으로
  select id into v_next from public.matches
   where session_id = m.session_id and status = 'playing' and court_no = m.court_no
   for update;
  if v_next is not null then
    update public.matches
       set status = 'queued', court_no = null, started_at = null,
           queue_pos = coalesce((select min(queue_pos) from public.matches
                                  where session_id = m.session_id and status = 'queued'), 1) - 1
     where id = v_next;
  end if;

  -- 이 경기 선수가 그 사이 다른 코트에서 경기를 시작했으면 되돌릴 수 없다
  if exists (select 1 from public.match_players mp
               join public.match_players o on o.registration_id = mp.registration_id and o.match_id <> mp.match_id
               join public.matches om on om.id = o.match_id and om.status = 'playing'
              where mp.match_id = p_match) then
    raise exception 'player_busy' using errcode = 'P0001';
  end if;

  perform set_config('app.quiet_court', '1', true);
  update public.matches set status = 'playing', finished_at = null where id = p_match;
  perform set_config('app.quiet_court', '', true);

  perform public.log_activity(v_club, m.session_id, 'board.undo_finish',
    jsonb_build_object('match_id', p_match, 'court_no', m.court_no, 'requeued', v_next));
end;
$$;

revoke execute on function public.registrations_notify_promoted() from public, anon, authenticated;
revoke execute on function public.sessions_notify_changed()       from public, anon, authenticated;
revoke execute on function public.undo_finish_match(uuid)         from public, anon;
grant execute on function public.undo_finish_match(uuid)          to authenticated;
