import { setUnexpectedErrorHandler, supabase } from './supabase'

// 사용자 폰에서 난 오류를 서버(client_errors)에 남긴다. 서비스 관리 > 시스템 상태에서 본다.
// 같은 오류는 1분에 한 번, 한 화면 세션에 최대 20건. 오류를 남기다 실패해도 앱에는 영향 없음.

type Kind = 'error' | 'unhandled' | 'render' | 'api'

const recent = new Map<string, number>()
let sent = 0

/** 우리 앱과 상관없는 흔한 잡음 */
function isNoise(message: string, stack?: string): boolean {
  return (
    /ResizeObserver loop/i.test(message) ||
    /^Script error\.?$/i.test(message) || // 다른 출처 스크립트(브라우저 확장 등)
    /(chrome|moz|safari(-web)?)-extension:\/\//i.test(stack ?? '') ||
    // 오프라인·네트워크 끊김은 오류가 아니라 상황 (다시 연결되면 새로 읽는다)
    (!navigator.onLine && /fetch|network|load failed/i.test(message)) ||
    /AbortError|The user aborted a request/i.test(message)
  )
}

export function reportError(kind: Kind, err: unknown, detail: Record<string, unknown> = {}) {
  try {
    const e = err as { message?: unknown; stack?: unknown; name?: unknown } | null
    const message = (e && typeof e === 'object' && 'message' in e ? String(e.message) : String(err)).slice(0, 500)
    const stack = e && typeof e === 'object' && typeof e.stack === 'string' ? e.stack : undefined
    if (isNoise(message, stack)) return
    const key = `${kind}:${message}`
    const now = Date.now()
    if ((recent.get(key) ?? 0) > now - 60_000 || sent >= 20) return
    recent.set(key, now)
    sent += 1
    void supabase
      .rpc('log_client_error', {
        p_kind: kind,
        p_message: message,
        p_stack: stack ?? null,
        p_path: location.pathname + location.search,
        p_detail: detail,
        p_user_agent: navigator.userAgent,
        p_app_version: import.meta.env.VITE_APP_VERSION ?? null,
      })
      .then(
        () => undefined,
        () => undefined,
      )
  } catch {
    /* 오류 기록 중 오류는 무시 */
  }
}

/** 화면 어디서든 잡히지 않은 오류 */
export function installErrorReporting() {
  // 화면에 '문제가 생겼어요: …'로 뜬 예상 못한 서버 오류 (코드·힌트 포함)
  setUnexpectedErrorHandler((err) => {
    const e = err as { code?: unknown; details?: unknown; hint?: unknown } | null
    reportError('api', err, e && typeof e === 'object' ? { code: e.code, details: e.details, hint: e.hint } : {})
  })
  window.addEventListener('error', (ev) => {
    reportError('error', ev.error ?? ev.message, { source: ev.filename, line: ev.lineno, col: ev.colno })
  })
  window.addEventListener('unhandledrejection', (ev) => {
    reportError('unhandled', ev.reason)
  })
}
