import type { Question } from '../types'

// Keep the original prompt/round mounted until the learner finishes, while
// still receiving an explicit force-stop or collection seal from the teacher.
export function pendingQuestion(held: Question | null, current: Question | null, history: Question[]) {
  if (!held) return current
  const latest = history.find(item => item.id === held.id)
  return { ...held, force_closed_at: latest?.force_closed_at ?? held.force_closed_at,
    collection_sealed_at: latest?.collection_sealed_at ?? held.collection_sealed_at }
}
