import { useState } from 'react'
import { useClub } from '../club/ClubLayout'
import type { Gender } from '../lib/autoDraft'
import { errorMessage, supabase } from '../lib/supabase'
import { GenderToggle } from './GenderToggle'
import { LevelPicker } from './LevelPicker'
import { IconX } from './icons'
import { useToast } from './toast'
import { Button } from './ui'

const HIDE_DAYS = 3
const key = (clubId: string) => `profilePromptHiddenAt:${clubId}`

function hiddenRecently(clubId: string) {
  try {
    const at = Number(localStorage.getItem(key(clubId)))
    return at > 0 && Date.now() - at < HIDE_DAYS * 86_400_000
  } catch {
    return false
  }
}

/**
 * 성별·급수가 비어 있으면 채워 달라는 카드.
 * 대진판 남/여 수, 자동 대진 실력 맞추기에 쓰여서 비어 있으면 운영진이 일일이 물어봐야 한다.
 * 닫으면 이 동아리에서 3일 동안 다시 안 보인다. always면 닫힘 기록과 상관없이 보인다 (참석 신청 직후).
 */
export function ProfilePrompt({ always = false, className = '' }: { always?: boolean; className?: string }) {
  const { club, me, reload } = useClub()
  const toast = useToast()
  const [hidden, setHidden] = useState(() => !always && hiddenRecently(club.id))
  const [gender, setGender] = useState<Gender | null>(me.gender ?? null)
  const [level, setLevel] = useState<string | null>(me.level ?? null)
  const [busy, setBusy] = useState(false)

  const missingGender = !me.gender
  const missingLevel = !me.level
  if (hidden || (!missingGender && !missingLevel)) return null

  const dismiss = () => {
    try {
      localStorage.setItem(key(club.id), String(Date.now()))
    } catch {
      /* 저장 못 해도 이번 화면에서는 숨긴다 */
    }
    setHidden(true)
  }

  const save = async () => {
    setBusy(true)
    const res = await Promise.all([
      missingGender && gender ? supabase.rpc('set_my_gender', { p_club: club.id, p_gender: gender }) : null,
      missingLevel && level ? supabase.rpc('set_my_level', { p_club: club.id, p_level: level }) : null,
    ])
    const error = res.find((r) => r?.error)?.error
    setBusy(false)
    if (error) {
      toast.error(errorMessage(error))
      return
    }
    toast.success('저장했어요')
    await reload()
  }

  const ready = (!missingGender || gender) && (!missingLevel || level)
  const what = missingGender && missingLevel ? '성별과 급수' : missingGender ? '성별' : '급수'

  return (
    <section className={`rounded-2xl border border-court-200 bg-court-50 p-4 ${className}`}>
      <div className="flex items-start justify-between gap-2">
        <div>
          <p className="text-[16px] font-bold text-ink">{what}를 알려주세요</p>
          <p className="mt-0.5 text-[13px] text-ink-soft">대진을 짤 때 {missingGender && missingLevel ? '남녀 수와 실력을' : missingGender ? '남녀 수를' : '실력을'} 맞추는 데 써요. 내 정보에서 언제든 바꿀 수 있어요.</p>
        </div>
        <button type="button" aria-label="나중에" onClick={dismiss} className="-m-1 p-1 text-ink-faint">
          <IconX />
        </button>
      </div>
      {missingGender && (
        <div className="mt-3">
          <GenderToggle value={gender} onChange={setGender} />
        </div>
      )}
      {missingLevel && (
        <div className="mt-3">
          <p className="text-[13px] font-semibold text-ink-soft">급수</p>
          <LevelPicker value={level} onChange={setLevel} />
        </div>
      )}
      <Button className="mt-3 w-full" disabled={busy || !ready} onClick={() => void save()}>
        저장
      </Button>
    </section>
  )
}
