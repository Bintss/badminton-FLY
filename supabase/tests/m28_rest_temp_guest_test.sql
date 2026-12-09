-- 휴식, 1회 게스트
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
  select ('d2800000-0000-0000-0000-0000000000' || lpad(n::text, 2, '0'))::uuid;
$$;
grant execute on all functions in schema pg_temp to authenticated;

insert into auth.users (id, raw_user_meta_data) select pg_temp.u(n), jsonb_build_object('name', '선수' || n) from generate_series(1, 9) n;
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select create_club('휴식 테스트') as club \gset
do $$ declare i int; c uuid := (select id from clubs where name = '휴식 테스트'); begin
  for i in 2..9 loop perform pg_temp.as_user(pg_temp.u(i)); perform request_join(c); end loop;
  perform pg_temp.as_user(pg_temp.u(1));
  for i in 2..9 loop perform decide_member(c, pg_temp.u(i), true); end loop;
end $$;
select create_flash(:'club', '번개', '', now() + interval '1 hour', now() + interval '3 hour', 12, 1, now() - interval '1 hour') as fs \gset
do $$ declare i int; s uuid := (select id from sessions where title = '번개' and club_id = (select id from clubs where name = '휴식 테스트')); begin
  for i in 1..9 loop perform pg_temp.as_user(pg_temp.u(i)); perform register(s); end loop;
end $$;
select pg_temp.as_user(pg_temp.u(1));
select array_agg(r.id order by p.n)::text as r
  from registrations r join (select pg_temp.u(n) as uid, n from generate_series(1, 9) n) p on p.uid = r.user_id
 where r.session_id = :'fs' \gset
select set_checked_in(x, true) from unnest(:'r'::uuid[]) x where x <> (:'r'::uuid[])[9];

-- ── 휴식 ───────────────────────────────────────────────────────
select pg_temp.fails(format('select set_resting(%L, true)', (:'r'::uuid[])[9]), 'not_here', '안 온 사람은 휴식 불가');
-- 코트1: 1~4 경기 중. 대기: A(5,6,7,8), B(1,2,3,5)
select (create_match(:'fs', (:'r'::uuid[])[1:4])).match_id as m1 \gset
select (create_match(:'fs', (:'r'::uuid[])[5:8])).match_id as ma \gset
select (create_match(:'fs', array[(:'r'::uuid[])[1], (:'r'::uuid[])[2], (:'r'::uuid[])[3], (:'r'::uuid[])[5]])).match_id as mb \gset
-- 확정자(선수6)도 휴식 처리 가능, 본인 아니어도
select pg_temp.as_user(pg_temp.u(6));
select set_resting((:'r'::uuid[])[8], true);
select set_resting((:'r'::uuid[])[8], true);   -- 두 번 눌러도 그대로
reset role;
select pg_temp.ok((select rest_at is not null from session_player_stats where registration_id = (:'r'::uuid[])[8]), '휴식 표시 (보기에도 나옴)');
select pg_temp.ok((select status = 'queued' from matches where id = :'ma'), '휴식해도 대기 경기는 그대로');
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select finish_match(:'m1');
reset role;
select pg_temp.ok((select status = 'playing' and court_no = 1 from matches where id = :'mb'), '휴식 중인 사람이 든 경기는 건너뛰고 다음 경기가 들어감');
select pg_temp.ok((select status = 'queued' from matches where id = :'ma'), '건너뛴 경기는 대기 맨 앞에 그대로');
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select finish_match(:'mb');
reset role;
select pg_temp.ok((select count(*) = 0 from matches where session_id = :'fs' and status = 'playing'), '코트가 비어도 휴식 경기는 안 들어감');
set role authenticated;
select pg_temp.as_user(pg_temp.u(8));
select set_resting((:'r'::uuid[])[8], false);
reset role;
select pg_temp.ok((select status = 'playing' and court_no = 1 from matches where id = :'ma'), '복귀하면 바로 빈 코트에 들어감');
-- 경기 중에도 휴식 표시 가능, 퇴근하면 휴식 표시 지워짐
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select set_resting((:'r'::uuid[])[5], true);
reset role;
select pg_temp.ok((select rest_at is not null from registrations where id = (:'r'::uuid[])[5]), '경기 중에도 휴식 예약');
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select set_resting((:'r'::uuid[])[4], true);
select set_left((:'r'::uuid[])[4], true);
reset role;
select pg_temp.ok((select rest_at is null and left_at is not null from registrations where id = (:'r'::uuid[])[4]), '퇴근하면 휴식 표시 지워짐');
set role authenticated;
select pg_temp.as_user(pg_temp.u(9));   -- 안 온 사람은 대진판 조작은 가능하지만…
select pg_temp.fails(format('select set_resting(%L, true)', (:'r'::uuid[])[4]), 'not_here', '퇴근한 사람은 휴식 불가');

