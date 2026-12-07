import { useCallback, useEffect, useState } from 'react'
import { DEFAULT_TZ } from '../lib/datetime'
import { errorMessage, supabase } from '../lib/supabase'
import { IconChevronDown } from './icons'
import { useToast } from './toast'
import { Badge, Card } from './ui'

export interface AttendanceEvent {
  at: string
  event: 'register' | 'waitlist' | 'fixed' | 'guest' | 'promoted' | 'cancel' | 'checkin' | 'left' | 'no_arrival'
  registration_id: string
  user_id: string | null
  name: string | null
  actor_name: string | null
  by_other: boolean
  timing: 'same_day' | 'after_start' | null
  minutes_before: number | null
}

/** 12/6 22:00 형식 (동아리 시간대) */
export function fmtAt(iso: string, tz = DEFAULT_TZ) {
  const parts = new Intl.DateTimeFormat('en-US', { timeZone: tz, month: 'numeric', day: 'numeric', hour: '2-digit', minute: '2-digit', hourCycle: 'h23' }).formatToParts(
    new Date(iso),
  )
  const get = (t: string) => parts.find((x) => x.type === t)?.value ?? ''
  return `${get('month')}/${get('day')} ${get('hour')}:${get('minute')}`
}

/** 12/6 형식 */
export function fmtDay(iso: string, tz = DEFAULT_TZ) {
  return fmtAt(iso, tz).split(' ')[0]
}

export function beforeText(min: number | null) {
  if (min === null) return ''
  if (min < 60) return `시작 ${min}분 전`
  if (min < 60 * 48) return `시작 ${Math.round(min / 60)}시간 전`
  return `시작 ${Math.round(min / 1440)}일 전`
}

export function TimingBadge({ timing }: { timing: 'same_day' | 'after_start' | null }) {
  if (timing === 'after_start') return <Badge tone="danger">시작 후 취소</Badge>
  if (timing === 'same_day') return <Badge tone="danger">당일 취소</Badge>
  return null
}

function line(e: AttendanceEvent): { text: string; tone?: 'danger' | 'muted' } {
  switch (e.event) {
    case 'register':
      return { text: '참석 신청' }
    case 'waitlist':
      return { text: '대기 신청' }
    case 'fixed':
      return { text: '고정 참석으로 자동 신청', tone: 'muted' }
    case 'guest':
      return { text: `게스트${e.actor_name ? ` (${e.actor_name}님이 데려옴)` : ''}` }
    case 'promoted':
      return { text: '대기에서 확정', tone: 'muted' }
    case 'cancel':
      return {
        text: `참석 취소${e.by_other ? (e.actor_name ? ` · ${e.actor_name}님이 취소` : ' · 탈퇴·내보내기로 자동 취소') : ''}${e.timing !== 'after_start' && e.minutes_before !== null ? ` · ${beforeText(e.minutes_before)}` : ''}`,
        tone: e.timing ? 'danger' : undefined,
      }
    case 'checkin':
      return { text: '도착', tone: 'muted' }
    case 'left':
      return { text: '퇴근', tone: 'muted' }
    case 'no_arrival':
      return { text: '도착 기록 없음', tone: 'danger' }
  }
}

/** 운동 화면(운영진): 이 운동의 참석 기록. 펼칠 때 읽고, 명단이 바뀌면 다시 읽는다 */
export function AttendanceLogCard({ sessionId, tz, refreshKey }: { sessionId: string; tz: string; refreshKey: string }) {
  const toast = useToast()
  const [open, setOpen] = useState(false)
  const [rows, setRows] = useState<AttendanceEvent[] | null>(null)
  const [all, setAll] = useState(false)

  const load = useCallback(async () => {
    const { data, error } = await supabase.rpc('session_attendance_log', { p_session: sessionId })
    if (error) return toast.error(errorMessage(error))
    setRows((data ?? []) as AttendanceEvent[])
  }, [sessionId, toast])

  useEffect(() => {
    if (open) void load()
  }, [open, load, refreshKey])

  const cancels = rows?.filter((r) => r.event === 'cancel') ?? []
  const late = cancels.filter((r) => r.timing).length
  const noArrival = rows?.filter((r) => r.event === 'no_arrival').length ?? 0
  const shown = rows ? (all ? rows : rows.slice(0, 12)) : []

  return (
    <Card className="mt-6">
      <button type="button" onClick={() => setOpen((v) => !v)} className="flex w-full items-center justify-between gap-2 text-left" aria-expanded={open}>
        <span>
          <span className="block font-semibold text-ink">참석 기록</span>
          <span className="block text-sm text-ink-soft">신청·취소·도착 순서 (운영진만 보여요)</span>
        </span>
        <IconChevronDown className={`h-5 w-5 shrink-0 text-ink-faint transition-transform ${open ? 'rotate-180' : ''}`} />
      </button>
      {open && (
        <div className="mt-3">
          {!rows ? (
            <p className="text-sm text-ink-faint">불러오는 중</p>
          ) : rows.length === 0 ? (
            <p className="text-sm text-ink-faint">아직 기록이 없어요.</p>
          ) : (
            <>
              <p className="mb-2 flex flex-wrap gap-1.5 text-sm">
                <Badge>취소 {cancels.length}</Badge>
                {late > 0 && <Badge tone="danger">당일·시작 후 취소 {late}</Badge>}
                {noArrival > 0 && <Badge tone="danger">도착 기록 없음 {noArrival}</Badge>}
              </p>
              <ol className="divide-y divide-black/[0.05]">
                {shown.map((e, i) => {
                  const l = line(e)
                  return (
                    <li key={`${e.registration_id}-${e.event}-${i}`} className="flex items-baseline gap-2 py-2 text-[14px]">
                      <span className="score w-[86px] shrink-0 text-[13px] text-ink-faint">{fmtAt(e.at, tz)}</span>
                      <span className={`min-w-0 flex-1 ${l.tone === 'danger' ? 'text-danger' : l.tone === 'muted' ? 'text-ink-soft' : 'text-ink'}`}>
                        <span className="font-semibold">{e.name ?? '?'}</span>님 {l.text}
                        {e.event === 'cancel' && (
                          <span className="ml-1 align-middle">
                            <TimingBadge timing={e.timing} />
                          </span>
                        )}
                      </span>
                    </li>
                  )
                })}
              </ol>
              {rows.length > 12 && (
                <button type="button" className="mt-1 text-sm font-medium text-ink-soft" onClick={() => setAll((v) => !v)}>
                  {all ? '접기' : `${rows.length - 12}개 더 보기`}
                </button>
              )}
            </>
          )}
        </div>
      )}
    </Card>
  )
}
