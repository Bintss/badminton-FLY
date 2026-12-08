-- 대기→확정 알림, 운동 변경·취소 알림, 자율 경기 종료 되돌리기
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
  select ('d2700000-0000-0000-0000-0000000000' || lpad(n::text, 2, '0'))::uuid;
$$;
grant execute on all functions in schema pg_temp to authenticated;

insert into auth.users (id, raw_user_meta_data) select pg_temp.u(n), jsonb_build_object('name', '회원' || n) from generate_series(1, 9) n;
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select create_club('알림 되돌리기 테스트') as club \gset
do $$ declare i int; c uuid := (select id from clubs where name = '알림 되돌리기 테스트'); begin
  for i in 2..9 loop perform pg_temp.as_user(pg_temp.u(i)); perform request_join(c); end loop;
  perform pg_temp.as_user(pg_temp.u(1));
  for i in 2..9 loop perform decide_member(c, pg_temp.u(i), true); end loop;
end $$;

-- ── 1) 대기 → 확정 ─────────────────────────────────────────────
-- 하루 뒤 운동, 정원 2: 회원2·3 확정, 회원4 대기
select create_flash(:'club', '내일운동', '체육관', now() + interval '1 day', now() + interval '1 day 3 hour', 2, 1, now() - interval '1 hour') as s \gset
select pg_temp.as_user(pg_temp.u(2)); select register(:'s');
select pg_temp.as_user(pg_temp.u(3)); select register(:'s');
select pg_temp.as_user(pg_temp.u(4)); select register(:'s');
select pg_temp.as_user(pg_temp.u(2));
select cancel_registration((select id from registrations where session_id = :'s' and user_id = pg_temp.u(2) and status <> 'canceled'));
reset role;
select pg_temp.ok((select count(*) = 1 from notifications where user_id = pg_temp.u(4) and kind = 'promoted' and session_id = :'s'
                    and body like '내일운동, %대기에서 확정됐어요%' and url like '%/s/' || :'s'), '대기에서 확정되면 본인에게 알림');
select pg_temp.ok((select count(*) = 0 from notifications where kind = 'promoted_late' and session_id = :'s'), '시작까지 3시간 넘게 남으면 운영진 알림 없음');

-- 2시간 뒤 운동: 회원1(운영진)이 아닌 회원5가 취소해 회원7 확정 → 운영진에게도
select pg_temp.as_user(pg_temp.u(1));
select create_flash(:'club', '곧운동', '', now() + interval '2 hour', now() + interval '4 hour', 1, 1, now() - interval '1 hour') as s2 \gset
select pg_temp.as_user(pg_temp.u(5)); select register(:'s2');
select pg_temp.as_user(pg_temp.u(7)); select register(:'s2');
-- 알림 끈 회원8은 받지 않음 (대기에 넣고 확인)
select pg_temp.as_user(pg_temp.u(8)); select set_notification_pref('promoted', false); select register(:'s2');
select pg_temp.as_user(pg_temp.u(5));
select cancel_registration((select id from registrations where session_id = :'s2' and user_id = pg_temp.u(5) and status <> 'canceled'));
reset role;
select pg_temp.ok((select count(*) = 1 from notifications where user_id = pg_temp.u(7) and kind = 'promoted' and session_id = :'s2'), '직전 확정 본인 알림');
select pg_temp.ok((select count(*) = 1 from notifications where user_id = pg_temp.u(1) and kind = 'promoted_late' and session_id = :'s2'
                    and body like '회원7님이 곧운동 시작 2시간 전에%'), '시작 3시간 안 확정은 운영진에게도');
-- 운영진이 직접 확정하면 본인에게 운영진 알림은 안 감
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select roster_remove((select id from registrations where session_id = :'s2' and user_id = pg_temp.u(7) and status <> 'canceled'));
reset role;
select pg_temp.ok((select status = 'confirmed' from registrations where session_id = :'s2' and user_id = pg_temp.u(8) and status <> 'canceled'), '회원8 확정됨');
select pg_temp.ok((select count(*) = 0 from notifications where user_id = pg_temp.u(8) and kind = 'promoted'), '알림 끈 사람은 받지 않음');
select pg_temp.ok((select count(*) = 1 from notifications where user_id = pg_temp.u(1) and kind = 'promoted_late' and session_id = :'s2'), '직접 처리한 운영진에겐 직전 확정 알림 안 감');

-- ── 2) 운동 변경·취소 ─────────────────────────────────────────
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select register(:'s');   -- 운영진 본인도 신청 (대기)
select update_session(:'s', '내일운동', '새체육관', now() + interval '1 day 1 hour', now() + interval '1 day 4 hour', 1, (select opens_at from sessions where id = :'s'));
reset role;
select pg_temp.ok((select count(*) = 1 from notifications where user_id = pg_temp.u(3) and kind = 'session_changed' and session_id = :'s'
                    and title = '운동 일정이 바뀌었어요' and body like '내일운동. 시간 % → %, 장소 체육관 → 새체육관'), '시간·장소 변경 알림 (확정자)');
