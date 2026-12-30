create schema if not exists interact;
grant usage on schema interact to anon, authenticated, service_role;
alter default privileges in schema interact grant all on tables to service_role;

create extension if not exists pgcrypto;

create table if not exists interact.sessions (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  code text unique not null,
  status text not null default 'active' check (status in ('active', 'ended')),
  danmaku_enabled boolean not null default true,
  anonymous_enabled boolean not null default true,
  current_question_id uuid null,
  -- The 討論板 that is open, which is not the same thing as the question the
  -- class is on. A board is a place rather than a moment: the presenter opens
  -- one for a topic, carries on teaching and dispatching other questions, and
  -- the class can go back to the board and add to it the whole time. Kept
  -- beside current_question_id rather than in it, because the student page
  -- shows exactly one current question and a board would have to fight it.
  board_question_id uuid null,
  short_join_url text null,
  exit_ticket_prompt text null,
  exit_ticket_prompt_en text null,
  exit_ticket_category text null check (exit_ticket_category in ('lesson_summary', 'learning_assessment', 'course_satisfaction', 'student_question')),
  exit_ticket_response_type text null check (exit_ticket_response_type in ('text', 'rating')),
  recording_enabled boolean not null default false,
  captions_enabled boolean not null default false,
  caption_status text not null default 'idle' check (caption_status in ('idle', 'starting', 'live', 'error')),
  caption_source_language text not null default 'zh-tw',
  caption_display_language text not null default 'zh-tw',
  caption_font_size integer not null default 32 check (caption_font_size between 24 and 96),
  caption_font_bold boolean not null default false,
  caption_position text not null default 'bottom' check (caption_position in ('top', 'center', 'bottom')),
  caption_started_at timestamptz null,
  interpretation_enabled boolean not null default false,
  interpretation_audio_enabled boolean not null default false,
  interpretation_languages text[] not null default '{}'::text[],
  created_at timestamptz not null default now(),
  ended_at timestamptz null,
  constraint sessions_captions_require_recording check (not captions_enabled or recording_enabled)
);

create table if not exists interact.participants (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references interact.sessions(id) on delete cascade,
  name text not null,
  device_id text not null,
  joined_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  unfocused_ms bigint not null default 0,
  focus_streak_ms bigint not null default 0,
  -- Set when the presenter removes someone from the class list. The row stays,
  -- because every answer, message and recording they made hangs off it by a
  -- cascading key — deleting it would take the lesson's evidence with it. The
  -- device_id is rewritten at the same time so the unique constraint below no
  -- longer blocks that device from joining again under a corrected name.
  removed_at timestamptz null,
  -- Set when the student asks to be called on, cleared when the presenter
  -- acknowledges it. A timestamp rather than a flag so the class list can put
  -- the longest-waiting hand first.
  hand_raised_at timestamptz null,
  unique (session_id, device_id)
);

create table if not exists interact.presenter_session_keys (
  session_id uuid not null references interact.sessions(id) on delete cascade,
  token_hash text not null,
  created_at timestamptz not null default now(),
  primary key (session_id, token_hash)
);

-- Existing presenter tokens remain valid while another device joins.
do $$
begin
  if exists (
    select 1 from pg_constraint
    where conrelid = 'interact.presenter_session_keys'::regclass
      and conname = 'presenter_session_keys_pkey'
      and cardinality(conkey) = 1
  ) then
    alter table interact.presenter_session_keys
      drop constraint presenter_session_keys_pkey,
      add primary key (session_id, token_hash);
  end if;
end;
$$;

create table if not exists interact.participant_session_keys (
  participant_id uuid primary key references interact.participants(id) on delete cascade,
  token_hash text not null,
  created_at timestamptz not null default now()
);

