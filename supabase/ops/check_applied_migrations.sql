-- =====================================================================
-- 운영 DB에 어떤 마이그레이션이 적용돼 있는지 확인 (읽기만 함)
--   Supabase CLI(db push)로 바꾸기 전에 한 번 실행한다.
--   마이그레이션마다 그 파일에서만 생기는 흔적(테이블·칸·함수·함수 내용)을 본다.
--   결과 맨 아래 줄에 CLI 기록 맞추기 명령(repair)이 나온다. 빠진 게 있으면 그 줄은 나오지 않는다.
-- =====================================================================
with checks(version, name, applied) as (
  values
  ('20261116000000', 'init',                     to_regclass('public.activity_log') is not null),
  ('20261116010000', 'registration',             exists (select 1 from pg_proc where proname = 'registration_position')),
  ('20261116020000', 'sessions',                 exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'sessions' and column_name = 'template_slot')),
  ('20261116030000', 'cron',                     case when to_regclass('cron.job') is null then false
                                                      else query_to_xml('select count(*) as c from cron.job where jobname = ''generate-regular-sessions''', false, true, '')::text like '%<c>1</c>%' end),
  ('20261116040000', 'realtime',                 exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'registrations')),
  ('20261117000000', 'board',                    exists (select 1 from pg_proc where proname = 'lock_board')),
  ('20261117010000', 'club_profile',             to_regclass('public.club_places') is not null),
  ('20261117020000', 'tournament',               exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'matches' and column_name = 'round_no')),
  ('20261117030000', 'tournament_create',        exists (select 1 from pg_proc where proname = 'create_tournament')),
  ('20261117040000', 'gender',                   exists (select 1 from pg_proc where proname = 'set_my_gender')),
  ('20261117050000', 'level_choice',             exists (select 1 from pg_constraint where conname = 'club_members_level_choice')),
  ('20261117060000', 'member_removal',           exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'club_members' and column_name = 'banned_at')),
  ('20261117070000', 'scores',                   exists (select 1 from pg_proc where proname = 'score_problem')),
  ('20261117080000', 'roster',                   exists (select 1 from pg_proc where proname = 'lock_roster')),
  ('20261118000000', 'realtime_match_players',   exists (select 1 from pg_trigger where tgname = 'match_players_touch_match')),
  ('20261118010000', 'notifications',            exists (select 1 from pg_proc where proname = 'claim_push_batch')),
  ('20261118020000', 'court_next',               exists (select 1 from pg_proc where proname = 'scheduled_court')),
  ('20261119000000', 'vote_guests',              exists (select 1 from pg_proc where proname = 'add_vote_guest')),
  ('20261119010000', 'permission_audit',         exists (select 1 from pg_proc where proname = 'can_operate_board' and prosrc like '%interval ''3 hours''%')),
  ('20261119020000', 'club_requests',            to_regclass('public.platform_admins') is not null),
  ('20261119030000', 'platform_delete_club',     exists (select 1 from pg_proc where proname = 'delete_club' and prosrc like '%is_platform_admin%')),
  ('20261119040000', 'exchange',                 exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'sessions' and column_name = 'partner_club_id')),
  ('20261119050000', 'notification_cleanup',     exists (select 1 from pg_proc where proname = 'cleanup_notifications')),
  ('20261119060000', 'cleanup',                  exists (select 1 from pg_proc where proname = 'josa')),
  ('20261121000000', 'fixed_and_invite',         to_regclass('public.club_invites') is not null),
  ('20261123000000', 'strict_court_order',       exists (select 1 from pg_proc where proname = 'fill_courts' and prosrc like '%not public.match_ready(v_match)%')),
  ('20261124000000', 'board_teams',              exists (select 1 from pg_proc where proname = 'create_match' and prosrc ilike '%with ordinality%')),
  ('20261124010000', 'board_live',               exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'sessions' and column_name = 'closed_courts'))
)
select version, name, case when applied then '적용됨' else '빠짐' end as 상태
  from checks
union all
select 'zz', '── CLI 기록 맞추기 명령 ──',
       case when bool_and(applied)
            then 'npx supabase migration repair --status applied ' || string_agg(version, ' ' order by version)
            else '빠진 마이그레이션이 있어요. 위에서 빠짐인 것부터 SQL Editor로 순서대로 실행한 뒤 다시 확인하세요'
       end
  from checks
order by 1;
