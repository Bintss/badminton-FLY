-- 20261208000000_attendance_log.sql 되돌리기 (앱 커밋을 먼저 revert하고 배포한 뒤)
drop function public.member_attendance_detail(uuid, uuid, int);
drop function public.member_attendance(uuid, int);
drop function public.session_attendance_log(uuid);
drop function public.cancel_timing(timestamptz, timestamptz, text);
