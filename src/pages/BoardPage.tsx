import { useCallback, useEffect, useMemo, useRef, useState, type FormEvent } from 'react'
import { Link, useParams } from 'react-router-dom'
import { useAuth } from '../auth/AuthProvider'
import { useClub } from '../club/ClubLayout'
import { ConfirmButton } from '../components/ConfirmButton'
import { ScoreSheet, type ScoreKind } from '../components/ScoreSheet'
import { GenderToggle } from '../components/GenderToggle'
import { LevelSelect, type Level } from '../components/LevelPicker'
import { particle } from '../lib/josa'
import { Input } from '../components/form'
import { IconChevronLeft, IconDown, IconSun, IconUp, IconX } from '../components/icons'
import { useToast } from '../components/toast'
import { Sheet } from '../components/Sheet'
import { Button, Empty, List, Page, SectionTitle, Skeleton } from '../components/ui'
import { DEFAULT_TZ, formatTime, trimSeconds } from '../lib/datetime'
import { useServerNow } from '../lib/serverTime'
import { errorMessage, supabase } from '../lib/supabase'
import { resubscribeReload, useLatest, useRefetchOnResume } from '../lib/useResume'
import { courtOf, blockReason, teamsOf, tournamentActive, type PlayerState, type ScheduledMatch } from '../lib/tournament'
import type { SessionOverview } from '../lib/types'

/** 이 시간 이상 쉰 사람은 강조 (분) */
const REST_ALERT_MIN = 30

interface PlayerStat {
  registration_id: string
  kind: 'member' | 'guest'
  user_id: string | null
  guest_name: string | null
  seq: number
  late_eta: string | null
  checked_in_at: string | null
  games: number
  last_finished_at: string | null
  is_playing: boolean
  queued_count: number
  left_at: string | null
  /** 휴식 중 (레슨·잠깐 쉼). 이 사람이 든 대기 경기는 코트에 안 들어간다 */
  rest_at: string | null
  /** 1회 게스트: 경기 하나만 치고 빠지는 이름 없는 게스트 */
  temp_guest: boolean
}

interface MatchRow {
  id: string
  court_no: number | null
  queue_pos: number | null
  status: 'queued' | 'playing'
  started_at: string | null
  created_at: string
  phase: 'free' | 'scheduled'
  round_no: number | null
  order_no: number | null
  match_players: { registration_id: string; team: 1 | 2 | null }[]
}

interface Player extends PlayerStat {
  name: string
  level?: string
  gender?: 'M' | 'F'
  restMin: number | null // 체크인 전이면 null
}

/** 대진판을 보는 동안 화면이 꺼지지 않게 (지원하는 브라우저만) */
function useWakeLock(enabled: boolean) {
  const [active, setActive] = useState(false)
  useEffect(() => {
    if (!enabled || !('wakeLock' in navigator)) return
    let lock: WakeLockSentinel | null = null
    let alive = true
    const acquire = async () => {
      try {
        lock = await navigator.wakeLock.request('screen')
        if (!alive) return void lock.release()
        setActive(true)
        lock.addEventListener('release', () => setActive(false))
      } catch {
        setActive(false)
      }
    }
    const onVisible = () => {
      if (document.visibilityState === 'visible') void acquire()
    }
    void acquire()
    document.addEventListener('visibilitychange', onVisible)
    return () => {
      alive = false
      document.removeEventListener('visibilitychange', onVisible)
      void lock?.release()
    }
  }, [enabled])
  return active
}

