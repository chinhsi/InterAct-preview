import { StrictMode, useState } from 'react'
import { createRoot } from 'react-dom/client'
import { StudentTimedQuestion } from '../src/components/StudentTimedQuestion'
import { pendingQuestion } from '../src/lib/pendingQuestion'
import type { Question, Participant } from '../src/types'

const test = (window as any).timingTest
const audio = new URLSearchParams(location.search).get('mode') === 'audio'
const first = { id: audio ? 'audio' : 'ordinary', session_id: 'local', type: audio ? 'oral_response' : 'short_answer',
  title: '原題', prompt_text: '原題內容', timing_version: 1, answer_round: 1, status: 'active',
  answer_seconds: audio ? 2 : 30, prepare_seconds: audio ? 1 : null, options: [],
  started_at: new Date(Date.now() - 12000).toISOString(), share_screenshot: true, screenshot_id: 'old-image' } as Question
const next = { ...first, id: 'next', prompt_text: '下一題內容', screenshot_id: 'new-image' }
const oldImage = 'data:image/svg+xml,' + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><rect width="10" height="10" fill="red"/></svg>')
const newImage = oldImage.replace('red', 'blue')
function Harness() {
  const [current, setCurrent] = useState(first)
  const [history, setHistory] = useState([first])
  const [held, setHeld] = useState<Question | null>(null)
  const [done, setDone] = useState(false)
  const display = pendingQuestion(held, current, history)!
  test.question = display
  return <>
    <button onClick={() => { setCurrent(next); setHistory([{ ...first, status: 'stopped' }, next]) }}>老師切下一題</button>
    <button onClick={() => setHistory([{ ...first, force_closed_at: new Date().toISOString() }, next])}>老師強制停止</button>
    <div data-testid="current">老師目前：{current.id}</div>
    {done ? <p>本地提交完成</p> : <StudentTimedQuestion key={`${display.id}:${display.answer_round}`} question={display}
      participant={{ id: 'learner', name: '本地學生' } as Participant} participantToken="fixture-token" locale="zh-TW"
      imageUrl={display.screenshot_id === 'old-image' ? oldImage : newImage} answer={null} audioResponse={null}
      onHold={() => setHeld(value => value || display)} onComplete={() => setDone(true)} />}
  </>
}
createRoot(document.getElementById('root')!).render(<StrictMode><Harness /></StrictMode>)
