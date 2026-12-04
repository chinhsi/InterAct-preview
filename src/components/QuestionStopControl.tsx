import { Play, RotateCcw, Send, Square } from 'lucide-react'
import { useState } from 'react'
import { requireSupabase } from '../lib/supabase'
import { getPresenterToken } from '../lib/presenterAuth'
import type { Question } from '../types'

type Props = {
  question: Question
  // Only the question the class is on can be stopped or reopened; an older one
  // in the history is a record, not a control.
  isCurrentQuestion: boolean
  busy: boolean
  onStop: () => Promise<void>
  onResume: () => Promise<void>
  onNextRound: () => Promise<void>
  // Puts an earlier question back in front of the class. Every other control
  // here needs the question to be the current one, and this is how one that is
  // not gets there.
  onRecall: () => Promise<void>
  // A second round only makes sense where the class picks from the same
  // options again; a recording or an upload is not asked twice this way.
  canRepeat: boolean
}

// One button that changes its mind rather than two that each go one way. The
// title says the stop is reversible, because a teacher who does not know that
// will not press it in the middle of an activity.
export function QuestionStopControl({ question, isCurrentQuestion, busy, canRepeat, onStop, onResume, onNextRound, onRecall }: Props) {
  const [toggling, setToggling] = useState(false)
  const [error, setError] = useState('')

  const stoppable = isCurrentQuestion && question.status === 'active'
  const lockedHotspot = question.hotspot_live && question.status === 'stopped'
  const resumable = isCurrentQuestion && question.status === 'stopped' && !lockedHotspot && !question.force_closed_at && !question.collection_sealed_at
  // An older question used to be a record with no controls at all, which left
  // a class that never got to answer it with no way back — and a question left
  // 'active' behind a newer one stuck in a state nothing could reach.
  const recallable = !isCurrentQuestion && !lockedHotspot && !question.force_closed_at && !question.collection_sealed_at
  if (!stoppable && !resumable && !recallable && !(lockedHotspot && canRepeat)) return null

  async function run(action: () => Promise<void>) {
    setToggling(true)
    setError('')
    try {
      await action()
    } catch (caught) {
      // Shown on the control the presenter actually pressed, rather than in a
      // panel somewhere else on the screen.
      setError(caught instanceof Error ? caught.message : '操作失敗。')
    } finally {
      setToggling(false)
    }
  }

  const repeatButton = canRepeat && <button aria-label="再做一次" className="question-stop-button is-repeat"
    disabled={busy || toggling} title="再做一次 —— 全班重新作答，保留舊紀錄" type="button"
    onClick={() => { if (window.confirm('全班重新作答，舊紀錄會保留。確定再做一次？')) void run(onNextRound) }}>
    <RotateCcw size={17} />
  </button>

  if (lockedHotspot) return (
    <span className="question-stop-control">
      {repeatButton}
      {error && <span className="error question-stop-error">{error}</span>}
    </span>
  )
  if (!stoppable && !resumable && !recallable) return repeatButton || null

  // Icons only. These sit in the panel heading beside the question title and
  // the status badge, and three labelled buttons there wrap onto their own
  // lines and crowd out the title. The name moves into the tooltip.
  if (recallable) {
    return (
      <span className="question-stop-control">
        {repeatButton}
        <button
          aria-label="重新派送"
          className="question-stop-button is-resume"
          disabled={busy || toggling}
          title="重新派送 —— 把這一題再送到學生面前。已經作答的人保留原本的作答，沒作答的可以補作答"
          type="button"
          onClick={() => void run(onRecall)}
        >
          <Send size={17} />
        </button>
        {error && <span className="error question-stop-error">{error}</span>}
      </span>
    )
  }

  return (
    <span className="question-stop-control">
      <button
        aria-label={resumable ? '恢復作答' : '停止作答'}
        className={`question-stop-button${resumable ? ' is-resume' : ''}`}
        disabled={busy || toggling}
        title={resumable ? '恢復新的開始；已開始者的原時間不重設' : question.hotspot_live ? '鎖定圖釘並停止作答' : question.timing_version === 1 ? '收題：停止新的開始，已開始者仍可完成及上傳' : '停止作答 —— 停止收答，之後仍可恢復'}
        type="button"
        onClick={() => void run(resumable ? onResume : onStop)}
      >
        {resumable ? <Play size={17} /> : <Square size={17} />}
      </button>
      {question.timing_version === 1 && !question.force_closed_at && !question.collection_sealed_at && <button type="button" disabled={busy || toggling} className="question-stop-button" title="強制停止：取消本輪尚未提交的作答" onClick={() => {
        if (!window.confirm('強制停止會取消尚未提交的作答與上傳。確定？')) return
        void run(async () => {
          const { error } = await requireSupabase().functions.invoke('presenter-action', { body: { action: 'force_stop_question', sessionId: question.session_id, questionId: question.id, presenterToken: getPresenterToken(question.session_id) } })
          if (error) throw error
        })
      }}>強制停止</button>}
      {repeatButton}
      {error && <span className="error question-stop-error">{error}</span>}
    </span>
  )
}