export default function BoardPage() {
  const { sessionId } = useParams()
  const { club, isAdmin } = useClub()
  const { session: auth } = useAuth()
  const uid = auth?.user.id
  const toast = useToast()
  const tz = club.timezone ?? DEFAULT_TZ
  const now = useServerNow(15_000)

  const [s, setS] = useState<SessionOverview | null>(null)
  const [stats, setStats] = useState<PlayerStat[]>([])
  const [matches, setMatches] = useState<MatchRow[]>([])
  const [names, setNames] = useState<Record<string, string>>({})
  const [meta, setMeta] = useState<Record<string, { level?: string; gender?: 'M' | 'F'; side?: string }>>({})
  const [closedCourts, setClosedCourts] = useState<number[]>([])
  const [canOperate, setCanOperate] = useState(false)
  const [loaded, setLoaded] = useState(false)

  const take = useLatest()
  /** silent: 실시간·주기 갱신처럼 뒤에서 읽을 때는 잠깐 끊겨도 오류 창을 띄우지 않는다 */
  const load = useCallback(async (opts?: { silent?: boolean }) => {
    if (!sessionId) return
    const ticket = take()
    const [ov, st, ms, rs, op, cc] = await Promise.all([
      supabase.from('session_overview').select('*').eq('id', sessionId).maybeSingle(),
      supabase.from('session_player_stats').select('*').eq('session_id', sessionId),
      supabase
        .from('matches')
        .select('id, court_no, queue_pos, status, started_at, created_at, phase, round_no, order_no, match_players(registration_id, team)')
        .eq('session_id', sessionId)
        .in('status', ['queued', 'playing']),
      supabase
        .from('registrations')
        .select('id, guest_name, profiles!registrations_user_id_fkey(display_name)')
        .eq('session_id', sessionId),
      // 조작 권한은 시간(시작 3시간 전부터)·참석 확정에 따라 바뀌므로 매번 다시 확인
      supabase.rpc('can_operate_board', { p_session: sessionId }),
      supabase.from('sessions').select('closed_courts').eq('id', sessionId).maybeSingle(),
    ])
    if (!take.isLatest(ticket)) return // 더 최근 요청이 있으면 이 응답은 버린다
    const err = ov.error ?? st.error ?? ms.error ?? rs.error
    if (err) {
      if (!opts?.silent) toast.error(errorMessage(err))
      return // 실패한 응답으로 화면을 비우지 않는다
    }
    if (!op.error) setCanOperate(Boolean(op.data))
    if (!cc.error) setClosedCourts(((cc.data as { closed_courts: number[] } | null)?.closed_courts ?? []).map(Number))
    setS((ov.data as SessionOverview | null) ?? null)
    setStats((st.data as PlayerStat[] | null) ?? [])
    setMatches((ms.data as MatchRow[] | null) ?? [])
    const map: Record<string, string> = {}
    for (const r of (rs.data as unknown as { id: string; guest_name: string | null; profiles: { display_name: string } | null }[] | null) ?? []) {
      map[r.id] = r.guest_name ?? r.profiles?.display_name ?? '이름 없음'
    }
    setNames(map)
    setLoaded(true)
  }, [sessionId, toast, take])

  useEffect(() => {
    void load()
  }, [load])
  useRefetchOnResume(() => load({ silent: true }))

  // 급수: 회원·게스트·교류전 상대 회원 모두 (등록 단위). 명단이 바뀌면 다시 읽는다
  const regKey = stats.map((p) => p.registration_id).sort().join(',')
  useEffect(() => {
    if (!sessionId || !regKey) return
    let alive = true
    void supabase.rpc('session_player_meta', { p_session: sessionId }).then(({ data }) => {
      if (!alive) return
      const map: Record<string, { level?: string; gender?: 'M' | 'F'; side?: string }> = {}
      for (const m of (data as { registration_id: string; level: string | null; gender: string | null; side_club_id: string | null }[] | null) ?? [])
        map[m.registration_id] = {
          level: m.level ?? undefined,
          gender: m.gender === 'M' || m.gender === 'F' ? m.gender : undefined,
          side: m.side_club_id ?? undefined,
        }
      setMeta(map)
    })
    return () => {
      alive = false
    }
  }, [sessionId, regKey])

  // 실시간: 다른 폰에서 바꾼 내용 반영 (짧게 모아서 한 번 다시 읽기)
  const reloadTimer = useRef<ReturnType<typeof setTimeout> | null>(null)
  useEffect(() => {
    if (!sessionId) return
    const schedule = () => {
      if (reloadTimer.current) return
      reloadTimer.current = setTimeout(() => {
        reloadTimer.current = null
        void load({ silent: true })
      }, 300 + Math.random() * 400)
    }
    // 실시간 연결 상태. 끊겨 있는 동안은 10초마다, 연결돼 있어도 60초마다 한 번 새로 읽는다
    // (폰 네트워크에서 연결이 조용히 죽어 이벤트가 안 오는 경우 대비)
    let live = false
    let lastLoad = Date.now()
    const reconnect = resubscribeReload(() => load({ silent: true }))
    const poll = setInterval(() => {
      if (document.visibilityState !== 'visible') return
      if (!live || Date.now() - lastLoad > 60_000) {
        lastLoad = Date.now()
        void load({ silent: true })
      }
    }, 10_000)
    const channel = supabase
      .channel(`board:${sessionId}`)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'matches', filter: `session_id=eq.${sessionId}` }, schedule)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'registrations', filter: `session_id=eq.${sessionId}` }, schedule)
      // 대회 확정·확정 취소·종료처럼 세션만 바뀌는 경우에도 대진판 모드가 바로 바뀌게
      .on('postgres_changes', { event: '*', schema: 'public', table: 'sessions', filter: `id=eq.${sessionId}` }, schedule)
      .subscribe((status) => {
        live = status === 'SUBSCRIBED'
        if (live) lastLoad = Date.now()
        reconnect(status)
      })
    return () => {
      clearInterval(poll)
      if (reloadTimer.current) clearTimeout(reloadTimer.current)
      reloadTimer.current = null
      void supabase.removeChannel(channel)
    }
  }, [sessionId, load])

  const operating = canOperate && !!s && !s.canceled_at
  const awake = useWakeLock(operating)

  const players: Player[] = useMemo(() => {
    return stats
      .map((p) => {
        const since = Math.max(p.checked_in_at ? Date.parse(p.checked_in_at) : 0, p.last_finished_at ? Date.parse(p.last_finished_at) : 0)
        return {
          ...p,
          name: names[p.registration_id] ?? p.guest_name ?? '이름 없음',
          level: meta[p.registration_id]?.level,
          gender: meta[p.registration_id]?.gender,
          restMin: p.checked_in_at ? Math.max(0, Math.floor((now - since) / 60000)) : null,
        }
      })
      .sort((a, b) => {
        // 도착한 사람 먼저 → 게임 수 적은 순 → 오래 쉰 순 → 신청 순
        if ((a.restMin === null) !== (b.restMin === null)) return a.restMin === null ? 1 : -1
        if (a.games !== b.games) return a.games - b.games
        if ((b.restMin ?? 0) !== (a.restMin ?? 0)) return (b.restMin ?? 0) - (a.restMin ?? 0)
        return a.seq - b.seq
      })
  }, [stats, names, meta, now])

  const byId = useMemo(() => Object.fromEntries(players.map((p) => [p.registration_id, p])), [players])
  // 대회 모드: 대회 경기만 돌아간다. 확정 전 초안(운영진에게만 보임)은 대진판에 섞지 않는다
  const tMode = tournamentActive(s)
  const visible = matches.filter((m) => m.phase === 'free' || tMode)
  const playing = visible.filter((m) => m.status === 'playing')
  const queued = visible
    .filter((m) => m.status === 'queued' && m.phase === 'free')
    .sort((a, b) => (a.queue_pos ?? 0) - (b.queue_pos ?? 0) || a.created_at.localeCompare(b.created_at))
  const tQueued = visible
    .filter((m) => m.status === 'queued' && m.phase === 'scheduled')
    .sort((a, b) => (a.round_no ?? 0) - (b.round_no ?? 0) || (a.order_no ?? 0) - (b.order_no ?? 0))
  const playerInfo = (id: string): PlayerState => {
    const p = byId[id]
    return p
      ? { name: p.name, confirmed: true, arrived: p.restMin !== null, playingElsewhere: p.is_playing }
      : { name: names[id] ?? '?', confirmed: false, arrived: false, playingElsewhere: false }
  }

  const back = (
    <Link to={s ? `/c/${club.id}/s/${s.id}` : `/c/${club.id}`} className="-ml-1 inline-flex items-center gap-0.5 text-sm font-medium text-ink-soft">
      <IconChevronLeft className="h-4 w-4" />
      {s?.title ?? '일정'}
    </Link>
  )

  if (!loaded) {
    return (
      <Page back={back} wide>
        <Skeleton className="h-7 w-32" />
        <div className="mt-4 grid gap-3 md:grid-cols-2">
          <Skeleton className="aspect-[2.2/1] w-full rounded-2xl" />
          <Skeleton className="aspect-[2.2/1] w-full rounded-2xl" />
        </div>
      </Page>
    )
  }
  if (!s) return <Page back={back}><Empty title="운동을 찾을 수 없어요" /></Page>

  const nameOf = (id: string) => byId[id]?.name ?? names[id] ?? '?'

  return (
    <Page back={back} wide>
      <div className="mb-4 flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1">
        <h1 className="text-[22px] font-bold tracking-tight text-ink">대진판</h1>
        <span className="flex items-center gap-2 text-sm text-ink-soft">
          {formatTime(s.starts_at, tz)}~{formatTime(s.ends_at, tz)}
          {awake && (
            <span className="inline-flex items-center gap-1 text-court-600" title="대진판을 보는 동안 화면이 꺼지지 않아요">
              <IconSun className="h-4 w-4" />
              화면 켜둠
            </span>
          )}
        </span>
      </div>
      {s.canceled_at && <p className="mb-3 rounded-xl bg-danger/10 px-3 py-2 text-sm text-danger">취소된 운동이에요.</p>}
      {tMode && (
        <Link to={`/c/${club.id}/s/${s.id}/tournament`} className="mb-3 flex items-center justify-between gap-3 rounded-xl bg-court-50 px-3 py-2.5 text-sm text-court-700 active:bg-court-100">
          <span>
            <span className="font-bold">{s.kind === 'exchange' ? '교류전' : '자체대회'} 진행 중.</span> 경기마다 코트가 정해져 있어요. 그 코트의 앞 경기가 끝나고 4명이 모두 오면 들어가요.
          </span>
          <span className="shrink-0 font-semibold underline underline-offset-4">대진표</span>
        </Link>
      )}
      {!canOperate && !s.canceled_at && <p className="mb-3 rounded-xl bg-black/[0.04] px-3 py-2 text-sm text-ink-soft">대진은 운영진, 그리고 운동 시작 3시간 전부터 끝나고 3시간까지 참석 확정자가 바꿀 수 있어요. 지금은 보기만 할 수 있어요.</p>}

      {/* 가로 화면(태블릿·가로 모드)에서는 왼쪽 코트·대기, 오른쪽 참석자 */}
      <div className="md:grid md:grid-cols-[minmax(0,1fr)_minmax(0,22rem)] md:gap-6">
        <div>
          <Courts
            s={s}
            playing={playing}
            now={now}
            nameOf={nameOf}
            canOperate={operating}
            isAdmin={isAdmin}
            myRegIds={new Set(players.filter((p) => p.user_id && p.user_id === uid).map((p) => p.registration_id))}
            waiting={tMode ? tQueued : []}
            info={playerInfo}
            closed={closedCourts}
            tournament={tMode}
            onChanged={load}
          />
          {tMode ? (
            <TournamentQueue
              queued={tQueued}
              courts={s.court_count}
              nameOf={nameOf}
              info={playerInfo}
              canCancel={operating && isAdmin}
              tournamentLink={`/c/${club.id}/s/${s.id}/tournament`}
              onChanged={load}
            />
          ) : (
            // 자율 경기: 대기 경기는 코트 바로 아래 (다음에 누가 들어가는지 먼저 보이게)
            <Queue queued={queued} nameOf={nameOf} resting={new Set(players.filter((p) => p.rest_at).map((p) => p.registration_id))} canOperate={operating} onChanged={load} />
          )}
        </div>
        <div>
          <Players
            sessionId={s.id}
            players={players}
            canOperate={operating}
            selectable={operating && !tMode}
            tournament={tMode}
            canManage={(p) => operating && isAdmin && (s.club_id === club.id || meta[p.registration_id]?.side === club.id)}
            myUid={uid}
            onChanged={load}
          />
        </div>
      </div>
    </Page>
  )
}

