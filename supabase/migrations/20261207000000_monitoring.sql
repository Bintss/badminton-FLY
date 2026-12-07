-- =====================================================================
-- 모니터링
--   1) 앱 오류 수집: client_errors (사용자 폰에서 난 오류, 화면 깨짐, 예상 못한 서버 응답)
--      log_client_error()로만 쌓는다. 한 사람 10분에 30건, 로그인 전(anon)은 전체 1시간 300건까지
--      30일 지나면 매일 지운다 (client-errors-cleanup)
--   2) 서비스 관리 '시스템 상태': platform_health() — 서비스 관리자만
--      오류 묶음, 자동 작업(크론) 최근 결과, 푸시 발송 상태, DB 크기, 사용량
--   3) 오류 묶음 '확인함' 표시: 확인한 뒤 같은 오류가 다시 나면 다시 보인다
-- 되돌리기: supabase/rollback/20261207000000_monitoring_down.sql
-- =====================================================================

create table public.client_errors (
  id           bigint generated always as identity primary key,
  created_at   timestamptz not null default now(),
  user_id      uuid references public.profiles(id) on delete set null,
  kind         text not null check (kind in ('error', 'unhandled', 'render', 'api')),
  fingerprint  text not null,             -- 같은 오류끼리 묶는 키 (종류 + 메시지)
  message      text not null,
  stack        text,
  path         text,
  detail       jsonb not null default '{}'::jsonb,
  user_agent   text,
  app_version  text
);
create index client_errors_created_idx on public.client_errors (created_at desc);
create index client_errors_fp_idx on public.client_errors (fingerprint, created_at desc);
create index client_errors_user_idx on public.client_errors (user_id, created_at desc);
alter table public.client_errors enable row level security;   -- 정책 없음: 함수로만
revoke all on public.client_errors from anon, authenticated;

create table public.client_error_acks (
  fingerprint  text primary key,
  acked_at     timestamptz not null default now(),
  acked_by     uuid references public.profiles(id) on delete set null
);
alter table public.client_error_acks enable row level security;
revoke all on public.client_error_acks from anon, authenticated;

-- 앱이 오류를 남긴다 (로그인 전에도 가능). 너무 많으면 조용히 버린다
create or replace function public.log_client_error(
  p_kind text, p_message text, p_stack text default null, p_path text default null,
  p_detail jsonb default '{}'::jsonb, p_user_agent text default null, p_app_version text default null
)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_uid  uuid := auth.uid();
  v_msg  text := left(coalesce(nullif(btrim(p_message), ''), '(메시지 없음)'), 500);
  v_kind text := case when p_kind in ('error', 'unhandled', 'render', 'api') then p_kind else 'error' end;
begin
  if v_uid is not null then
    if (select count(*) from public.client_errors where user_id = v_uid and created_at > now() - interval '10 minutes') >= 30 then
      return;
    end if;
  elsif (select count(*) from public.client_errors where user_id is null and created_at > now() - interval '1 hour') >= 300 then
    return;
  end if;
  insert into public.client_errors (user_id, kind, fingerprint, message, stack, path, detail, user_agent, app_version)
  values (v_uid, v_kind,
          -- 숫자·id가 섞인 메시지도 같은 오류로 묶이게 숫자·uuid를 지운다
          md5(v_kind || ':' || regexp_replace(v_msg, '[0-9a-f]{8}-[0-9a-f-]{27}|[0-9]+', '#', 'gi')),
          v_msg, left(p_stack, 4000), left(p_path, 300),
          case when pg_column_size(coalesce(p_detail, '{}'::jsonb)) > 4000 then '{"truncated": true}'::jsonb else coalesce(p_detail, '{}'::jsonb) end,
          left(p_user_agent, 300), left(p_app_version, 40));
end;
$$;

-- 서비스 관리자: 오류 묶음 확인함
create or replace function public.ack_client_error(p_fingerprint text)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if not public.is_platform_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  insert into public.client_error_acks (fingerprint, acked_by) values (p_fingerprint, auth.uid())
  on conflict (fingerprint) do update set acked_at = now(), acked_by = excluded.acked_by;
end;
$$;

-- 서비스 관리자: 시스템 상태 한 번에
create or replace function public.platform_health()
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_errors jsonb;
  v_cron   jsonb := '[]'::jsonb;
  v_push   jsonb;
  v_net    jsonb := null;
  v_usage  jsonb;