create table if not exists interact.messages (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references interact.sessions(id) on delete cascade,
  participant_id uuid not null references interact.participants(id) on delete cascade,
  participant_name text not null,
  content text not null,
  anonymous_at_display boolean not null default true,
  displayed boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists interact.screenshots (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references interact.sessions(id) on delete cascade,
  storage_path text not null,
  public_url text not null,
  screen_summary jsonb null,
  ai_status text not null default 'skipped' check (ai_status in ('pending', 'success', 'failed', 'skipped')),
  created_at timestamptz not null default now()
);

create table if not exists interact.questions (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references interact.sessions(id) on delete cascade,
  screenshot_id uuid null references interact.screenshots(id) on delete set null,
  type text not null check (type in ('send_screen', 'poll', 'rating', 'multiple_choice', 'true_false', 'short_answer', 'pronunciation', 'oral_response', 'custom_quiz', 'file_upload', 'drawing', 'hotspot', 'ordering', 'matching', 'board', 'camera_poll')),
  status text not null default 'active' check (status in ('draft', 'active', 'stopped', 'closed')),
  title text not null default '',
  prompt_text text null,
  options jsonb not null default '[]'::jsonb,
  allow_multiple boolean not null default false,
  correct_answer text null,
  correct_answers text[] not null default '{}'::text[],
  started_at timestamptz null default now(),
  -- Null means untimed. Two clocks rather than one because the pause before
  -- speaking IS the exercise in a spoken challenge, while a written question
  -- has nothing to prepare; one combined field would lie about one of them.
  prepare_seconds integer null check (prepare_seconds is null or prepare_seconds between 5 and 300),
  answer_seconds integer null check (answer_seconds is null or answer_seconds between 5 and 600),
  -- How many points one student may drop on a hotspot image. Null everywhere else.
  max_pins integer null check (max_pins is null or max_pins between 1 and 10),
  -- The selectable side of a matching question. `options` holds the prompts,
  -- this holds what they are matched against, shuffled. Both are visible; only
  -- the pairing between them is secret, and that lives in question_keys.
  choices text[] not null default '{}'::text[],
  -- 排序題 only: the pieces are one sentence cut up, not a list of things to
  -- rank. Length cannot tell the two apart — four short opinions look exactly
  -- like four words — so the presenter says which it is when they dispatch.
  sentence_mode boolean not null default false,
  -- Whether the class sees the capture the question was made from. True for the
  -- types that are *about* the picture; 排序題 and 配對題 ask for it explicitly,
  -- because for a sliced ordering the uncut original is the answer key.
  share_screenshot boolean not null default true,
  camera_gesture_map text[] not null default '{}'::text[],
  camera_result jsonb null,
  camera_published_at timestamptz null,
  -- Bumped by 再做一次 so the class can answer the same question twice and the
  -- two rounds can be compared. Answers carry the round they were given in.
  answer_round integer not null default 1,
  stopped_at timestamptz null,
  translations jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

-- Added ahead of the policies below, which read answer_seconds: on a database
-- created before timing existed the policy would otherwise be built against a
-- column that is not there yet.
alter table interact.questions
  add column if not exists prepare_seconds integer null,
  add column if not exists answer_seconds integer null,
  add column if not exists max_pins integer null,
  add column if not exists choices text[] not null default '{}'::text[],
  add column if not exists sentence_mode boolean not null default false,
  add column if not exists share_screenshot boolean not null default true,
  -- 討論板 only. Which kinds of card the class may put on the board: any of
  -- 'text', 'link', 'image', 'file', 'audio'. Empty means the screen was
  -- dispatched with nothing to answer, which is the plain 派送畫面 it has
  -- always been — the board is the same dispatch with replies switched on.
  add column if not exists board_formats text[] not null default '{}'::text[],
  -- How many cards one student may put up. Null is the infinity option, and is
  -- the reason this is nullable rather than a large number: the presenter picks
  -- 1, 2, 3, 5 or ∞, and ∞ has to mean it.
  add column if not exists board_max_posts integer null,
  -- When the class could see each other's cards. Normally set the moment the
  -- board is dispatched, because a wall everyone can see is what a wall is for.
  -- Null means the presenter asked for 自行作答: each student sees only their
  -- own until the board is opened. Reversible in both directions — a presenter
  -- may want the class to think alone first and then look, or to share from the
  -- start and then close it again to settle everyone down.
  add column if not exists board_revealed_at timestamptz null,
  add column if not exists camera_gesture_map text[] not null default '{}'::text[],
  add column if not exists camera_result jsonb null,
  add column if not exists camera_published_at timestamptz null,
  add column if not exists answer_round integer not null default 1;

alter table interact.questions drop constraint if exists questions_board_max_posts_check;
alter table interact.questions
  add constraint questions_board_max_posts_check
  check (board_max_posts is null or board_max_posts between 1 and 50);

-- The base table above only runs on a fresh database, so an existing one keeps
-- whatever list of types it was created with. Replacing the constraint outright
-- is how a new question type actually reaches a project already in use.
alter table interact.questions drop constraint if exists questions_type_check;
alter table interact.questions
  add constraint questions_type_check check (type in (
    'send_screen', 'poll', 'multiple_choice', 'true_false', 'short_answer',
    'pronunciation', 'oral_response', 'custom_quiz', 'file_upload', 'drawing',
    'hotspot', 'ordering', 'matching', 'board', 'camera_poll', 'rating'
  ));

alter table interact.questions drop constraint if exists questions_rating_shape_check;
alter table interact.questions add constraint questions_rating_shape_check check (
  type <> 'rating' or (
    options = '["1","2","3","4","5","6","7","8","9","10"]'::jsonb
    and not allow_multiple and correct_answer is null and cardinality(correct_answers) = 0
  )
);

alter table interact.questions drop constraint if exists questions_camera_result_check;
alter table interact.questions add constraint questions_camera_result_check check (
  camera_result is null or (
    jsonb_typeof(camera_result) = 'object'
    and jsonb_typeof(camera_result -> 'counts') = 'array'
    and jsonb_typeof(camera_result -> 'unknownCount') = 'number'
    and jsonb_typeof(camera_result -> 'totalDetected') = 'number'
  )
);

do $mig$ begin
  alter table interact.questions
    add constraint questions_prepare_seconds_check
    check (prepare_seconds is null or prepare_seconds between 5 and 300);
exception when duplicate_object then null; end $mig$;

do $mig$ begin
  alter table interact.questions
    add constraint questions_answer_seconds_check
    check (answer_seconds is null or answer_seconds between 5 and 600);
exception when duplicate_object then null; end $mig$;

alter table interact.sessions
  drop constraint if exists sessions_current_question_id_fkey;

alter table interact.sessions
  add constraint sessions_current_question_id_fkey
  foreign key (current_question_id) references interact.questions(id)
  on delete set null;

alter table interact.sessions
  add column if not exists board_question_id uuid null;

alter table interact.sessions
  drop constraint if exists sessions_board_question_id_fkey;

alter table interact.sessions
  add constraint sessions_board_question_id_fkey
  foreign key (board_question_id) references interact.questions(id)
  on delete set null;

create table if not exists interact.answers (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references interact.sessions(id) on delete cascade,
  question_id uuid not null references interact.questions(id) on delete cascade,
  participant_id uuid not null references interact.participants(id) on delete cascade,
  participant_name text not null,
  answer_value text null,
  answer_values text[] null,
  answer_text text null,
  is_correct boolean null,
  submitted_at timestamptz not null default now(),
  round integer not null default 1,
  unique (question_id, participant_id, round)
);

create table if not exists interact.audio_responses (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references interact.sessions(id) on delete cascade,
  question_id uuid not null references interact.questions(id) on delete cascade,
  participant_id uuid not null references interact.participants(id) on delete cascade,
  participant_name text not null,
  storage_path text not null unique,
  mime_type text not null,
  duration_ms integer not null check (duration_ms between 250 and 180000),
  file_size integer not null check (file_size between 1 and 10485760),
  analysis_status text not null default 'pending' check (analysis_status in ('pending', 'success', 'failed')),
  detected_language text null,
  transcript text null,
  score integer null check (score between 0 and 100),
  analysis_json jsonb null,
  error_message text null,
  submitted_at timestamptz not null default now(),
  analyzed_at timestamptz null,
  unique (question_id, participant_id)
);

create table if not exists interact.shared_files (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references interact.sessions(id) on delete cascade,
  name text not null,
  mime_type text not null,
  file_size bigint not null check (file_size between 1 and 209715200),
  storage_path text not null unique,
  created_at timestamptz not null default now()
);
create index if not exists shared_files_session_idx on interact.shared_files (session_id, created_at);

create table if not exists interact.file_responses (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references interact.sessions(id) on delete cascade,
  question_id uuid not null references interact.questions(id) on delete cascade,
  participant_id uuid not null references interact.participants(id) on delete cascade,
  participant_name text not null,
  name text not null,
  mime_type text not null,
  file_size bigint not null check (file_size between 1 and 209715200),
  storage_path text not null unique,
  analysis_status text not null default 'pending'
    check (analysis_status in ('pending', 'analyzing', 'success', 'failed', 'unsupported')),
  analysis_json jsonb null,
  error_message text null,
  submitted_at timestamptz not null default now(),
  analyzed_at timestamptz null
);
-- Points a presenter hands out by tapping + beside a name. Separate from the
-- participation score, which is arithmetic over what the class actually did and
-- has to stay reproducible; this is the teacher's own judgement and belongs in
-- its own column. Stored per award rather than as a total so a mistaken tap can
-- be traced, and so the report can show what the points were for.
create table if not exists interact.participant_points (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references interact.sessions(id) on delete cascade,
  participant_id uuid not null references interact.participants(id) on delete cascade,
  points integer not null default 1 check (points between 1 and 10),
  created_at timestamptz not null default now()
);

create index if not exists participant_points_session_idx on interact.participant_points (session_id, participant_id);

-- Cards on a 討論板. One row is one thing a student put on the wall: a note, a
-- link, a photograph, a file or a recording.
--
-- Deliberately not folded into file_responses or audio_responses, which already
-- hold student uploads. Those two are homework: one submission per student per
-- question (audio_responses enforces it with a unique key), private to the
-- presenter, and carrying an AI marking pipeline. A wall is the opposite on
-- every count — several cards per student, read by the whole class, and nothing
-- to mark. Reusing them would have meant weakening the parts that make them
-- right for what they already do.
create table if not exists interact.board_posts (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references interact.sessions(id) on delete cascade,
  question_id uuid not null references interact.questions(id) on delete cascade,
  participant_id uuid not null references interact.participants(id) on delete cascade,
  participant_name text not null,
  kind text not null check (kind in ('text', 'link', 'image', 'file', 'audio', 'drawing')),
  -- The words on the card: the note itself, or the caption under a photograph.
  body text null,
  url text null,
  storage_path text null,
  mime_type text null,
  file_size bigint null check (file_size is null or file_size between 1 and 209715200),
  duration_ms integer null check (duration_ms is null or duration_ms between 250 and 300000),
  -- A reply to another card. Replies do not count against the per-student
  -- limit: that limit is how many contributions to the topic one student may
  -- make, and a class where answering someone costs you your own card is not a
  -- discussion. Replies are only possible after the board is revealed, because
  -- before that there is nothing to reply to.
  reply_to uuid null references interact.board_posts(id) on delete cascade,
  -- Whether the class saw a name on this card, decided when it was written.
  -- Kept per row rather than read from the session, so turning anonymity off
  -- later cannot retroactively put names on cards written under it.
  anonymous_at_display boolean not null default true,
  -- The student took their own card back down. Kept rather than deleted so the
  -- report still shows it was written, and so the per-student count cannot be
  -- reset by deleting and reposting.
  deleted_at timestamptz null,
  -- The student corrected their own card. Recorded so the wall can say a card
  -- was changed after the class read it, rather than quietly showing different
  -- words to whoever looks next.
  edited_at timestamptz null,
  -- The presenter took it down for everyone.
  hidden_at timestamptz null,
  -- The presenter pushed it to the front of the wall.
  pinned_at timestamptz null,
  created_at timestamptz not null default now()
);

alter table interact.board_posts drop constraint if exists board_posts_kind_check;
alter table interact.board_posts
  add constraint board_posts_kind_check
  check (kind in ('text', 'link', 'image', 'file', 'audio', 'drawing'));

create index if not exists board_posts_question_idx on interact.board_posts (question_id, created_at);
create index if not exists board_posts_participant_idx on interact.board_posts (question_id, participant_id);
create index if not exists board_posts_reply_idx on interact.board_posts (reply_to);

-- Who liked what. One row per student per card per emoji, so the primary key
-- does the de-duplication and a second tap is an ordinary delete.
create table if not exists interact.board_reactions (
  post_id uuid not null references interact.board_posts(id) on delete cascade,
  participant_id uuid not null references interact.participants(id) on delete cascade,
  session_id uuid not null references interact.sessions(id) on delete cascade,
  emoji text not null check (char_length(emoji) between 1 and 8),
  created_at timestamptz not null default now(),
  primary key (post_id, participant_id, emoji)
);

create index if not exists board_reactions_session_idx on interact.board_reactions (session_id);

create table if not exists interact.question_keys (
  question_id uuid primary key references interact.questions(id) on delete cascade,
  session_id uuid not null references interact.sessions(id) on delete cascade,
  -- The correct sequence, or the correct right-hand item for each left-hand
  -- one, in the order the left-hand items are stored on the question.
  correct_values text[] not null default '{}'::text[],
  created_at timestamptz not null default now()
);

create index if not exists file_responses_question_idx on interact.file_responses (question_id, submitted_at);

create table if not exists interact.ai_summaries (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references interact.sessions(id) on delete cascade,
  question_id uuid null references interact.questions(id) on delete cascade,
  type text not null check (type in ('screen_preview', 'short_answer_summary', 'question_analysis', 'exit_ticket_summary')),
  input_json jsonb not null default '{}'::jsonb,
  output_json jsonb not null default '{}'::jsonb,
  status text not null check (status in ('success', 'failed')),
  created_at timestamptz not null default now()
);

create table if not exists interact.exit_tickets (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references interact.sessions(id) on delete cascade,
  participant_id uuid not null references interact.participants(id) on delete cascade,
  participant_name text not null,
  most_useful text not null default '',
  still_confused text not null default '',
  understanding_score int null check (understanding_score between 1 and 5),
  engagement_score int null check (engagement_score between 1 and 5),
  next_suggestion text not null default '',
  response_text text null,
  rating int null check (rating between 1 and 5),
  submitted_at timestamptz not null default now(),
  unique (session_id, participant_id)
);

create table if not exists interact.shared_contents (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references interact.sessions(id) on delete cascade,
  body text null,
  url text null,
  created_at timestamptz not null default now(),
  constraint shared_contents_has_content check (
    nullif(btrim(coalesce(body, '')), '') is not null
    or nullif(btrim(coalesce(url, '')), '') is not null
  )
);

create table if not exists interact.quizzes (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references interact.sessions(id) on delete cascade,
  question_id uuid not null unique references interact.questions(id) on delete cascade,
  title text not null,
  direction text not null,
  requested_count integer null check (requested_count between 1 and 10),
  requested_type text not null check (requested_type in ('random', 'multiple_choice', 'fill_blank', 'short_answer')),
  total_points integer not null default 100 check (total_points = 100),
  created_at timestamptz not null default now()
);

create table if not exists interact.quiz_items (
  id uuid primary key default gen_random_uuid(),
  quiz_id uuid not null references interact.quizzes(id) on delete cascade,
  position integer not null check (position between 1 and 10),
  type text not null check (type in ('multiple_choice', 'fill_blank', 'short_answer')),
  prompt_text text not null check (char_length(prompt_text) between 1 and 2000),
  options jsonb not null default '[]'::jsonb,
  points integer not null check (points between 1 and 100),
  translations jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  unique (quiz_id, position)
);

create table if not exists interact.quiz_item_keys (
  item_id uuid primary key references interact.quiz_items(id) on delete cascade,
  accepted_answers text[] not null default '{}'::text[],
  rubric text not null default '',
  created_at timestamptz not null default now()
);

create table if not exists interact.quiz_attempts (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references interact.sessions(id) on delete cascade,
  question_id uuid not null references interact.questions(id) on delete cascade,
  quiz_id uuid not null references interact.quizzes(id) on delete cascade,
  participant_id uuid not null references interact.participants(id) on delete cascade,
  participant_name text not null,
  status text not null default 'grading' check (status in ('grading', 'graded', 'failed')),
  total_score numeric(6,2) null check (total_score between 0 and 100),
  max_score integer not null default 100 check (max_score = 100),
  feedback jsonb null,
  error_message text null,
  submitted_at timestamptz not null default now(),
  graded_at timestamptz null,
  unique (question_id, participant_id)
);

create table if not exists interact.quiz_item_answers (
  id uuid primary key default gen_random_uuid(),
  attempt_id uuid not null references interact.quiz_attempts(id) on delete cascade,
  item_id uuid not null references interact.quiz_items(id) on delete cascade,
  answer_text text null check (coalesce(char_length(answer_text), 0) <= 4000),
  answer_values text[] null,
  score numeric(6,2) null check (score >= 0),
  feedback jsonb null,
  created_at timestamptz not null default now(),
  unique (attempt_id, item_id)
);

create table if not exists interact.caption_segments (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references interact.sessions(id) on delete cascade,
  language text not null check (char_length(language) between 2 and 20),
  source_language text not null check (char_length(source_language) between 2 and 20),
  text text not null check (char_length(btrim(text)) between 1 and 4000),
  is_translation boolean not null default false,
  started_at timestamptz null,
  ended_at timestamptz null,
  created_at timestamptz not null default now()
);

create index if not exists shared_contents_session_created_idx
  on interact.shared_contents (session_id, created_at desc);
create index if not exists caption_segments_session_created_idx
  on interact.caption_segments (session_id, created_at);

create table if not exists interact.session_events (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references interact.sessions(id) on delete cascade,
  event_type text not null check (event_type in ('lottery', 'lottery_result', 'buzzer')),
  payload jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create index if not exists session_events_session_type_created_idx
  on interact.session_events (session_id, event_type, created_at desc);

create index if not exists ai_summaries_question_id_idx on interact.ai_summaries (question_id);
create index if not exists ai_summaries_session_id_idx on interact.ai_summaries (session_id);
create index if not exists answers_participant_id_idx on interact.answers (participant_id);
create index if not exists answers_session_id_idx on interact.answers (session_id);
create index if not exists audio_responses_session_id_idx on interact.audio_responses (session_id);
create index if not exists audio_responses_question_id_idx on interact.audio_responses (question_id);
create index if not exists audio_responses_participant_id_idx on interact.audio_responses (participant_id);
create index if not exists exit_tickets_participant_id_idx on interact.exit_tickets (participant_id);
create index if not exists messages_participant_id_idx on interact.messages (participant_id);
create index if not exists messages_session_id_idx on interact.messages (session_id);
create index if not exists questions_screenshot_id_idx on interact.questions (screenshot_id);
create index if not exists questions_session_id_idx on interact.questions (session_id);
create index if not exists screenshots_session_id_idx on interact.screenshots (session_id);
create index if not exists sessions_current_question_id_idx on interact.sessions (current_question_id);
create index if not exists quizzes_session_id_idx on interact.quizzes (session_id);
create index if not exists quiz_items_quiz_id_idx on interact.quiz_items (quiz_id, position);
create index if not exists quiz_attempts_question_id_idx on interact.quiz_attempts (question_id, submitted_at);
create index if not exists quiz_attempts_participant_id_idx on interact.quiz_attempts (participant_id, submitted_at);
create index if not exists quiz_attempts_quiz_id_idx on interact.quiz_attempts (quiz_id, submitted_at);
create index if not exists quiz_attempts_session_id_idx on interact.quiz_attempts (session_id, submitted_at);
create index if not exists quiz_item_answers_attempt_id_idx on interact.quiz_item_answers (attempt_id);
create index if not exists quiz_item_answers_item_id_idx on interact.quiz_item_answers (item_id);

create or replace function interact.claim_buzzer(
  p_event_id uuid,
  p_session_id uuid,
  p_participant_id uuid
)
returns setof interact.session_events
language sql
security invoker
set search_path = ''
as $$
  with winner as (
    select participant.id, participant.name
    from interact.participants as participant
    where participant.id = p_participant_id
      and participant.session_id = p_session_id
  ),
  claimed as (
    update interact.session_events as event
    set payload = event.payload || jsonb_build_object(
      'winner_id', winner.id,
      'winner_name', winner.name,
      'accepting', false,
      'finalized', true,
      'finalized_at', now(),
      'duration_ms', 6000
    )
    from winner
    where event.id = p_event_id
      and event.session_id = p_session_id
      and event.event_type = 'buzzer'
      and coalesce((event.payload ->> 'accepting')::boolean, false) = true
      and coalesce((event.payload ->> 'finalized')::boolean, false) = false
      and coalesce((event.payload ->> 'cancelled')::boolean, false) = false
      and (event.payload ->> 'expires_at')::timestamptz > now()
      and coalesce(event.payload -> 'candidate_ids', '[]'::jsonb) ? p_participant_id::text
    returning event.*
  )
  select * from claimed
  union all
  select event.*
  from interact.session_events as event
  where event.id = p_event_id
    and event.session_id = p_session_id
    and event.event_type = 'buzzer'
    and not exists (select 1 from claimed)
  limit 1;
$$;

revoke all on function interact.claim_buzzer(uuid, uuid, uuid) from public, anon, authenticated;
grant execute on function interact.claim_buzzer(uuid, uuid, uuid) to service_role;

alter table interact.sessions enable row level security;
alter table interact.participants enable row level security;
alter table interact.presenter_session_keys enable row level security;
alter table interact.participant_session_keys enable row level security;
alter table interact.messages enable row level security;
alter table interact.screenshots enable row level security;
alter table interact.questions enable row level security;
alter table interact.answers enable row level security;
alter table interact.audio_responses enable row level security;
alter table interact.ai_summaries enable row level security;
alter table interact.exit_tickets enable row level security;
alter table interact.shared_contents enable row level security;
alter table interact.caption_segments enable row level security;
alter table interact.session_events enable row level security;
alter table interact.quizzes enable row level security;
alter table interact.quiz_items enable row level security;
alter table interact.quiz_item_keys enable row level security;
alter table interact.quiz_attempts enable row level security;
alter table interact.quiz_item_answers enable row level security;
alter table interact.shared_files enable row level security;
alter table interact.board_posts enable row level security;
alter table interact.board_reactions enable row level security;
alter table interact.participant_points enable row level security;
alter table interact.question_keys enable row level security;
alter table interact.file_responses enable row level security;

drop policy if exists "mvp read sessions" on interact.sessions;
create policy "mvp read sessions" on interact.sessions for select using (true);
revoke insert on interact.sessions from anon, authenticated;

drop policy if exists "mvp read participants" on interact.participants;
create policy "mvp read participants" on interact.participants for select using (true);
drop policy if exists "join active sessions" on interact.participants;
create policy "join active sessions" on interact.participants for insert
to anon, authenticated
with check (
  exists (
    select 1 from interact.sessions
    where sessions.id = participants.session_id and sessions.status = 'active'
  )
  and char_length(btrim(name)) between 1 and 80
  and char_length(device_id) between 1 and 200
);
-- Read like the rest of a session's data, which the roster window and the report
-- both load directly. The matching grant is in the block near the end of this
-- file, which revokes everything from anon first — a policy on its own grants
-- nothing, and a table left out of that block is readable by nobody.
drop policy if exists "mvp read participant points" on interact.participant_points;
create policy "mvp read participant points" on interact.participant_points for select using (true);

drop policy if exists "mvp read messages" on interact.messages;
create policy "mvp read messages" on interact.messages for select using (true);
drop policy if exists "send messages to active sessions" on interact.messages;
create policy "send messages to active sessions" on interact.messages for insert
to anon, authenticated
with check (
  exists (
    select 1 from interact.sessions
    where sessions.id = messages.session_id and sessions.status = 'active'
      -- Switched off means switched off. A page left open on a phone, or one
      -- that missed the change, would otherwise keep writing into a table
      -- nobody is watching.
      and sessions.danmaku_enabled
  )
  and exists (
    select 1 from interact.participants
    where participants.id = messages.participant_id
      and participants.session_id = messages.session_id
      and participants.name = messages.participant_name
  )
  and char_length(btrim(content)) between 1 and 180
);

-- A board card is readable by the class only once the presenter has revealed
-- the board. Enforced here rather than in the page, because 先遮後揭 stops
-- being worth anything the moment it is only a decision the client makes: a
-- student who reloads, or who looks at the network tab, would have the whole
-- wall. Before the reveal a student's own cards come back through
-- participant-action, which can prove who is asking; the presenter reads
-- everything through presenter-action on the service role, so the wall is
-- never hidden from the person running the class.
drop policy if exists "read a revealed board" on interact.board_posts;
create policy "read a revealed board" on interact.board_posts for select
to anon, authenticated
using (
  exists (
    select 1 from interact.questions
    where questions.id = board_posts.question_id
      and questions.board_revealed_at is not null
  )
);

-- Both of these exist because a policy on board_posts cannot ask questions
-- about board_posts: the inner select is itself subject to the policy being
-- evaluated, and Postgres stops with "infinite recursion detected". A security
-- definer function runs as the owner and so is not re-checked. Neither returns
-- any content — one returns a count, the other a yes or no about whether a
-- card exists — so running them with the owner's rights gives nothing away.
create or replace function interact.board_card_count(target_question uuid, target_participant uuid)
returns integer
language sql
security definer
stable
set search_path = ''
as $board$
  select case when interact.interact_owns_participant(target_participant) then (
    select count(*)::int from interact.board_posts
    where question_id = target_question
      and participant_id = target_participant
      and reply_to is null
      -- Deleting gives the card back. A deleted card no longer fills the wall.
      and deleted_at is null
  ) else 0 end
$board$;

create or replace function interact.board_parent_exists(target_question uuid, target_parent uuid)
returns boolean
language sql
security definer
stable
set search_path = ''
as $board$
  select exists (
    select 1 from interact.board_posts p
    join interact.questions q on q.id = p.question_id
    where p.id = target_parent
      and p.question_id = target_question
      and p.reply_to is null
      and q.board_revealed_at is not null
      and interact.interact_member_of(p.session_id)
  )
$board$;

grant execute on function interact.board_card_count(uuid, uuid) to anon, authenticated;
grant execute on function interact.board_parent_exists(uuid, uuid) to anon, authenticated;

drop policy if exists "post to an open board" on interact.board_posts;
create policy "post to an open board" on interact.board_posts for insert
to anon, authenticated
with check (
  exists (
    select 1 from interact.questions q
    join interact.sessions s on s.id = q.session_id
    where q.id = board_posts.question_id
      and q.session_id = board_posts.session_id
      and q.type = 'board'
      and q.status = 'active'
      and s.status = 'active'
      -- Only the kinds of card this board was opened for — and only for cards.
      -- The format list says how a student may ANSWER the topic; answering a
      -- classmate is a different act and is always words. Applying it to both
      -- meant that on a board opened for 電繪 alone, every reply was refused:
      -- a reply is text, text was not on the list, and the class was told
      -- 貼文失敗 with nothing to do about it.
      and (
        board_posts.reply_to is not null
        or board_posts.kind = any (q.board_formats)
      )
      -- A reply is text, on a card on this same board, and only once the board
      -- has been revealed — there is nothing to answer before that.
      and (
        board_posts.reply_to is null
        or (
          board_posts.kind = 'text'
          and q.board_revealed_at is not null
          and interact.board_parent_exists(board_posts.question_id, board_posts.reply_to)
        )
      )
      -- The per-student limit, counted here rather than trusted from the page.
      -- Deleting frees a slot; see board_card_count. Replies are not counted,
      -- because a class where answering someone costs you your own card is not
      -- a discussion.
      and (
        board_posts.reply_to is not null
        or q.board_max_posts is null
        or interact.board_card_count(board_posts.question_id, board_posts.participant_id) < q.board_max_posts
      )
  )
  and exists (
    select 1 from interact.participants
    where participants.id = board_posts.participant_id
      and participants.session_id = board_posts.session_id
      and participants.name = board_posts.participant_name
  )
  -- A card has to be something. Which field carries it depends on the kind.
  and (
    case board_posts.kind
      when 'text' then char_length(btrim(coalesce(board_posts.body, ''))) between 1 and 1000
      when 'link' then char_length(btrim(coalesce(board_posts.url, ''))) between 4 and 2000
      else char_length(coalesce(board_posts.storage_path, '')) > 0
    end
  )
);

drop policy if exists "read reactions on a revealed board" on interact.board_reactions;
create policy "read reactions on a revealed board" on interact.board_reactions for select
to anon, authenticated
using (
  exists (
    select 1 from interact.board_posts p
    join interact.questions q on q.id = p.question_id
    where p.id = board_reactions.post_id and q.board_revealed_at is not null
  )
);

drop policy if exists "mvp read screenshots" on interact.screenshots;
create policy "mvp read screenshots" on interact.screenshots for select using (true);

drop policy if exists "mvp read questions" on interact.questions;
create policy "mvp read questions" on interact.questions for select using (true);

drop policy if exists "read dispatched quizzes" on interact.quizzes;
create policy "read dispatched quizzes" on interact.quizzes for select
to anon, authenticated
using (
  exists (
    select 1 from interact.questions
    where questions.id = quizzes.question_id
      and questions.session_id = quizzes.session_id
  )
);

drop policy if exists "read dispatched quiz items" on interact.quiz_items;
create policy "read dispatched quiz items" on interact.quiz_items for select
to anon, authenticated
using (
  exists (
    select 1 from interact.quizzes
    join interact.questions on questions.id = quizzes.question_id
    where quizzes.id = quiz_items.quiz_id
  )
);

drop policy if exists "mvp read answers" on interact.answers;
create policy "mvp read answers" on interact.answers for select using (true);
drop policy if exists "answer active questions" on interact.answers;
drop policy if exists "valid rating answers" on interact.answers;
create policy "valid rating answers" on interact.answers as restrictive for insert
to anon, authenticated with check (
  not exists (select 1 from interact.questions where questions.id = answers.question_id and questions.type = 'rating')
  or (answer_value in ('1','2','3','4','5','6','7','8','9','10')
    and answer_values is null and answer_text is null and is_correct is null)
);
create policy "answer active questions" on interact.answers for insert
to anon, authenticated
with check (
  exists (
    select 1 from interact.sessions
    where sessions.id = answers.session_id and sessions.status = 'active'
  )
  and exists (
    select 1 from interact.questions
    where questions.id = answers.question_id
      and questions.session_id = answers.session_id
      and questions.status = 'active'
      and questions.type <> 'custom_quiz'
      and questions.answer_round = answers.round
      -- Three seconds of grace for the round trip on school wifi. Without it a
      -- student who taps at 29.8s is rejected at 30.2s, their answer vanishes,
      -- and the teacher sees a bug rather than a deadline. It is never shown:
      -- the grace quietly rescues an answer sent just before the deadline
      -- rather than advertising itself as extra time.
      and (
        questions.answer_seconds is null
        or questions.started_at is null
        or now() <= questions.started_at + make_interval(secs => questions.answer_seconds + 3)
      )
  )
  and exists (
    select 1 from interact.participants
    where participants.id = answers.participant_id
      and participants.session_id = answers.session_id
      and participants.name = answers.participant_name
  )
  and is_correct is null
  and coalesce(char_length(answer_value), 0) <= 500
  and coalesce(char_length(answer_text), 0) <= 1000
  and coalesce(array_length(answer_values, 1), 0) <= 20
  and not exists (
    select 1
    from unnest(coalesce(answer_values, '{}'::text[])) as submitted_value
    where char_length(submitted_value) > 500
  )
);
drop policy if exists "mvp read ai summaries" on interact.ai_summaries;
create policy "mvp read ai summaries" on interact.ai_summaries for select using (true);
revoke insert on interact.ai_summaries from anon, authenticated;

drop policy if exists "mvp read exit tickets" on interact.exit_tickets;
create policy "mvp read exit tickets" on interact.exit_tickets for select using (true);
drop policy if exists "submit exit tickets to active sessions" on interact.exit_tickets;
create policy "submit exit tickets to active sessions" on interact.exit_tickets for insert
to anon, authenticated
with check (
  exists (
    select 1 from interact.sessions
    where sessions.id = exit_tickets.session_id
      and sessions.status = 'active'
      and sessions.exit_ticket_prompt is not null
  )
  and exists (
    select 1 from interact.participants
    where participants.id = exit_tickets.participant_id
      and participants.session_id = exit_tickets.session_id
      and participants.name = exit_tickets.participant_name
  )
  and coalesce(char_length(response_text), 0) <= 2000
);

drop policy if exists "public read shared contents" on interact.shared_contents;
create policy "public read shared contents" on interact.shared_contents for select to anon, authenticated using (true);
drop policy if exists "public read shared files" on interact.shared_files;
create policy "public read shared files" on interact.shared_files for select to anon, authenticated using (true);
drop policy if exists "public read caption segments" on interact.caption_segments;
create policy "public read caption segments" on interact.caption_segments for select to anon, authenticated using (true);
drop policy if exists "public read session events" on interact.session_events;
create policy "public read session events" on interact.session_events for select to anon, authenticated using (true);

-- Scope grants to InterAct: this database also hosts ten-second-class.
revoke all on interact.sessions, interact.participants, interact.presenter_session_keys, interact.participant_session_keys, interact.messages, interact.screenshots, interact.questions, interact.answers, interact.audio_responses, interact.shared_files, interact.file_responses, interact.participant_points, interact.board_posts, interact.board_reactions, interact.question_keys, interact.ai_summaries, interact.exit_tickets, interact.shared_contents, interact.quizzes, interact.quiz_items, interact.quiz_item_keys, interact.quiz_attempts, interact.quiz_item_answers, interact.caption_segments, interact.session_events from anon, authenticated;
grant select on interact.sessions, interact.screenshots, interact.questions, interact.ai_summaries,
  interact.shared_contents, interact.session_events, interact.caption_segments,
  interact.quizzes, interact.quiz_items, interact.shared_files, interact.participant_points to anon, authenticated;
grant select, insert on interact.participants to anon, authenticated;
grant select, insert on interact.messages, interact.answers, interact.exit_tickets to anon, authenticated;
-- A card is written straight from the page, the way a danmaku message is, so
-- it appears on the wall the instant it is sent. Taking one down, and liking
-- one, go through participant-action instead: those need to know WHICH student
-- is asking, and a policy cannot tell — it can only check that the row names
-- somebody who is in this session.
grant select, insert on interact.board_posts to anon, authenticated;
grant select on interact.board_reactions to anon, authenticated;
grant all on interact.board_posts, interact.board_reactions to service_role;

revoke all on interact.participant_session_keys, interact.audio_responses, interact.file_responses, interact.quiz_item_keys,
  interact.quiz_attempts, interact.quiz_item_answers, interact.question_keys from public, anon, authenticated;
grant all on interact.participant_session_keys, interact.audio_responses, interact.shared_files, interact.file_responses, interact.quizzes, interact.quiz_items,
  interact.quiz_item_keys, interact.quiz_attempts, interact.quiz_item_answers, interact.question_keys to service_role;

do $$ begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'interact' and tablename = 'sessions'
  ) then
    alter publication supabase_realtime add table interact.sessions;
  end if;
end $$;
do $$ begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'interact' and tablename = 'participants'
  ) then
    alter publication supabase_realtime add table interact.participants;
  end if;
end $$;
do $$ begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'interact' and tablename = 'participant_points'
  ) then
    alter publication supabase_realtime add table interact.participant_points;
  end if;