/** 코트를 위에서 본 라인 (복식). 가로로 긴 코트, 가운데가 네트 */
function CourtLines({ empty }: { empty: boolean }) {
  const stroke = empty ? 'rgba(19,100,79,0.28)' : 'rgba(255,255,255,0.55)'
  return (
    <svg viewBox="0 0 440 200" preserveAspectRatio="none" className="absolute inset-0 h-full w-full" aria-hidden>
      <g fill="none" stroke={stroke} strokeWidth="2" vectorEffect="non-scaling-stroke">
        <rect x="6" y="6" width="428" height="188" />
        <line x1="6" y1="20" x2="434" y2="20" />
        <line x1="6" y1="180" x2="434" y2="180" />
        <line x1="30" y1="6" x2="30" y2="194" />
        <line x1="410" y1="6" x2="410" y2="194" />
        <line x1="160" y1="6" x2="160" y2="194" />
        <line x1="280" y1="6" x2="280" y2="194" />
        <line x1="6" y1="100" x2="160" y2="100" />
        <line x1="280" y1="100" x2="434" y2="100" />
      </g>
      <line x1="220" y1="0" x2="220" y2="200" stroke={empty ? 'rgba(19,100,79,0.45)' : '#fff'} strokeWidth="3" strokeDasharray="3 4" vectorEffect="non-scaling-stroke" />
    </svg>
  )
}