-- ── 1회 게스트 ─────────────────────────────────────────────────
select pg_temp.as_user(pg_temp.u(1));
select finish_match(:'ma');
select set_resting((:'r'::uuid[])[5], false);
select (create_match_with_temp(:'fs', array[(:'r'::uuid[])[1], null, (:'r'::uuid[])[2], null]::uuid[])).match_id as mt \gset
reset role;
select pg_temp.ok((select count(*) = 2 from registrations where session_id = :'fs' and temp_guest and status = 'confirmed'), '빈 자리마다 1회 게스트');
select pg_temp.ok((select array_agg(r.guest_name order by r.guest_name) = '{게스트 1,게스트 2}' from registrations r where session_id = :'fs' and temp_guest), '이름은 게스트 1, 2');
select pg_temp.ok((select array_agg(coalesce(r.guest_name, '선수') || mp.team order by mp.team, r.guest_name nulls first)::text = '{선수1,"게스트 11",선수2,"게스트 22"}'
                     from match_players mp join registrations r on r.id = mp.registration_id where mp.match_id = :'mt'), '고른 순서대로 팀 (선수1·게스트1 vs 선수2·게스트2)');
select pg_temp.ok((select status = 'playing' from matches where id = :'mt'), '빈 코트면 바로 시작');
select pg_temp.ok((select count(*) = 2 from session_player_stats where session_id = :'fs' and temp_guest and is_playing), '경기 중엔 대진판에 보임');
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select finish_match(:'mt');
reset role;
select pg_temp.ok((select count(*) = 0 from session_player_stats where session_id = :'fs' and temp_guest), '경기가 끝나면 명단에서 빠짐');
select pg_temp.ok((select count(*) = 2 from match_players mp join registrations r on r.id = mp.registration_id where mp.match_id = :'mt' and r.temp_guest), '지난 경기 기록은 남음');
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select undo_finish_match(:'mt');
reset role;
select pg_temp.ok((select count(*) = 2 from session_player_stats where session_id = :'fs' and temp_guest and is_playing), '종료를 되돌리면 다시 들어옴');
-- 대기 경기에서 취소해도 빠짐, 번호는 이어서
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select (create_match_with_temp(:'fs', array[null, (:'r'::uuid[])[6], (:'r'::uuid[])[7], (:'r'::uuid[])[3]]::uuid[])).match_id as mq \gset
reset role;
select pg_temp.ok((select guest_name = '게스트 3' from registrations r join match_players mp on mp.registration_id = r.id where mp.match_id = :'mq' and r.temp_guest), '번호는 이어서 게스트 3');
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select cancel_match(:'mq');
reset role;
select pg_temp.ok((select r.status = 'canceled' from registrations r join match_players mp on mp.registration_id = r.id where mp.match_id = :'mq' and r.temp_guest), '대기 경기를 지우면 1회 게스트도 빠짐');
-- 실패하면 아무것도 안 남음 (같은 사람 두 번)
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select pg_temp.fails(format('select create_match_with_temp(%L, array[%L, %L, null, null]::uuid[])', :'fs', (:'r'::uuid[])[6], (:'r'::uuid[])[6]), 'need_four_players', '같은 사람 두 번이면 실패');
select pg_temp.fails(format('select create_match_with_temp(%L, array[null, null]::uuid[])', :'fs'), 'need_four_players', '4칸이 아니면 실패');
reset role;
select pg_temp.ok((select count(*) = 3 from registrations where session_id = :'fs' and temp_guest), '실패한 시도는 게스트를 남기지 않음');
-- 참석 기록·정원·참석 명단에 안 나옴
select pg_temp.ok((select confirmed_count = 9 from session_overview where id = :'fs'), '정원 인원에 안 셈');
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select pg_temp.ok((select count(*) = 0 from session_attendance_log(:'fs') where name like '게스트 %'), '참석 기록에 안 나옴');
reset role;
