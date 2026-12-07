import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import './index.css'
import App from './App.tsx'
import { registerServiceWorker } from './lib/pwa'
import { installErrorReporting } from './lib/errorReport'
import { ErrorBoundary } from './components/ErrorBoundary'

installErrorReporting()

// iOS(아이패드 포함) 표시: 고무줄 스크롤 막기 등 iOS 전용 CSS에 쓴다
if (/iP(hone|ad|od)/.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1)) {
  document.documentElement.classList.add('ios')
}

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <ErrorBoundary>
      <App />
    </ErrorBoundary>
  </StrictMode>,
)

registerServiceWorker()