function Courts({
  s,
  playing,
  now,
  nameOf,
  canOperate,
  isAdmin,
  myRegIds,
  waiting,
  info,
  closed,
  tournament,
  onChanged,
}: {
  s: SessionOverview
  playing: MatchRow[]
  now: number
  nameOf: (id: string) => string
  canOperate: boolean
  isAdmin: boolean
  /** 내 신청 id (대회 경기 점수 입력 권한 판단) */
  myRegIds: Set<string>
  /** 대회: 남은 대회 경기 (매치 순). 빈 코트에 무엇을 기다리는지 보여준다 */
  waiting: MatchRow[]
  info: (id: string) => PlayerState
  /** 운영진이 닫은 코트 */
  closed: number[]
  tournament: boolean
  onChanged: () => Promise<void>
}) {
  const toast = useToast()
  const [busy, setBusy] = useState<string | null>(null)
  const [scoring, setScoring] = useState<MatchRow | null>(null)
  /** 방금 끝낸 자율 경기: 서버는 2분까지 되돌릴 수 있지만 화면에는 90초만 보여준다 (시계 차이 여유) */
  const [undo, setUndo] = useState<{ id: string; court: number | null } | null>(null)
  useEffect(() => {
    if (!undo) return
    const t = window.setTimeout(() => setUndo(null), 90_000)
    return () => window.clearTimeout(t)
  }, [undo])
  const undoFinish = async () => {
    if (!undo) return
    setBusy('undo')
    const { error } = await supabase.rpc('undo_finish_match', { p_match: undo.id })
    if (error) toast.error(errorMessage(error))
    else toast.info(`코트 ${undo.court} 경기를 다시 진행 중으로 돌렸어요`)
    setUndo(null)
    await onChanged()
    setBusy(null)
  }

  /** 대회 경기 종료 + 점수. 실패하면 창에 보여줄 문구 */
  const finishScheduled = async (m: MatchRow, kind: ScoreKind, a: number | null, b: number | null): Promise<string | null> => {
    const { data, error } = await supabase.rpc('finish_with_score', { p_match: m.id, p_score1: a, p_score2: b, p_kind: kind })
    if (error) {
      await onChanged()
      return errorMessage(error)
    }
    const result = kind === 'normal' ? ` ${a}:${b} 기록` : kind ? ' 기권승 기록' : ', 점수는 나중에 입력'
    toast.success(`코트 ${m.court_no} 종료${result}${data ? '. 다음 경기가 들어갔어요' : ''}`)
    await onChanged()
    return null
  }
  const courts = Array.from({ length: s.court_count }, (_, i) => i + 1)

  const act = async (m: MatchRow, rpc: 'finish_match' | 'cancel_match') => {
    setBusy(m.id)
    const { data, error } = await supabase.rpc(rpc, { p_match: m.id })
    if (error) toast.error(errorMessage(error))
    else if (rpc === 'finish_match') {
      toast.success(data ? `코트 ${m.court_no} 종료, 다음 경기가 들어갔어요` : `코트 ${m.court_no} 종료`)
      setUndo({ id: m.id, court: m.court_no })
    } else toast.info(`코트 ${m.court_no} 경기를 취소했어요`)
    await onChanged()
    setBusy(null)
  }

  const setOpen = async (no: number, open: boolean) => {
    setBusy(`court-${no}`)
    const { error } = await supabase.rpc('set_court_open', { p_session: s.id, p_court: no, p_open: open })
    if (error) toast.error(errorMessage(error))
    else toast.info(open ? `코트 ${no}를 열었어요` : `코트 ${no}를 닫았어요. 새 경기를 넣지 않아요`)
    await onChanged()
    setBusy(null)
  }
  const setCount = async (n: number) => {
    setBusy('count')
    const { error } = await supabase.rpc('set_court_count', { p_session: s.id, p_count: n })
    if (error) toast.error(errorMessage(error))
    await onChanged()
    setBusy(null)
  }
  const openCount = courts.filter((no) => !closed.includes(no)).length

  return (
    <>
    {undo && (
      <div className="mb-2 flex items-center justify-between gap-2 rounded-xl bg-ink px-3 py-2 text-[14px] text-white">
        <span>코트 {undo.court} 경기를 끝냈어요</span>
        <span className="flex items-center gap-1">
          <button
            type="button"
            disabled={busy === 'undo'}
            onClick={() => void undoFinish()}
            className="rounded-lg bg-white/15 px-3 py-1.5 font-semibold disabled:opacity-50"
          >
            잘못 눌렀어요, 되돌리기
          </button>
          <button type="button" aria-label="닫기" onClick={() => setUndo(null)} className="p-1.5 text-white/70">
            <IconX className="h-4 w-4" />
          </button>
        </span>
      </div>
    )}
    <div className="mb-2 flex items-center justify-between">
      <span className="text-[13px] font-semibold text-ink-soft">
        코트 <span className="score text-[16px] text-ink">{openCount}</span>
        {openCount !== s.court_count && <span className="text-ink-faint"> / {s.court_count}면 (닫힘 {s.court_count - openCount})</span>}
        {openCount === s.court_count && '면'}
      </span>
      {canOperate && !tournament && (
        <span className="flex items-center gap-1">
          <button
            type="button"
            aria-label="코트 줄이기"
            disabled={busy === 'count' || s.court_count <= 1}
            onClick={() => void setCount(s.court_count - 1)}
            className="flex h-8 w-8 items-center justify-center rounded-full bg-black/[0.05] text-lg font-bold text-ink-soft disabled:opacity-40"
          >
            −
          </button>
          <button
            type="button"
            aria-label="코트 늘리기"
            disabled={busy === 'count' || s.court_count >= 20}
            onClick={() => void setCount(s.court_count + 1)}
            className="flex h-8 w-8 items-center justify-center rounded-full bg-black/[0.05] text-lg font-bold text-ink-soft disabled:opacity-40"
          >
            +
          </button>
        </span>
      )}
    </div>
    {/* 코트는 두 줄로: 폰에서도 코트 4면이 한 화면 안에 들어오고 참석자 목록이 덜 밀려나게 */}
    <section className="grid grid-cols-2 gap-x-3 gap-y-4">
      {courts.map((no) => {
        const isClosed = closed.includes(no)
        const m = playing.find((x) => x.court_no === no)
        const sides = m ? teamsOf(m.match_players) : [[], []]
        // 대회: 빈 코트는 자기 다음 경기만 기다린다 (뒤 경기를 당겨오지 않음)
        const next = !m ? waiting.find((w) => courtOf(w.order_no, s.court_count) === no) : undefined
        const nextWhy = next ? blockReason(next as unknown as ScheduledMatch, info) : null
        return (
          <div key={no}>
            <div className="mb-1 flex items-baseline justify-between px-0.5">
              <span className="text-[12px] font-bold text-ink-soft">
                코트 <span className="score text-[17px] text-ink">{no}</span>
                {m?.phase === 'scheduled' && <span className="ml-1.5 font-semibold text-court-600">매치 {m.round_no}</span>}
              </span>
              <span className="flex items-baseline gap-2">
                {m?.started_at && (
                  <span className="score text-[15px] font-semibold text-ink-soft">{Math.max(0, Math.floor((now - Date.parse(m.started_at)) / 60000))}분</span>
                )}
                {canOperate && (
                  <button
                    type="button"
                    disabled={busy === `court-${no}`}
                    onClick={() => void setOpen(no, isClosed)}
                    className={`text-[12px] font-semibold underline-offset-2 ${isClosed ? 'text-court-600 underline' : 'text-ink-faint'}`}
                  >
                    {isClosed ? '열기' : '닫기'}
                  </button>
                )}
              </span>
            </div>
            <div
              className={`relative aspect-[1.55/1] overflow-hidden rounded-xl ${
                m ? `bg-court-600 ${isClosed ? 'opacity-70' : ''}` : isClosed ? 'bg-black/[0.06]' : 'border border-dashed border-court-200 bg-court-50'
              }`}
            >
              {!isClosed || m ? <CourtLines empty={!m} /> : null}
              {m ? (
                <div className="absolute inset-0 grid grid-cols-2">
                  {sides.map((side, i) => (
                    <div key={i} className="flex min-w-0 flex-col items-center justify-center gap-1.5 px-1">
                      {side.map((id) => (
                        <span
                          key={id}
                          className={`max-w-full truncate rounded-md bg-court-700/60 px-1.5 py-0.5 font-bold leading-tight text-white ${nameOf(id).length > 4 ? 'text-[13px]' : 'text-[15px]'}`}
                        >
                          {nameOf(id)}
                        </span>
                      ))}
                    </div>
                  ))}
                </div>
              ) : (
                <div className="absolute inset-0 flex items-center justify-center p-2">
                  <span className="line-clamp-3 rounded-md bg-court-50/90 px-1.5 py-0.5 text-center text-[13px] font-medium leading-snug text-court-700">
                    {isClosed ? '닫힌 코트' : next ? `매치 ${next.round_no} 기다리는 중${nextWhy ? ` · ${nextWhy}` : ''}` : '비어 있음'}
                  </span>
                </div>
              )}
            </div>
            {m && canOperate && (
              <div className="mt-1.5 flex gap-1.5">
                {(m.phase === 'free' || isAdmin) && (
                  <ConfirmButton
                    label={<IconX />}
                    ariaLabel={`코트 ${no} 경기 취소`}
                    confirmLabel="취소"
                    className="h-10 w-10 shrink-0 border border-black/10 bg-white text-ink-soft"
                    armedClassName="h-10 shrink-0 bg-danger px-2.5 text-sm text-white"
                    disabled={busy === m.id}
                    onConfirm={() => void act(m, 'cancel_match')}
                  />
                )}
                {m.phase === 'scheduled' ? (
                  <Button className="h-10 flex-1 bg-ink px-2 text-[14px] text-white" disabled={busy === m.id} onClick={() => setScoring(m)}>
                    종료 · 점수
                  </Button>
                ) : (
                  <ConfirmButton
                    label="경기 종료"
                    confirmLabel="한 번 더"
                    className="h-10 flex-1 bg-ink px-2 text-[14px] text-white"
                    armedClassName="h-10 flex-1 bg-court-700 px-2 text-[14px] text-white"
                    disabled={busy === m.id}
                    onConfirm={() => void act(m, 'finish_match')}
                  />
                )}
              </div>
            )}
          </div>
        )
      })}
      {scoring && (
        <ScoreSheet
          mode="finish"
          title={`코트 ${scoring.court_no} · 매치 ${scoring.round_no}`}
          team1={teamsOf(scoring.match_players)[0].map(nameOf).join(', ')}
          team2={teamsOf(scoring.match_players)[1].map(nameOf).join(', ')}
          target={s.score_target}
          cap={s.score_cap}
          canScore={isAdmin || scoring.match_players.some((p) => myRegIds.has(p.registration_id))}
          onSubmit={(kind, a, b) => finishScheduled(scoring, kind, a, b)}
          onClose={() => setScoring(null)}
        />
      )}
    </section>
    </>
  )
}

