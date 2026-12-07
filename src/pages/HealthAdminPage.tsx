import { useCallback, useEffect, useState } from 'react'
import { Link, Navigate } from 'react-router-dom'
import { IconChevronLeft } from '../components/icons'
import { useToast } from '../components/toast'
import { Badge, Button, Card, Empty, List, ListSkeleton, Page, SectionTitle } from '../components/ui'
import { errorMessage, supabase } from '../lib/supabase'

interface ErrorGroup {
  fingerprint: string
  kind: 'error' | 'unhandled' | 'render' | 'api'
  message: string
  count: number
  count_24h: number
  users: number
  first_at: string
  last_at: string
  path: string | null
  stack: string | null
  detail: Record<string, unknown> | null
  user_agent: string | null
  app_version: string | null
  acked: boolean
}
interface CronJob {
  name: string
  schedule: string
  active: boolean
  last_status: string | null
  last_start: string | null
  last_end: string | null
  last_message: string | null
  fails_24h: number
  runs_24h: number
}
interface Health {
  now: string
  errors: ErrorGroup[]
  cron: CronJob[]
  push: {
    created_24h: number
    pushed_24h: number
    failed_24h: number
    stuck: number
    subscriptions: number
    configured: boolean
    errors: { error: string; count: number; last_at: string }[]
  }
  net: { total: number; failed: number; last_error: string | null } | null
  usage: {
    db_size_mb: number
    users: number
    clubs: number
    active_users_7d: number
    sessions_7d: number
    matches_7d: number
    errors_24h: number
    error_users_24h: number
  }
}

const KIND_LABEL: Record<ErrorGroup['kind'], string> = {
  error: '스크립트',
  unhandled: '처리 안 된 오류',
  render: '화면 깨짐',
  api: '서버 응답',
}

/** 자동 작업 이름과 '이 시간보다 오래 안 돌면 멈춘 것' 기준(분) */
const JOBS: Record<string, { label: string; staleMin: number }> = {
  'notifications-tick': { label: '알림·푸시 보내기 (매분)', staleMin: 5 },
  'generate-regular-sessions': { label: '정기운동 일정 만들기 (매시)', staleMin: 90 },
  'notifications-cleanup': { label: '지난 알림 정리 (10분마다)', staleMin: 30 },
  'client-errors-cleanup': { label: '오래된 오류 기록 정리 (매일)', staleMin: 60 * 26 },
}

const FREE_DB_MB = 500 // Supabase 무료 플랜 DB 용량

function ago(iso: string | null, now: number): string {
  if (!iso) return '기록 없음'
  const m = Math.max(0, Math.round((now - Date.parse(iso)) / 60000))
  if (m < 1) return '방금'
  if (m < 60) return `${m}분 전`
  const h = Math.round(m / 60)
  if (h < 48) return `${h}시간 전`
  return `${Math.round(h / 24)}일 전`
}

