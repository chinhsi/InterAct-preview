// This fixture has no backend credentials and never contacts Supabase or AI.
const state = window as any
state.timingTest = { calls: [], failUpload: true, committed: false, inserts: [], lease: null }
const test = state.timingTest
export function requireSupabase() {
  return {
    functions: { invoke: async (_name: string, { body }: any) => {
      test.calls.push(body)
      if (body.action === 'begin_question_attempt') {
        const key = `local-lease:${body.questionId}`
        let attempt = JSON.parse(localStorage.getItem(key) || 'null')
        const created = !attempt
        if (!attempt) {
          const now = Date.now(), audio = body.questionId === 'audio'
          attempt = { id: `lease-${body.questionId}`, round: 1, starts_at: new Date(now + 500).toISOString(),
            answer_starts_at: new Date(now + (audio ? 1500 : 500)).toISOString(),
            answer_deadline: new Date(now + (audio ? 3500 : 30500)).toISOString(), upload_deadline: new Date(now + 63500).toISOString(),
            question_snapshot: test.question }
          localStorage.setItem(key, JSON.stringify(attempt))
        }
        test.lease = attempt
        const server_now = new Date().toISOString()
        if (new URLSearchParams(location.search).has('slow')) await new Promise(resolve => setTimeout(resolve, 4500))
        return { data: { attempt, server_now, created }, error: null }
      }
      if (body.action === 'get_recording_result') return { data: { response: test.committed ? { id: 'recorded' } : null }, error: null }
      if (body.action === 'prepare_recording_upload') return { data: { recordingId: 'recorded', storagePath: 'fixed.wav', uploadToken: 'local-only' }, error: null }
      if (body.action === 'submit_recording') { test.committed = true; return { data: { response: { id: 'recorded' } }, error: null } }
      return { data: {}, error: null }
    } },
    from: (table: string) => {
      const chain: any = { select: () => chain, eq: () => chain,
        maybeSingle: async () => ({ data: table === 'question_attempts' ? test.lease : null, error: null }),
        insert: (row: unknown) => { test.inserts.push(row); return { setHeader: async () => ({ error: null }) } } }
      return chain
    },
    storage: { from: () => ({ uploadToSignedUrl: async (_path: string, _token: string, file: File, options: any) => {
      test.calls.push({ action: 'upload', size: file.size, upsert: options.upsert })
      if (test.failUpload) { test.failUpload = false; return { error: new Error('本地模擬上傳中斷') } }
      return { error: null }
    } }) },
  }
}
