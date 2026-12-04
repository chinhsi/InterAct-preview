import { useEffect, useState } from 'react'
import { requireSupabase } from '../lib/supabase'
import { getPresenterToken } from '../lib/presenterAuth'
import type { Question } from '../types'

type Progress = { waiting: number; expired: number; preparing: number; answering: number; uploading: number; submitted: number; grading: number; outstanding: number; sealed: boolean }
export function QuestionAttemptProgress({ question }: { question: Question }) {
  const [progress, setProgress] = useState<Progress | null>(null)
  const [error, setError] = useState(false)
  useEffect(() => {
    if (question.timing_version !== 1) return
    let active = true, running = false
    const refresh = async () => {
      if (running || document.visibilityState === 'hidden') return
      running = true
      try {
        const { data, error } = await requireSupabase().functions.invoke('presenter-action', { body: {
          action: 'question_attempt_progress', sessionId: question.session_id, questionId: question.id,
          presenterToken: getPresenterToken(question.session_id),
        } })
        if (!active) return
        setError(Boolean(error))
        if (!error) setProgress(data?.progress || null)
      } catch { if (active) setError(true) } finally { running = false }
    }
    void refresh()
    const timer = window.setInterval(() => void refresh(), 3000)
    return () => { active = false; window.clearInterval(timer) }
  }, [question.id, question.timing_version, question.session_id])
  if (question.timing_version !== 1) return null
  return <section className="panel" aria-live="polite"><strong>學生個別計時</strong>
    {error && <p className="error">進度連線中斷；以下為上次收到的狀態，請勿據此強制收題。</p>}
    {progress ? <><p>未開始 {progress.waiting} 人 · 準備中 {progress.preparing} 人 · 作答中 {progress.answering} 人 · 上傳中 {progress.uploading} 人 · 已交 {progress.submitted} 人 · 逾時 {progress.expired} 人</p>
      <p>{progress.sealed ? '本輪收件已封存' : `尚有 ${progress.outstanding} 人未完成提交，${progress.grading} 份判題中`}</p></> : <p>正在取得學生進度…</p>}
    <p className="muted">學生載入就緒後才起算；派題90秒後停止新的開始。收題保留已開始者的作答與上傳期限。</p>
  </section>
}
