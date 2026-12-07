-- 모니터링: 앱 오류 수집, 횟수 제한, 시스템 상태(서비스 관리자만)
\set ON_ERROR_STOP on
\pset footer off
\set QUIET on

create or replace function pg_temp.ok(cond boolean, msg text) returns void language plpgsql as $$
begin
  if cond is distinct from true then raise exception 'FAIL: %', msg; end if;
  raise notice 'PASS: %', msg;
end $$;
create or replace function pg_temp.fails(sql text, expect text, msg text) returns void language plpgsql as $$
begin
  begin
    execute sql;
  exception when others then
    if position(expect in sqlerrm) > 0 then raise notice 'PASS: % (%)', msg, sqlerrm; return; end if;
    raise exception 'FAIL: % — unexpected error: %', msg, sqlerrm;
  end;
  raise exception 'FAIL: % — no error raised', msg;
end $$;
create or replace function pg_temp.as_user(p uuid) returns void language sql as $$
  select set_config('request.jwt.claim.sub', coalesce(p::text, ''), false);
$$;
grant execute on all functions in schema pg_temp to anon, authenticated;

insert into auth.users (id, raw_user_meta_data) values
  ('e2400000-0000-0000-0000-000000000001', '{"name":"관리자"}'),
  ('e2400000-0000-0000-0000-000000000002', '{"name":"회원"}');
delete from platform_admins where user_id = 'e2400000-0000-0000-0000-000000000002';
insert into platform_admins (user_id) values ('e2400000-0000-0000-0000-000000000001') on conflict do nothing;

set role authenticated;
select pg_temp.as_user('e2400000-0000-0000-0000-000000000002');
select log_client_error('render', 'Cannot read properties of undefined (reading ''name'') at 12', 'stack...', '/c/x/board', '{"a":1}', 'UA', 'abc123');
select log_client_error('render', 'Cannot read properties of undefined (reading ''name'') at 99', null, '/c/x/board');
select log_client_error('weird', '');
select pg_temp.fails('select * from client_errors', 'permission denied', '오류 테이블은 직접 못 읽음');
select pg_temp.fails('select platform_health()', 'forbidden', '시스템 상태는 서비스 관리자만');
select pg_temp.fails($$select ack_client_error('x')$$, 'forbidden', '확인함 표시도 서비스 관리자만');

-- 횟수 제한: 10분에 30건
do $$ begin for i in 1..40 loop perform log_client_error('error', 'spam ' || i); end loop; end $$;
reset role;
select pg_temp.ok((select count(*) from client_errors where user_id = 'e2400000-0000-0000-0000-000000000002') = 30, '한 사람 10분 30건까지만');
select pg_temp.ok((select kind = 'error' and message = '(메시지 없음)' from client_errors where message = '(메시지 없음)'), '이상한 종류·빈 메시지도 정리해서 저장');
delete from client_errors where message like 'spam%' or message = '(메시지 없음)';

-- 로그인 전
set role anon;
select pg_temp.as_user(null);
select log_client_error('unhandled', 'login failed');
reset role;
select pg_temp.ok(exists (select 1 from client_errors where user_id is null and message = 'login failed'), '로그인 전 오류도 남음');

-- 시스템 상태
set role authenticated;
select pg_temp.as_user('e2400000-0000-0000-0000-000000000001');
select platform_health() as h \gset
select pg_temp.ok(((:'h')::jsonb -> 'errors' -> 0 ->> 'count')::int >= 1, '오류 목록');
select pg_temp.ok((select count(*) from jsonb_array_elements((:'h')::jsonb -> 'errors') e where e->>'message' like 'Cannot read%') = 1
              and (select (e->>'count')::int from jsonb_array_elements((:'h')::jsonb -> 'errors') e where e->>'message' like 'Cannot read%') = 2,
  '숫자만 다른 같은 오류는 한 묶음');
select pg_temp.ok((:'h')::jsonb -> 'usage' ? 'db_size_mb' and (:'h')::jsonb -> 'push' ? 'stuck', '사용량·푸시 상태');

-- 확인함 → 다시 나면 새로
select (e->>'fingerprint') as fp from jsonb_array_elements((:'h')::jsonb -> 'errors') e where e->>'message' like 'Cannot read%' \gset
select ack_client_error(:'fp');
select pg_temp.ok((select (e->>'acked')::boolean from jsonb_array_elements(platform_health() -> 'errors') e where e->>'fingerprint' = :'fp'), '확인함 표시');
select pg_temp.as_user('e2400000-0000-0000-0000-000000000002');
select pg_sleep(0.01);
select log_client_error('render', 'Cannot read properties of undefined (reading ''name'') at 7');
select pg_temp.as_user('e2400000-0000-0000-0000-000000000001');
select pg_temp.ok(not (select (e->>'acked')::boolean from jsonb_array_elements(platform_health() -> 'errors') e where e->>'fingerprint' = :'fp'), '확인 뒤 같은 오류가 또 나면 다시 보임');
reset role;
