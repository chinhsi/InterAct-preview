const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const os = require('node:os')
const { PGlite } = require(process.env.INTERACT_PGLITE || path.join(os.homedir(), '.cache/interact-timing-tools/node_modules/@electric-sql/pglite'))

async function main() {
  const db = new PGlite()
  const query = async (sql, params = []) => (await db.query(sql, params)).rows
  await db.exec(`create role anon; create role authenticated; create role service_role bypassrls;
    create schema auth; create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid $$;
    create schema interact; create schema storage; create schema realtime;
    create table storage.buckets(id text primary key,name text,public boolean,file_size_limit bigint,allowed_mime_types text[]);
    create function realtime.send(jsonb,text,text,boolean) returns void language sql as $$ select $$;
    create publication supabase_realtime;
    create function interact.interact_owns_participant(uuid) returns boolean language sql as $$ select false $$;
    create function interact.interact_member_of(uuid) returns boolean language sql as $$ select false $$;
    create function interact.interact_is_presenter() returns boolean language sql as $$ select false $$;`)
  await db.exec(fs.readFileSync('supabase/schema.sql', 'utf8').replace('create extension if not exists pgcrypto;', ''))
  await db.exec(fs.readFileSync('supabase/hardening.sql', 'utf8'))
  // Idempotence uses the exact checked-in migration, not a second implementation.
  await db.exec(fs.readFileSync('supabase/migrations/20261204032356_student_ready_timing.sql', 'utf8'))
  const uid = crypto.randomUUID(), otherUid = crypto.randomUUID()
  const sid = (await query("insert into interact.sessions(title,code) values('local timing','LOCAL1') returning id"))[0].id
  const pid = (await query('insert into interact.participants(session_id,name,device_id,auth_uid) values($1,$2,$3,$4) returning id', [sid,'Local learner','local-1',uid]))[0].id
  const other = (await query('insert into interact.participants(session_id,name,device_id,auth_uid) values($1,$2,$3,$4) returning id', [sid,'Other learner','local-2',otherUid]))[0].id
  const make = async (type = 'short_answer', prepare = 10, answer = 30, age = 12) => (await query(`insert into interact.questions(session_id,type,title,timing_version,prepare_seconds,answer_seconds,started_at)
    values($1,$2,'Local question',1,$3,$4,clock_timestamp()-make_interval(secs=>$5)) returning *`, [sid,type,prepare,answer,age]))[0]
  const begin = async (q, student = pid) => (await query('select interact.begin_question_attempt($1,$2,$3,1) as result', [sid,q.id,student]))[0].result.attempt
  const readyForAnswer = async id => query("update interact.question_attempts set starts_at=clock_timestamp()-interval '12 seconds',answer_starts_at=clock_timestamp()-interval '2 seconds',answer_deadline=clock_timestamp()+interval '28 seconds',upload_deadline=clock_timestamp()+interval '31 seconds' where id=$1", [id])
  const asStudent = async (id, run) => {
    await query("select set_config('request.jwt.claim.sub',$1,false)", [id]); await db.exec('set role authenticated')
    try { return await run() } finally { await db.exec('reset role') }
  }
  const insertAnswer = (q, student = pid, name = 'Local learner', text = 'original') => query(`insert into interact.answers(session_id,question_id,participant_id,participant_name,answer_text,round) values($1,$2,$3,$4,$5,1) returning id`, [sid,q.id,student,name,text])
  let checks = 0
  const pass = name => { checks++; console.log('PASS', name) }
  const q = await make(), a = await begin(q)
  assert.equal(Date.parse(a.answer_deadline)-Date.parse(a.starts_at),40000)
  assert(Date.parse(a.starts_at)>Date.parse(q.started_at)+12000)
  assert.equal((await begin(q)).id,a.id)
  assert.equal((await begin(q)).starts_at,a.starts_at)
  pass('late delivery gets a complete preparation/answer window; reload/duplicate start preserves it')
  await readyForAnswer(a.id)
  await assert.rejects(asStudent(otherUid, () => insertAnswer(q)), /row-level security/)
  pass('another student cannot submit through an existing lease')
  await query("update interact.questions set status='stopped',stopped_at=clock_timestamp() where id=$1",[q.id])
  await assert.rejects(begin(q,other), /停止新的開始/)
  const ans = await asStudent(uid, () => insertAnswer(q))
  assert(ans[0].id)
  assert((await query('select submitted_at from interact.question_attempts where id=$1',[a.id]))[0].submitted_at)
  await assert.rejects(asStudent(uid, () => insertAnswer(q,pid,'Local learner','changed')), /已提交/)
  assert.equal((await query('select answer_text from interact.answers where id=$1',[ans[0].id]))[0].answer_text,'original')
  pass('soft close rejects new starts but accepts the existing answer once, then freezes it')

  const expired = await make('short_answer',null,30), ex = await begin(expired)
  await readyForAnswer(ex.id)
  await query("update interact.question_attempts set answer_deadline=clock_timestamp()-interval '10 seconds',upload_deadline=clock_timestamp()-interval '7 seconds' where id=$1",[ex.id])
  await assert.rejects(asStudent(uid, () => insertAnswer(expired)), /提交期限/)
  await assert.rejects(begin(await make('short_answer',null,30,91)), /停止新的開始/)
  pass('late submissions and starts beyond the finite start window are rejected')

  const force = await make('short_answer',null,30), fa = await begin(force)
  await readyForAnswer(fa.id)
  await query("update interact.questions set force_closed_at=clock_timestamp(),status='stopped' where id=$1",[force.id])
  await assert.rejects(asStudent(uid, () => insertAnswer(force)), /已封存|提交期限/)
  pass('force close prevents all pending submissions')

  const spoken = await make('oral_response',null,30), speech = await begin(spoken), rid = crypto.randomUUID()
  await readyForAnswer(speech.id)
  await query("update interact.question_attempts set recording_id=$2,answer_deadline=clock_timestamp()-interval '5 seconds',upload_deadline=clock_timestamp()+interval '55 seconds' where id=$1",[speech.id,rid])
  await query("update interact.questions set status='stopped' where id=$1",[spoken.id])
  const file = `sessions/${sid}/recordings/${spoken.id}/${pid}/${rid}.wav`
  await assert.rejects(query('select interact.submit_attempt_recording($1,$2,$3,90000,32044)',[speech.id,rid,file]),/錄音資料/)
  assert.equal((await query('select count(*)::int as n from interact.audio_responses where question_id=$1',[spoken.id]))[0].n,0)
  const save = (await query('select interact.submit_attempt_recording($1,$2,$3,30000,960044) as result',[speech.id,rid,file]))[0].result
  assert.equal(save.created,true)
  const replay = (await query('select interact.submit_attempt_recording($1,$2,$3,30000,960044) as result',[speech.id,rid,file]))[0].result
  assert.equal(replay.created,false)
  assert.equal(save.response.id,replay.response.id)
  pass('audio and placeholder commit atomically, survive soft close, and replay without creating another grading job')
  await assert.rejects(query('select interact.seal_question_collection($1,$2,false)',[sid,spoken.id]),/判題中/)
  await query("update interact.audio_responses set analysis_status='failed' where id=$1",[rid])
  await query('select interact.seal_question_collection($1,$2,false)',[sid,spoken.id])
  pass('whole-class collection waits for individual grading to finish; failed grading is terminal')

  const partial = await make('short_answer',null,30), pa = await begin(partial)
  await readyForAnswer(pa.id)
  await query("update interact.questions set status='stopped' where id=$1",[partial.id])
  await assert.rejects(query('select interact.seal_question_collection($1,$2,false)',[sid,partial.id]),/仍有/)
  await query('select interact.seal_question_collection($1,$2,true)',[sid,partial.id])
  await assert.rejects(asStudent(uid, () => insertAnswer(partial)), /已封存/)
  pass('explicit partial summary seals collection and cannot accept a later answer')

  const forged = await make('oral_response',null,30), forgeAttempt = await begin(forged)
  await readyForAnswer(forgeAttempt.id)
  await assert.rejects(asStudent(uid, () => insertAnswer(forged)), /row-level security/)
  assert.equal((await query('select submitted_at from interact.question_attempts where id=$1',[forgeAttempt.id]))[0].submitted_at,null)
  pass('oral answers cannot spoof completion through direct browser inserts')

  const unlimited = await make('short_answer',90,null), unlimitedAttempt = await begin(unlimited)
  await query("update interact.questions set status='stopped' where id=$1",[unlimited.id])
  const clipped = (await query('select * from interact.question_attempts where id=$1',[unlimitedAttempt.id]))[0]
  assert.equal(Date.parse(clipped.answer_deadline)-Date.parse(clipped.answer_starts_at),60000)
  pass('soft-closing an untimed answer preserves preparation before its 60s completion allowance')

  const written = await make('short_answer',null,30), wa = await begin(written)
  await query('update interact.questions set written_grading=true where id=$1',[written.id])
  await readyForAnswer(wa.id)
  await query("update interact.questions set status='stopped' where id=$1",[written.id])
  const ws = (await query("select interact.submit_timed_written_answer($1,'original written') as result",[wa.id]))[0].result
  assert.equal(ws.created,true)
  const wr = (await query("select interact.submit_timed_written_answer($1,'changed written') as result",[wa.id]))[0].result
  assert.equal(wr.created,false)
  assert.equal(wr.answer.answer_text,'original written')
  assert.equal((await query('select count(*)::int as n from interact.written_answer_grades where answer_id=$1',[ws.answer.id]))[0].n,1)
  await assert.rejects(query('select interact.seal_question_collection($1,$2,false)',[sid,written.id]),/判題中/)
  pass('written answer and exactly one grading job commit together, and retry cannot replace the answer')

  const fresh = (await query('select interact.repeat_assignment($1,$2,$3) as result',[sid,partial.id,crypto.randomUUID()]))[0].result
  assert.notEqual(fresh.id,partial.id)
  assert.equal(fresh.collection_sealed_at,null)
  assert.equal(fresh.force_closed_at,null)
  assert.equal(fresh.collection_partial,false)
  assert.equal(fresh.timing_version,1)
  assert.equal((await begin(fresh)).question_id,fresh.id)
  pass('repeat of a sealed question creates a fresh unsealed assignment with no reused attempt')

  const complete = await make('short_answer',null,30), ca = await begin(complete)
  await readyForAnswer(ca.id); await insertAnswer(complete)
  await query("update interact.questions set status='stopped' where id=$1",[complete.id])
  await query('select interact.seal_question_collection($1,$2,false)',[sid,complete.id])
  await query('select interact.seal_question_collection($1,$2,true)',[sid,complete.id])
  assert.equal((await query('select collection_partial from interact.questions where id=$1',[complete.id]))[0].collection_partial,false)
  pass('summary retry cannot relabel an already complete seal as partial')

  const grouped = await make('short_answer',null,30)
  await query('update interact.questions set target_participant_ids=$2 where id=$1',[grouped.id,[other]])
  await assert.rejects(begin(grouped),/沒有派送/)
  pass('group assignment excludes students outside the target list')

  const legacy = await make('short_answer',null,30)
  await query('update interact.questions set timing_version=0 where id=$1',[legacy.id])
  await asStudent(uid,()=>insertAnswer(legacy))
  assert.equal((await query('select count(*)::int n from interact.question_attempts where question_id=$1',[legacy.id]))[0].n,0)
  pass('historical questions still accept their original timer path without a new attempt')

  const uncapped = await make('oral_response',10,null), uncappedAttempt = await begin(uncapped)
  assert.equal(Date.parse(uncappedAttempt.answer_deadline)-Date.parse(uncappedAttempt.answer_starts_at),180000)
  pass('uncapped oral questions still have a real 180s server deadline, never a null audio deadline')

  const roleQuestion = await make('short_answer',null,30)
  await db.exec('set role service_role')
  let roleAttempt
  try { roleAttempt = await begin(roleQuestion) } finally { await db.exec('reset role') }
  assert(roleAttempt.id)
  pass('the actual service role can execute the start RPC with its deployed table/schema grants')

  const hidden = await asStudent(otherUid,()=>query('select id from interact.question_attempts where participant_id=$1',[pid]))
  assert.equal(hidden.length,0)
  assert.equal((await query("select has_function_privilege('anon','interact.begin_question_attempt(uuid,uuid,uuid,integer)','execute') as allowed"))[0].allowed,false)
  assert.equal((await query("select has_table_privilege('authenticated','interact.question_attempts','insert') as allowed"))[0].allowed,false)
  pass('attempts are read-scoped and every mutation RPC remains server-only')
  const examId=crypto.randomUUID()
  const examItems=[{type:'multiple_choice',prompt_text:'Synthetic check',options:['A','B'],points:100,accepted_answers:['A'],rubric:''}]
  const publishedExam=(await query('select interact.publish_original_exam($1,$2,$3,null,null,$4,$5) q',[sid,examId,'Synthetic original exam',JSON.stringify({pages:[]}),JSON.stringify(examItems)]))[0].q
  assert.equal(publishedExam.id,examId)
  assert.equal((await query('select count(*)::int n from interact.quiz_items i join interact.quizzes q on q.id=i.quiz_id where q.question_id=$1',[examId]))[0].n,1)
  pass('the actual original-exam publication RPC creates its question and item atomically')
  const board = await make('board',null,null)
  await query('update interact.questions set timing_version=0 where id=$1',[board.id])
  const repeatedBoard = (await query('select interact.repeat_assignment($1,$2,$3) q',[sid,board.id,crypto.randomUUID()]))[0].q
  assert.equal((await query('select status from interact.questions where id=$1',[board.id]))[0].status,'stopped')
  assert.equal(repeatedBoard.status,'active')
  pass('repeating a discussion board closes its previous round while opening the new one')
  await query("update interact.participants set removed_at=clock_timestamp() where id=$1",[pid])
  const removedRows = await asStudent(uid,()=>query('select id from interact.sessions where id=$1',[sid]))
  assert.equal(removedRows.length,0)
  await assert.rejects(asStudent(uid,()=>query("insert into interact.messages(session_id,participant_id,participant_name,content) values($1,$2,'Local learner','removed')",[sid,pid])),/row-level security/)
  pass('removing a participant immediately revokes direct classroom reads and message inserts')
  await db.close()
  console.log(`${checks} real PostgreSQL checks passed (PGlite; one connection, not a contention benchmark).`)
}
main().catch(error => { console.error(error.message); process.exitCode = 1 })
