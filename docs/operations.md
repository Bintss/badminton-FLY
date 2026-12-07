# 운영 안내

## 1. 마이그레이션: Supabase CLI로 적용 (처음 한 번 전환)

지금까지는 SQL Editor에서 손으로 실행해서, 운영 DB가 어떤 마이그레이션을 적용했는지 기록이 없었다.
CLI로 바꾸면 `npx supabase db push` 한 줄로 **아직 안 한 것만 순서대로** 적용된다.

### 처음 한 번 (Windows PowerShell, 저장소 폴더에서)

1. **운영 DB 상태 확인**: SQL Editor에 `supabase/ops/check_applied_migrations.sql`을 붙여 실행
   - 모두 `적용됨`이면 맨 아래 줄에 `npx supabase migration repair --status applied ...` 명령이 나온다 → 복사
   - `빠짐`이 있으면 그 파일부터 SQL Editor로 순서대로 실행하고 다시 확인
2. `npx supabase login` — 브라우저가 열리면 로그인
3. `npx supabase init` — `supabase/config.toml`이 생긴다 (VS Code 설정 질문은 N). 기존 migrations 폴더는 그대로
4. `npx supabase link --project-ref <프로젝트 ref>` — ref는 대시보드 주소 `supabase.com/dashboard/project/<ref>`. DB 비밀번호를 묻는다
5. 1번에서 복사한 `migration repair` 명령 실행 — "이 28개는 이미 적용됨"으로 기록만 남긴다 (SQL은 실행 안 함)
6. `npx supabase migration list` — Local과 Remote가 나란히 보인다. Remote가 비어 있는 건 `20261207000000`(모니터링) 하나여야 정상
7. `npx supabase db push` — 목록을 보여주고 확인을 받은 뒤 모니터링 마이그레이션을 적용

`supabase/config.toml`은 커밋해도 된다(비밀 없음). `supabase/.temp`(프로젝트 ref 등)는 init이 .gitignore에 넣는다.

### 앞으로

- 새 마이그레이션이 생기면: `npx supabase db push` → 그다음 `git push`
- 적용 상태 확인: `npx supabase migration list`
- 되돌리기 SQL(`supabase/rollback/*_down.sql`)은 CLI가 모른다. 되돌릴 때는 SQL Editor로 실행한 뒤
  `npx supabase migration repair --status reverted <버전>`으로 기록도 되돌린다
- 푸시 함수 배포도 CLI로 가능: `npx supabase functions deploy send-push`
- **절대 db push에 넣지 말 것**: `supabase/tests/`의 파일(특히 local_fixtures.sql)은 로컬 테스트 전용. CLI는 migrations 폴더만 읽는다

## 2. 모니터링: 서비스 관리 > 시스템 상태

서비스 관리자(platform_admins)만 볼 수 있다. 동아리 목록 > 서비스 관리 > 시스템 상태.

- **맨 위 요약**: 문제가 있으면 빨간색으로 무엇인지 한 줄
- **앱 오류**: 사용자 폰에서 난 오류를 같은 것끼리 묶어서 보여준다 (최근 7일, 30일 지나면 자동 삭제)
  - 화면 깨짐: 화면을 그리다 오류 → 사용자에게는 "새로고침" 안내 화면이 뜬다
  - 서버 응답: 앱이 모르는 서버 오류("문제가 생겼어요: ..."로 뜬 것)
  - 스크립트 / 처리 안 된 오류: 그 밖의 자바스크립트 오류
  - 누르면 스택·기기·앱 버전. 고쳤으면 "확인함" → 같은 오류가 또 나면 다시 보인다
- **자동 작업**: 크론 작업별 마지막 실행·실패. 알림 보내기는 5분, 정기운동 만들기는 90분 넘게 안 돌면 "멈춘 것 같아요"
- **푸시 알림**: 24시간 생성·보냄·실패·밀림. 밀림이 계속 늘면 알림 보내기 작업이나 send-push 함수 문제
- **사용량**: 7일 활동 인원, 오늘 오류, DB 용량(무료 500MB 대비)

오류 기록은 한 사람 10분에 30건, 로그인 전 전체 1시간 300건까지만 쌓인다 (폭주 방지).

## 3. 백업

`docs/db-backup.yml`을 `.github/workflows/db-backup.yml`로 옮기고 파일 맨 위 설명대로 Secrets 두 개를 넣는다.
매일 03:30(KST)에 백업하고, Actions 탭에서 `Run workflow`로 바로 돌려볼 수 있다. 첫 실행이 성공하는지 꼭 확인.

### 복구 (필요할 때)

```bash
gpg -d backup-20261208-0330.tar.gpg | tar -xf -      # 암호 입력
# 새 Supabase 프로젝트라면: 먼저 npx supabase db push 로 스키마를 만든 뒤 데이터만 넣는다
pg_restore --data-only --no-owner --disable-triggers -d "$DB_URL" auth-20261208-0330.dump
pg_restore --data-only --no-owner --disable-triggers -d "$DB_URL" public-20261208-0330.dump
# 같은 프로젝트에서 특정 테이블만 살릴 때: pg_restore -t 테이블명 --data-only ...
```

복구는 처음에 연습용 프로젝트에서 한 번 해보는 걸 권장 (백업이 실제로 열리는지 확인).
