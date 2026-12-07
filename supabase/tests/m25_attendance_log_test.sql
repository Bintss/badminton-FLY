-- 운영진 참석 기록: 운동별 기록, 회원별 요약·상세, 당일 취소·도착 기록 없음, 권한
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
  select ('d2500000-0000-0000-0000-0000000000' || lpad(n::text, 2, '0'))::uuid;
$$;
grant execute on all functions in schema pg_temp to authenticated;

insert into auth.users (id, raw_user_meta_data) select pg_temp.u(n), jsonb_build_object('name', '회원' || n) from generate_series(1, 6) n;
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select create_club('기록 테스트') as club \gset
do $$ declare i int; c uuid := (select id from clubs where name = '기록 테스트'); begin
  for i in 2..6 loop perform pg_temp.as_user(pg_temp.u(i)); perform request_join(c); end loop;
  perform pg_temp.as_user(pg_temp.u(1));
  for i in 2..6 loop perform decide_member(c, pg_temp.u(i), true); end loop;
end $$;

-- 운동 A: 정원 2. 회원2·3 확정, 회원4 대기 → 회원3 취소로 회원4 승격. 회원5 확정 후 운영진이 취소
select create_flash(:'club', '운동 A', '', now() + interval '20 hour', now() + interval '23 hour', 3, 1, now() - interval '1 hour') as sa \gset
select pg_temp.as_user(pg_temp.u(2)); select register(:'sa');
select pg_temp.as_user(pg_temp.u(3)); select register(:'sa');
select pg_temp.as_user(pg_temp.u(5)); select register(:'sa');
select pg_temp.as_user(pg_temp.u(4)); select register(:'sa');
select pg_temp.as_user(pg_temp.u(3)); select cancel_registration((select id from registrations where session_id = :'sa' and user_id = pg_temp.u(3)));
select pg_temp.as_user(pg_temp.u(1)); select cancel_registration((select id from registrations where session_id = :'sa' and user_id = pg_temp.u(5) and status <> 'canceled'));

select pg_temp.as_user(pg_temp.u(2));
select pg_temp.fails(format('select * from session_attendance_log(%L)', :'sa'), 'forbidden', '참석 기록은 운영진만');
select pg_temp.fails(format('select * from member_attendance(%L)', :'club'), 'forbidden', '회원별 요약도 운영진만');

select pg_temp.as_user(pg_temp.u(1));
select pg_temp.ok((select count(*) from session_attendance_log(:'sa') where event = 'register') = 3, '신청 3건 (확정)');
select pg_temp.ok((select count(*) from session_attendance_log(:'sa') where event = 'waitlist' and name = '회원4') = 1, '대기 신청');
select pg_temp.ok((select count(*) from session_attendance_log(:'sa') where event = 'promoted' and name = '회원4') = 1, '대기 → 확정');
select pg_temp.ok((select not by_other from session_attendance_log(:'sa') where event = 'cancel' and name = '회원3'), '본인 취소');
select pg_temp.ok((select by_other and actor_name = '회원1' from session_attendance_log(:'sa') where event = 'cancel' and name = '회원5'), '운영진이 취소하면 누가 했는지');

-- 시각을 옮겨서: 운동 A는 어제 끝남, 회원3 취소는 당일, 회원5 취소는 시작 후. 회원2는 도착, 회원4는 도착 기록 없음
reset role;
update sessions set opens_at = now() - interval '3 day',
                    starts_at = date_trunc('day', now() at time zone 'Asia/Seoul') at time zone 'Asia/Seoul' - interval '1 day' + interval '19 hour',
                    ends_at   = date_trunc('day', now() at time zone 'Asia/Seoul') at time zone 'Asia/Seoul' - interval '1 day' + interval '22 hour'
 where id = :'sa';
update registrations r set canceled_at = s.starts_at - interval '3 hour' from sessions s where s.id = r.session_id and r.session_id = :'sa' and r.user_id = pg_temp.u(3);
update registrations r set canceled_at = s.starts_at + interval '10 minute' from sessions s where s.id = r.session_id and r.session_id = :'sa' and r.user_id = pg_temp.u(5);
update registrations r set checked_in_at = s.starts_at from sessions s where s.id = r.session_id and r.session_id = :'sa' and r.user_id = pg_temp.u(2);
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select pg_temp.ok((select timing = 'same_day' and minutes_before = 180 from session_attendance_log(:'sa') where event = 'cancel' and name = '회원3'), '당일 취소, 시작 3시간 전');
select pg_temp.ok((select timing from session_attendance_log(:'sa') where event = 'cancel' and name = '회원5') = 'after_start', '시작 후 취소');
select pg_temp.ok((select count(*) from session_attendance_log(:'sa') where event = 'checkin') = 1, '도착');
select pg_temp.ok((select array_agg(name) from session_attendance_log(:'sa') where event = 'no_arrival') = array['회원4'], '도착 기록 없음 (확정인데 안 옴)');

-- 운동 B: 아무도 도착 처리 안 함 → 도착 기록 없음으로 세지 않음
select create_flash(:'club', '운동 B', '', now() + interval '2 hour', now() + interval '4 hour', 8, 1, now() - interval '1 hour') as sb \gset
select pg_temp.as_user(pg_temp.u(4)); select register(:'sb');
reset role;
update sessions set opens_at = now() - interval '1 day', starts_at = now() - interval '5 hour', ends_at = now() - interval '3 hour' where id = :'sb';
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select pg_temp.ok(not exists (select 1 from session_attendance_log(:'sb') where event = 'no_arrival'), '도착 처리를 안 쓴 운동은 도착 기록 없음으로 안 셈');

-- 회원별 요약
select pg_temp.ok((select applied = 1 and canceled = 1 and same_day_canceled = 1 from member_attendance(:'club') where name = '회원3'), '회원3: 당일 취소 1');
select pg_temp.ok((select same_day_canceled = 1 from member_attendance(:'club') where name = '회원5'), '시작 후 취소도 당일 취소로 셈');
select pg_temp.ok((select applied = 2 and attended = 0 and no_arrival = 1 and canceled = 0 from member_attendance(:'club') where name = '회원4'), '회원4: 신청 2, 도착 기록 없음 1');
select pg_temp.ok((select applied = 1 and attended = 1 from member_attendance(:'club') where name = '회원2'), '회원2: 참석 1');
select pg_temp.ok((select applied = 0 from member_attendance(:'club') where name = '회원6'), '신청 없는 회원도 목록에');

-- 회원 상세
select pg_temp.ok((select count(*) from member_attendance_detail(:'club', pg_temp.u(4))) = 2
              and (select no_arrival from member_attendance_detail(:'club', pg_temp.u(4)) where title = '운동 A')
              and not (select no_arrival from member_attendance_detail(:'club', pg_temp.u(4)) where title = '운동 B'), '회원4 상세');
select pg_temp.ok((select by_other and timing = 'after_start' from member_attendance_detail(:'club', pg_temp.u(5))), '회원5 상세: 운영진이 시작 후 취소');
reset role;
