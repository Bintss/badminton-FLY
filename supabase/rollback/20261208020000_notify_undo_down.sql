-- 20261208020000_notify_undo.sql 되돌리기 (앱 커밋을 먼저 revert하고 배포한 뒤)
drop function public.undo_finish_match(uuid);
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
drop trigger sessions_notify_changed on public.sessions;
drop function public.sessions_notify_changed();
drop trigger registrations_notify_promoted on public.registrations;
drop function public.registrations_notify_promoted();
create or replace function public.set_notification_pref(p_kind text, p_enabled boolean)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if auth.uid() is null then
    raise exception 'not_authenticated' using errcode = '28000';
  end if;
  if p_kind not in ('join_request', 'join_approved', 'vote_created', 'vote_soon', 'court_assigned', 'court_next') then
    raise exception 'invalid_kind' using errcode = '22023';
  end if;
  if p_enabled then
    delete from public.notification_mutes where user_id = auth.uid() and kind = p_kind;
  else
    insert into public.notification_mutes (user_id, kind) values (auth.uid(), p_kind) on conflict do nothing;
  end if;
end;
$$;
delete from public.notification_mutes where kind in ('promoted', 'promoted_late', 'session_changed');
delete from public.notifications where kind in ('promoted', 'promoted_late', 'session_changed');
alter table public.notification_mutes drop constraint notification_mutes_kind_check;
alter table public.notification_mutes add constraint notification_mutes_kind_check
  check (kind in ('join_request', 'join_approved', 'vote_created', 'vote_soon', 'court_assigned', 'court_next'));
alter table public.notifications drop constraint notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check
  check (kind in ('join_request', 'join_approved', 'vote_created', 'vote_soon', 'court_assigned', 'court_next',
                  'club_request', 'club_decided', 'club_deleted', 'exchange_invite', 'exchange_reply'));