begin
  if not public.is_platform_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  -- 최근 7일 오류 묶음 (확인 후 다시 난 것만 '새로')
  select coalesce(jsonb_agg(g order by g->>'last_at' desc), '[]'::jsonb) into v_errors
    from (
      select jsonb_build_object(
               'fingerprint', e.fingerprint,
               'kind', max(e.kind),
               'message', (array_agg(e.message order by e.created_at desc))[1],
               'count', count(*),
               'count_24h', count(*) filter (where e.created_at > now() - interval '24 hours'),
               'users', count(distinct e.user_id),
               'first_at', min(e.created_at),
               'last_at', max(e.created_at),
               'path', (array_agg(e.path order by e.created_at desc))[1],
               'stack', (array_agg(e.stack order by e.created_at desc))[1],
               'detail', (array_agg(e.detail order by e.created_at desc))[1],
               'user_agent', (array_agg(e.user_agent order by e.created_at desc))[1],
               'app_version', (array_agg(e.app_version order by e.created_at desc))[1],
               'acked', a.acked_at is not null and max(e.created_at) <= a.acked_at
             ) as g
        from public.client_errors e
        left join public.client_error_acks a on a.fingerprint = e.fingerprint
       where e.created_at > now() - interval '7 days'
       group by e.fingerprint, a.acked_at
       order by max(e.created_at) desc
       limit 50
    ) x;

  -- 자동 작업(크론): 작업마다 마지막 실행과 24시간 실패 수
  if to_regclass('cron.job') is not null and to_regclass('cron.job_run_details') is not null then
    execute $q$
      select coalesce(jsonb_agg(jsonb_build_object(
               'name', j.jobname, 'schedule', j.schedule, 'active', j.active,
               'last_status', d.status, 'last_start', d.start_time, 'last_end', d.end_time,
               'last_message', left(d.return_message, 300),
               'fails_24h', (select count(*) from cron.job_run_details f
                              where f.jobid = j.jobid and f.status = 'failed' and f.start_time > now() - interval '24 hours'),
               'runs_24h', (select count(*) from cron.job_run_details f
                             where f.jobid = j.jobid and f.start_time > now() - interval '24 hours')
             ) order by j.jobname), '[]'::jsonb)
        from cron.job j
        left join lateral (
          select * from cron.job_run_details r where r.jobid = j.jobid order by r.start_time desc limit 1
        ) d on true
    $q$ into v_cron;
  end if;

  -- 푸시: 최근 24시간 알림 중 보낸 것·실패·밀린 것
  select jsonb_build_object(
           'created_24h', count(*),
           'pushed_24h', count(*) filter (where pushed_at is not null and push_error is null),
           'failed_24h', count(*) filter (where push_error is not null),
           'stuck', count(*) filter (where pushed_at is null and created_at < now() - interval '5 minutes'),
           'subscriptions', (select count(*) from public.push_subscriptions),
           'configured', public.vault_secret('push_function_url') is not null,
           'errors', (select coalesce(jsonb_agg(x), '[]'::jsonb) from (
                        select jsonb_build_object('error', left(push_error, 200), 'count', count(*), 'last_at', max(created_at)) as x
                          from public.notifications
                         where push_error is not null and created_at > now() - interval '7 days'
                         group by left(push_error, 200) order by max(created_at) desc limit 5) y)
         ) into v_push
    from public.notifications
   where created_at > now() - interval '24 hours';

  -- pg_net: 푸시 함수 호출 응답 (보관 기간 동안)
  if to_regclass('net._http_response') is not null then
    execute $q$
      select jsonb_build_object(
               'total', count(*),
               'failed', count(*) filter (where status_code is null or status_code >= 400 or error_msg is not null),
               'last_error', (select left(coalesce(error_msg, 'HTTP ' || status_code), 200) from net._http_response
                               where status_code is null or status_code >= 400 or error_msg is not null
                               order by created desc limit 1)
             )
        from net._http_response
    $q$ into v_net;
  end if;

  select jsonb_build_object(
           'db_size_mb', round(pg_database_size(current_database()) / 1024.0 / 1024.0, 1),
           'users', (select count(*) from public.profiles),
           'clubs', (select count(*) from public.clubs),
           'active_users_7d', (select count(distinct actor_id) from public.activity_log where created_at > now() - interval '7 days'),
           'sessions_7d', (select count(*) from public.sessions where starts_at between now() - interval '7 days' and now()),
           'matches_7d', (select count(*) from public.matches where created_at > now() - interval '7 days'),
           'errors_24h', (select count(*) from public.client_errors where created_at > now() - interval '24 hours'),
           'error_users_24h', (select count(distinct user_id) from public.client_errors where created_at > now() - interval '24 hours')
         ) into v_usage;

  return jsonb_build_object('now', now(), 'errors', v_errors, 'cron', v_cron, 'push', v_push, 'net', v_net, 'usage', v_usage);
end;
$$;

-- 30일 지난 오류 지우기
create or replace function public.cleanup_client_errors()
returns void
language sql security definer set search_path = ''
as $$
  delete from public.client_errors where created_at < now() - interval '30 days';
  delete from public.client_error_acks a
   where not exists (select 1 from public.client_errors e where e.fingerprint = a.fingerprint);
$$;

revoke execute on function public.log_client_error(text, text, text, text, jsonb, text, text) from public;
revoke execute on function public.ack_client_error(text)    from public, anon;
revoke execute on function public.platform_health()         from public, anon;
revoke execute on function public.cleanup_client_errors()   from public, anon, authenticated;
grant execute on function public.log_client_error(text, text, text, text, jsonb, text, text) to anon, authenticated;
grant execute on function public.ack_client_error(text)     to authenticated;
grant execute on function public.platform_health()          to authenticated;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'client-errors-cleanup';
    perform cron.schedule('client-errors-cleanup', '17 4 * * *', 'select public.cleanup_client_errors()');
  else
    raise notice 'pg_cron not installed: client-errors-cleanup not scheduled';
  end if;
end $$;
