import { Component, type ReactNode } from 'react'
import { reportError } from '../lib/errorReport'

/** 화면을 그리다 오류가 나면 흰 화면 대신 안내 + 새로고침. 오류는 서버에 남긴다 */
export class ErrorBoundary extends Component<{ children: ReactNode }, { failed: boolean }> {
  state = { failed: false }

  static getDerivedStateFromError() {
    return { failed: true }
  }

  componentDidCatch(error: unknown, info: { componentStack?: string | null }) {
    // 새 버전 배포 직후 옛 화면 조각을 못 찾는 경우: 한 번만 자동 새로고침
    const msg = String((error as Error)?.message ?? error)
    if (/Failed to fetch dynamically imported module|Importing a module script failed|Loading chunk/i.test(msg) && !sessionStorage.getItem('chunk-reload')) {
      sessionStorage.setItem('chunk-reload', '1')
      location.reload()
      return
    }
    reportError('render', error, { componentStack: info.componentStack?.slice(0, 2000) })
  }

  render() {
    if (!this.state.failed) return this.props.children
    return (
      <main className="mx-auto flex min-h-dvh max-w-md flex-col items-center justify-center px-6 text-center">
        <p className="text-[20px] font-bold text-ink">화면을 여는 중에 문제가 생겼어요</p>
        <p className="mt-2 text-sm text-ink-soft">오류 내용은 운영자에게 자동으로 전달됐어요. 새로고침하면 대부분 해결돼요.</p>
        <button
          type="button"
          onClick={() => location.reload()}
          className="mt-6 h-12 w-full rounded-2xl bg-court-600 text-[16px] font-semibold text-white active:bg-court-700"
        >
          새로고침
        </button>
        <a href={import.meta.env.BASE_URL} className="mt-3 text-sm font-medium text-ink-soft underline underline-offset-2">
          처음 화면으로
        </a>
      </main>
    )
  }
}