end $$;
do $$ begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'interact' and tablename = 'messages'
  ) then
    alter publication supabase_realtime add table interact.messages;
  end if;
end $$;
do $$ begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'interact' and tablename = 'board_posts'
  ) then
    alter publication supabase_realtime add table interact.board_posts;
  end if;
end $$;
do $$ begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'interact' and tablename = 'board_reactions'
  ) then
    alter publication supabase_realtime add table interact.board_reactions;
  end if;
end $$;
do $$ begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'interact' and tablename = 'screenshots'
  ) then
    alter publication supabase_realtime add table interact.screenshots;
  end if;
end $$;
do $$ begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'interact' and tablename = 'questions'
  ) then
    alter publication supabase_realtime add table interact.questions;
  end if;
end $$;
do $$ begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'interact' and tablename = 'answers'
  ) then
    alter publication supabase_realtime add table interact.answers;
  end if;
end $$;
do $$ begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'interact' and tablename = 'ai_summaries'
  ) then
    alter publication supabase_realtime add table interact.ai_summaries;
  end if;
end $$;
do $$ begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'interact' and tablename = 'exit_tickets'
  ) then
    alter publication supabase_realtime add table interact.exit_tickets;
  end if;
end $$;
do $$ begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'interact' and tablename = 'shared_contents'
  ) then
    alter publication supabase_realtime add table interact.shared_contents;
  end if;
