import react from '@vitejs/plugin-react'
import tailwindcss from '@tailwindcss/vite'
import { defineConfig, loadEnv } from 'vite'

// GitHub Pages 프로젝트 페이지(username.github.io/<repo>/)면 VITE_BASE_PATH=/<repo>/
// 커스텀 도메인이면 '/' 그대로
export default defineConfig(({ mode }) => {
  const env = loadEnv(mode, process.cwd(), '')
  return {
    base: env.VITE_BASE_PATH || '/',
    plugins: [react(), tailwindcss()],
    // 오류 기록에 붙는 앱 버전: GitHub Actions 빌드면 커밋 앞 7자리, 아니면 빌드 시각
    define: {
      'import.meta.env.VITE_APP_VERSION': JSON.stringify(
        (process.env.GITHUB_SHA ?? '').slice(0, 7) || new Date().toISOString().slice(0, 16).replace('T', ' '),
      ),
    },
  }
})
