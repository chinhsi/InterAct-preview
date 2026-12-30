const assert = require('node:assert/strict')
const fs = require('node:fs')
const vm = require('node:vm')
const ts = require('typescript')
const sid = '11111111-1111-4111-8111-111111111111'
const pid = '22222222-2222-4222-8222-222222222222'
const qid = '33333333-3333-4333-8333-333333333333'
const uid = '44444444-4444-4444-8444-444444444444'
let valid = true, removed = false, signed = 0, keysRead = 0, heartbeat, handler
const question = { id: qid, type: 'ordering', status: 'stopped', timing_version: 1, collection_sealed_at: null }
const admin = {
  from(table) {
    const result = () => ({ error: null, data: table === 'participant_devices' ? valid ? {
      participant_id: pid, device_id: `browser~${uid}`,
      participants: { id: pid, session_id: sid, name: 'Local', removed_at: removed ? 'now' : null, device_id: 'browser', auth_uid: uid },
    } : null : table === 'questions' ? question : table === 'question_keys' ? (keysRead++, { correct_values: ['B','A'] })
      : table === 'shared_files' ? { storage_bucket: 'interact-teacher-files', storage_path: 'local.txt', name: 'local.txt' } : null })
    const query = { select() { return this }, eq() { return this }, is() { return this },
      maybeSingle: async () => result(), then(resolve) { return Promise.resolve(result()).then(resolve) } }
    return query
  },
  rpc: async (name, input) => { assert.equal(name, 'bump_participant_presence'); heartbeat = input; return { data: {}, error: null } },
  storage: { from: () => ({ createSignedUrl: async () => { signed++; return { data: { signedUrl: 'fixture://download' }, error: null } } }) },
}
vm.runInNewContext(ts.transpile(fs.readFileSync('supabase/functions/participant-action/index.ts','utf8'), {
  module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022,
}), { exports: {}, Response, Request, console, Deno: { serve: fn => { handler = fn } },
  require: name => name.includes('/supabase') ? { getAdminClient: () => admin, hashParticipantToken: async () => 'local-hash' }
    : { corsHeaders: {}, jsonResponse: (data, status = 200) => Response.json(data, { status }), errorDetail: String },
})
async function call(action, extra = {}) {
  return handler({ method: 'POST', json: async () => ({ action, sessionId: sid, participantId: pid, participantToken: 'x'.repeat(40), questionId: qid, fileId: qid, ...extra }) })
}
async function main() {
  valid = false
  assert.equal((await call('get_shared_file_download')).status,403); assert.equal(signed,0)
  valid = true; removed = true
  assert.equal((await call('get_shared_file_download')).status,403); assert.equal(signed,0)
  removed = false
  assert.equal((await call('get_shared_file_download')).status,200); assert.equal(signed,1)
  assert.deepEqual((await (await call('get_question_key')).json()).correctValues,[]); assert.equal(keysRead,0)
  question.collection_sealed_at = 'now'
  assert.deepEqual((await (await call('get_question_key')).json()).correctValues,['B','A']); assert.equal(keysRead,1)
  assert.equal((await call('heartbeat', { unfocusedMs: 3, focusStreakMs: 4 })).status,200)
  assert.equal(heartbeat.unfocused_delta,3)
  console.log('PASS: downloads require a current participant, timed keys wait for seal, Auth-scoped canonical devices retain presence counts')
}
main().catch(error => { console.error(error); process.exitCode = 1 })
