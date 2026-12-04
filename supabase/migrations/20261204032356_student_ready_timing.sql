-- Additive: historical questions keep their original timing semantics.
alter table interact.questions add column if not exists timing_version integer not null default 0;
alter table interact.questions alter column timing_version set default 0;
alter table interact.questions add column if not exists force_closed_at timestamptz;
alter table interact.questions add column if not exists collection_sealed_at timestamptz;
alter table interact.questions add column if not exists collection_partial boolean not null default false;

create table if not exists interact.question_attempts (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references interact.sessions(id) on delete cascade,
  question_id uuid not null references interact.questions(id) on delete cascade,
  participant_id uuid not null references interact.participants(id) on delete cascade,
  round integer not null,
  ready_at timestamptz not null default clock_timestamp(),
  starts_at timestamptz not null,
  answer_starts_at timestamptz not null,
  answer_deadline timestamptz,
  upload_deadline timestamptz,
  phase text not null default 'preparing' check (phase in ('preparing','answering','recording','uploading','submitted')),
  submitted_at timestamptz,
  recording_id uuid,
  question_snapshot jsonb not null,
  unique(question_id, participant_id, round)
);
create index if not exists question_attempts_session_question on interact.question_attempts(session_id, question_id);
alter table interact.question_attempts enable row level security;
revoke all on interact.question_attempts from public, anon, authenticated;
grant select, insert, update, delete on interact.question_attempts to service_role;
grant select on interact.question_attempts to authenticated;
drop policy if exists "own attempt or presenter" on interact.question_attempts;
create policy "own attempt or presenter" on interact.question_attempts for select to authenticated
using (interact.interact_is_presenter() or interact.interact_owns_participant(participant_id));

create or replace function interact.begin_question_attempt(target_session uuid, target_question uuid, target_participant uuid, target_round integer)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare q interact.questions%rowtype; a interact.question_attempts%rowtype; t timestamptz:=clock_timestamp(); seconds integer; inserted integer;
begin
  select * into q from interact.questions where id=target_question and session_id=target_session for share;
  if not found or q.timing_version<>1 then raise exception '題目尚未啟用個人計時。'; end if;
  select * into a from interact.question_attempts where question_id=q.id and participant_id=target_participant and round=target_round;
  if found then return jsonb_build_object('attempt',to_jsonb(a),'server_now',clock_timestamp(),'created',false); end if;
  if q.status<>'active' or q.force_closed_at is not null or q.collection_sealed_at is not null
    or q.answer_round<>target_round or t>q.started_at+interval '90 seconds'
    or not exists(select 1 from interact.sessions where id=target_session and status='active') then
    raise exception '本輪已停止新的開始，請告知老師。';
  end if;
  if not exists(select 1 from interact.participants where id=target_participant and session_id=target_session and removed_at is null)
    or (q.target_participant_ids is not null and not(target_participant=any(q.target_participant_ids))) then
    raise exception '這一題沒有派送給你。';
  end if;
  -- The frontend has already loaded the image and obtained microphone permission.
  -- Schedule a future start so an ordinary registration response does not eat preparation time.
  a.starts_at:=t+interval '2 seconds';
  a.answer_starts_at:=a.starts_at+make_interval(secs=>coalesce(q.prepare_seconds,0));
  seconds:=case when q.type in ('oral_response','pronunciation') then least(coalesce(q.answer_seconds,180),180) else q.answer_seconds end;
  a.answer_deadline:=case when seconds is null then null else a.answer_starts_at+make_interval(secs=>seconds) end;
  a.upload_deadline:=case when a.answer_deadline is null then null else a.answer_deadline+case when q.type in ('oral_response','pronunciation') then interval '60 seconds' else interval '3 seconds' end end;
  insert into interact.question_attempts(session_id,question_id,participant_id,round,starts_at,answer_starts_at,answer_deadline,upload_deadline,question_snapshot)
  values(target_session,q.id,target_participant,target_round,a.starts_at,a.answer_starts_at,a.answer_deadline,a.upload_deadline,to_jsonb(q))
  on conflict(question_id,participant_id,round) do nothing;
  get diagnostics inserted = row_count;
  select * into a from interact.question_attempts where question_id=q.id and participant_id=target_participant and round=target_round;
  return jsonb_build_object('attempt',to_jsonb(a),'server_now',clock_timestamp(),'created',inserted=1);
