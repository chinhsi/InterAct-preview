import { getAdminClient } from './supabase.ts'

type Db = ReturnType<typeof getAdminClient>
const stateError = (message: string) => Object.assign(new Error(message), { code: 'INTERACT_ATTEMPT_STATE' })
export async function requireQuestionAttempt(db: Db, question: { id: string; session_id: string; timing_version?: number; force_closed_at?: string; collection_sealed_at?: string }, participantId: string, attemptId: unknown) {
  if (question.timing_version !== 1) return null
  if (typeof attemptId !== 'string') throw stateError('請先完成題目載入與計時同步。')
  const { data, error } = await db.from('question_attempts').select('*').eq('id', attemptId)
    .eq('question_id', question.id).eq('session_id', question.session_id).eq('participant_id', participantId).maybeSingle()
  if (error) throw error
  if (!data) throw stateError('找不到本輪開始紀錄，請重新載入。')
  if (!data.submitted_at && (question.force_closed_at || question.collection_sealed_at ||
    (data.upload_deadline && Date.now() > Date.parse(data.upload_deadline)))) throw stateError('本輪已封存或已超過提交期限。')
  return data
}
