import { useEffect, useRef, useState } from 'react'
import { ParticipantQuestionView } from './ParticipantQuestionView'
import { requireSupabase } from '../lib/supabase'
import { useSecondsLeft } from '../lib/questionTiming'
import type { Answer, AudioResponse, Participant, Question, QuestionAttempt } from '../types'
import type { ParticipantLocale } from '../lib/participantI18n'

type Props = {
  question: Question; participant: Participant; participantToken: string; imageUrl?: string | null
  answer: Answer | null; audioResponse: AudioResponse | null; locale: ParticipantLocale
  onHold: () => void; onComplete: () => void
}

export function StudentTimedQuestion({ question, participant, participantToken, imageUrl, answer, audioResponse, locale, onHold, onComplete }: Props) {
  const [attempt, setAttempt] = useState<QuestionAttempt | null>(null)
  const [offset, setOffset] = useState(0)
  const [error, setError] = useState('')
  const [imageVersion, setImageVersion] = useState(0)
  const [busy, setBusy] = useState(false)
  const [ready, setReady] = useState(!question.share_screenshot && question.type !== 'hotspot')
  const starting = useRef(false)
  const mounted = useRef(true)
  const complete = () => { if (mounted.current) onComplete() }
  const microphone = useRef<MediaStream | null>(null)
  const audio = ['oral_response', 'pronunciation'].includes(question.type)
  const upload = useRef<{ recordingId: string; storagePath: string; uploadToken: string } | null>(null)
  const original = attempt?.question_snapshot || question
  const localTime = (value: string | null) => value ? Date.parse(value) + offset : null

  const beginsIn = useSecondsLeft(attempt ? localTime(attempt.answer_starts_at) : null)

  async function invoke(body: Record<string, unknown>) {
    const { data, error: requestError } = await requireSupabase().functions.invoke('participant-action', {
      body: { sessionId: question.session_id, participantId: participant.id, participantToken, ...body },
    })
    if (requestError) {
      let message = '連線暫時中斷，請重試；已開始的時間不會重設。'
      try { message = (await requestError.context.clone().json()).message || message } catch {}
      throw new Error(message)
    }
    return data
  }

  useEffect(() => {
    if (!question.share_screenshot && question.type !== 'hotspot') { setReady(true); return }
    if (!imageUrl) return
    let active = true
    const image = new Image()
    image.onload = () => { if (active) setReady(true) }
    image.onerror = () => { if (active) setError('題目圖片尚未載入，請檢查網路後重新整理。') }
    image.src = imageUrl
    return () => { active = false }
  }, [imageUrl, question.share_screenshot, question.type, imageVersion])
  useEffect(() => {
    mounted.current = true
    return () => { mounted.current = false; microphone.current?.getTracks().forEach(track => track.stop()) }
  }, [])

  async function begin() {
    if (starting.current || !ready || answer || audioResponse || document.visibilityState === 'hidden') return
    starting.current = true
    setError('')
    onHold()
    try {
      if (audio && !microphone.current) microphone.current = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: true, noiseSuppression: true } })
      if (!mounted.current) { microphone.current?.getTracks().forEach(track => track.stop()); return }
      const before = performance.now()
      const data = await invoke({ action: 'begin_question_attempt', questionId: question.id, round: question.answer_round })
      if (!mounted.current) { microphone.current?.getTracks().forEach(track => track.stop()); return }
      const roundTrip = performance.now() - before
      const delta = Date.now() - Date.parse(data.server_now) - roundTrip / 2
      if (!data.attempt) throw new Error('無法取得本輪開始紀錄。')
      // A slow registration must not silently consume the full preparation window.
      // Existing leases (reloads) deliberately resume their original clock.
      if (data.created === true && roundTrip > 4000 && Date.parse(data.attempt.starts_at) + delta < Date.now()) {
        throw new Error('計時同步耗時過長，請告知老師重新開一輪；本輪不會重新給時間。')
      }
      setOffset(delta)
      setAttempt(data.attempt)
    } catch (caught) {
      microphone.current?.getTracks().forEach(track => track.stop()); microphone.current = null
      if (mounted.current) setError(caught instanceof Error ? caught.message : '無法使用麥克風或同步計時。')
    } finally { starting.current = false }
  }
  useEffect(() => {
    const startWhenVisible = () => { if (!audio && ready && !attempt && !error) void begin() }
    startWhenVisible()
    document.addEventListener('visibilitychange', startWhenVisible)
    return () => document.removeEventListener('visibilitychange', startWhenVisible)
    // Each round is mounted separately; the unique server record prevents renewal.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [ready, audio, attempt, error])

  // Untimed answers acquire a finite completion window when the teacher closes.
  useEffect(() => {
    if (!attempt || attempt.answer_deadline) return
    const attemptId = attempt.id
    let active = true, running = false
    const refresh = async () => {
      if (running) return
      running = true
      try {
        const { data, error } = await requireSupabase().from('question_attempts').select('*').eq('id', attemptId).maybeSingle()
        if (active && !error && data) setAttempt(data)
      } catch { /* The server still enforces the last recorded deadline. */ }
      finally { running = false }
    }
    const timer = window.setInterval(() => void refresh(), 3000)
    return () => { active = false; window.clearInterval(timer) }
  }, [attempt])

  async function submit(value: string | string[], ordered = false) {
    if (!attempt || busy) return
    setBusy(true); setError('')
    try {
      if (ordered || original.written_grading) {
        await invoke({ action: ordered ? 'submit_ordered_answer' : 'submit_written_answer',
          attemptId: attempt.id, questionId: original.id, round: attempt.round,
          ...(ordered ? { values: value } : { answerText: value }) })
      } else {
        const previous = await requireSupabase().from('answers').select('id').eq('question_id', original.id).eq('participant_id', participant.id).eq('round', attempt.round).maybeSingle()
        if (previous.error) throw previous.error
        if (previous.data) { complete(); return }
        const short = original.type === 'short_answer'
        const { error: saveError } = await requireSupabase().from('answers').insert({
          session_id: original.session_id, question_id: original.id, participant_id: participant.id,
          participant_name: participant.name, round: attempt.round,
          answer_text: short ? value : null, answer_value: !short && !Array.isArray(value) ? value : null,
          answer_values: !short && Array.isArray(value) ? value : null,
        }).setHeader('x-interact-participant-token', participantToken)
        if (saveError && saveError.code !== '23505') throw saveError
      }
      complete()
    } catch (caught) { setError(caught && typeof caught === 'object' && 'message' in caught ? String(caught.message) : '提交失敗，請重試。') }
    finally { setBusy(false) }
  }
  async function submitAudio(file: File, durationMs: number) {
    if (!attempt) throw new Error('尚未取得開始紀錄。')
    setBusy(true); setError('')
    try {
      // Lost submit responses are recovered without another upload or another AI call.
      const existing = await invoke({ action: 'get_recording_result', questionId: original.id })
      if (existing.response) { complete(); return }
      if (!upload.current) upload.current = await invoke({ action: 'prepare_recording_upload', questionId: original.id, attemptId: attempt.id, fileSize: file.size })
      const target = upload.current!
      const sent = await requireSupabase().storage.from('interact-recordings').uploadToSignedUrl(target.storagePath, target.uploadToken, file, { contentType: 'audio/wav', upsert: false })
      if (sent.error && String((sent.error as { statusCode?: string }).statusCode) !== '409') throw sent.error
      await invoke({ action: 'submit_recording', questionId: original.id, attemptId: attempt.id,
        recordingId: target.recordingId, storagePath: target.storagePath, durationMs })
      complete()
    } catch (caught) {
      const message = caught && typeof caught === 'object' && 'message' in caught ? String(caught.message) : '上傳失敗，錄音仍保留在這個畫面。'
      setError(message); throw new Error(message)
    } finally { setBusy(false) }
  }
  if (question.force_closed_at || question.collection_sealed_at) return <section className="panel"><p>老師已強制停止或封存本輪，不能再提交。</p><button onClick={onComplete}>查看目前題目</button></section>
  if (audio && answer && !audioResponse) return <section className="panel"><p>錄音已送出，正在取得判題結果。</p><button onClick={onComplete}>查看目前題目</button></section>
  if (answer || audioResponse) return <ParticipantQuestionView question={question} answer={answer} audioResponse={audioResponse} locale={locale}
    audioBusy={false} orderedBusy={false} onSubmit={() => {}} onSubmitOrdered={async () => {}} onSubmitAudio={async () => {}} imageUrl={imageUrl} />
  const viewQuestion = { ...original, status: 'active' as const,
    timing_deadline: audio ? null : attempt?.answer_deadline ? new Date(localTime(attempt.answer_deadline)!).toISOString() : null }
  return <>
    {imageUrl && original.share_screenshot && original.type !== 'hotspot' && <img alt="題目圖片" className="participant-image" src={imageUrl} />}
    {!attempt && <section className="panel"><h2>{question.prompt_text || question.title}</h2>
      <p>{ready ? audio ? '先確認麥克風可用，再開始準備倒數。' : '正在同步個人作答時間…' : '正在載入完整題目，尚未開始計時…'}</p>
      {(audio || error) && <button disabled={starting.current} onClick={() => { if (ready) void begin(); else { setError(''); setImageVersion(value => value + 1) } }}> {!ready ? '重新載入圖片' : audio ? '檢查麥克風並開始' : '重試計時同步'} </button>}
    </section>}
    {error && <p role="alert" className="error">{error}</p>}
    {attempt && !audio && beginsIn !== null && beginsIn > 0 && <section className="panel"><h2>{original.prompt_text || original.title}</h2><p>準備開始：{beginsIn}</p></section>}
    {attempt && (audio || beginsIn === 0) && <ParticipantQuestionView question={viewQuestion} answer={answer} audioResponse={audioResponse} locale={locale} imageUrl={imageUrl}
      audioBusy={busy} orderedBusy={busy} onSubmit={value => submit(value)} onSubmitOrdered={value => submit(value, true)} onSubmitAudio={submitAudio}
      recordingTiming={audio ? { startsAt: localTime(attempt.starts_at)!, preparationDeadline: localTime(attempt.answer_starts_at)!, answerDeadline: localTime(attempt.answer_deadline)!, stream: microphone.current } : undefined} />}
    {(attempt || error) && <button className="ghost-button" onClick={() => { if (window.confirm('結束這一題會放棄尚未提交的內容，確定查看目前題目？')) onComplete() }}>結束本題並查看目前題目</button>}
    {attempt && <p className="muted">本輪時間已固定，重新整理不會重算。老師收題後，已開始者仍可在期限內完成。</p>}
  </>
}