end; $$;
revoke all on function interact.begin_question_attempt(uuid,uuid,uuid,integer) from public,anon,authenticated;
grant execute on function interact.begin_question_attempt(uuid,uuid,uuid,integer) to service_role;

-- This helper is used only by RLS. It binds the row to the logged-in student;
-- it does not grant browser writes or turn an arbitrary participant ID into authority.
create or replace function interact_private.can_submit_attempt(qid uuid, pid uuid, answer_round integer)
returns boolean language sql stable security definer set search_path='' as $$
 select interact.interact_owns_participant(pid) and exists(
  select 1 from interact.question_attempts a join interact.questions q on q.id=a.question_id
  where a.question_id=qid and a.participant_id=pid and a.round=answer_round
    and a.submitted_at is null and q.force_closed_at is null and q.collection_sealed_at is null
    and now()>=a.answer_starts_at and (a.upload_deadline is null or now()<=a.upload_deadline));
$$;
revoke all on function interact_private.can_submit_attempt(uuid,uuid,integer) from public;
grant execute on function interact_private.can_submit_attempt(uuid,uuid,integer) to authenticated;

create or replace function interact_private.freeze_question_answer()
returns trigger language plpgsql security definer set search_path='' as $$
declare q interact.questions%rowtype; a interact.question_attempts%rowtype;
begin
 if TG_WHEN='AFTER' then
   update interact.question_attempts set phase='submitted',submitted_at=clock_timestamp()
   where question_id=NEW.question_id and participant_id=NEW.participant_id and round=NEW.round;
   return NEW;
 end if;
 select * into q from interact.questions where id=NEW.question_id for share;
 if q.timing_version<>1 then return NEW; end if;
 select * into a from interact.question_attempts where question_id=q.id and participant_id=NEW.participant_id and round=NEW.round for update;
 if not found or a.session_id<>NEW.session_id or q.collection_sealed_at is not null or q.force_closed_at is not null
   or clock_timestamp()<a.answer_starts_at or (a.upload_deadline is not null and clock_timestamp()>a.upload_deadline) then
   raise exception '本輪未開始、已封存，或已超過提交期限。';
 end if;
 if a.submitted_at is not null then
   raise unique_violation using message='本輪答案已提交。';
 end if;
 return NEW;
end; $$;
revoke all on function interact_private.freeze_question_answer() from public,anon,authenticated;
drop trigger if exists freeze_question_answer on interact.answers;
create trigger freeze_question_answer before insert on interact.answers for each row execute function interact_private.freeze_question_answer();
drop trigger if exists mark_question_answer_submitted on interact.answers;
create trigger mark_question_answer_submitted after insert on interact.answers for each row execute function interact_private.freeze_question_answer();

-- Preserve all original validation and restrictive member/group policies.
drop policy if exists "answer active questions" on interact.answers;
create policy "answer active questions" on interact.answers for insert to anon,authenticated with check (
 exists(select 1 from interact.sessions s where s.id=answers.session_id and s.status='active')
 and exists(select 1 from interact.questions q where q.id=answers.question_id and q.session_id=answers.session_id
   and q.type<>'custom_quiz' and q.answer_round=answers.round and (
     (q.timing_version=1 and q.type not in ('oral_response','pronunciation') and interact_private.can_submit_attempt(q.id,answers.participant_id,answers.round))
     or (q.timing_version=0 and q.status='active' and (q.answer_seconds is null or q.started_at is null or now()<=q.started_at+make_interval(secs=>q.answer_seconds+3)))))
 and exists(select 1 from interact.participants p where p.id=answers.participant_id and p.session_id=answers.session_id and p.name=answers.participant_name)
 and is_correct is null and coalesce(char_length(answer_value),0)<=500 and coalesce(char_length(answer_text),0)<=1000
 and coalesce(array_length(answer_values,1),0)<=20
 and not exists(select 1 from unnest(coalesce(answer_values,'{}'::text[])) v where char_length(v)>500)
);

create or replace function interact_private.close_question_attempts()
returns trigger language plpgsql security definer set search_path='' as $$
begin
 if NEW.force_closed_at is not null then
   update interact.question_attempts set answer_deadline=least(coalesce(answer_deadline,NEW.force_closed_at),NEW.force_closed_at),
     upload_deadline=least(coalesce(upload_deadline,NEW.force_closed_at),NEW.force_closed_at)
   where question_id=NEW.id and submitted_at is null;
 elsif NEW.status<>'active' and OLD.status='active' then
   update interact.question_attempts set answer_deadline=greatest(clock_timestamp(),answer_starts_at)+interval '60 seconds',upload_deadline=greatest(clock_timestamp(),answer_starts_at)+interval '63 seconds'
   where question_id=NEW.id and submitted_at is null and answer_deadline is null;
 end if;
 return NEW;