function Queue({
  queued,
  nameOf,
  resting,
  canOperate,
  onChanged,
}: {
  queued: MatchRow[]
  nameOf: (id: string) => string
  /** 휴식 중인 사람 (그 사람이 든 경기는 건너뛴다) */
  resting: Set<string>
  canOperate: boolean
  onChanged: () => Promise<void>
}) {
  const toast = useToast()
  const [busy, setBusy] = useState(false)

  const run = async (fn: () => PromiseLike<{ error: unknown }>, ok?: string) => {
    setBusy(true)
    const { error } = await fn()
    if (error) toast.error(errorMessage(error))
    else if (ok) toast.info(ok)
    await onChanged()
    setBusy(false)
  }

  return (
    <section className="mb-6 mt-4">
      {queued.length === 0 ? (
        <p className="rounded-xl bg-black/[0.035] px-3 py-2.5 text-sm text-ink-soft">
          <span className="font-semibold text-ink">대기 경기 없음</span> · 아래 이름표에서 4명을 골라 만들어요
        </p>
      ) : (
        <div className="overflow-hidden rounded-2xl border border-court-200 bg-court-50/60">
          <p className="flex items-baseline justify-between px-3 pt-2.5 text-[13px] font-semibold text-court-700">
            <span>
              대기 경기 <span className="score text-[17px]">{queued.length}</span>
            </span>
            <span className="text-xs font-medium text-court-700/80">코트가 비면 위에서부터 들어가요</span>
          </p>
          <ol className="divide-y divide-court-200/60">
            {queued.map((m, i) => {
              const [t1, t2] = teamsOf(m.match_players)
              const restIn = m.match_players.some((p) => resting.has(p.registration_id))
              const who = (ids: string[]) =>
                ids.map((id, k) => (
                  <span key={id}>
                    {k > 0 && ', '}
                    {nameOf(id)}
                    {resting.has(id) && <span className="text-[11px] font-semibold text-shuttle-800">(휴식)</span>}
                  </span>
                ))
              return (
                <li key={m.id} className={`flex items-center gap-2 px-3 py-2 ${i === 0 ? 'bg-white' : ''}`}>
                  <span className="flex w-8 shrink-0 flex-col items-center leading-none">
                    {i === 0 ? (
                      <span className="rounded bg-court-600 px-1 py-0.5 text-[11px] font-bold text-white">다음</span>
                    ) : (
                      <span className="score text-[18px] font-semibold text-court-600">{i + 1}</span>
                    )}
                  </span>
                  <span className={`min-w-0 flex-1 leading-snug ${i === 0 ? 'text-[15px] font-semibold text-ink' : 'text-[14px] text-ink'}`}>
                    <span className="whitespace-nowrap">{who(t1)}</span>{' '}
                    <span className="px-0.5 text-xs font-bold text-ink-faint">vs</span>{' '}
                    <span className="whitespace-nowrap">{who(t2)}</span>
                    {restIn && <span className="block text-[11px] font-medium text-shuttle-800">휴식 중인 사람이 있어서 복귀할 때까지 건너뛰어요</span>}
                  </span>
                  {canOperate && (
                    <div className="flex shrink-0 items-center gap-1">
                      <button
                        className="flex h-8 w-8 items-center justify-center rounded-lg bg-black/[0.05] text-ink-soft disabled:opacity-30"
                        disabled={busy || i === 0}
                        onClick={() => void run(() => supabase.rpc('move_match', { p_match: m.id, p_direction: -1 }))}
                        aria-label={`${i + 1}번 경기 위로`}
                      >
                        <IconUp />
                      </button>
                      <button
                        className="flex h-8 w-8 items-center justify-center rounded-lg bg-black/[0.05] text-ink-soft disabled:opacity-30"
                        disabled={busy || i === queued.length - 1}
                        onClick={() => void run(() => supabase.rpc('move_match', { p_match: m.id, p_direction: 1 }))}
                        aria-label={`${i + 1}번 경기 아래로`}
                      >
                        <IconDown />
                      </button>
                      <ConfirmButton
                        label={<IconX />}
                        ariaLabel={`${i + 1}번 경기 삭제`}
                        confirmLabel="삭제"
                        className="h-8 w-8 bg-black/[0.05] text-ink-soft"
                        armedClassName="h-8 px-2.5 bg-danger text-white text-sm"
                        disabled={busy}
                        onConfirm={() => void run(() => supabase.rpc('cancel_match', { p_match: m.id }), '대기 경기를 삭제했어요')}
                      />
                    </div>
                  )}
                </li>
              )
            })}
          </ol>
        </div>
      )}
    </section>
  )
}

/** 대회 모드 대기열: 대진표 순서. 못 들어가는 경기는 이유를 보여준다 */
const TQUEUE_PREVIEW = 8
function TournamentQueue({
  queued,
  courts,
  nameOf,
  info,
  canCancel,
  tournamentLink,
  onChanged,
}: {
  queued: MatchRow[]
  courts: number
  nameOf: (id: string) => string
  info: (id: string) => PlayerState
  canCancel: boolean
  tournamentLink: string
  onChanged: () => Promise<void>
}) {
  const toast = useToast()
  const [busy, setBusy] = useState(false)
  const [all, setAll] = useState(false)
  const shown = all ? queued : queued.slice(0, TQUEUE_PREVIEW)
  // 코트마다 바로 다음 경기 (그 경기만 코트에 들어갈 수 있다)
  const heads = new Set<string>()
  const seen = new Set<number>()
  for (const m of queued) {
    const c = courtOf(m.order_no, courts)
    if (!seen.has(c)) (seen.add(c), heads.add(m.id))
  }

  const cancel = async (m: MatchRow) => {
    setBusy(true)
    const { error } = await supabase.rpc('cancel_match', { p_match: m.id })
    if (error) toast.error(errorMessage(error))
    else toast.info(`매치 ${m.round_no} 코트 ${courtOf(m.order_no, courts)} 경기를 취소했어요`)
    await onChanged()
    setBusy(false)
  }

  return (
    <section>
      <SectionTitle right={<Link to={tournamentLink} className="font-semibold text-court-600">대진표 전체</Link>}>
        남은 대회 경기 <span className="score text-[17px]">{queued.length}</span>
      </SectionTitle>
      {queued.length === 0 ? (
        <p className="rounded-2xl border border-dashed border-black/15 px-4 py-4 text-center text-sm text-ink-soft">
          남은 대회 경기가 없어요. 진행 중인 경기가 끝나면 대회가 끝나요.
        </p>
      ) : (
        <List>
          {shown.map((m) => {
            const [t1, t2] = teamsOf(m.match_players)
            const head = heads.has(m.id)
            const reason = head ? blockReason(m as unknown as ScheduledMatch, info) : null
            const court = courtOf(m.order_no, courts)
            const sub = !head
              ? `매치 ${m.round_no}. 코트 ${court} 앞 경기들이 끝나면 차례예요`
              : reason
                ? `${reason}. 코트 ${court}${particle(String(court), '은', '는')} 이 경기를 기다려요`
                : `매치 ${m.round_no}. 앞 경기가 끝나면 코트 ${court}에 들어가요`
            return (
              <div key={m.id} className="flex items-center gap-2 px-3 py-2.5">
                <span className={`flex w-9 shrink-0 flex-col items-center leading-none ${head && !reason ? 'text-court-600' : 'text-ink-faint'}`}>
                  <span className="text-[10px] font-semibold">코트</span>
                  <span className="score text-[19px] font-semibold">{court}</span>
                </span>
                <div className="min-w-0 flex-1">
                  <p className="text-[15px] leading-snug text-ink">
                    <span className="whitespace-nowrap">{t1.map(nameOf).join(', ')}</span> <span className="px-0.5 text-xs font-bold text-ink-faint">vs</span>{' '}
                    <span className="whitespace-nowrap">{t2.map(nameOf).join(', ')}</span>
                  </p>
                  <p className={`text-xs ${!head ? 'text-ink-faint' : reason ? 'text-shuttle-800' : 'text-court-600'}`}>{sub}</p>
                </div>
                {canCancel && (
                  <ConfirmButton
                    label={<IconX />}
                    ariaLabel={`매치 ${m.round_no} 코트 ${court} 경기 취소`}
                    confirmLabel="취소"
                    className="h-10 w-10 shrink-0 bg-black/[0.05] text-ink-soft"
                    armedClassName="h-10 shrink-0 px-3 bg-danger text-white text-sm"
                    disabled={busy}
                    onConfirm={() => void cancel(m)}
                  />
                )}
              </div>
            )
          })}
        </List>
      )}
      {queued.length > TQUEUE_PREVIEW && (
        <button type="button" onClick={() => setAll((v) => !v)} className="mt-2 w-full rounded-xl py-2 text-sm font-semibold text-ink-soft active:bg-black/5">
          {all ? '접기' : `${queued.length - TQUEUE_PREVIEW}경기 더 보기`}
        </button>
      )}
    </section>
  )
}

