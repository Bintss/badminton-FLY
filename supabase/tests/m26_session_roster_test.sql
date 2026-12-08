-- 일반 운동(정기·번개) 운영진 명단 관리: 불참 처리, 대신 확정, 대기에서 확정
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
  select set_config('request.jwt.claim.sub', p::text, false);
$$;
create or replace function pg_temp.u(n int) returns uuid language sql immutable as $$
  select ('d2600000-0000-0000-0000-0000000000' || lpad(n::text, 2, '0'))::uuid;
$$;
grant execute on all functions in schema pg_temp to authenticated;

insert into auth.users (id, raw_user_meta_data) select pg_temp.u(n), jsonb_build_object('name', '회원' || n) from generate_series(1, 6) n;
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select create_club('일반운동 명단 테스트') as club \gset
do $$ declare i int; c uuid := (select id from clubs where name = '일반운동 명단 테스트'); begin
  for i in 2..6 loop perform pg_temp.as_user(pg_temp.u(i)); perform request_join(c); end loop;
  perform pg_temp.as_user(pg_temp.u(1));
  for i in 2..6 loop perform decide_member(c, pg_temp.u(i), true); end loop;
end $$;

-- 정원 2: 회원2·3 확정, 회원4 대기
select create_flash(:'club', '정기', '', now() + interval '1 day', now() + interval '1 day 3 hour', 2, 1, now() - interval '1 hour') as s \gset
select pg_temp.as_user(pg_temp.u(2)); select register(:'s');
select pg_temp.as_user(pg_temp.u(3)); select register(:'s');
select pg_temp.as_user(pg_temp.u(4)); select register(:'s');

select pg_temp.as_user(pg_temp.u(5));
select pg_temp.fails(format('select roster_remove(%L)', (select id from registrations where session_id = :'s' and user_id = pg_temp.u(2))), 'forbidden', '일반 회원은 남을 불참 처리 못 함');

-- 운영진이 회원2 불참 처리 → 회원4 확정
select pg_temp.as_user(pg_temp.u(1));
select roster_remove((select id from registrations where session_id = :'s' and user_id = pg_temp.u(2)));
reset role;
select pg_temp.ok((select status = 'canceled' from registrations where session_id = :'s' and user_id = pg_temp.u(2)), '운영진 불참 처리');
select pg_temp.ok((select status = 'confirmed' from registrations where session_id = :'s' and user_id = pg_temp.u(4)), '대기 1번 자동 확정');
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select pg_temp.ok((select by_other and actor_name = '회원1' from session_attendance_log(:'s') where event = 'cancel' and name = '회원2'), '참석 기록에 운영진이 취소로 남음');

-- 미신청 회원5를 운영진이 대신 확정 (정원 꽉 참 → 정원 +1)
select roster_add_member(:'s', pg_temp.u(5));
reset role;
select pg_temp.ok((select capacity from sessions where id = :'s') = 3 and (select status = 'confirmed' from registrations where session_id = :'s' and user_id = pg_temp.u(5) and status <> 'canceled'), '대신 확정, 정원 늘림');
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select pg_temp.fails(format('select roster_add_member(%L, %L)', :'s', pg_temp.u(5)), 'already_registered', '이미 확정이면 다시 못 넣음');

-- 취소된 운동은 불가
select cancel_session(:'s');
select pg_temp.fails(format('select roster_add_member(%L, %L)', :'s', pg_temp.u(6)), 'session_canceled', '취소된 운동은 명단 관리 불가');
reset role;
