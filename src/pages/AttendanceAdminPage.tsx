import { useCallback, useEffect, useState } from 'react'
import { Link, Navigate } from 'react-router-dom'
import { useClub } from '../club/ClubLayout'
import { fmtAt, fmtDay, TimingBadge } from '../components/AttendanceLog'
import { Segmented } from '../components/form'
import { IconChevronLeft, IconChevronRight } from '../components/icons'
import { Sheet } from '../components/Sheet'
import { useToast } from '../components/toast'
import { Badge, Empty, List, ListSkeleton, Page } from '../components/ui'
import { errorMessage, supabase } from '../lib/supabase'

interface MemberStat {
  user_id: string
  name: string
  applied: number
  attended: number
  canceled: number
  same_day_canceled: number
  no_arrival: number
  last_at: string | null
}
interface DetailRow {
  session_id: string
  title: string
  starts_at: string
  status: 'confirmed' | 'waitlisted' | 'canceled'
  is_fixed: boolean
  registered_at: string
  canceled_at: string | null
  timing: 'same_day' | 'after_start' | null
  by_other: boolean | null
  checked_in: boolean
  left_early: boolean
  no_arrival: boolean
}

type Sort = 'problem' | 'name'

/** 운영진: 회원별 참석 기록 (노쇼·당일 취소) */
export default function AttendanceAdminPage() {
  const { club, isAdmin } = useClub()
  const toast = useToast()
  const [days, setDays] = useState<'30' | '90'>('30')
  const [sort, setSort] = useState<Sort>('problem')
  const [rows, setRows] = useState<MemberStat[] | null>(null)
  const [open, setOpen] = useState<MemberStat | null>(null)

  const load = useCallback(async () => {
    setRows(null)
    const { data, error } = await supabase.rpc('member_attendance', { p_club: club.id, p_days: Number(days) })
    if (error) return toast.error(errorMessage(error))
    setRows((data ?? []) as MemberStat[])
  }, [club.id, days, toast])

  useEffect(() => {
    void load()
  }, [load])

  const back = (
    <Link to={`/c/${club.id}/me`} className="-ml-1 inline-flex items-center gap-0.5 text-sm font-medium text-ink-soft">
      <IconChevronLeft className="h-4 w-4" />
      내 정보
    </Link>
  )
  if (!isAdmin) return <Navigate to={`/c/${club.id}`} replace />

  const problem = (r: MemberStat) => r.same_day_canceled + r.no_arrival
  const sorted = [...(rows ?? [])].sort((a, b) =>
    sort === 'name'
      ? a.name.localeCompare(b.name, 'ko')
      : problem(b) - problem(a) || b.canceled - a.canceled || b.applied - a.applied || a.name.localeCompare(b.name, 'ko'),
  )

  return (
    <Page title="참석 기록" back={back}>
      <p className="mb-3 text-sm leading-relaxed text-ink-soft">
        운영진만 볼 수 있어요. <b className="text-ink">당일 취소</b>는 운동 날 취소(시작 후 포함), <b className="text-ink">도착 기록 없음</b>은 참석
        확정인데 대진판에서 도착 처리가 안 된 경우예요. 도착 처리를 아무도 안 한 운동은 세지 않아요.
      </p>
      <div className="mb-4 grid grid-cols-2 gap-2">
        <Segmented
          value={days}
          onChange={setDays}
          options={[
            { value: '30', label: '최근 30일' },
            { value: '90', label: '90일' },
          ]}
        />
        <Segmented
          value={sort}
          onChange={setSort}
          options={[
            { value: 'problem', label: '취소 많은 순' },
            { value: 'name', label: '이름순' },
          ]}
        />
      </div>

      {!rows ? (
        <ListSkeleton rows={4} />
      ) : sorted.length === 0 ? (
        <Empty title="회원이 없어요" />
      ) : (
        <List>
          {sorted.map((r) => (
            <button key={r.user_id} type="button" onClick={() => setOpen(r)} className="flex w-full items-center gap-3 px-4 py-3 text-left active:bg-floor">
              <span className="min-w-0 flex-1">
                <span className="flex items-center gap-1.5">
                  <span className="truncate font-semibold text-ink">{r.name}</span>
                  {r.same_day_canceled > 0 && <Badge tone="danger">당일 취소 {r.same_day_canceled}</Badge>}
                  {r.no_arrival > 0 && <Badge tone="danger">도착 기록 없음 {r.no_arrival}</Badge>}
                </span>
                <span className="mt-0.5 block text-sm text-ink-soft">
                  {r.applied === 0 ? '신청 없음' : `신청 ${r.applied} · 참석 ${r.attended} · 취소 ${r.canceled}`}
                  {r.last_at && <span className="text-ink-faint"> · 마지막 {fmtDay(r.last_at)}</span>}
                </span>
              </span>
              <IconChevronRight className="h-4 w-4 shrink-0 text-ink-faint" />
            </button>
          ))}
        </List>
      )}
      <p className="mt-3 text-xs text-ink-faint">참석은 도착 처리된 운동만 세요. 대진판 도착을 쓰지 않는 날은 참석으로 잡히지 않아요.</p>

      {open && <MemberDetail clubId={club.id} member={open} days={Number(days)} onClose={() => setOpen(null)} />}
    </Page>
  )
}

