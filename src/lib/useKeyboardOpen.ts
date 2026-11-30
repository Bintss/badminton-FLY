import { useEffect, useState } from 'react'

/** 글자를 치는 입력칸인지 (체크박스·버튼 등은 키보드가 안 뜬다) */
function isTyping(el: Element | null): boolean {
  if (!el) return false
  if (el instanceof HTMLTextAreaElement) return true
  if (el instanceof HTMLInputElement) return !['checkbox', 'radio', 'button', 'submit', 'reset', 'file', 'range', 'color'].includes(el.type)
  return (el as HTMLElement).isContentEditable === true
}

/**
 * 화면 키보드가 떠 있는지. 하단 탭을 키보드 위로 끌려 올라가지 않게 숨기는 데 쓴다.
 * 터치 기기에서 글자 입력칸에 포커스가 있으면 키보드가 떠 있다고 본다 (PC에서는 숨기지 않는다).
 * 키보드가 닫히면 iOS에서 고정 요소가 엉뚱한 위치에 남는 문제가 있어 스크롤 위치를 한 번 다시 잡아 준다.
 */
export function useKeyboardOpen(): boolean {
  const [open, setOpen] = useState(false)
  useEffect(() => {
    const touch = window.matchMedia?.('(pointer: coarse)').matches ?? false
    if (!touch) return
    const vv = window.visualViewport
    const check = () => {
      const next = isTyping(document.activeElement)
      setOpen((prev) => {
        if (prev && !next) requestAnimationFrame(() => window.scrollTo(window.scrollX, window.scrollY))
        return next
      })
    }
    const onFocusOut = () => setTimeout(check, 50) // 다음 입력칸으로 옮겨 가는 중이면 그대로 둔다
    document.addEventListener('focusin', check)
    document.addEventListener('focusout', onFocusOut)
    vv?.addEventListener('resize', check)
    return () => {
      document.removeEventListener('focusin', check)
      document.removeEventListener('focusout', onFocusOut)
      vv?.removeEventListener('resize', check)
    }
  }, [])
  return open
}