function Players({
  sessionId,
  players,
  canOperate,
  selectable,
  tournament,
  canManage,
  myUid,
  onChanged,
}: {
  sessionId: string
  players: Player[]
  /** 체크인·게스트 추가 */
  canOperate: boolean
  /** 4명 골라 경기 만들기 (대회 중에는 꺼짐) */
  selectable: boolean
  tournament: boolean
  /** 남의 퇴근·도착 상태를 바꿀 수 있는 운영진인가 */
  canManage: (p: Player) => boolean
  myUid: string | undefined
  onChanged: () => Promise<void>
}) {
  const toast = useToast()
  const [selected, setSelected] = useState<string[]>([])
  const [warned, setWarned] = useState(false)
  const [guest, setGuest] = useState('')
  const [guestGender, setGuestGender] = useState<'M' | 'F' | null>(null)
  const [guestLevel, setGuestLevel] = useState<Level | null>(null)
  const [busy, setBusy] = useState(false)
  const [manage, setManage] = useState(false)
  const [acting, setActing] = useState<Player | null>(null)
  const [showLeft, setShowLeft] = useState(false)

  const isLeft = (p: Player) => !!p.left_at
  const isAway = (p: Player) => p.restMin === null && !isLeft(p)
  /** 휴식 중이고 지금 경기는 안 하는 사람 (경기 중에 휴식을 누르면 그 경기가 끝난 뒤부터) */
  const isResting = (p: Player) => !!p.rest_at && !isLeft(p) && !p.is_playing
  const isIdle = (p: Player) => p.restMin !== null && !p.is_playing && p.queued_count === 0 && !p.rest_at
  // 쉬는 사람(경기 만들 사람) → 경기 중·대기 → 휴식 → 아직 안 옴. 퇴근한 사람은 접어 둔다
  const idle = players.filter(isIdle)
  const busyList = players.filter((p) => p.restMin !== null && !isIdle(p) && !isResting(p))
  const resting = players.filter(isResting)
  const away = players.filter(isAway)
  const left = players.filter(isLeft)
  const anyManage = players.some(canManage)

  // 선택한 사람이 명단에서 빠지면(참석 취소·퇴근 등) 선택에서도 뺀다. temp: 로 시작하면 1회 게스트 자리
  const isTemp = (id: string) => id.startsWith('temp:')
  const valid = selectable ? selected.filter((id) => isTemp(id) || players.some((p) => p.registration_id === id && !isLeft(p))) : []
  const busyPeople = valid.filter((id) => {
    const p = players.find((x) => x.registration_id === id)
    return p && (p.is_playing || p.queued_count > 0)
  })
  // 도착 수에는 1회 게스트를 넣지 않는다
  const regulars = players.filter((p) => !p.temp_guest)
  const arrivedCount = regulars.filter((p) => p.restMin !== null).length

  const addTemp = () => {
    setWarned(false)
    setSelected((cur) => (cur.length >= 4 ? cur : [...cur, `temp:${Date.now()}`]))
  }
  const toggle = (id: string) => {
    setWarned(false)
    setSelected((cur) => (cur.includes(id) ? cur.filter((x) => x !== id) : cur.length >= 4 ? cur : [...cur, id]))
  }

  const createMatch = async () => {
    if (valid.length !== 4) return
    if (busyPeople.length > 0 && !warned) {
      setWarned(true) // 경고 한 번, 다시 누르면 진행
      return
    }
    setBusy(true)
    const temps = valid.filter(isTemp).length
    const { data, error } =
      temps > 0
        ? await supabase.rpc('create_match_with_temp', { p_session: sessionId, p_slots: valid.map((id) => (isTemp(id) ? null : id)) })
        : await supabase.rpc('create_match', { p_session: sessionId, p_registrations: valid })
    setBusy(false)
    if (error) {
      toast.error(errorMessage(error))
      return
    }
    const row = (Array.isArray(data) ? data[0] : data) as { status: string; court_no: number | null } | undefined
    toast.success(
      (row?.status === 'playing' ? `코트 ${row.court_no}에서 바로 시작해요` : '대기 경기에 추가했어요') +
        (temps > 0 ? '. 1회 게스트는 경기가 끝나면 명단에서 빠져요' : ''),
    )
    setSelected([])
    setWarned(false)
    await onChanged()
  }

  const setCheckIn = async (p: Player, value: boolean) => {
    const { error } = await supabase.rpc('set_checked_in', { p_registration: p.registration_id, p_checked_in: value })
    if (error) toast.error(errorMessage(error))
    else toast.info(value ? `${p.name}님 도착` : `${p.name}님 도착을 취소했어요`)
    await onChanged()
  }

  const setLeft = async (p: Player, value: boolean) => {
    const { data, error } = await supabase.rpc('set_left', { p_registration: p.registration_id, p_left: value })
    if (error) toast.error(errorMessage(error))
    else if (value) toast.info(`${p.name}님 퇴근${(data as number) > 0 ? `, 대기 경기 ${data}개를 취소했어요` : ''}`)
    else toast.success(`${p.name}님 복귀`)
    await onChanged()
  }

  const setRest = async (p: Player, value: boolean) => {
    const { error } = await supabase.rpc('set_resting', { p_registration: p.registration_id, p_rest: value })
    if (error) toast.error(errorMessage(error))
    else if (value) toast.info(p.is_playing ? `${p.name}님은 이 경기가 끝나면 휴식이에요` : `${p.name}님 휴식. 든 대기 경기는 복귀할 때까지 건너뛰어요`)
    else toast.success(`${p.name}님 휴식 끝`)
    await onChanged()
  }

  const addGuest = async (e: FormEvent) => {
    e.preventDefault()
    if (!guest.trim()) return
    setBusy(true)
    const { error } = await supabase.rpc('add_guest', { p_session: sessionId, p_name: guest.trim(), p_gender: guestGender, p_level: guestLevel })
    setBusy(false)
    if (error) toast.error(errorMessage(error))
    else {
      toast.success(`게스트 ${guest.trim()}님을 추가했어요`)
      setGuest('')
      setGuestGender(null)
      setGuestLevel(null)
    }
    await onChanged()
  }

  /** 이름표 누르기: 관리 모드면 상태 바꾸기 창, 안 온 사람은 도착, 나머지는 경기 고르기 */
  const tap = (p: Player) => {
    if (manage) return canManage(p) || p.user_id === myUid ? setActing(p) : toast.info('다른 편 선수는 그 편 운영진이 바꿀 수 있어요')
    if (isAway(p)) return canOperate ? void setCheckIn(p, true) : undefined
    if (isResting(p)) return canOperate ? setActing(p) : undefined // 잘못 눌러 복귀시키지 않게 창에서 한 번 더
    if (selectable) toggle(p.registration_id)
  }

  const chip = (p: Player) => {
    const isSel = valid.includes(p.registration_id)
    const idleNow = isIdle(p)
    const longRest = idleNow && !tournament && (p.restMin ?? 0) >= REST_ALERT_MIN
    const away = isAway(p)
    const rest = isResting(p)
    const clickable = manage || ((away || rest) && canOperate) || (!away && selectable)
    const restFor = p.rest_at ? Math.max(0, Math.floor((Date.now() - Date.parse(p.rest_at)) / 60000)) : 0
    const status = rest
      ? `휴식 ${restFor}분`
      : away
      ? p.late_eta
        ? `${trimSeconds(p.late_eta)} 예정`
        : canOperate
          ? '눌러서 도착'
          : '아직'
      : idleNow
        ? `${p.restMin}분`
        : p.is_playing
          ? p.rest_at
            ? '휴식 예정'
            : '경기 중'
          : tournament
            ? `${p.queued_count}경기 남음`
            : '대기'
    return (
      <button
        key={p.registration_id}
        type="button"
        disabled={!clickable}
        aria-pressed={selectable && !manage ? isSel : undefined}
        onClick={() => tap(p)}
        className={`relative min-w-0 overflow-hidden rounded-lg border py-1.5 pl-2 pr-1 text-left disabled:cursor-default ${
          isSel
            ? 'border-court-600 bg-court-600 text-white'
            : away
              ? 'border-dashed border-black/15 bg-transparent'
              : rest
                ? 'border-dashed border-shuttle-400/60 bg-shuttle-100/40'
              : longRest
                ? 'border-shuttle-200 bg-shuttle-100'
                : idleNow
                  ? 'border-black/[0.08] bg-white'
                  : 'border-transparent bg-black/[0.04]'
        } ${clickable ? 'active:scale-[0.97]' : ''} ${manage && !isSel ? 'ring-1 ring-ink/10' : ''}`}
      >
        {/* 성별은 왼쪽 띠 색으로 (남 하늘, 여 분홍) */}
        {p.gender && <span className={`absolute inset-y-0 left-0 w-1 ${p.gender === 'M' ? 'bg-sky-500' : 'bg-rose-400'}`} aria-label={p.gender === 'M' ? '남' : '여'} />}
        <span className="flex items-baseline gap-0.5">
          <span className={`truncate text-[14px] font-bold leading-tight ${isSel ? 'text-white' : away || rest ? 'text-ink-faint' : idleNow ? 'text-ink' : 'text-ink-soft'}`}>{p.name}</span>
          {p.level && <span className={`shrink-0 text-[10px] font-semibold ${isSel ? 'text-white/80' : 'text-ink-faint'}`}>{p.level.replace('조', '')}</span>}
        </span>
        <span className={`mt-0.5 flex items-center gap-1 text-[11px] leading-none ${isSel ? 'text-white/85' : 'text-ink-soft'}`}>
          {!away && <span className="score">{p.games}겜</span>}
          <span className={`truncate ${(longRest || rest || (p.is_playing && p.rest_at)) && !isSel ? 'font-semibold text-shuttle-800' : !idleNow && !away && !isSel ? 'font-semibold text-court-600' : ''}`}>{status}</span>
        </span>
        {isSel && (
          <span className="score absolute right-1 top-1 flex h-4 w-4 items-center justify-center rounded-full bg-white text-[10px] font-bold text-court-700">
            {valid.indexOf(p.registration_id) + 1}
          </span>
        )}
      </button>
    )
  }

  /** 고른 1회 게스트 자리 (누르면 뺀다) + 새로 넣는 버튼 */
  const tempChips = () => (
    <>
      {valid.filter(isTemp).map((id) => (
        <button
          key={id}
          type="button"
          onClick={() => toggle(id)}
          className="relative min-w-0 overflow-hidden rounded-lg border border-court-600 bg-court-600 py-1.5 pl-2 pr-1 text-left text-white active:scale-[0.97]"
        >
          <span className="block truncate text-[14px] font-bold leading-tight">1회 게스트</span>
          <span className="mt-0.5 block text-[11px] leading-none text-white/85">이번 경기만</span>
          <span className="score absolute right-1 top-1 flex h-4 w-4 items-center justify-center rounded-full bg-white text-[10px] font-bold text-court-700">
            {valid.indexOf(id) + 1}
          </span>
        </button>
      ))}
      {valid.length < 4 && (
        <button
          type="button"
          onClick={addTemp}
          className="flex min-w-0 flex-col items-start justify-center rounded-lg border border-dashed border-court-600/40 py-1.5 pl-2 pr-1 text-left text-court-700 active:scale-[0.97]"
        >
          <span className="text-[14px] font-bold leading-tight">+ 게스트</span>
          <span className="mt-0.5 text-[11px] leading-none text-court-700/80">1회, 이름 없이</span>
        </button>
      )}
    </>
  )

  const label = (text: string, n: number) => (
    <p className="col-span-full mt-1 px-0.5 text-[12px] font-semibold text-ink-soft first:mt-0">
      {text} <span className="score text-[13px] text-ink">{n}</span>
    </p>
  )

  const me = players.find((p) => p.user_id && p.user_id === myUid)

  return (
    <section>
      <SectionTitle
        right={
          anyManage ? (
            <button
              type="button"
              onClick={() => (setManage((v) => !v), setSelected([]))}
              className={`rounded-full px-3 py-1 text-sm font-semibold ${manage ? 'bg-ink text-white' : 'bg-black/[0.05] text-ink-soft'}`}
            >
              {manage ? '관리 끝내기' : '인원 관리'}
            </button>
          ) : (
            `도착 ${arrivedCount}/${regulars.length}`
          )
        }
      >
        참석자 {anyManage && <span className="ml-1 text-sm font-medium text-ink-faint">도착 {arrivedCount}/{regulars.length}</span>}
      </SectionTitle>
      <p className="-mt-1 mb-2 text-xs text-ink-faint">
        {manage
          ? '이름을 누르면 휴식·퇴근·복귀·도착 취소를 할 수 있어요.'
          : tournament
            ? '대회 중에는 경기를 새로 만들지 않아요. 안 온 사람은 이름을 눌러 도착 처리해요.'
            : canOperate
              ? '4명을 누르면 1·2번 vs 3·4번으로 경기를 만들어요. 점선은 아직 안 온 사람이에요(누르면 도착). 한두 게임만 치는 사람은 + 게스트로 넣어요.'
              : '게임 수가 적은 순서예요.'}
      </p>
      {players.length === 0 ? (
        <Empty title="참석 확정자가 없어요" />
      ) : (
        <div className="grid grid-cols-4 gap-1.5 sm:grid-cols-5 md:grid-cols-4">
          {label(tournament ? '쉬는 사람' : '쉬는 사람 · 게임 적은 순', idle.length)}
          {idle.map(chip)}
          {selectable && !manage && tempChips()}
          {busyList.length > 0 && label(tournament ? '경기 중 · 남은 경기' : '경기 중 · 대기', busyList.length)}
          {busyList.map(chip)}
          {resting.length > 0 && label('휴식', resting.length)}
          {resting.map(chip)}
          {away.length > 0 && label('아직 안 옴', away.length)}
          {away.map(chip)}
          {left.length > 0 && (
            <button type="button" onClick={() => setShowLeft((v) => !v)} className="col-span-full mt-1 flex items-center gap-1 px-0.5 text-left text-[12px] font-semibold text-ink-faint">
              퇴근 <span className="score text-[13px]">{left.length}</span> {showLeft ? '접기' : '보기'}
            </button>
          )}
          {showLeft &&
            left.map((p) => (
              <button
                key={p.registration_id}
                type="button"
                disabled={!(manage && (canManage(p) || p.user_id === myUid))}
                onClick={() => setActing(p)}
                className="min-w-0 truncate rounded-lg bg-black/[0.03] px-2 py-1.5 text-left text-[13px] text-ink-faint line-through decoration-ink-faint/40"
              >
                {p.name}
              </button>
            ))}
        </div>
      )}
      <p className="mt-2 text-xs leading-relaxed text-ink-faint">
        {REST_ALERT_MIN}분 넘게 쉰 사람은 노란색이에요. 쉰 시간은 도착한 때부터 세서, 늦게 온 사람이 불리하지 않아요.
      </p>
      {/* 운영진이 아니어도 본인은 휴식·퇴근 처리할 수 있다 */}
      {canOperate && me && !isLeft(me) && me.restMin !== null && (
        <div className="mt-2 flex flex-wrap gap-2">
          {!tournament && (
            <button
              type="button"
              onClick={() => void setRest(me, !me.rest_at)}
              className={`h-9 rounded-xl px-3 text-sm font-semibold ${me.rest_at ? 'bg-shuttle-100 text-shuttle-800' : 'bg-black/[0.05] text-ink-soft'}`}
            >
              {me.rest_at ? '휴식 끝내기' : me.is_playing ? '이 경기 끝나고 휴식' : '나 휴식하기'}
            </button>
          )}
          {!anyManage && !me.is_playing && (
            <ConfirmButton
              label="나 퇴근하기"
              confirmLabel="게임판에서 빠지기"
              className="h-9 px-3 text-sm font-medium text-ink-soft"
              armedClassName="h-9 bg-danger px-3 text-sm text-white"
              onConfirm={() => void setLeft(me, true)}
            />
          )}
        </div>
      )}

      {canOperate && (
        <form onSubmit={addGuest} className="mt-4 space-y-2">
          <Input value={guest} onChange={(e) => setGuest(e.target.value)} maxLength={30} placeholder="게스트 이름" className="!mt-0" aria-label="게스트 이름" />
          <div className="flex items-center gap-2">
            <GenderToggle compact value={guestGender} onChange={setGuestGender} label="게스트 성별" />
            <LevelSelect value={guestLevel} onChange={setGuestLevel} label="게스트 급수" />
            <Button type="submit" variant="secondary" disabled={busy || !guest.trim()} className="ml-auto">
              게스트 추가
            </Button>
          </div>
        </form>
      )}

      {acting && (
        <Sheet title={acting.name} onClose={() => setActing(null)}>
          <div className="space-y-2 p-4">
            {(() => {
              const p = players.find((x) => x.registration_id === acting.registration_id) ?? acting
              const close = (fn: () => Promise<void>) => () => void fn().then(() => setActing(null))
              const restButton = !tournament && (
                <Button variant="secondary" className="w-full" onClick={close(() => setRest(p, !p.rest_at))}>
                  {p.rest_at ? '휴식 끝 (다시 경기에 넣기)' : p.is_playing ? '이 경기 끝나고 휴식' : '휴식 (레슨·잠깐 쉼)'}
                </Button>
              )
              if (p.temp_guest) return <p className="text-sm text-ink-soft">1회 게스트예요. 경기가 끝나면 명단에서 빠져요.</p>
              // 운영진이 아닌 참석자가 휴식 중인 사람을 누른 경우: 휴식만
              if (!manage || !(canManage(p) || p.user_id === myUid))
                return (
                  <>
                    <p className="text-sm text-ink-soft">
                      휴식 중이에요{p.queued_count > 0 ? `. 든 대기 경기 ${p.queued_count}개는 복귀할 때까지 건너뛰어요` : ''}.
                    </p>
                    {restButton}
                  </>
                )
              if (isLeft(p))
                return (
                  <>
                    <p className="text-sm text-ink-soft">퇴근 처리된 사람이에요.</p>
                    <Button className="w-full" onClick={close(() => setLeft(p, false))}>
                      복귀 (다시 도착)
                    </Button>
                  </>
                )
              if (isAway(p))
                return (
                  <>
                    <p className="text-sm text-ink-soft">아직 도착 전이에요.</p>
                    <Button className="w-full" onClick={close(() => setCheckIn(p, true))}>
                      도착 처리
                    </Button>
                  </>
                )
              if (p.is_playing)
                return (
                  <>
                    <p className="text-sm text-ink-soft">지금 경기 중이에요. 경기가 끝난 뒤에 퇴근 처리할 수 있어요.</p>
                    {restButton}
                  </>
                )
              return (
                <>
                  <p className="text-sm text-ink-soft">
                    {p.games}게임, {p.queued_count > 0 ? (tournament ? `대회 경기 ${p.queued_count}개 남음` : `대기 경기 ${p.queued_count}개`) : `${p.restMin}분째 쉬는 중`}
                    {p.rest_at ? ', 휴식 중' : ''}
                  </p>
                  {restButton}
                  <Button className="w-full bg-danger text-white" onClick={close(() => setLeft(p, true))}>
                    퇴근 처리{!tournament && p.queued_count > 0 ? ` (대기 경기 ${p.queued_count}개 취소)` : ''}
                  </Button>
                  {tournament && p.queued_count > 0 && <p className="text-xs text-ink-faint">남은 대회 경기는 대진표에서 선수를 바꿔 주세요.</p>}
                  {p.games === 0 && p.queued_count === 0 && (
                    <Button variant="secondary" className="w-full" onClick={close(() => setCheckIn(p, false))}>
                      도착 취소 (잘못 누른 경우)
                    </Button>
                  )}
                </>
              )
            })()}
          </div>
        </Sheet>
      )}

      {/* 선택 바: 하단 탭 바로 위에 붙는다 */}
      {selectable && !manage && valid.length > 0 && (
        <div className="fixed inset-x-0 bottom-[calc(4rem+env(safe-area-inset-bottom))] z-20 border-t border-black/[0.08] bg-white/95 shadow-[0_-8px_24px_rgba(0,0,0,0.06)] backdrop-blur">
          <div className="mx-auto max-w-md px-4 py-3">
            <p className="mb-2 truncate text-sm text-ink">
              {(() => {
                const n = valid.map((id) => (isTemp(id) ? '1회 게스트' : (players.find((p) => p.registration_id === id)?.name ?? '')))
                return n.length > 2 ? `${n.slice(0, 2).join(', ')}  vs  ${n.slice(2).join(', ')}` : n.join(', ')
              })()}
            </p>
            {warned && busyPeople.length > 0 && (
              <p className="mb-2 rounded-lg bg-shuttle-100 px-3 py-2 text-sm text-shuttle-800">
                {busyPeople.map((id) => players.find((p) => p.registration_id === id)?.name).join(', ')}님은 이미 경기 중이거나 대기 경기에 있어요. 그래도 만들려면 한 번 더 누르세요.
              </p>
            )}
            <div className="flex gap-2">
              <Button
                variant="secondary"
                onClick={() => {
                  setSelected([])
                  setWarned(false)
                }}
              >
                선택 해제
              </Button>
              <Button className="flex-1" disabled={busy || valid.length !== 4} onClick={() => void createMatch()}>
                {valid.length === 4 ? (warned ? '그래도 경기 만들기' : '경기 만들기') : `${4 - valid.length}명 더 골라주세요`}
              </Button>
            </div>
          </div>
        </div>
      )}
    </section>
  )
}