select pg_temp.ok((select count(*) = 1 from notifications where user_id = pg_temp.u(4) and kind = 'session_changed' and session_id = :'s'), '확정자 회원4도 받음');
select pg_temp.ok((select count(*) = 0 from notifications where user_id = pg_temp.u(2) and kind = 'session_changed'), '취소한 사람은 받지 않음');
select pg_temp.ok((select count(*) = 0 from notifications where user_id = pg_temp.u(1) and kind = 'session_changed'), '바꾼 사람은 받지 않음');
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select update_session(:'s', '내일운동 (이름만)', '새체육관', (select starts_at from sessions where id = :'s'), (select ends_at from sessions where id = :'s'), 1, (select opens_at from sessions where id = :'s'));
reset role;
select pg_temp.ok((select count(*) = 1 from notifications where user_id = pg_temp.u(3) and kind = 'session_changed'), '이름만 바꾸면 알리지 않음');
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select cancel_session(:'s');
reset role;
select pg_temp.ok((select count(*) = 1 from notifications where user_id = pg_temp.u(3) and kind = 'session_changed' and title = '운동이 취소됐어요'), '취소 알림');
select pg_temp.ok((select count(*) = 0 from notifications where user_id = pg_temp.u(1) and kind = 'session_changed'), '취소한 운영진은 받지 않음');

-- ── 3) 경기 종료 되돌리기 ─────────────────────────────────────
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select create_flash(:'club', '번개', '', now() + interval '1 hour', now() + interval '3 hour', 12, 1, now() - interval '1 hour') as fs \gset
do $$ declare i int; s uuid := (select id from sessions where title = '번개' and club_id = (select id from clubs where name = '알림 되돌리기 테스트')); begin
  for i in 1..9 loop perform pg_temp.as_user(pg_temp.u(i)); perform register(s); end loop;
end $$;
select pg_temp.as_user(pg_temp.u(1));
select array_agg(r.id order by p.n)::text as r
  from registrations r join (select pg_temp.u(n) as uid, n from generate_series(1, 9) n) p on p.uid = r.user_id
 where r.session_id = :'fs' \gset
select set_checked_in(x, true) from unnest(:'r'::uuid[]) x;
select (create_match(:'fs', (:'r'::uuid[])[1:4])).match_id as m1 \gset
select (create_match(:'fs', (:'r'::uuid[])[5:8])).match_id as m2 \gset
select (create_match(:'fs', array[(:'r'::uuid[])[9], (:'r'::uuid[])[1], (:'r'::uuid[])[2], (:'r'::uuid[])[3]])).match_id as m3 \gset
select pg_temp.fails(format('select undo_finish_match(%L)', :'m1'), 'cannot_undo', '경기 중인 경기는 되돌릴 게 없음');
select finish_match(:'m1');
reset role;
select pg_temp.ok((select status = 'playing' and court_no = 1 from matches where id = :'m2'), '종료하면 다음 대기 경기가 코트에 들어감');
select count(*) as n_before from notifications where kind = 'court_assigned' \gset
set role authenticated;
select pg_temp.as_user(pg_temp.u(9));   -- 확정자도 대진판 조작 가능
select undo_finish_match(:'m1');
reset role;
select pg_temp.ok((select status = 'playing' and court_no = 1 and finished_at is null from matches where id = :'m1'), '되돌리면 다시 경기 중');
select pg_temp.ok((select status = 'queued' and court_no is null and started_at is null from matches where id = :'m2'), '들어갔던 경기는 대기로');
select pg_temp.ok((select queue_pos < (select queue_pos from matches where id = :'m3') from matches where id = :'m2'), '대기 맨 앞으로');
select pg_temp.ok((select count(*) = :n_before from notifications where kind = 'court_assigned'), '되돌린 경기는 코트 알림을 다시 보내지 않음');
select pg_temp.ok((select count(*) = 1 from activity_log where action = 'board.undo_finish'), '활동 기록');

-- 2분 지나면 불가
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select finish_match(:'m1');
reset role;
update matches set finished_at = now() - interval '3 minutes' where id = :'m1';
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select pg_temp.fails(format('select undo_finish_match(%L)', :'m1'), 'undo_expired', '2분 지나면 되돌릴 수 없음');
-- 다음 경기 다시 들어감 확인 후, 그 선수가 다른 경기 중이면 불가
reset role;
update matches set finished_at = now() where id = :'m1';
select pg_temp.ok((select status = 'playing' from matches where id = :'m2'), 'm2 다시 경기 중');
-- 코트를 하나 늘리면 m3(선수1·2·3 포함)가 코트2에 들어감
set role authenticated;
select pg_temp.as_user(pg_temp.u(1));
select set_court_count(:'fs', 2);
select pg_temp.fails(format('select undo_finish_match(%L)', :'m1'), 'player_busy', '선수가 다른 코트에서 경기 중이면 불가');
reset role;
select pg_temp.ok((select status = 'playing' and court_no = 1 from matches where id = :'m2'), '실패하면 아무것도 바뀌지 않음');
