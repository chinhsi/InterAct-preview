const assert = require('node:assert/strict')
const fs = require('node:fs')
const vm = require('node:vm')
const ts = require('typescript')
const compile = source => ts.transpile(source, { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 })
function load(file, imports = {}) {
  const exports = {}
  vm.runInNewContext(compile(fs.readFileSync(file, 'utf8')), { exports, Uint8Array, DataView, require: () => imports })
  return exports
}
const { wavDurationMs } = load('supabase/functions/_shared/wav-timing.ts')
const { requireQuestionAttempt } = load('supabase/functions/_shared/question-attempts.ts')
function wav(milliseconds) {
  const bytes = Buffer.alloc(44 + milliseconds * 32)
  bytes.write('RIFF'); bytes.writeUInt32LE(bytes.length - 8, 4); bytes.write('WAVE', 8)
  bytes.write('fmt ', 12); bytes.writeUInt32LE(16, 16); bytes.writeUInt16LE(1, 20); bytes.writeUInt16LE(1, 22)
  bytes.writeUInt32LE(16000, 24); bytes.writeUInt32LE(32000, 28); bytes.writeUInt16LE(2, 32); bytes.writeUInt16LE(16, 34)
  bytes.write('data', 36); bytes.writeUInt32LE(bytes.length - 44, 40)
  return bytes
}
async function main() {
  assert.equal(wavDurationMs(wav(30000)), 30000)
  assert.throws(() => wavDurationMs(wav(1000).subarray(0, 44)), /不正確|不完整/)
  const forged = wav(1000); forged.writeUInt32LE(1, 28)
  assert.throws(() => wavDurationMs(forged), /PCM16/)
  console.log('PASS server derives actual WAV duration and rejects truncated or forged headers')
  const sid = '11111111-1111-4111-8111-111111111111', pid = '22222222-2222-4222-8222-222222222222'
  const qid = '33333333-3333-4333-8333-333333333333', rid = '44444444-4444-4444-8444-444444444444'
  const aid = '55555555-5555-4555-8555-555555555555'
  let handler, valid = true, created = true, committed = false, analysisCalls = 0, audioBytes = wav(1000), resolveAnalysis
  let question = { id: qid, session_id: sid, type: 'oral_response', timing_version: 1, status: 'stopped', screenshot_id: 'current', prompt_text: 'changed' }
  let attempt = { id: aid, participant_id: pid, question_id: qid, session_id: sid, round: 1, submitted_at: null,
    upload_deadline: new Date(Date.now() + 60000).toISOString(),
    question_snapshot: { type: 'oral_response', answer_seconds: 2, screenshot_id: 'original', prompt_text: 'original prompt' } }
  const waits = [], events = [], filters = []
  const admin = {
    from(table) {
      const result = () => ({ error: null, count: 0, data: table === 'participant_session_keys' ? valid ? { participants: { id: pid, session_id: sid, name: 'Local' } } : null
        : table === 'questions' ? question : table === 'question_attempts' ? attempt
        : table === 'sessions' ? { status: 'active' } : table === 'screenshots' ? { public_url: 'fixture://original-image' } : null })
      const query = { select() { return this }, eq(key, value) { filters.push([table, key, value]); return this },
        is() { return this }, update() { return this }, maybeSingle: async () => result(), single: async () => result(),
        then(resolve) { return Promise.resolve(result()).then(resolve) } }
      return query
    },
    rpc: async name => {
      assert.equal(name, 'submit_attempt_recording')
      events.push('commit'); committed = true
      return { error: null, data: { created, response: { id: rid, analysis_status: 'pending' } } }
    },
    storage: { from: () => ({ download: async () => ({ data: new Blob([audioBytes]), error: null }) }) },
  }
  vm.runInNewContext(compile(fs.readFileSync('supabase/functions/participant-action/index.ts', 'utf8')), {
    exports: {}, Response, Request, Blob, Uint8Array, console, Deno: { serve: fn => { handler = fn } }, EdgeRuntime: { waitUntil: promise => waits.push(promise) },
    require: name => name.includes('/supabase') ? { getAdminClient: () => admin, hashParticipantToken: async () => 'local-hash' }
      : name.includes('question-attempts') ? { requireQuestionAttempt } : name.includes('wav-timing') ? { wavDurationMs }
      : name.includes('audio-analysis') ? { analyzeAudioResponse: async request => {
        assert(committed, 'AI cannot begin before database commit'); events.push('AI'); analysisCalls++
        assert.equal(request.promptText, 'original prompt')
        return new Promise(resolve => { resolveAnalysis = resolve })
      } }
      : { corsHeaders: {}, jsonResponse: (data, status = 200) => Response.json(data, { status }), errorDetail: String },
  })
  const input = { action: 'submit_recording', sessionId: sid, participantId: pid, participantToken: 'x'.repeat(40),
    questionId: qid, attemptId: aid, recordingId: rid, storagePath: `sessions/${sid}/recordings/${qid}/${pid}/${rid}.wav`, durationMs: 1000 }
  const request = () => handler({ method: 'POST', json: async () => input })
  assert.equal((await request()).status, 200)
  await new Promise(setImmediate)
  assert.equal(waits.length, 1); assert.equal(analysisCalls, 1)
  assert.deepEqual(events, ['commit', 'AI'])
  assert(filters.some(row => row[0] === 'screenshots' && row[2] === 'original'))
  resolveAnalysis({ score: 80 }); await Promise.all(waits)
  console.log('PASS soft-closed recording commits first, responds while AI runs, and grades the original prompt/screenshot')
  created = false; attempt.submitted_at = new Date().toISOString(); question.force_closed_at = new Date().toISOString()
  assert.equal((await request()).status, 200)
  assert.equal(analysisCalls, 1); assert.equal(waits.length, 1)
  console.log('PASS retry of an already committed answer works after force stop without starting another AI job')
  attempt.submitted_at = null
  assert.equal((await request()).status, 409)
  question.force_closed_at = null; audioBytes = wav(3000)
  assert.equal((await request()).status, 400)
  valid = false
  assert.equal((await request()).status, 403)
  assert.equal(analysisCalls, 1)
  console.log('PASS force stop, actual overlength audio, and invalid participant token reject before AI')
  let presenterHandler, collectionBusy = true, published = 0, keyWrites = 0
  const presenterDb = { from(table) {
    const query = { select() { return this }, eq() { return this }, update() { published++; return this },
      upsert() { keyWrites++; return this }, delete() { return this },
      maybeSingle: async () => ({ data: table === 'presenter_session_keys' ? { session_id: sid } :
        { id: qid, type: input.action === 'set_ordering_key' ? 'ordering' : 'multiple_choice', timing_version: 1, status: 'stopped', options: ['A','B'] }, error: null }),
      then(resolve) { return Promise.resolve({ data: [], error: null }).then(resolve) } }
    return query
  }, rpc: async name => { assert.equal(name,'seal_question_collection'); return collectionBusy ? { error: { message: '仍有學生作答中' } } : { data: {}, error: null } } }
  vm.runInNewContext(compile(fs.readFileSync('supabase/functions/presenter-action/index.ts','utf8')), {
    exports: {}, Response, Request, console, Deno: { serve: fn => { presenterHandler = fn } },
    require: name => name.includes('/supabase') ? { getAdminClient: () => presenterDb, hashPresenterToken: async () => 'local-hash' }
      : name.includes('/owner') ? { isOwner: () => false }
      : name.includes('/board') ? { BOARD_KINDS: [] }
      : { corsHeaders: {}, jsonResponse: (data,status=200) => Response.json(data,{status}), errorDetail: String },
  })
  input.presenterToken = 'local-presenter'; input.correctAnswers = ['A']; input.correctValues = ['A','B']
  for (const action of ['grade_question','set_ordering_key']) {
    input.action = action; collectionBusy = true
    const before = published + keyWrites
    assert.equal((await presenterHandler({ method: 'POST', json: async () => input })).status,409)
    assert.equal(published + keyWrites,before)
    collectionBusy = false
    assert.equal((await presenterHandler({ method: 'POST', json: async () => input })).status,200)
    assert(published + keyWrites > before)
  }
  console.log('PASS objective grading/key publication waits for collection seal, so pending learners cannot see a key and late answers cannot miss grading')
  console.log('5 Edge-action checks passed with local storage/DB/AI doubles; no remote calls.')
}
main().catch(error => { console.error(error); process.exitCode = 1 })