end $$;
do $$ begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'interact' and tablename = 'session_events'
  ) then
    alter publication supabase_realtime add table interact.session_events;
  end if;
end $$;
do $$ begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'interact' and tablename = 'caption_segments'
  ) then
    alter publication supabase_realtime add table interact.caption_segments;
  end if;
end $$;
do $$ begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'interact' and tablename = 'shared_files'
  ) then
    alter publication supabase_realtime add table interact.shared_files;
  end if;
end $$;


-- Columns introduced by later migrations. `create table if not exists` above does
-- nothing when the table already exists, so without these an existing project
-- never gains them however many times this file is applied.

alter table interact.answers
  add column if not exists answer_values text[] null,
  add column if not exists round integer not null default 1;

-- One answer per student per question BECOMES one per round. Dropping the old
-- constraint by its generated name is safe: it is what Postgres called the
-- inline `unique (question_id, participant_id)` on this table.
--
-- This has to sit down here, below the table, and not beside the question-type
-- migration it was written next to. Up there it ran before `create table
-- interact.answers`, so on a project that did not have the table yet it raised
-- 42P01 — and the whole file is one transaction, so every table it had already
-- made was rolled back. A brand new project came out of a successful-looking
-- deployment with nothing in it at all.
do $mig$ begin
  alter table interact.answers drop constraint if exists answers_question_id_participant_id_key;
  alter table interact.answers
    add constraint answers_question_participant_round_key
    unique (question_id, participant_id, round);
exception when duplicate_table or duplicate_object then null; end $mig$;

alter table interact.exit_tickets
  add column if not exists response_text text null,
  add column if not exists rating int null;

alter table interact.questions
  add column if not exists allow_multiple boolean not null default false,
  add column if not exists correct_answers text[] not null default '{}'::text[],
  add column if not exists prompt_text text null,
  add column if not exists translations jsonb not null default '{}'::jsonb;

alter table interact.sessions
  add column if not exists exit_ticket_prompt text null,
  add column if not exists exit_ticket_category text null,
  add column if not exists exit_ticket_response_type text null,
  add column if not exists captions_enabled boolean not null default false,
  add column if not exists caption_status text not null default 'idle'
    check (caption_status in ('idle', 'starting', 'live', 'error')),
  add column if not exists caption_source_language text not null default 'zh-tw',
  add column if not exists caption_display_language text not null default 'zh-tw',
  add column if not exists interpretation_enabled boolean not null default false,
  add column if not exists interpretation_languages text[] not null default '{}'::text[],
  add column if not exists caption_started_at timestamptz,
  add column if not exists interpretation_audio_enabled boolean not null default false,
  add column if not exists recording_enabled boolean not null default false,
  add column if not exists caption_font_size integer not null default 32,
  add column if not exists caption_font_bold boolean not null default true,
  add column if not exists exit_ticket_prompt_en text,
  add column if not exists caption_position text not null default 'bottom';

-- Defaults that changed after the column already existed. `add column if not
-- exists` above leaves an existing column exactly as it was, so a project that
-- has been deployed once would keep handing out the old value forever.
alter table interact.sessions
  alter column caption_font_size set default 32;

-- Tracks how long a student had the class page in the background. Added here
-- rather than only in the table above so a project deployed earlier gains it.
alter table interact.participants
  add column if not exists unfocused_ms bigint not null default 0,
  add column if not exists focus_streak_ms bigint not null default 0,
  add column if not exists removed_at timestamptz null,
  -- Set when the student asks to be called on, cleared when the presenter
  -- acknowledges it. A timestamp rather than a flag so the class list can put
  -- the longest-waiting hand first.
  add column if not exists hand_raised_at timestamptz null;

-- Students may now correct a card instead of withdrawing it, which cost them
-- one of their allotted cards.
alter table interact.board_posts
  add column if not exists edited_at timestamptz null;

-- Accumulating a column cannot be expressed through the REST API, and reading
-- then writing would lose concurrent heartbeats.
create or replace function interact.bump_participant_presence(
  target_id uuid,
  unfocused_delta bigint,
  focus_streak bigint default 0
)
returns void
language sql
security definer
set search_path = interact
as $$
  update interact.participants
  set last_seen_at = now(),
      unfocused_ms = unfocused_ms + greatest(unfocused_delta, 0)
        -- A silence far longer than the heartbeat interval means the page was
        -- not running at all — closed, or on a sleeping device — and a page
        -- that is not running cannot report the time it was away.
        --
        -- That absence used to live only in the gap between last_seen_at and
        -- now, which is a live reading and nothing more: the first heartbeat
        -- back moved last_seen_at to the present and the whole absence
        -- vanished. A student who shut the tab for twenty minutes and came
        -- back looked exactly like one who never left. Folding it in here is
        -- what makes it survive their return, and it cannot double count —
        -- whatever the client did manage to measure is taken off first.
        + case
            when now() - last_seen_at > interval '90 seconds' then
              greatest(
                extract(epoch from (now() - last_seen_at)) * 1000
                  - greatest(unfocused_delta, 0),
                0
              )::bigint
            else 0
          end,
      -- The client reports its current unbroken stretch, which resets to zero
      -- when the student leaves; keeping the largest is what "was focused for
      -- ten minutes at a time" means.
      focus_streak_ms = greatest(focus_streak_ms, greatest(focus_streak, 0))
  where id = target_id;
$$;


insert into storage.buckets (id, name, public)
values ('interact-screenshots', 'interact-screenshots', true)
on conflict (id) do update set public = excluded.public;

insert into storage.buckets (id, name, public)
values ('interact-files', 'interact-files', true)
on conflict (id) do update set public = excluded.public;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('interact-recordings', 'interact-recordings', false, 10485760, array['audio/wav']::text[])
on conflict (id) do update set
  public = excluded.public,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

-- PostgREST answers from a cached copy of the schema, so a column added above is
-- invisible until it reloads — the app would keep reporting PGRST204 for a column
-- that already exists.
-- Public invalidation hints contain IDs only, never answers or AI content.
-- Keep legacy publications for installed presenters and unmigrated browsers.
create or replace function interact.notify_classroom_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare row_data jsonb;
begin
  if TG_TABLE_NAME = 'participants' and TG_OP = 'UPDATE' then
    if (to_jsonb(OLD) - array['last_seen_at','unfocused_ms','focus_streak_ms'])
      is not distinct from (to_jsonb(NEW) - array['last_seen_at','unfocused_ms','focus_streak_ms']) then
      return null;
    end if;
  end if;
  if TG_OP = 'DELETE' then row_data := to_jsonb(OLD); else row_data := to_jsonb(NEW); end if;
  perform realtime.send(jsonb_build_object('table', TG_TABLE_NAME, 'eventType', TG_OP,
    'id', row_data->>'id', 'session_id', row_data->>'session_id'),
    'change:' || TG_TABLE_NAME, 'classroom-changes:' || (row_data->>'session_id'), false);
  return null;
end;
$$;
revoke all on function interact.notify_classroom_change() from public, anon, authenticated;

do $$
declare t text;
begin
  foreach t in array array['questions','screenshots','ai_summaries','shared_contents','session_events','participants'] loop
    execute format('drop trigger if exists classroom_change_broadcast on interact.%I', t);
    execute format('create trigger classroom_change_broadcast after insert or update or delete on interact.%I for each row execute function interact.notify_classroom_change()', t);
  end loop;
end;
$$;
-- Advertise support only after all notification triggers exist.
alter table interact.sessions add column if not exists classroom_sync_version integer not null default 1;
notify pgrst, 'reload schema';
alter table interact.questions add column if not exists repeat_root_id uuid references interact.questions(id) on delete set null;
alter table interact.questions add column if not exists repeat_number integer not null default 1;
alter table interact.questions add column if not exists repeat_request_id uuid unique;
alter table interact.questions add column if not exists assignment_audience uuid[];

create or replace function interact.capture_assignment_audience() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if NEW.assignment_audience is null then
    select coalesce(array_agg(id), '{}'::uuid[]) into NEW.assignment_audience
    from interact.participants where session_id=NEW.session_id and removed_at is null
      and last_seen_at >= now()-interval '90 seconds';
  end if;
  return NEW;
end; $$;
revoke all on function interact.capture_assignment_audience() from public, anon, authenticated;
drop trigger if exists capture_assignment_audience on interact.questions;
create trigger capture_assignment_audience before insert on interact.questions
for each row execute function interact.capture_assignment_audience();

create or replace function interact.repeat_assignment(target_session uuid, target_question uuid, request_id uuid)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare
  q interact.questions%rowtype; source interact.questions%rowtype;
  quiz interact.quizzes%rowtype; item interact.quiz_items%rowtype;
  old_quiz uuid; old_item uuid; new_quiz uuid;
begin
  perform 1 from interact.sessions where id=target_session and status='active' for update;
  if not found then raise exception '課堂已結束。'; end if;
  select * into q from interact.questions where session_id=target_session and repeat_request_id=request_id;
  if found then return to_jsonb(q); end if;
  select * into source from interact.questions where id=target_question and session_id=target_session;
  if not found then raise exception '找不到題目。'; end if;
  if source.type='camera_poll' then raise exception '相機作答請重新拍攝。'; end if;
  q:=source;
  q.id:=gen_random_uuid(); q.repeat_request_id:=request_id;
  q.repeat_root_id:=coalesce(source.repeat_root_id,source.id);
  select coalesce(max(greatest(repeat_number,answer_round)),1)+1 into q.repeat_number from interact.questions
    where id=q.repeat_root_id or repeat_root_id=q.repeat_root_id;
  select title into q.title from interact.questions where id=q.repeat_root_id;
  q.title:=coalesce(q.title,source.title) || '（第' || q.repeat_number || '輪）';
  q.status:='active'; q.answer_round:=1; q.created_at:=now(); q.started_at:=now(); q.stopped_at:=null;
  q.assignment_audience:=null;
  if q.board_revealed_at is not null then q.board_revealed_at:=now(); end if;
  if source.type <> 'send_screen' then
    update interact.questions set status='stopped',stopped_at=now()
      where session_id=target_session and status='active' and (type<>'board' or source.type='board');
  end if;
  insert into interact.questions select q.* returning * into q;
  insert into interact.question_keys(question_id,session_id,correct_values)
    select q.id,target_session,correct_values from interact.question_keys where question_id=source.id;
  if q.type='custom_quiz' then
    select * into quiz from interact.quizzes where question_id=source.id;
    if not found or not exists(select 1 from interact.quiz_items where quiz_id=quiz.id) then
      raise exception '測驗尚未出題完成，請稍後重試。';
    end if;
    old_quiz:=quiz.id; quiz.id:=gen_random_uuid(); new_quiz:=quiz.id;
    quiz.question_id:=q.id; quiz.created_at:=now();
    insert into interact.quizzes select quiz.*;
    for item in select * from interact.quiz_items where quiz_id=old_quiz order by position loop
      old_item:=item.id; item.id:=gen_random_uuid(); item.quiz_id:=new_quiz; item.created_at:=now();
      insert into interact.quiz_items select item.*;
      insert into interact.quiz_item_keys(item_id,accepted_answers,rubric)
        select item.id,accepted_answers,rubric from interact.quiz_item_keys where item_id=old_item;
    end loop;
  end if;
  update interact.sessions set current_question_id=case when q.type='send_screen'
      then coalesce((select id from interact.questions where session_id=target_session and status='active'
        and type not in ('send_screen','board') order by created_at desc limit 1),q.id) else q.id end,
    board_question_id=case when q.type='board' then q.id else board_question_id end where id=target_session;
  return to_jsonb(q);
end; $$;
revoke all on function interact.repeat_assignment(uuid,uuid,uuid) from public,anon,authenticated;
grant execute on function interact.repeat_assignment(uuid,uuid,uuid) to service_role;

create or replace function interact.assignment_progress(target_session uuid, target_question uuid)
returns jsonb language sql security invoker set search_path = '' as $$
  with q as (select * from interact.questions where id=target_question and session_id=target_session),
  submitted as (
    select a.participant_id from interact.answers a join q on q.id=a.question_id where a.round=q.answer_round
    union select a.participant_id from interact.audio_responses a join q on q.id=a.question_id
    union select a.participant_id from interact.file_responses a join q on q.id=a.question_id
    union select a.participant_id from interact.quiz_attempts a join q on q.id=a.question_id
  )
  select jsonb_build_object('questionId',q.id,'status',q.status,'type',q.type,'round',q.repeat_number,
    'expectedIds',coalesce((select jsonb_agg(p.id) from interact.participants p where p.session_id=target_session
      and p.removed_at is null and (p.id=any(q.assignment_audience) or (q.assignment_audience is null and p.joined_at<=q.created_at)
        or p.joined_at between q.created_at and coalesce(q.stopped_at,now()) or p.id in(select participant_id from submitted))), '[]'::jsonb),
    'submittedIds',coalesce((select jsonb_agg(participant_id) from submitted),'[]'::jsonb)) from q;