end; $$;
revoke all on function interact_private.close_question_attempts() from public,anon,authenticated;
drop trigger if exists close_question_attempts on interact.questions;
create trigger close_question_attempts after update of status,force_closed_at on interact.questions for each row execute function interact_private.close_question_attempts();

create or replace function interact.question_attempt_progress(target_session uuid,target_question uuid)
returns jsonb language sql security invoker set search_path='' as $$
 select jsonb_build_object('server_now',clock_timestamp(),
 'started',(select count(*) from interact.question_attempts where question_id=q.id),
 'waiting',(select count(*) from interact.participants p where p.session_id=target_session and p.removed_at is null
   and (q.target_participant_ids is null or p.id=any(q.target_participant_ids))
   and not exists(select 1 from interact.question_attempts a where a.question_id=q.id and a.participant_id=p.id)),
 'preparing',(select count(*) from interact.question_attempts a where a.question_id=q.id and a.submitted_at is null and clock_timestamp()<a.answer_starts_at and (a.upload_deadline is null or clock_timestamp()<=a.upload_deadline)),
 'answering',(select count(*) from interact.question_attempts a where a.question_id=q.id and a.submitted_at is null and clock_timestamp()>=a.answer_starts_at and (a.answer_deadline is null or clock_timestamp()<=a.answer_deadline)),
 'uploading',(select count(*) from interact.question_attempts a where a.question_id=q.id and a.submitted_at is null and a.answer_deadline<clock_timestamp() and a.upload_deadline>=clock_timestamp()),
 'submitted',(select count(*) from interact.question_attempts where question_id=q.id and submitted_at is not null),
 'outstanding',(select count(*) from interact.question_attempts where question_id=q.id and submitted_at is null and (upload_deadline is null or clock_timestamp()<=upload_deadline)),
 'expired',(select count(*) from interact.question_attempts where question_id=q.id and submitted_at is null and upload_deadline<clock_timestamp()),
 'grading',(select count(*) from interact.audio_responses where question_id=q.id and analysis_status='pending')+
   (select count(*) from interact.written_answer_grades g join interact.answers ans on ans.id=g.answer_id where ans.question_id=q.id and g.status='pending'),
 'latest_deadline',(select max(answer_deadline) from interact.question_attempts where question_id=q.id and submitted_at is null),
 'sealed',q.collection_sealed_at is not null,'partial',q.collection_partial)
 from interact.questions q where q.id=target_question and q.session_id=target_session;
$$;
revoke all on function interact.question_attempt_progress(uuid,uuid) from public,anon,authenticated;
grant execute on function interact.question_attempt_progress(uuid,uuid) to service_role;

create or replace function interact.seal_question_collection(target_session uuid,target_question uuid,allow_partial boolean default false)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare q interact.questions%rowtype; progress jsonb;
begin
 select * into q from interact.questions where id=target_question and session_id=target_session for update;
 if not found then raise exception '找不到題目。'; end if;
 if q.timing_version<>1 then return '{}'::jsonb; end if;
 if q.status='active' then raise exception '請先收題，停止新的開始。'; end if;
 select interact.question_attempt_progress(target_session,target_question) into progress;
 if not allow_partial and ((progress->>'outstanding')::integer>0 or (progress->>'grading')::integer>0) then
   raise exception '仍有 % 人作答／上傳、% 份判題中；可等待或明確選擇部分綜整。',progress->>'outstanding',progress->>'grading';
 end if;
 update interact.questions set collection_sealed_at=coalesce(collection_sealed_at,clock_timestamp()),collection_partial=case when collection_sealed_at is null then allow_partial and ((progress->>'outstanding')::integer+(progress->>'grading')::integer+(progress->>'waiting')::integer+(progress->>'expired')::integer>0) else collection_partial end where id=q.id;
 return interact.question_attempt_progress(target_session,target_question);
end; $$;
revoke all on function interact.seal_question_collection(uuid,uuid,boolean) from public,anon,authenticated;
grant execute on function interact.seal_question_collection(uuid,uuid,boolean) to service_role;
notify pgrst,'reload schema';