/** 서비스 관리자: 앱 오류, 자동 작업, 푸시, 사용량 */
export default function HealthAdminPage() {
  const toast = useToast()
  const [h, setH] = useState<Health | null>(null)
  const [denied, setDenied] = useState(false)
  const [open, setOpen] = useState<string | null>(null)
  const [showAcked, setShowAcked] = useState(false)
  const [loading, setLoading] = useState(false)

  const load = useCallback(async () => {
    setLoading(true)
    const { data, error } = await supabase.rpc('platform_health')
    setLoading(false)
    if (error) {
      if (error.message === 'forbidden') setDenied(true)
      else toast.error(errorMessage(error))
      return
    }
    setH(data as Health)
  }, [toast])

  useEffect(() => {
    void load()
  }, [load])

  const ack = async (fp: string) => {
    const { error } = await supabase.rpc('ack_client_error', { p_fingerprint: fp })
    if (error) return toast.error(errorMessage(error))
    toast.info('확인함으로 표시했어요. 같은 오류가 또 나면 다시 보여요')
    await load()
  }

  const back = (
    <Link to="/admin/clubs" className="-ml-1 inline-flex items-center gap-0.5 text-sm font-medium text-ink-soft">
      <IconChevronLeft className="h-4 w-4" />
      서비스 관리
    </Link>
  )
  if (denied) return <Navigate to="/clubs" replace />
  if (!h)
    return (
      <Page title="시스템 상태" back={back}>
        <ListSkeleton rows={3} />
      </Page>
    )

  const now = Date.parse(h.now)
  const fresh = h.errors.filter((e) => !e.acked)
  const shown = showAcked ? h.errors : fresh
  const jobProblem = (j: CronJob) => {
    const rule = JOBS[j.name]
    if (!j.active) return '꺼져 있어요'
    if (j.last_status === 'failed') return '마지막 실행 실패'
    if (rule && (!j.last_start || now - Date.parse(j.last_start) > rule.staleMin * 60000)) return '멈춘 것 같아요'
    return null
  }
  const problems = [
    fresh.some((e) => e.count_24h > 0) && `새 오류 ${fresh.filter((e) => e.count_24h > 0).length}종류`,
    h.cron.some(jobProblem) && '자동 작업 이상',
    h.push.stuck > 0 && `푸시 ${h.push.stuck}건 밀림`,
    !h.push.configured && '푸시 설정 없음',
    h.usage.db_size_mb > FREE_DB_MB * 0.8 && 'DB 용량 80% 넘음',
  ].filter(Boolean) as string[]

  return (
    <Page title="시스템 상태" back={back}>
      <Card className={`mb-5 ${problems.length ? 'border-danger/30 bg-danger/5' : 'border-court-200 bg-court-50'}`}>
        <div className="flex items-center justify-between gap-3">
          <p className={`text-[17px] font-bold ${problems.length ? 'text-danger' : 'text-court-700'}`}>
            {problems.length ? '살펴볼 게 있어요' : '모두 정상이에요'}
          </p>
          <Button variant="secondary" className="h-9 px-3 text-sm" disabled={loading} onClick={() => void load()}>
            새로고침
          </Button>
        </div>
        {problems.length > 0 && <p className="mt-1 text-sm text-ink">{problems.join(' · ')}</p>}
        <p className="mt-1 text-xs text-ink-faint">{new Date(h.now).toLocaleString('ko-KR')} 기준</p>
      </Card>

      <SectionTitle>사용량</SectionTitle>
      <div className="mb-6 grid grid-cols-2 gap-2">
        {[
          ['최근 7일 활동한 사람', `${h.usage.active_users_7d}명`, `가입 ${h.usage.users}명 · 동아리 ${h.usage.clubs}개`],
          ['최근 7일 운동·경기', `${h.usage.sessions_7d}회`, `경기 ${h.usage.matches_7d}개`],
          ['오늘 오류', `${h.usage.errors_24h}건`, `${h.usage.error_users_24h}명에게서`],
          ['DB 용량', `${h.usage.db_size_mb}MB`, `무료 한도 ${FREE_DB_MB}MB의 ${Math.round((h.usage.db_size_mb / FREE_DB_MB) * 100)}%`],
        ].map(([label, value, sub]) => (
          <div key={label} className="rounded-xl border border-black/[0.06] bg-white px-3 py-2.5">
            <p className="text-xs text-ink-soft">{label}</p>
            <p className="score text-[22px] font-semibold text-ink">{value}</p>
            <p className="text-[11px] text-ink-faint">{sub}</p>
          </div>
        ))}
      </div>

      <SectionTitle
        right={
          h.errors.length > fresh.length ? (
            <button type="button" className="text-sm font-medium text-ink-soft" onClick={() => setShowAcked((v) => !v)}>
              {showAcked ? '새 오류만' : `확인한 것도 보기 (${h.errors.length - fresh.length})`}
            </button>
          ) : undefined
        }
      >
        앱 오류 <span className="text-sm font-medium text-ink-faint">최근 7일</span>
      </SectionTitle>
      {shown.length === 0 ? (
        <Empty title="새 오류가 없어요">사용자 폰에서 오류가 나면 여기에 모여요.</Empty>
      ) : (
        <List className="mb-6">
          {shown.map((e) => (
            <div key={e.fingerprint} className={`px-4 py-3 ${e.acked ? 'opacity-60' : ''}`}>
              <button type="button" className="block w-full text-left" onClick={() => setOpen(open === e.fingerprint ? null : e.fingerprint)}>
                <span className="flex items-center gap-1.5">
                  <Badge tone={e.kind === 'render' ? 'danger' : e.kind === 'api' ? 'shuttle' : 'neutral'}>{KIND_LABEL[e.kind]}</Badge>
                  {e.acked && <Badge tone="outline">확인함</Badge>}
                  <span className="ml-auto shrink-0 text-xs text-ink-faint">{ago(e.last_at, now)}</span>
                </span>
                <span className="mt-1 line-clamp-2 block break-all text-[14px] font-medium text-ink">{e.message}</span>
                <span className="mt-0.5 block text-xs text-ink-soft">
                  {e.count}번 (오늘 {e.count_24h}) · {e.users}명 · {e.path ?? '경로 없음'}
                </span>
              </button>
              {open === e.fingerprint && (
                <div className="mt-2 space-y-2">
                  <p className="text-xs text-ink-soft">
                    처음 {ago(e.first_at, now)} · 앱 버전 {e.app_version ?? '?'}
                    <br />
                    {e.user_agent}
                  </p>
                  {e.detail && Object.keys(e.detail).length > 0 && (
                    <pre className="max-h-40 overflow-auto whitespace-pre-wrap break-all rounded-lg bg-floor p-2 text-[11px] text-ink-soft">
                      {JSON.stringify(e.detail, null, 2)}
                    </pre>
                  )}
                  {e.stack && (
                    <pre className="max-h-56 overflow-auto whitespace-pre-wrap break-all rounded-lg bg-floor p-2 text-[11px] text-ink-soft">{e.stack}</pre>
                  )}
                  {!e.acked && (
                    <Button variant="secondary" className="h-9 w-full text-sm" onClick={() => void ack(e.fingerprint)}>
                      확인함 (고쳤거나 무시해도 되는 오류)
                    </Button>
                  )}
                </div>
              )}
            </div>
          ))}
        </List>
      )}

      <SectionTitle>자동 작업</SectionTitle>
      {h.cron.length === 0 ? (
        <Empty title="자동 작업 정보를 읽을 수 없어요">pg_cron이 켜져 있는지 확인해 주세요.</Empty>
      ) : (
        <List className="mb-6">
          {h.cron.map((j) => {
            const problem = jobProblem(j)
            return (
              <div key={j.name} className="px-4 py-3">
                <span className="flex items-center gap-2">
                  <span className="min-w-0 flex-1 truncate text-[15px] font-medium text-ink">{JOBS[j.name]?.label ?? j.name}</span>
                  <Badge tone={problem ? 'danger' : 'court'}>{problem ?? '정상'}</Badge>
                </span>
                <span className="mt-0.5 block text-xs text-ink-soft">
                  마지막 실행 {ago(j.last_start, now)} · 24시간 {j.runs_24h}번{j.fails_24h > 0 ? `, 실패 ${j.fails_24h}번` : ''}
                </span>
                {j.last_status === 'failed' && j.last_message && (
                  <span className="mt-1 block break-all rounded-lg bg-danger/5 px-2 py-1 text-[11px] text-danger">{j.last_message}</span>
                )}
              </div>
            )
          })}
        </List>
      )}

      <SectionTitle>푸시 알림</SectionTitle>
      <Card className="mb-6">
        {!h.push.configured && (
          <p className="mb-2 rounded-lg bg-danger/5 px-3 py-2 text-sm text-danger">푸시 함수 주소가 Vault에 없어요. 알림은 앱 안에만 쌓이고 폰으로는 안 가요.</p>
        )}
        <div className="grid grid-cols-4 gap-2 text-center">
          {[
            ['알림 생성', h.push.created_24h],
            ['보냄', h.push.pushed_24h],
            ['실패', h.push.failed_24h],
            ['밀림', h.push.stuck],
          ].map(([l, v]) => (
            <div key={l as string}>
              <p className="score text-[22px] font-semibold text-ink">{v}</p>
              <p className="text-[11px] text-ink-soft">{l}</p>
            </div>
          ))}
        </div>
        <p className="mt-2 text-xs text-ink-faint">
          최근 24시간 · 푸시를 켠 기기 {h.push.subscriptions}대. 밀림은 5분 넘게 처리 안 된 알림이에요(알림 보내기 작업이 멈췄을 때 늘어나요).
          {h.net && ` 푸시 함수 호출 ${h.net.total}번 중 실패 ${h.net.failed}번.`}
        </p>
        {h.net?.last_error && <p className="mt-1 break-all text-xs text-danger">마지막 호출 오류: {h.net.last_error}</p>}
        {h.push.errors.length > 0 && (
          <ul className="mt-2 space-y-1">
            {h.push.errors.map((x) => (
              <li key={x.error} className="break-all text-xs text-ink-soft">
                <span className="font-semibold text-ink">{x.count}건</span> {x.error} ({ago(x.last_at, now)})
              </li>
            ))}
          </ul>
        )}
      </Card>
    </Page>
  )
}