$$;
revoke all on function interact.assignment_progress(uuid,uuid) from public,anon,authenticated;
grant execute on function interact.assignment_progress(uuid,uuid) to service_role;
notify pgrst,'reload schema';

alter table interact.questions add column if not exists written_grading boolean not null default false;

create table if not exists interact.written_question_keys (
  question_id uuid primary key references interact.questions(id) on delete cascade,
  rubric text not null,
  reference_answer text not null
);

create table if not exists interact.written_answer_grades (
  answer_id uuid primary key references interact.answers(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending', 'graded', 'failed', 'reviewed')),
  score numeric(5,2) check (score between 0 and 100),
  feedback text not null default '',
  feedback_en text not null default '',
  updated_at timestamptz not null default clock_timestamp()
);

alter table interact.written_question_keys enable row level security;
alter table interact.written_answer_grades enable row level security;
revoke all on interact.written_question_keys, interact.written_answer_grades from public, anon, authenticated;
grant select, insert, update, delete on interact.written_question_keys, interact.written_answer_grades to service_role;

drop policy if exists "submit written assessments via function" on interact.answers;
create policy "submit written assessments via function" on interact.answers as restrictive for insert
to anon, authenticated with check (not exists (
  select 1 from interact.questions where id = answers.question_id and written_grading
));

create or replace function interact.copy_written_question_key() returns trigger
language plpgsql security invoker set search_path = '' as $$
begin
  insert into interact.written_question_keys(question_id, rubric, reference_answer)
  select NEW.id, rubric, reference_answer from interact.written_question_keys where question_id = NEW.repeat_root_id;
  if not found then raise exception '找不到原題的評分標準。'; end if;
  return NEW;
end;
$$;
revoke all on function interact.copy_written_question_key() from public, anon, authenticated;
drop trigger if exists copy_written_question_key on interact.questions;
create trigger copy_written_question_key after insert on interact.questions for each row
when (NEW.written_grading and NEW.repeat_root_id is not null)
execute function interact.copy_written_question_key();

create or replace function interact.publish_written_question(target_session uuid, target_question uuid, rubric_text text, reference_text text)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare
  q interact.questions%rowtype;
begin
  perform 1 from interact.sessions where id = target_session and status = 'active' for update;
  if not found then raise exception '課堂已結束。'; end if;
  select * into q from interact.questions where id = target_question and session_id = target_session
    and status = 'draft' and type = 'short_answer' and written_grading for update;
  if not found then raise exception '找不到待派送的問答題。'; end if;
  insert into interact.written_question_keys values (q.id, rubric_text, reference_text);
  update interact.questions set status = 'stopped', stopped_at = now()
    where session_id = target_session and status = 'active' and type <> 'board';
  update interact.questions set status = 'active', started_at = now() where id = q.id returning * into q;
  update interact.sessions set current_question_id = q.id where id = target_session;
  return to_jsonb(q);
end;
$$;

create or replace function interact.submit_written_answer(target_session uuid, target_question uuid, target_participant uuid, target_round integer, response_text text)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare
  q interact.questions%rowtype;
  a interact.answers%rowtype;
  student_name text;
  session_status text;
begin
  select status into session_status from interact.sessions where id = target_session for share;
  if not found then return null; end if;
  select * into q from interact.questions where id = target_question and session_id = target_session
    and type = 'short_answer' and written_grading for share;
  if not found then return null; end if;
  select name into student_name from interact.participants where id = target_participant
    and session_id = target_session and removed_at is null;
  if not found then return null; end if;
  select * into a from interact.answers where question_id = q.id and participant_id = target_participant and round = target_round;
  if found then return jsonb_build_object('answer', to_jsonb(a), 'created', false); end if;
  if q.status <> 'active' or q.answer_round <> target_round
    or session_status <> 'active'
    or now() > q.started_at + make_interval(secs => q.answer_seconds + 3)
    or response_text is null or char_length(trim(response_text)) not between 1 and 1000 then return null; end if;
  insert into interact.answers(session_id, question_id, participant_id, participant_name, answer_text, round)
    values (target_session, q.id, target_participant, student_name, response_text, target_round)
    on conflict (question_id, participant_id, round) do nothing returning * into a;
  if not found then
    select * into a from interact.answers where question_id = q.id and participant_id = target_participant and round = target_round;
    return jsonb_build_object('answer', to_jsonb(a), 'created', false);
  end if;
  insert into interact.written_answer_grades(answer_id) values (a.id);
  return jsonb_build_object('answer', to_jsonb(a), 'created', true);
end;
$$;

revoke all on function interact.publish_written_question(uuid, uuid, text, text),
  interact.submit_written_answer(uuid, uuid, uuid, integer, text) from public, anon, authenticated;
grant execute on function interact.publish_written_question(uuid, uuid, text, text),
  interact.submit_written_answer(uuid, uuid, uuid, integer, text) to service_role;
notify pgrst, 'reload schema';

alter table interact.questions add column if not exists target_participant_ids uuid[];
alter table interact.questions add column if not exists hotspot_pins_paused boolean not null default false;

create schema if not exists interact_private;
grant usage on schema interact_private to anon, authenticated;

create or replace function interact_private.valid_group_member(target_session uuid, target_participant uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from interact.participant_session_keys k
    join interact.participants p on p.id = k.participant_id
    where p.id = target_participant and p.session_id = target_session and p.removed_at is null
      and k.token_hash = encode(sha256(convert_to(
        nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-interact-participant-token',
        'UTF8'
      )), 'hex')
  );
$$;
revoke all on function interact_private.valid_group_member(uuid, uuid) from public;
grant execute on function interact_private.valid_group_member(uuid, uuid) to anon, authenticated;

drop policy if exists "answer assigned questions" on interact.answers;
create policy "answer assigned questions" on interact.answers as restrictive for insert
to anon, authenticated
with check (exists (
  select 1 from interact.questions q
  where q.id = answers.question_id and q.session_id = answers.session_id
    and (q.target_participant_ids is null or (
      answers.participant_id = any(q.target_participant_ids)
      and interact_private.valid_group_member(answers.session_id, answers.participant_id)
    ))
));

drop policy if exists "post to assigned boards" on interact.board_posts;
create policy "post to assigned boards" on interact.board_posts as restrictive for insert
to anon, authenticated
with check (exists (
  select 1 from interact.questions q
  where q.id = board_posts.question_id and q.session_id = board_posts.session_id
    and (q.target_participant_ids is null or (
      board_posts.participant_id = any(q.target_participant_ids)
      and interact_private.valid_group_member(board_posts.session_id, board_posts.participant_id)
    ))
));

drop policy if exists "read ungrouped board posts" on interact.board_posts;
create policy "read ungrouped board posts" on interact.board_posts as restrictive for select
to anon, authenticated
using (exists (
  select 1 from interact.questions q
  where q.id = board_posts.question_id and q.session_id = board_posts.session_id
    and q.target_participant_ids is null
));

-- Broadcast an invalidation hint. Post contents stay behind the member check.
create or replace function interact_private.notify_group_board_change()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  changed jsonb;
  board_id uuid;
begin
  if TG_OP = 'DELETE' then changed := to_jsonb(OLD); else changed := to_jsonb(NEW); end if;
  if TG_TABLE_NAME = 'board_posts' then
    board_id := (changed->>'question_id')::uuid;
  else
    select question_id into board_id from interact.board_posts where id = (changed->>'post_id')::uuid;
  end if;
  if exists (select 1 from interact.questions where id = board_id and target_participant_ids is not null) then
    perform realtime.send('{}'::jsonb, 'refresh', 'group-board:' || board_id, false);
  end if;
  return null;
end;
$$;
revoke all on function interact_private.notify_group_board_change() from public, anon, authenticated;

drop trigger if exists group_board_refresh on interact.board_posts;
create trigger group_board_refresh after insert or update or delete on interact.board_posts
for each row execute function interact_private.notify_group_board_change();

drop trigger if exists group_board_refresh on interact.board_reactions;
create trigger group_board_refresh after insert or delete on interact.board_reactions
for each row execute function interact_private.notify_group_board_change();

create or replace function interact.repeat_assignment(target_session uuid, target_question uuid, request_id uuid)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare
  q interact.questions%rowtype; source interact.questions%rowtype;
  quiz interact.quizzes%rowtype; item interact.quiz_items%rowtype;
  old_quiz uuid; old_item uuid; new_quiz uuid;
begin
  perform 1 from interact.sessions where id=target_session and status='active' for update;
  if not found then raise exception '課堂已結束。'; end if;
  select * into q from interact.questions where session_id=target_session and repeat_request_id=request_id;
  if found then return to_jsonb(q); end if;
  select * into source from interact.questions where id=target_question and session_id=target_session;
  if not found then raise exception '找不到題目。'; end if;
  if source.type='camera_poll' then raise exception '相機作答請重新拍攝。'; end if;
  q:=source;
  q.hotspot_pins_paused:=false;
  q.id:=gen_random_uuid(); q.repeat_request_id:=request_id;
  q.repeat_root_id:=coalesce(source.repeat_root_id,source.id);
  select coalesce(max(greatest(repeat_number,answer_round)),1)+1 into q.repeat_number from interact.questions
    where id=q.repeat_root_id or repeat_root_id=q.repeat_root_id;
  select title into q.title from interact.questions where id=q.repeat_root_id;
  q.title:=coalesce(q.title,source.title) || '（第' || q.repeat_number || '輪）';
  q.status:='active'; q.answer_round:=1; q.created_at:=now(); q.started_at:=now(); q.stopped_at:=null;
  q.assignment_audience:=source.target_participant_ids;
  if q.board_revealed_at is not null then q.board_revealed_at:=now(); end if;
  if source.type <> 'send_screen' then
    update interact.questions set status='stopped',stopped_at=now()
      where session_id=target_session and status='active' and (type<>'board' or source.type='board');
  end if;
  insert into interact.questions select q.* returning * into q;
  insert into interact.question_keys(question_id,session_id,correct_values)
    select q.id,target_session,correct_values from interact.question_keys where question_id=source.id;
  if q.type='custom_quiz' then
    select * into quiz from interact.quizzes where question_id=source.id;
    if not found or not exists(select 1 from interact.quiz_items where quiz_id=quiz.id) then
      raise exception '測驗尚未出題完成，請稍後重試。';
    end if;
    old_quiz:=quiz.id; quiz.id:=gen_random_uuid(); new_quiz:=quiz.id;
    quiz.question_id:=q.id; quiz.created_at:=now();
    insert into interact.quizzes select quiz.*;
    for item in select * from interact.quiz_items where quiz_id=old_quiz order by position loop
      old_item:=item.id; item.id:=gen_random_uuid(); item.quiz_id:=new_quiz; item.created_at:=now();
      insert into interact.quiz_items select item.*;
      insert into interact.quiz_item_keys(item_id,accepted_answers,rubric)
        select item.id,accepted_answers,rubric from interact.quiz_item_keys where item_id=old_item;
    end loop;
  end if;
  update interact.sessions set current_question_id=case when q.type='send_screen'
      then coalesce((select id from interact.questions where session_id=target_session and status='active'
        and type not in ('send_screen','board') order by created_at desc limit 1),q.id) else q.id end,
    board_question_id=case when q.type='board' then q.id else board_question_id end where id=target_session;
  return to_jsonb(q);
end; $$;
revoke all on function interact.repeat_assignment(uuid,uuid,uuid) from public,anon,authenticated;
grant execute on function interact.repeat_assignment(uuid,uuid,uuid) to service_role;

create or replace function interact.assignment_progress(target_session uuid, target_question uuid)
returns jsonb language sql security invoker set search_path = '' as $$
  with q as (select * from interact.questions where id=target_question and session_id=target_session),
  submitted as (
    select a.participant_id from interact.answers a join q on q.id=a.question_id where a.round=q.answer_round
    union select a.participant_id from interact.audio_responses a join q on q.id=a.question_id
    union select a.participant_id from interact.file_responses a join q on q.id=a.question_id
    union select a.participant_id from interact.quiz_attempts a join q on q.id=a.question_id
  )
  select jsonb_build_object('questionId',q.id,'status',q.status,'type',q.type,'round',q.repeat_number,
    'expectedIds',coalesce((select jsonb_agg(p.id) from interact.participants p where p.session_id=target_session
      and p.removed_at is null and (
        (q.target_participant_ids is not null and p.id=any(q.target_participant_ids))
        or (q.target_participant_ids is null and (p.id=any(q.assignment_audience)
          or (q.assignment_audience is null and p.joined_at<=q.created_at)
          or p.joined_at between q.created_at and coalesce(q.stopped_at,now())
          or p.id in(select participant_id from submitted))))), '[]'::jsonb),
    'submittedIds',coalesce((select jsonb_agg(participant_id) from submitted
      where q.target_participant_ids is null or participant_id=any(q.target_participant_ids)),'[]'::jsonb)) from q;
$$;
revoke all on function interact.assignment_progress(uuid,uuid) from public,anon,authenticated;
grant execute on function interact.assignment_progress(uuid,uuid) to service_role;
create or replace function interact.submit_written_answer(target_session uuid, target_question uuid, target_participant uuid, target_round integer, response_text text)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare
  q interact.questions%rowtype;
  a interact.answers%rowtype;
  student_name text;
  session_status text;
begin
  select status into session_status from interact.sessions where id = target_session for share;
  if not found then return null; end if;
  select * into q from interact.questions where id = target_question and session_id = target_session
    and type = 'short_answer' and written_grading for share;
  if not found then return null; end if;
  select name into student_name from interact.participants where id = target_participant
    and session_id = target_session and removed_at is null;
  if not found or (q.target_participant_ids is not null and not(target_participant = any(q.target_participant_ids))) then
    return null;
  end if;
  select * into a from interact.answers where question_id = q.id and participant_id = target_participant and round = target_round;
  if found then return jsonb_build_object('answer', to_jsonb(a), 'created', false); end if;
  if q.status <> 'active' or q.answer_round <> target_round
    or session_status <> 'active'
    or now() > q.started_at + make_interval(secs => q.answer_seconds + 3)
    or response_text is null or char_length(trim(response_text)) not between 1 and 1000 then return null; end if;
  insert into interact.answers(session_id, question_id, participant_id, participant_name, answer_text, round)
    values (target_session, q.id, target_participant, student_name, response_text, target_round)
    on conflict (question_id, participant_id, round) do nothing returning * into a;
  if not found then
    select * into a from interact.answers where question_id = q.id and participant_id = target_participant and round = target_round;
    return jsonb_build_object('answer', to_jsonb(a), 'created', false);
  end if;
  insert into interact.written_answer_grades(answer_id) values (a.id);
  return jsonb_build_object('answer', to_jsonb(a), 'created', true);
end;
$$;

notify pgrst, 'reload schema';
alter table interact.sessions add column if not exists classroom_groups jsonb;
alter table interact.sessions add column if not exists classroom_group_revision integer not null default 0;

create or replace function interact.change_classroom_groups(
  target_session uuid, actor uuid, operation text, input jsonb
) returns jsonb language plpgsql security invoker set search_path = '' as $$
declare
  state jsonb;
  item jsonb;
  group_id text := input->>'id';
  label text;
  label_key text;
  icon text;
begin
  select classroom_groups into state from interact.sessions
  where id=target_session and status='active' for update;
  if not found then raise exception '課程已結束。'; end if;
  state := coalesce(state, '{"groups": [], "members": {}, "chosen": {}, "round": null, "allowCustom": false}'::jsonb);

  if actor is not null then
    if operation <> 'choose' or not exists (
      select 1 from interact.participants where id=actor and session_id=target_session and removed_at is null
    ) then raise exception '學員無法操作分組。'; end if;
    if state->>'round' is null or state->>'round' is distinct from input->>'round' then
      raise exception '這一輪選組已結束。';
    end if;
    if (state->'chosen') ? actor::text then return state; end if;
    if group_id is null and not (state->>'allowCustom')::boolean then raise exception '老師尚未開放自訂組名。'; end if;
  elsif operation = 'choose' then raise exception '缺少學員身分。';
  end if;

  if operation in ('add','rename') or (operation='choose' and group_id is null) then
    label := btrim(regexp_replace(normalize(coalesce(input->>'name',''), NFKC), '[[:space:]]+', ' ', 'g'));
    if char_length(label) not between 1 and 32 then raise exception '組名請輸入 1 到 32 個字。'; end if;
    label_key := lower(label);
    select value into item from jsonb_array_elements(state->'groups')
      where lower(value->>'name')=label_key and (operation<>'rename' or value->>'id'<>group_id);
    if found then
      if operation <> 'choose' then raise exception '這個組名已存在。'; end if;
      group_id := item->>'id';
    elsif operation = 'rename' then
      if not exists(select 1 from jsonb_array_elements(state->'groups') where value->>'id'=group_id) then
        raise exception '找不到此組別。';
      end if;
      state := jsonb_set(state, '{groups}', (
        select jsonb_agg(case when value->>'id'=group_id then value || jsonb_build_object('name',label,'icon',coalesce(input->>'icon', value->>'icon')) else value end order by ord)
        from jsonb_array_elements(state->'groups') with ordinality as g(value,ord)
      ));
    else
      if jsonb_array_length(state->'groups') >= 100 then raise exception '每場最多 100 組。'; end if;
      group_id := gen_random_uuid()::text;
      icon := case when actor is null then left(coalesce(nullif(input->>'icon',''),'🎨'),12) else '🌱' end;
      state := jsonb_set(state, '{groups}', (state->'groups') || jsonb_build_array(jsonb_build_object('id',group_id,'name',label,'icon',icon)));
    end if;
  end if;

  case operation
    when 'generate' then
      if jsonb_typeof(input->'groups') is distinct from 'array' then raise exception '組別資料格式不正確。'; end if;
      if jsonb_array_length(state->'groups')+jsonb_array_length(input->'groups')>100 then raise exception '每場最多 100 組。'; end if;
      for item in select value from jsonb_array_elements(input->'groups') loop
        label := btrim(regexp_replace(normalize(coalesce(item->>'name',''), NFKC), '[[:space:]]+', ' ', 'g'));
        if char_length(label) not between 1 and 32 then raise exception '組名請輸入 1 到 32 個字。'; end if;
        if exists(select 1 from jsonb_array_elements(state->'groups') where lower(value->>'name')=lower(label)) then
          raise exception '這個組名已存在。';
        end if;
        icon := left(coalesce(nullif(item->>'icon',''),'🎨'),12);
        state := jsonb_set(state, '{groups}', (state->'groups') || jsonb_build_array(
          jsonb_build_object('id',gen_random_uuid(),'name',label,'icon',icon)));
      end loop;
    when 'import' then
      if jsonb_array_length(state->'groups')>0 then return state; end if;
      if jsonb_typeof(input->'legacy') is distinct from 'object' then raise exception '舊組別資料格式不正確。'; end if;
      for item in select jsonb_build_object('name',key,'ids',value) from jsonb_each(input->'legacy') limit 100 loop
        label := btrim(regexp_replace(normalize(item->>'name', NFKC), '[[:space:]]+', ' ', 'g'));
        if char_length(label) not between 1 and 32 or jsonb_typeof(item->'ids') <> 'array' then continue; end if;
        select value->>'id' into group_id from jsonb_array_elements(state->'groups') where lower(value->>'name')=lower(label);
        if not found then
          group_id := gen_random_uuid()::text;
          state := jsonb_set(state, '{groups}', (state->'groups') || jsonb_build_array(jsonb_build_object('id',group_id,'name',label,'icon','🎨')));
        end if;
        state := jsonb_set(state, '{members}', (state->'members') || coalesce((
          select jsonb_object_agg(id::text,group_id) from interact.participants
          where session_id=target_session and removed_at is null and (item->'ids') ? id::text
        ),'{}'::jsonb));
      end loop;
    when 'assign' then
      if not exists(select 1 from interact.participants where id=(input->>'participantId')::uuid and session_id=target_session and removed_at is null) then raise exception '找不到此學員。'; end if;
      if group_id is null then
        state := jsonb_set(state, '{members}', (state->'members') - (input->>'participantId'));
      else
        if not exists(select 1 from jsonb_array_elements(state->'groups') where value->>'id'=group_id) then raise exception '找不到此組別。'; end if;
        state := jsonb_set(state, array['members',input->>'participantId'], to_jsonb(group_id));
      end if;
      if state->>'round' is not null then
        state := jsonb_set(state, array['chosen',input->>'participantId'], 'true'::jsonb);
      end if;
    when 'choose' then
      if not exists(select 1 from jsonb_array_elements(state->'groups') where value->>'id'=group_id) then raise exception '找不到此組別。'; end if;
      state := jsonb_set(state, array['members',actor::text], to_jsonb(group_id));
      state := jsonb_set(state, array['chosen',actor::text], 'true'::jsonb);
    when 'remove' then
      if not exists(select 1 from jsonb_array_elements(state->'groups') where value->>'id'=group_id) then
        raise exception '找不到此組別。';
      end if;
      state := jsonb_set(state, '{groups}', (select coalesce(jsonb_agg(value order by ord),'[]'::jsonb) from jsonb_array_elements(state->'groups') with ordinality as g(value,ord) where value->>'id'<>group_id));
      state := jsonb_set(state, '{members}', (select coalesce(jsonb_object_agg(key,value),'{}'::jsonb) from jsonb_each(state->'members') where value<>to_jsonb(group_id)));
    when 'open' then
      if jsonb_array_length(state->'groups')=0 and not coalesce((input->>'allowCustom')::boolean,false) then raise exception '請先新增組別。'; end if;
      state := state || jsonb_build_object('round',gen_random_uuid(),'allowCustom',coalesce((input->>'allowCustom')::boolean,false),'chosen','{}'::jsonb);
    when 'close' then state := state || '{"round":null}'::jsonb;
    when 'add' then null;
    when 'rename' then null;
    else raise exception '不支援的分組操作。';
  end case;
  update interact.sessions set classroom_groups=state, classroom_group_revision=classroom_group_revision+1 where id=target_session;
  return state;
end;
$$;
revoke all on function interact.change_classroom_groups(uuid,uuid,text,jsonb) from public, anon, authenticated;
grant execute on function interact.change_classroom_groups(uuid,uuid,text,jsonb) to service_role;
notify pgrst, 'reload schema';

-- Live drafts belong to the student who made them and the teacher. The public
-- Realtime topic carries only a refresh hint, never names or coordinates.
alter table interact.questions add column if not exists hotspot_live boolean not null default false;

create table if not exists interact.hotspot_pins (
  question_id uuid not null references interact.questions(id) on delete cascade,
  participant_id uuid not null references interact.participants(id) on delete cascade,
  positions text[] not null,
  primary key (question_id, participant_id)
);
create index if not exists hotspot_pins_participant_idx on interact.hotspot_pins (participant_id);

create table if not exists interact.hotspot_scorecards (
  question_id uuid primary key references interact.questions(id) on delete cascade,
  areas jsonb not null
);
alter table interact.hotspot_pins enable row level security;
alter table interact.hotspot_scorecards enable row level security;
revoke all on interact.hotspot_pins, interact.hotspot_scorecards from public, anon, authenticated;
grant select, insert, update, delete on interact.hotspot_pins, interact.hotspot_scorecards to service_role;

alter table interact.answers add column if not exists hotspot_score integer
  check (hotspot_score between 0 and 20 and mod(hotspot_score, 2) = 0);

drop policy if exists "live hotspots use verified pin updates" on interact.answers;
create policy "live hotspots use verified pin updates" on interact.answers as restrictive for insert
to anon, authenticated with check (
  hotspot_score is null
  and not exists (select 1 from interact.questions q where q.id = question_id and q.hotspot_live)
);

create or replace function interact.save_hotspot_pins(target_session uuid, target_question uuid, actor uuid, pins text[])
returns boolean language plpgsql security invoker set search_path = '' as $$
declare
  q interact.questions%rowtype;
begin
  perform 1 from interact.sessions where id = target_session and status = 'active'
    and current_question_id = target_question for share;
  if not found then return false; end if;

  -- Writers can share this lock with each other. Stopping the question waits
  -- for accepted edits, then archives that exact snapshot in the same transaction.
  select * into q from interact.questions where id = target_question and session_id = target_session for share;
  if not found or not q.hotspot_live or q.status <> 'active' or q.hotspot_pins_paused
    or (q.target_participant_ids is not null and not (actor = any(q.target_participant_ids)))
    or (q.answer_seconds is not null and q.started_at is not null
        and clock_timestamp() > q.started_at + make_interval(secs => q.answer_seconds + 3))
    or not exists (select 1 from interact.participants where id = actor and session_id = target_session and removed_at is null)
    or pins is null or cardinality(pins) > coalesce(q.max_pins, 1)
    or exists (select 1 from unnest(pins) p where p is null or length(p) <> 13 or p !~ '^(0[.][0-9]{4}|1[.]0000),(0[.][0-9]{4}|1[.]0000)')
  then return false; end if;

  insert into interact.hotspot_pins (question_id, participant_id, positions)
  values (target_question, actor, pins)
  on conflict (question_id, participant_id) do update set positions = excluded.positions
  where interact.hotspot_pins.positions is distinct from excluded.positions;

  if found then perform realtime.send('{}'::jsonb, 'refresh', 'hotspot:' || target_question, false); end if;
  return true;
end;
$$;
revoke all on function interact.save_hotspot_pins(uuid, uuid, uuid, text[]) from public, anon, authenticated;
grant execute on function interact.save_hotspot_pins(uuid, uuid, uuid, text[]) to service_role;

create or replace function interact_private.freeze_hotspot_pins()
returns trigger language plpgsql security invoker set search_path = '' as $$
begin
  if new.answer_round <> old.answer_round or (old.status = 'stopped' and new.status = 'active') then
    raise exception '已鎖定的圖上點選無法重新開放。';
  end if;

  if old.status = 'active' and new.status = 'stopped' then
    insert into interact.answers (session_id, question_id, participant_id, participant_name, answer_values, round)
    select new.session_id, new.id, p.id, p.name, pins.positions, new.answer_round
      from interact.hotspot_pins pins
      join interact.participants p on p.id = pins.participant_id
      where pins.question_id = new.id and p.removed_at is null and cardinality(pins.positions) > 0
    on conflict (question_id, participant_id, round) do nothing;
    perform realtime.send('{}'::jsonb, 'refresh', 'hotspot:' || new.id, false);
  end if;
  return new;
end;
$$;
revoke all on function interact_private.freeze_hotspot_pins() from public, anon, authenticated;
drop trigger if exists freeze_hotspot_pins on interact.questions;
create trigger freeze_hotspot_pins after update of status, answer_round on interact.questions
for each row when (old.hotspot_live and (old.status is distinct from new.status or old.answer_round is distinct from new.answer_round))
execute function interact_private.freeze_hotspot_pins();

create or replace function interact.confirm_hotspot_score(target_session uuid, target_question uuid, areas jsonb, scores jsonb)
returns boolean language plpgsql security invoker set search_path = '' as $$
declare
  max_pins integer;
  locked_round integer;
begin
  select coalesce(q.max_pins, 1), q.answer_round into max_pins, locked_round from interact.questions q
  where q.id = target_question and q.session_id = target_session and q.hotspot_live and q.status = 'stopped'
  for update;
  if not found or jsonb_typeof(areas) is distinct from 'array' then return false; end if;
  if jsonb_array_length(areas) not between 1 and max_pins then return false; end if;

  -- Commit the scorecard and answer grades together. A retried confirmation
  -- keeps the original grades.
  insert into interact.hotspot_scorecards (question_id, areas) values (target_question, areas)
  on conflict (question_id) do nothing;
  if not found then return false; end if;

  with scored_answers as (
    select a.id,
      2 * least(greatest(coalesce(score.hits, 0), 0), cardinality(a.answer_values), jsonb_array_length(areas)) as points
    from interact.answers a
    left join jsonb_to_recordset(scores) as score(participant_id uuid, hits integer)
      on score.participant_id = a.participant_id
    where a.question_id = target_question and a.round = locked_round
  )
  update interact.answers a
  set hotspot_score = scored_answers.points
  from scored_answers where a.id = scored_answers.id;
  perform realtime.send('{}'::jsonb, 'refresh', 'hotspot:' || target_question, false);
  return true;
end;
$$;
revoke all on function interact.confirm_hotspot_score(uuid, uuid, jsonb, jsonb) from public, anon, authenticated;
grant execute on function interact.confirm_hotspot_score(uuid, uuid, jsonb, jsonb) to service_role;

notify pgrst, 'reload schema';


alter table interact.questions add column if not exists audio_ai_grading boolean not null default true;
alter table interact.hotspot_pins add column if not exists pin_times jsonb not null default '{}';
alter table interact.hotspot_scorecards add column if not exists scored_at timestamptz;
alter table interact.hotspot_scorecards add column if not exists stage_ids uuid[] not null default '{}';

create or replace function interact_private.stamp_hotspot_pins()
returns trigger language plpgsql security invoker set search_path = '' as $$
declare
  saved_times jsonb := '{}';
begin
  if tg_op = 'UPDATE' then saved_times := old.pin_times; end if;
  select coalesce(jsonb_object_agg(pin, coalesce(saved_times -> pin, to_jsonb(clock_timestamp()))), '{}')
    into new.pin_times
    from unnest(new.positions) pin;
  return new;
end;
$$;

revoke all on function interact_private.stamp_hotspot_pins() from public, anon, authenticated;
drop trigger if exists stamp_hotspot_pins on interact.hotspot_pins;
create trigger stamp_hotspot_pins before insert or update of positions on interact.hotspot_pins
for each row execute function interact_private.stamp_hotspot_pins();

create or replace function interact_private.freeze_hotspot_pins()
returns trigger language plpgsql security invoker set search_path = '' as $$
begin
  if new.answer_round <> old.answer_round or (old.status = 'stopped' and new.status = 'active') then
    raise exception '已鎖定的圖上點選無法重新開放。';
  end if;
  if old.status = 'active' and new.status = 'stopped' then
    insert into interact.answers (session_id, question_id, participant_id, participant_name, answer_values, round)
    select new.session_id, new.id, p.id, p.name, pins.positions, new.answer_round
    from interact.hotspot_pins pins join interact.participants p on p.id = pins.participant_id
    where pins.question_id = new.id and p.removed_at is null
      and (cardinality(pins.positions) > 0 or exists (
        select 1 from interact.answers a where a.question_id = new.id and a.participant_id = p.id and a.round = new.answer_round
      ))
    on conflict (question_id, participant_id, round) do update set answer_values = excluded.answer_values;
    perform realtime.send('{}'::jsonb, 'refresh', 'hotspot:' || new.id, false);
  end if;
  return new;
end;
$$;

create or replace function interact.award_hotspot_stage(target_session uuid, target_question uuid, stage_id uuid, area jsonb)
returns boolean language plpgsql security invoker set search_path = '' as $$
declare
  q interact.questions%rowtype;
  card interact.hotspot_scorecards%rowtype;
  left_edge numeric := (area->>'left')::numeric;
  right_edge numeric := (area->>'right')::numeric;
  top_edge numeric := (area->>'top')::numeric;
  bottom_edge numeric := (area->>'bottom')::numeric;
  stage_time timestamptz;
begin
  -- Pin saves take a shared lock on this row, so the stage uses exactly the
  -- pins accepted up to the instant this exclusive lock is acquired.
  select * into q from interact.questions where id = target_question and session_id = target_session
    and hotspot_live and status in ('active','stopped') for update;
  if not found or stage_id is null or left_edge is null or right_edge is null or top_edge is null or bottom_edge is null
    or left_edge < 0 or top_edge < 0 or right_edge > 1 or bottom_edge > 1 or left_edge >= right_edge or top_edge >= bottom_edge then
    return false;
  end if;
  select * into card from interact.hotspot_scorecards where question_id = target_question;
  if stage_id = any(card.stage_ids) then return true; end if;
  if card.question_id is not null and (card.scored_at is null or jsonb_array_length(card.areas) >= 10) then
    return false;
  end if;
  stage_time := clock_timestamp();
  insert into interact.hotspot_scorecards (question_id, areas, scored_at, stage_ids)
    values (target_question, jsonb_build_array(area), stage_time, array[stage_id])
  on conflict (question_id) do update set areas = hotspot_scorecards.areas || excluded.areas,
    scored_at = excluded.scored_at, stage_ids = hotspot_scorecards.stage_ids || excluded.stage_ids;

  insert into interact.answers (session_id, question_id, participant_id, participant_name, round, hotspot_score)
  select target_session, target_question, p.id, p.name, q.answer_round, 2
  from interact.hotspot_pins draft join interact.participants p on p.id = draft.participant_id
  where draft.question_id = target_question and p.removed_at is null and exists (
    select 1 from unnest(draft.positions) pin
    where (card.scored_at is null or (draft.pin_times ->> pin)::timestamptz > card.scored_at)
      and split_part(pin, ',', 1)::numeric between left_edge and right_edge
      and split_part(pin, ',', 2)::numeric between top_edge and bottom_edge
  )
  on conflict (question_id, participant_id, round) do update
    set hotspot_score = least(20, coalesce(answers.hotspot_score, 0) + excluded.hotspot_score);
  perform realtime.send('{}'::jsonb, 'refresh', 'hotspot:' || target_question, false);
  return true;
end;
$$;

revoke all on function interact.award_hotspot_stage(uuid, uuid, uuid, jsonb) from public, anon, authenticated;
grant execute on function interact.award_hotspot_stage(uuid, uuid, uuid, jsonb) to service_role;
notify pgrst, 'reload schema';

alter table interact.participant_points add column if not exists group_award_id uuid;
alter table interact.participant_points drop constraint if exists participant_points_points_check;
alter table interact.participant_points add constraint participant_points_points_check
  check (points > 0 and (group_award_id is not null or points <= 10));

create table if not exists interact.group_award_batches (
  session_id uuid not null references interact.sessions(id) on delete cascade,
  request_id uuid not null,
  primary key (session_id, request_id)
);
alter table interact.group_award_batches enable row level security;
revoke all on interact.group_award_batches from public, anon, authenticated;
grant select, insert, update, delete on interact.group_award_batches to service_role;

create or replace function interact.award_classroom_groups(target_session uuid, batch_id uuid, awards jsonb)
returns integer language plpgsql set search_path = '' as $$
declare
  state jsonb;
  affected integer;
begin
  select classroom_groups into state from interact.sessions where id = target_session for share;
  insert into interact.group_award_batches values (target_session, batch_id) on conflict do nothing;
  if not found then return 0; end if;
  if jsonb_typeof(awards) is distinct from 'object' or awards = '{}'::jsonb then
    raise exception '請填寫至少一組的加分。';
  end if;
  if exists (
    select 1 from jsonb_each(awards) a
    where jsonb_typeof(a.value) <> 'number' or a.value::text !~ '^[1-9][0-9]{0,9}$'
      or (a.value::text)::numeric > 2147483647
      or not exists (select 1 from jsonb_array_elements(coalesce(state -> 'groups','[]'::jsonb)) g where g ->> 'id' = a.key)
  ) then
    raise exception '加分須為正整數，且組別須在目前名單中。';
  end if;
  insert into interact.participant_points(session_id, participant_id, points, group_award_id)
  select target_session, p.id, a.value::integer, batch_id
  from interact.participants p
  join jsonb_each_text(awards) a on a.key = state -> 'members' ->> p.id::text
  where p.session_id = target_session and p.removed_at is null;
  get diagnostics affected = row_count;
  return affected;
end;
$$;
revoke all on function interact.award_classroom_groups(uuid, uuid, jsonb) from public, anon, authenticated;
grant execute on function interact.award_classroom_groups(uuid, uuid, jsonb) to service_role;

alter table interact.participants add column if not exists device_count integer not null default 1;
alter table interact.participants add column if not exists identity_separated boolean not null default false;
create index if not exists participants_session_display_name_idx on interact.participants (session_id, lower(btrim(name)));

create table if not exists interact.participant_devices (
  session_id uuid not null references interact.sessions(id) on delete cascade,
  device_id text not null,
  participant_id uuid not null references interact.participants(id) on delete cascade,
  token_hash text not null,
  primary key (session_id, device_id)
);
create index if not exists participant_devices_participant_idx on interact.participant_devices (participant_id);
create unique index if not exists participant_devices_token_idx on interact.participant_devices (session_id, token_hash);
alter table interact.participant_devices enable row level security;
revoke all on interact.participant_devices from public, anon, authenticated;
grant select, insert, update, delete on interact.participant_devices to service_role;

create or replace function interact.join_classroom_device(target_session uuid, display_name text, device text, credential text)
returns jsonb language plpgsql set search_path = '' as $$
declare
  current_participant interact.participants%rowtype;
  blocked boolean;
begin
  perform 1 from interact.sessions where id = target_session and status = 'active' for update;
  if not found then raise exception '這個場次目前無法加入。'; end if;

  select p.* into current_participant from interact.participant_devices d
    join interact.participants p on p.id = d.participant_id
    where d.session_id = target_session and d.device_id = device;
  if not found then
    select p.* into current_participant from interact.participants p
      where p.session_id = target_session and p.device_id = device;
  end if;

  if current_participant.removed_at is not null then
    delete from interact.participant_devices where session_id = target_session and device_id = device;
    update interact.participants set device_id = 'removed:' || id::text
      where session_id = target_session and device_id = device and removed_at is not null;
    current_participant := null;
  end if;

  if current_participant.id is null then
    select exists (
      select 1 from interact.participants p where p.session_id = target_session
      and lower(btrim(p.name)) = lower(btrim(display_name)) and p.identity_separated and p.removed_at is null
    ) into blocked;
    if not blocked then
      select p.* into current_participant from interact.participants p
        where p.session_id = target_session and p.removed_at is null
          and lower(btrim(p.name)) = lower(btrim(display_name))
        order by p.joined_at, p.id limit 1;
    end if;
    if current_participant.id is null then
      insert into interact.participants(session_id, name, device_id, identity_separated)
        values (target_session, display_name, device, blocked) returning * into current_participant;
    end if;
  end if;

  insert into interact.participant_devices(session_id, device_id, participant_id, token_hash)
  values (target_session, device, current_participant.id, credential)
  on conflict (session_id, device_id) do update set token_hash = excluded.token_hash,
    participant_id = excluded.participant_id;
  if current_participant.device_id = device then
    delete from interact.participant_session_keys where participant_id = current_participant.id;
  end if;
  update interact.participants p set device_count = (
    select count(*) from interact.participant_devices d where d.participant_id = p.id and d.device_id <> p.device_id
  ) + 1, last_seen_at = now() where p.id = current_participant.id returning * into current_participant;
  return to_jsonb(current_participant);
end;
$$;

create or replace function interact.split_classroom_devices(target_session uuid, actor uuid)
returns integer language plpgsql set search_path = '' as $$
declare
  state jsonb;
  original interact.participants%rowtype;
  device record;
  new_participant uuid;
  group_id text;
  moved integer := 0;
begin
  select classroom_groups into state from interact.sessions where id = target_session for update;
  select * into original from interact.participants where id = actor and session_id = target_session and removed_at is null for update;
  if not found or original.device_count < 2 then return 0; end if;

  group_id := state -> 'members' ->> actor::text;
  for device in select device_id from interact.participant_devices
    where participant_id = actor and session_id = target_session and device_id <> original.device_id
  loop
    insert into interact.participants(session_id, name, device_id, identity_separated, auth_uid)
      values (target_session, original.name, device.device_id, true, original.auth_uid)
      returning id into new_participant;
    update interact.participant_devices d set participant_id = new_participant
      where d.session_id = target_session and d.device_id = device.device_id;
    if group_id is not null then
      state := jsonb_set(state, array['members', new_participant::text], to_jsonb(group_id), true);
    end if;
    update interact.questions set target_participant_ids = array_append(target_participant_ids, new_participant)
      where session_id = target_session and status = 'active' and actor = any(target_participant_ids);
    moved := moved + 1;
  end loop;
  update interact.sessions set classroom_groups = state, classroom_group_revision = classroom_group_revision + 1
    where id = target_session and group_id is not null;
  update interact.participants set device_count = 1, identity_separated = true where id = actor;
  return moved;
end;
$$;
revoke all on function interact.join_classroom_device(uuid,text,text,text), interact.split_classroom_devices(uuid,uuid)
  from public, anon, authenticated;
grant execute on function interact.join_classroom_device(uuid,text,text,text), interact.split_classroom_devices(uuid,uuid)
  to service_role;

create or replace function interact_private.valid_group_member(target_session uuid, target_participant uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  with credential as (
    select encode(sha256(convert_to(nullif(current_setting('request.headers', true), '')::jsonb
      ->> 'x-interact-participant-token', 'UTF8')), 'hex') as hash
  )
  select exists (
    select 1 from interact.participants p cross join credential c
    where p.id = target_participant and p.session_id = target_session and p.removed_at is null
      and (
        exists (select 1 from interact.participant_session_keys k where k.participant_id = p.id and k.token_hash = c.hash)
        or exists (select 1 from interact.participant_devices d where d.participant_id = p.id and d.session_id = target_session and d.token_hash = c.hash)
      )
  );
$$;

drop policy if exists "verify shared answer identity" on interact.answers;
create policy "verify shared answer identity" on interact.answers as restrictive for insert to anon, authenticated
with check (not exists (select 1 from interact.participants p where p.id = answers.participant_id
  and (p.device_count > 1 or p.identity_separated))
  or interact_private.valid_group_member(answers.session_id, answers.participant_id));

drop policy if exists "verify shared message identity" on interact.messages;
create policy "verify shared message identity" on interact.messages as restrictive for insert to anon, authenticated
with check (not exists (select 1 from interact.participants p where p.id = messages.participant_id
  and (p.device_count > 1 or p.identity_separated))
  or interact_private.valid_group_member(messages.session_id, messages.participant_id));

notify pgrst, 'reload schema';

alter table interact.shared_files add column if not exists downloadable boolean not null default false;
alter table interact.shared_files add column if not exists storage_bucket text not null default 'interact-files';
insert into storage.buckets (id, name, public) values ('interact-teacher-files', 'interact-teacher-files', false)
on conflict (id) do update set public = false;
drop policy if exists "public read shared files" on interact.shared_files;
create policy "public read shared files" on interact.shared_files for select to anon, authenticated using (downloadable);

alter table interact.quizzes add column if not exists graded boolean not null default true;
alter table interact.quizzes drop constraint if exists quizzes_total_points_check;
alter table interact.quizzes alter column total_points type numeric(10,2);
alter table interact.quizzes add constraint quizzes_total_points_check check (total_points >= 0 and (graded = (total_points > 0)));
alter table interact.quiz_items add column if not exists allow_multiple boolean not null default false;
alter table interact.quiz_items drop constraint if exists quiz_items_position_check;
alter table interact.quiz_items add constraint quiz_items_position_check check (position between 1 and 100);
alter table interact.quiz_items drop constraint if exists quiz_items_prompt_text_check;
alter table interact.quiz_items add constraint quiz_items_prompt_text_check check (char_length(prompt_text) between 1 and 12000);
alter table interact.quiz_items drop constraint if exists quiz_items_points_check;
alter table interact.quiz_items alter column points type numeric(10,2);
alter table interact.quiz_items add constraint quiz_items_points_check check (points >= 0);
alter table interact.quiz_attempts drop constraint if exists quiz_attempts_max_score_check;
alter table interact.quiz_attempts drop constraint if exists quiz_attempts_total_score_check;
alter table interact.quiz_attempts alter column max_score type numeric(10,2), alter column total_score type numeric(10,2);
alter table interact.quiz_attempts add constraint quiz_attempts_max_score_check check (max_score >= 0);
alter table interact.quiz_attempts add constraint quiz_attempts_total_score_check check (total_score between 0 and max_score);
alter table interact.quiz_item_answers alter column score type numeric(10,2);

notify pgrst, 'reload schema';

alter table interact.quizzes add column if not exists survey_description text;
alter table interact.quiz_items add column if not exists survey_details jsonb;
create or replace function interact.submit_classroom_survey(
  target_session uuid, target_question uuid, target_quiz uuid, actor uuid,
  participant_display_name text, attempt_id uuid, responses jsonb
) returns jsonb language plpgsql set search_path = '' as $$
declare
  activity interact.questions%rowtype;
  attempt interact.quiz_attempts%rowtype;
begin
  perform 1 from interact.sessions where id = target_session and status = 'active' for share;
  if not found then raise exception '問卷已停止填答。'; end if;
  select * into activity from interact.questions
    where id = target_question and session_id = target_session and status = 'active' for share;
  if not found then raise exception '問卷已停止填答。'; end if;
  if activity.answer_seconds is not null and activity.started_at is not null
    and clock_timestamp() > activity.started_at + make_interval(secs => activity.answer_seconds + 3) then
    raise exception '填答時間已結束。';
  end if;
  if not exists (select 1 from interact.quizzes where id = target_quiz and question_id = target_question and not graded) then
    raise exception '找不到可填答的問卷。';
  end if;
  insert into interact.quiz_attempts(id, session_id, question_id, quiz_id, participant_id, participant_name, status, max_score)
    values (attempt_id, target_session, target_question, target_quiz, actor, participant_display_name, 'graded', 0)
    returning * into attempt;
  insert into interact.quiz_item_answers(attempt_id, item_id, answer_text, answer_values)
    select attempt_id, r.item_id, r.answer_text, r.answer_values
    from jsonb_to_recordset(responses) as r(item_id uuid, answer_text text, answer_values text[]);
  insert into interact.answers(session_id, question_id, participant_id, participant_name, answer_text, round)
    values (target_session, target_question, actor, participant_display_name, '[問卷已送出]', activity.answer_round);
  return to_jsonb(attempt);
end;
$$;
revoke all on function interact.submit_classroom_survey(uuid,uuid,uuid,uuid,text,uuid,jsonb) from public, anon, authenticated;
grant execute on function interact.submit_classroom_survey(uuid,uuid,uuid,uuid,text,uuid,jsonb) to service_role;
notify pgrst, 'reload schema';

alter table interact.quizzes add column if not exists original_exam jsonb;
alter table interact.quiz_item_answers add column if not exists image_path text;
alter table interact.quiz_items drop constraint if exists quiz_items_type_check;
alter table interact.quiz_items add constraint quiz_items_type_check
  check (type in ('multiple_choice', 'fill_blank', 'short_answer', 'ordering', 'matching'));
alter table interact.questions drop constraint if exists questions_answer_seconds_check;
alter table interact.questions add constraint questions_answer_seconds_check
  check (answer_seconds is null or answer_seconds between 5 and (case when type='custom_quiz' then 10800 else 600 end));

insert into storage.buckets(id, name, public, file_size_limit, allowed_mime_types)
values ('interact-exam-answers', 'interact-exam-answers', false, 5242880, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public=false, file_size_limit=excluded.file_size_limit, allowed_mime_types=excluded.allowed_mime_types;

create or replace function interact.publish_original_exam(target_session uuid, draft_id uuid, draft_title text, audience uuid[], answer_time integer, exam jsonb, items jsonb)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare
  q interact.questions%rowtype;
  exam_id uuid := gen_random_uuid();
  item jsonb;
  item_id uuid;
  item_position integer := 0;
begin
  perform 1 from interact.sessions where id=target_session and status='active' for update;
  if not found then raise exception '場次已停止。'; end if;
  select * into q from interact.questions where id=draft_id and session_id=target_session and type='custom_quiz';
  if found then return to_jsonb(q); end if;
  update interact.questions set status='stopped', stopped_at=now()
    where session_id=target_session and status='active' and (type<>'board' or source.type='board');
  insert into interact.questions(id,session_id,type,status,title,target_participant_ids,assignment_audience,answer_seconds)
    values (draft_id,target_session,'custom_quiz','active',draft_title,audience,audience,answer_time)
    returning * into q;
  insert into interact.quizzes(id,session_id,question_id,title,direction,requested_type,total_points,graded,original_exam)
    values (exam_id,target_session,q.id,draft_title,'','random',
      (select sum((entry->>'points')::numeric) from jsonb_array_elements(items) entry),true,exam);
  for item in select value from jsonb_array_elements(items) loop
    item_position := item_position + 1;
    insert into interact.quiz_items(quiz_id, position, type, prompt_text, options, points, allow_multiple)
      values (exam_id,item_position,item->>'type',item->>'prompt_text',item->'options',(item->>'points')::numeric,
        coalesce((item->>'allow_multiple')::boolean,false))
      returning id into item_id;
    insert into interact.quiz_item_keys(item_id,accepted_answers,rubric)
      values (item_id,array(select jsonb_array_elements_text(item->'accepted_answers')),item->>'rubric');
  end loop;
  update interact.sessions set current_question_id=q.id where id=target_session;
  return to_jsonb(q);
end;
$$;

create or replace function interact.submit_original_exam(target_session uuid, target_question uuid, target_quiz uuid,
  actor uuid, actor_name text, attempt_id uuid, responses jsonb)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare
  q interact.questions%rowtype;
  quiz interact.quizzes%rowtype;
  attempt interact.quiz_attempts%rowtype;
begin
  perform 1 from interact.sessions where id=target_session and status='active' for share;
  if not found then raise exception '測驗已停止作答。'; end if;
  select * into q from interact.questions where id=target_question and session_id=target_session and status='active' for share;
  if not found or (q.target_participant_ids is not null and not (actor=any(q.target_participant_ids))) then
    raise exception '測驗已停止或未派送給你。';
  end if;
  if q.answer_seconds is not null and clock_timestamp() > q.started_at + make_interval(secs => q.answer_seconds + 3) then
    raise exception '作答時間已結束。';
  end if;
  select * into quiz from interact.quizzes where id=target_quiz and question_id=q.id and original_exam is not null;
  if not found then raise exception '找不到原卷。'; end if;
  insert into interact.quiz_attempts(id,session_id,question_id,quiz_id,participant_id,participant_name,max_score,status)
    values (attempt_id,target_session,q.id,quiz.id,actor,actor_name,quiz.total_points,
      case when quiz.original_exam->>'collectOnly'='true' then 'graded' else 'grading' end)
    returning * into attempt;
  insert into interact.quiz_item_answers(attempt_id,item_id,answer_text,answer_values,image_path)
    select attempt.id,r.item_id,r.answer_text,r.answer_values,r.image_path
    from jsonb_to_recordset(responses) as r(item_id uuid,answer_text text,answer_values text[],image_path text)
    join interact.quiz_items i on i.id=r.item_id and i.quiz_id=quiz.id;
  insert into interact.answers(session_id,question_id,participant_id,participant_name,answer_text,round)
    values (target_session,q.id,actor,actor_name,case when attempt.status='graded' then '[原卷已交卷]' else '[自訂測驗評分中]' end,q.answer_round);
  return to_jsonb(attempt);
end;
$$;

revoke all on function interact.publish_original_exam(uuid,uuid,text,uuid[],integer,jsonb,jsonb),
  interact.submit_original_exam(uuid,uuid,uuid,uuid,text,uuid,jsonb) from public,anon,authenticated;
grant execute on function interact.publish_original_exam(uuid,uuid,text,uuid[],integer,jsonb,jsonb),
  interact.submit_original_exam(uuid,uuid,uuid,uuid,text,uuid,jsonb) to service_role;
notify pgrst, 'reload schema';

-- Explicit grants stay within this application schema.
grant select, insert, update, delete on table interact.ai_summaries, interact.answers, interact.audio_responses, interact.board_posts, interact.board_reactions, interact.caption_segments, interact.exit_tickets, interact.file_responses, interact.group_award_batches, interact.hotspot_pins, interact.hotspot_scorecards, interact.messages, interact.participant_devices, interact.participant_points, interact.participant_session_keys, interact.participants, interact.presenter_session_keys, interact.question_keys, interact.questions, interact.quiz_attempts, interact.quiz_item_answers, interact.quiz_item_keys, interact.quiz_items, interact.quizzes, interact.screenshots, interact.session_events, interact.sessions, interact.shared_contents, interact.shared_files, interact.written_answer_grades, interact.written_question_keys to service_role;
grant select, insert, update, delete on table interact.sessions, interact.participants, interact.presenter_session_keys, interact.participant_session_keys, interact.messages, interact.screenshots, interact.questions, interact.answers, interact.audio_responses, interact.shared_files, interact.file_responses, interact.participant_points, interact.board_posts, interact.board_reactions, interact.question_keys, interact.ai_summaries, interact.exit_tickets, interact.shared_contents, interact.quizzes, interact.quiz_items, interact.quiz_item_keys, interact.quiz_attempts, interact.quiz_item_answers, interact.caption_segments, interact.session_events, interact.written_question_keys, interact.written_answer_grades to service_role;
grant all on all routines in schema interact to service_role;

-- Student-ready timing (local validation feature)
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