create or replace function interact.submit_attempt_recording(target_attempt uuid, recording uuid, path text, duration integer, bytes integer)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare a interact.question_attempts%rowtype; q interact.questions%rowtype; r interact.audio_responses%rowtype; student_name text;
begin
 select question_id into a.question_id from interact.question_attempts where id=target_attempt;
 select * into q from interact.questions where id=a.question_id for share;
 select * into a from interact.question_attempts where id=target_attempt for update;
 if not found then raise exception '找不到本輪開始紀錄。'; end if;
 select * into r from interact.audio_responses where question_id=a.question_id and participant_id=a.participant_id;
 if found then return jsonb_build_object('response',jsonb_build_object('id',r.id,'analysis_status',r.analysis_status,'submitted_at',r.submitted_at),'created',false); end if;
 if recording is null or path is null or duration is null or bytes is null or a.recording_id is distinct from recording or path<>format('sessions/%s/recordings/%s/%s/%s.wav',a.session_id,a.question_id,a.participant_id,recording)
   or duration<250 or duration>least(coalesce((a.question_snapshot->>'answer_seconds')::integer,180),180)*1000+500
   or bytes not between 1 and 10485760 or q.collection_sealed_at is not null or q.force_closed_at is not null
   or a.upload_deadline<clock_timestamp() then raise exception '錄音資料不正確或已超過上傳期限。'; end if;
 select name into student_name from interact.participants where id=a.participant_id and session_id=a.session_id and removed_at is null;
 if not found then raise exception '學員權限失效。'; end if;
 insert into interact.audio_responses(id,session_id,question_id,participant_id,participant_name,storage_path,mime_type,duration_ms,file_size)
 values(recording,a.session_id,a.question_id,a.participant_id,student_name,path,'audio/wav',duration,bytes) returning * into r;
 insert into interact.answers(session_id,question_id,participant_id,participant_name,answer_text,round)
 values(a.session_id,a.question_id,a.participant_id,student_name,'[錄音已送出]',a.round);
 return jsonb_build_object('response',jsonb_build_object('id',r.id,'analysis_status',r.analysis_status,'submitted_at',r.submitted_at),'created',true);
end; $$;
revoke all on function interact.submit_attempt_recording(uuid,uuid,text,integer,integer) from public,anon,authenticated;
grant execute on function interact.submit_attempt_recording(uuid,uuid,text,integer,integer) to service_role;

create or replace function interact.submit_timed_written_answer(target_attempt uuid,response_text text)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare a interact.question_attempts%rowtype; q interact.questions%rowtype; ans interact.answers%rowtype; student_name text;
begin
 select question_id into a.question_id from interact.question_attempts where id=target_attempt;
 select * into q from interact.questions where id=a.question_id for share;
 select * into a from interact.question_attempts where id=target_attempt for update;
 if not found or not q.written_grading or q.type<>'short_answer' then raise exception '找不到評分題開始紀錄。'; end if;
 select * into ans from interact.answers where question_id=a.question_id and participant_id=a.participant_id and round=a.round;
 if found then return jsonb_build_object('answer',to_jsonb(ans),'created',false); end if;
 if response_text is null or char_length(trim(response_text)) not between 1 and 1000 then raise exception '答案長度不正確。'; end if;
 select name into student_name from interact.participants where id=a.participant_id and session_id=a.session_id and removed_at is null;
 if not found then raise exception '學員權限失效。'; end if;
 insert into interact.answers(session_id,question_id,participant_id,participant_name,answer_text,round)
 values(a.session_id,a.question_id,a.participant_id,student_name,response_text,a.round) returning * into ans;
 insert into interact.written_answer_grades(answer_id) values(ans.id);
 return jsonb_build_object('answer',to_jsonb(ans),'created',true);
end; $$;
revoke all on function interact.submit_timed_written_answer(uuid,text) from public,anon,authenticated;
grant execute on function interact.submit_timed_written_answer(uuid,text) to service_role;

-- A repeated assignment is a fresh question, even if its source was sealed.
create or replace function interact_private.reset_question_collection()
returns trigger language plpgsql security invoker set search_path='' as $$
begin NEW.force_closed_at:=null; NEW.collection_sealed_at:=null; NEW.collection_partial:=false; return NEW; end; $$;
revoke all on function interact_private.reset_question_collection() from public,anon,authenticated;
drop trigger if exists reset_question_collection on interact.questions;
create trigger reset_question_collection before insert on interact.questions for each row execute function interact_private.reset_question_collection();
