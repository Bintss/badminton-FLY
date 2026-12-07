-- 20261207000000_monitoring.sql 되돌리기
-- 순서: 앱 커밋을 먼저 revert하고 배포한 뒤 이 SQL을 실행 (앱이 log_client_error를 부르기 때문)
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'client-errors-cleanup';
  end if;
end $$;
drop function public.cleanup_client_errors();
drop function public.platform_health();
drop function public.ack_client_error(text);
drop function public.log_client_error(text, text, text, text, jsonb, text, text);
drop table public.client_error_acks;
drop table public.client_errors;