function MemberDetail({ clubId, member, days, onClose }: { clubId: string; member: MemberStat; days: number; onClose: () => void }) {
  const toast = useToast()
  const [rows, setRows] = useState<DetailRow[] | null>(null)
  useEffect(() => {
    void supabase.rpc('member_attendance_detail', { p_club: clubId, p_user: member.user_id, p_days: days }).then(({ data, error }) => {
      if (error) toast.error(errorMessage(error))
      setRows((data ?? []) as DetailRow[])
    })
  }, [clubId, member.user_id, days, toast])

  const label = (r: DetailRow) => {
    if (r.status === 'canceled')
      return (
        <span className="flex flex-wrap items-center gap-1">
          <span className={r.timing ? 'text-danger' : 'text-ink-soft'}>취소 {r.canceled_at ? fmtAt(r.canceled_at) : ''}</span>
          <TimingBadge timing={r.timing} />
          {r.by_other && <Badge tone="outline">운영진·자동 취소</Badge>}
        </span>
      )
    if (r.no_arrival) return <span className="font-semibold text-danger">도착 기록 없음</span>
    if (r.status === 'waitlisted') return <span className="text-ink-soft">대기</span>
    if (r.checked_in) return <span className="text-court-700">참석{r.left_early ? ' · 퇴근' : ''}</span>
    return <span className="text-ink-soft">참석 확정{new Date(r.starts_at) > new Date() ? ' (예정)' : ''}</span>
  }

  return (
    <Sheet title={`${member.name}님 참석 기록`} onClose={onClose}>
      <div className="p-4">
        <p className="mb-3 text-sm text-ink-soft">
          최근 {days}일 · 신청 {member.applied} · 참석 {member.attended} · 취소 {member.canceled}
          {member.same_day_canceled > 0 && ` (당일 ${member.same_day_canceled})`}
          {member.no_arrival > 0 && ` · 도착 기록 없음 ${member.no_arrival}`}
        </p>
        {!rows ? (
          <ListSkeleton rows={3} />
        ) : rows.length === 0 ? (
          <p className="py-6 text-center text-sm text-ink-faint">이 기간에 신청한 운동이 없어요</p>
        ) : (
          <ol className="divide-y divide-black/[0.05]">
            {rows.map((r, i) => (
              <li key={`${r.session_id}-${i}`} className="py-2.5">
                <Link to={`/c/${clubId}/s/${r.session_id}`} className="block">
                  <span className="flex items-baseline justify-between gap-2">
                    <span className="truncate text-[15px] font-medium text-ink">
                      {r.title}
                      {r.is_fixed && <span className="ml-1 text-xs text-ink-faint">고정</span>}
                    </span>
                    <span className="score shrink-0 text-[13px] text-ink-faint">{fmtAt(r.starts_at)}</span>
                  </span>
                  <span className="mt-0.5 block text-sm">{label(r)}</span>
                </Link>
              </li>
            ))}
          </ol>
        )}
      </div>
    </Sheet>
  )
}
