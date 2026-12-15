-- ============================================================================
-- HackEval — Supabase / PostgreSQL schema
-- ============================================================================
--
-- SCOPE AND PROVENANCE
--
-- This file was reconstructed by reading every Supabase call in backend/app.
-- It is the schema the application code requires in order to run: every table,
-- column, constraint and index here is referenced somewhere in the codebase.
--
-- It is NOT a dump of an existing production database. If you are connecting
-- to a Supabase project that already has these tables, diff before applying.
-- For a fresh project, running this file top to bottom produces a database the
-- application can work against.
--
-- Columns the API *accepts* but never persists are deliberately absent --
-- ProjectCreateRequest.description, .track_mode and .theme_desc are validated
-- and then dropped by services/projects.py. See docs/KNOWN_GAPS.md.
--
-- HOW TO APPLY
--   Supabase Studio -> SQL Editor -> paste -> Run
--   or: psql "$SUPABASE_DB_URL" -f db/schema.sql
--
-- ORDER MATTERS: tables are created parent-first for foreign keys, and the
-- submissions <-> problem_statements cycle is resolved with a deferred ALTER.
-- ============================================================================

begin;

create extension if not exists "pgcrypto";   -- gen_random_uuid()


-- ============================================================================
-- 1. users
-- ----------------------------------------------------------------------------
-- Mirrors auth.users. user_id is the Supabase auth id, NOT a separate key:
-- services/auth.py maps the JWT's `id` claim onto this column.
--
-- access_status is the system's authorisation gate. Every request except
-- POST /auth/sync passes through require_approved_user, which re-reads this
-- column, so revoking access takes effect on the caller's next request.
-- New users are always created as 'pending'; promotion is manual.
-- ============================================================================
create table if not exists public.users (
    user_id       uuid primary key references auth.users (id) on delete cascade,
    email         text not null,
    full_name     text,
    avatar_url    text,
    google_sub    text,
    access_status text not null default 'pending'
                  check (access_status in ('pending', 'approved')),
    created_at    timestamptz not null default now(),
    updated_at    timestamptz not null default now()
);

comment on column public.users.access_status is
    'Authorisation gate. Re-read on every request by require_approved_user. '
    'Promote with: update users set access_status = ''approved'' where email = ...';
comment on column public.users.google_sub is
    'Google identity subject, taken from the matching entry in user.identities.';


-- ============================================================================
-- 2. projects
-- ----------------------------------------------------------------------------
-- One hackathon or track collection, owned by exactly one user. There is no
-- organisation or team model.
--
-- status is written as 'draft' at creation and flipped to 'active' by the
-- extraction worker once the first submission is processed.
-- ============================================================================
create table if not exists public.projects (
    project_id                   uuid primary key default gen_random_uuid(),
    owner_user_id                uuid not null references public.users (user_id) on delete cascade,
    project_name                 text not null,
    drive_folder_id              text not null,
    drive_folder_url             text not null,
    status                       text not null default 'draft'
                                 check (status in ('draft', 'active', 'archived')),
    submission_deadline          timestamptz,
    auto_categorization_enabled  boolean not null default true,
    plagiarism_detection_enabled boolean not null default true,
    created_at                   timestamptz not null default now(),
    updated_at                   timestamptz not null default now(),

    -- services/projects.py enforces this in application code as well, so the
    -- user gets a 400 with a readable message rather than a constraint error.
    constraint projects_unique_name_per_owner unique (owner_user_id, project_name)
);

create index if not exists idx_projects_owner on public.projects (owner_user_id, created_at desc);

comment on column public.projects.plagiarism_detection_enabled is
    'Stored and surfaced in the UI, but no plagiarism stage is implemented yet.';


-- ============================================================================
-- 3. problem_statements
-- ----------------------------------------------------------------------------
-- The tracks a submission may be addressing. Embedded into Qdrant at project
-- creation so submissions can be matched against them in pipeline stage 4.
--
-- The qdrant_* columns are the sync flags between Postgres and the vector
-- store. qdrant_point_id always equals statement_id: embedding_service.py
-- reuses the primary key as the Qdrant point id so the two stores join
-- without a mapping table.
-- ============================================================================
create table if not exists public.problem_statements (
    statement_id      uuid primary key default gen_random_uuid(),
    project_id        uuid not null references public.projects (project_id) on delete cascade,
    title             text not null,
    description       text not null default '',

    -- Read by embed_problem_statements() as ps.get("tag", "") and folded into
    -- the embedded text as "Focus Areas". Optional; empty is fine.
    tag               text,

    qdrant_point_id   text,
    qdrant_indexed    boolean not null default false,
    qdrant_indexed_at timestamptz,
    created_at        timestamptz not null default now()
);

create index if not exists idx_ps_project on public.problem_statements (project_id);


-- ============================================================================
-- 4. scoring_criteria
-- ----------------------------------------------------------------------------
-- One rubric dimension. Weights are percentages and must sum to exactly 100
-- across a project; that invariant is enforced in services/projects.py because
-- it is a cross-row property a CHECK constraint cannot express.
--
-- criterion_name is used verbatim as the rubric label in the Prometheus
-- grading prompt, so it should read as a human evaluation dimension
-- ("Technical Depth"), not as a slug.
-- ============================================================================
create table if not exists public.scoring_criteria (
    criterion_id   uuid primary key default gen_random_uuid(),
    project_id     uuid not null references public.projects (project_id) on delete cascade,
    criterion_name text not null,
    weight         integer not null check (weight >= 0 and weight <= 100),
    description    text,
    created_at     timestamptz not null default now()
);

create index if not exists idx_criteria_project on public.scoring_criteria (project_id);


-- ============================================================================
-- 5. submissions
-- ----------------------------------------------------------------------------
-- One team's PDF deck.
--
-- drive_file_id is globally UNIQUE and is the natural key that makes ingestion
-- idempotent: scan_and_store_submissions() upserts on it, so re-scanning a
-- folder after teams add files registers only the new ones.
--
-- processing_status has NO 'extracted' value. Extraction, embedding and
-- categorisation all leave a submission in 'processing'; only the evaluation
-- task promotes it to 'completed'. pdf_processor.py carries an explicit
-- comment about this constraint. Per-stage progress lives in processing_jobs.
-- ============================================================================
create table if not exists public.submissions (
    submission_id     uuid primary key default gen_random_uuid(),
    project_id        uuid not null references public.projects (project_id) on delete cascade,
    team_name         text not null,

    drive_file_id     text not null unique,
    drive_file_name   text not null,
    drive_file_url    text,
    file_size_bytes   bigint,

    processing_status text not null default 'pending'
                      check (processing_status in
                            ('pending', 'queued', 'processing', 'completed', 'failed')),

    -- NULL is meaningful: no track scored above the 0.45 similarity threshold,
    -- i.e. the submission is treated as open innovation. The confidence is
    -- still recorded in that case so near-misses can be audited.
    detected_problem_statement_id uuid,
    detection_confidence          numeric(6, 4),

    created_at        timestamptz not null default now(),
    updated_at        timestamptz not null default now()
);

-- Resolved after both tables exist (submissions and problem_statements would
-- otherwise be a creation cycle).
alter table public.submissions
    drop constraint if exists submissions_detected_ps_fkey;
alter table public.submissions
    add constraint submissions_detected_ps_fkey
    foreign key (detected_problem_statement_id)
    references public.problem_statements (statement_id)
    on delete set null;

create index if not exists idx_submissions_project on public.submissions (project_id, created_at desc);
-- Serves the pending-submission lookup in start-processing and the stuck-row
-- sweep in recover-stuck, which filters on status and updated_at together.
create index if not exists idx_submissions_status on public.submissions (project_id, processing_status, updated_at);


-- ============================================================================
-- 6. submission_slides
-- ----------------------------------------------------------------------------
-- One row per PDF page. This is where all extracted content lives; the PDF
-- itself is streamed from Drive into memory and never persisted.
--
-- qdrant_indexed is the idempotency flag for pipeline stage 3: the embedding
-- task selects only rows where it is false, so re-running the task cannot
-- duplicate vectors.
-- ============================================================================
create table if not exists public.submission_slides (
    slide_id          uuid primary key default gen_random_uuid(),
    submission_id     uuid not null references public.submissions (submission_id) on delete cascade,
    project_id        uuid not null references public.projects (project_id) on delete cascade,
    slide_number      integer not null check (slide_number > 0),

    -- NULL when PyMuPDF found no selectable text on the page.
    text_content      text,
    -- Array of { "markdown": ..., "csv": ... }, one entry per detected table.
    -- Markdown feeds the LLM prompt; CSV is kept for structured consumers.
    tables_data       jsonb,
    -- Populated only by the EasyOCR fallback, i.e. only for image-only pages.
    images_ocr_text   text,
    -- { "text_blocks": n, "tables": n, "pictures": n }
    element_counts    jsonb,
    -- min(1.0, (1*text_blocks + 3*tables + 2*pictures) / 25). Stored and
    -- indexed into the Qdrant payload, but not yet an input to grading.
    complexity_score  numeric(6, 4),

    qdrant_point_id   text,
    qdrant_indexed    boolean not null default false,
    qdrant_indexed_at timestamptz,
    embedding_model   text,
    embedding_version integer,

    created_at        timestamptz not null default now(),

    constraint submission_slides_unique_page unique (submission_id, slide_number)
);

create index if not exists idx_slides_submission on public.submission_slides (submission_id, slide_number);
-- Drives the "unindexed slides" query at the head of the embedding task.
create index if not exists idx_slides_unindexed on public.submission_slides (submission_id)
    where qdrant_indexed = false;


-- ============================================================================
-- 7. processing_jobs
-- ----------------------------------------------------------------------------
-- A durable progress ledger: one row per (submission, pipeline stage). This is
-- NOT a queue -- Redis is the queue. Keeping them separate means progress
-- survives a broker flush and the progress endpoint can answer from Postgres
-- without reaching into Celery internals.
--
-- In practice this table is the most useful operational artefact in the
-- system: it answers "where is submission X stuck?" in one query.
--
-- retry_count and max_retries are read unguarded by pdf_processor.py
-- (job_res.data["retry_count"]), so both must be NOT NULL with defaults.
-- ============================================================================
create table if not exists public.processing_jobs (
    job_id              uuid primary key default gen_random_uuid(),
    submission_id       uuid not null references public.submissions (submission_id) on delete cascade,
    project_id          uuid not null references public.projects (project_id) on delete cascade,

    job_type            text not null
                        check (job_type in ('pdf_extraction', 'embedding', 'evaluation')),
    status              text not null default 'queued'
                        check (status in ('queued', 'running', 'completed', 'failed')),

    progress_percentage integer not null default 0
                        check (progress_percentage between 0 and 100),
    retry_count         integer not null default 0,
    max_retries         integer not null default 3,
    error_message       text,

    started_at          timestamptz,
    completed_at        timestamptz,
    created_at          timestamptz not null default now(),

    -- Every writer in the codebase addresses a job as
    -- (submission_id, job_type) and expects at most one row. Without this
    -- constraint a retry that races the insert silently creates duplicates
    -- and the progress counts drift.
    constraint processing_jobs_unique_stage unique (submission_id, job_type)
);

create index if not exists idx_jobs_project_type on public.processing_jobs (project_id, job_type, status);


-- ============================================================================
-- 8. evaluation_scores
-- ----------------------------------------------------------------------------
-- One row per (submission, criterion): the judge's integer score plus its
-- written feedback. A project with five criteria produces five rows per
-- submission, each from its own LLM call.
--
-- NOTE: evaluation_service.py currently does a plain INSERT here, so a Celery
-- retry duplicates rows for the same criterion. The unique constraint below
-- closes that hole, but the application code must be switched to an upsert on
-- (submission_id, criterion_id) to match. See docs/KNOWN_GAPS.md #3 -- apply
-- this constraint and the code change together, or retries will start raising
-- instead of double-writing.
-- ============================================================================
create table if not exists public.evaluation_scores (
    score_id      uuid primary key default gen_random_uuid(),
    submission_id uuid not null references public.submissions (submission_id) on delete cascade,
    criterion_id  uuid not null references public.scoring_criteria (criterion_id) on delete cascade,

    score         integer not null check (score between 1 and 5),
    feedback      text,

    created_at    timestamptz not null default now(),
    updated_at    timestamptz not null default now(),

    constraint evaluation_scores_unique_criterion unique (submission_id, criterion_id)
);

create index if not exists idx_scores_submission on public.evaluation_scores (submission_id);


-- ============================================================================
-- updated_at maintenance
-- ----------------------------------------------------------------------------
-- The application sets updated_at explicitly in most paths, but not all of
-- them -- recover-stuck relies on it to find abandoned rows, so a missed
-- update there would hide a stuck submission from the sweep.
-- ============================================================================
create or replace function public.touch_updated_at()
returns trigger
language plpgsql
as $$
begin
    new.updated_at = now();
    return new;
end;
$$;

drop trigger if exists trg_users_touch on public.users;
create trigger trg_users_touch before update on public.users
    for each row execute function public.touch_updated_at();

drop trigger if exists trg_projects_touch on public.projects;
create trigger trg_projects_touch before update on public.projects
    for each row execute function public.touch_updated_at();

drop trigger if exists trg_submissions_touch on public.submissions;
create trigger trg_submissions_touch before update on public.submissions
    for each row execute function public.touch_updated_at();

drop trigger if exists trg_scores_touch on public.evaluation_scores;
create trigger trg_scores_touch before update on public.evaluation_scores
    for each row execute function public.touch_updated_at();


-- ============================================================================
-- ROW LEVEL SECURITY
-- ----------------------------------------------------------------------------
-- These policies are the system's actual authorisation boundary.
--
-- The API builds a fresh PostgREST client per request from the ANON key and
-- injects the caller's JWT (app/database.py :: get_user_client), so every
-- browser-originated query is evaluated as that user and these policies
-- decide which rows exist.
--
-- Celery workers use the SERVICE_ROLE key, which bypasses RLS entirely. That
-- is intentional -- they act for the system, not for a signed-in user -- and
-- it is why app/database.py refuses to start unless each key's `role` claim
-- matches what it is being used for. Swapping the two keys would silently
-- disable every policy below.
--
-- Ownership always resolves through projects.owner_user_id. Child tables have
-- no owner column of their own; they are reached by an EXISTS walk up to the
-- owning project.
-- ============================================================================

alter table public.users              enable row level security;
alter table public.projects           enable row level security;
alter table public.problem_statements enable row level security;
alter table public.scoring_criteria   enable row level security;
alter table public.submissions        enable row level security;
alter table public.submission_slides  enable row level security;
alter table public.processing_jobs    enable row level security;
alter table public.evaluation_scores  enable row level security;


-- ---- users ----------------------------------------------------------------
-- A user may read and update only their own row.
--
-- There is deliberately NO policy permitting a user to change access_status.
-- The insert policy exists so POST /auth/sync can create the caller's own
-- 'pending' row on first sign-in; promotion to 'approved' is a service-role
-- operation performed by a maintainer.
drop policy if exists users_select_own on public.users;
create policy users_select_own on public.users
    for select using (auth.uid() = user_id);

drop policy if exists users_insert_own on public.users;
create policy users_insert_own on public.users
    for insert with check (auth.uid() = user_id);

drop policy if exists users_update_own on public.users;
create policy users_update_own on public.users
    for update using (auth.uid() = user_id)
             with check (auth.uid() = user_id);


-- ---- projects --------------------------------------------------------------
drop policy if exists projects_owner_all on public.projects;
create policy projects_owner_all on public.projects
    for all using (auth.uid() = owner_user_id)
            with check (auth.uid() = owner_user_id);


-- ---- problem_statements ------------------------------------------------------
drop policy if exists ps_owner_all on public.problem_statements;
create policy ps_owner_all on public.problem_statements
    for all using (
        exists (
            select 1 from public.projects p
            where p.project_id = problem_statements.project_id
              and p.owner_user_id = auth.uid()
        )
    )
    with check (
        exists (
            select 1 from public.projects p
            where p.project_id = problem_statements.project_id
              and p.owner_user_id = auth.uid()
        )
    );


-- ---- scoring_criteria --------------------------------------------------------
drop policy if exists criteria_owner_all on public.scoring_criteria;
create policy criteria_owner_all on public.scoring_criteria
    for all using (
        exists (
            select 1 from public.projects p
            where p.project_id = scoring_criteria.project_id
              and p.owner_user_id = auth.uid()
        )
    )
    with check (
        exists (
            select 1 from public.projects p
            where p.project_id = scoring_criteria.project_id
              and p.owner_user_id = auth.uid()
        )
    );


-- ---- submissions -------------------------------------------------------------
drop policy if exists submissions_owner_all on public.submissions;
create policy submissions_owner_all on public.submissions
    for all using (
        exists (
            select 1 from public.projects p
            where p.project_id = submissions.project_id
              and p.owner_user_id = auth.uid()
        )
    )
    with check (
        exists (
            select 1 from public.projects p
            where p.project_id = submissions.project_id
              and p.owner_user_id = auth.uid()
        )
    );


-- ---- submission_slides -------------------------------------------------------
-- This policy is what makes GET /submissions/{id}/slides safe. The handler
-- also performs an explicit submission -> project -> owner check in Python as
-- defence in depth, so a mistake in either layer alone is not a data leak.
drop policy if exists slides_owner_all on public.submission_slides;
create policy slides_owner_all on public.submission_slides
    for all using (
        exists (
            select 1 from public.projects p
            where p.project_id = submission_slides.project_id
              and p.owner_user_id = auth.uid()
        )
    )
    with check (
        exists (
            select 1 from public.projects p
            where p.project_id = submission_slides.project_id
              and p.owner_user_id = auth.uid()
        )
    );


-- ---- processing_jobs ----------------------------------------------------------
-- Written by both tiers: the API creates 'queued' rows when enqueueing work,
-- and workers advance them. Owners need full access because start-processing
-- and reset-submissions upsert these rows with the user-scoped client.
drop policy if exists jobs_owner_all on public.processing_jobs;
create policy jobs_owner_all on public.processing_jobs
    for all using (
        exists (
            select 1 from public.projects p
            where p.project_id = processing_jobs.project_id
              and p.owner_user_id = auth.uid()
        )
    )
    with check (
        exists (
            select 1 from public.projects p
            where p.project_id = processing_jobs.project_id
              and p.owner_user_id = auth.uid()
        )
    );


-- ---- evaluation_scores ---------------------------------------------------------
-- Read-only for owners. Scores are written exclusively by the evaluation
-- worker under the service role, so there is no owner INSERT or UPDATE policy:
-- a judge's score should not be editable through the public API. Add an update
-- policy here if and when a human-override feature is built.
drop policy if exists scores_owner_select on public.evaluation_scores;
create policy scores_owner_select on public.evaluation_scores
    for select using (
        exists (
            select 1
            from public.submissions s
            join public.projects p on p.project_id = s.project_id
            where s.submission_id = evaluation_scores.submission_id
              and p.owner_user_id = auth.uid()
        )
    );


-- ============================================================================
-- leaderboard view (optional)
-- ----------------------------------------------------------------------------
-- The frontend's Leaderboard page expects GET /projects/{id}/leaderboard,
-- which does not exist in the backend yet (docs/KNOWN_GAPS.md #2). This view
-- computes the weighted total that endpoint would need, so implementing it is
-- a thin read over one relation.
--
-- Scores are 1-5 and weights are percentages, so the weighted score is
-- normalised to a 0-100 scale:  sum(score/5 * weight).
--
-- Security: views run with the permissions of their owner, so this is created
-- with security_invoker so the querying user's RLS policies still apply.
-- ============================================================================
create or replace view public.submission_leaderboard
with (security_invoker = true)
as
select
    s.submission_id,
    s.project_id,
    s.team_name,
    s.processing_status,
    s.detected_problem_statement_id,
    ps.title                                            as problem_statement_title,
    s.detection_confidence,
    count(es.score_id)                                   as criteria_scored,
    round(sum(es.score::numeric / 5 * sc.weight), 2)     as total_score,
    round(avg(es.score::numeric), 2)                     as average_raw_score
from public.submissions s
left join public.evaluation_scores es on es.submission_id = s.submission_id
left join public.scoring_criteria  sc on sc.criterion_id  = es.criterion_id
left join public.problem_statements ps on ps.statement_id = s.detected_problem_statement_id
group by
    s.submission_id, s.project_id, s.team_name, s.processing_status,
    s.detected_problem_statement_id, ps.title, s.detection_confidence;

comment on view public.submission_leaderboard is
    'Weighted 0-100 total per submission. Backs the not-yet-implemented '
    'GET /projects/{id}/leaderboard endpoint.';

commit;


-- ============================================================================
-- POST-INSTALL
-- ----------------------------------------------------------------------------
-- Sign in through the app once to create your 'pending' user row, then
-- approve yourself:
--
--   update public.users
--      set access_status = 'approved'
--    where email = 'you@example.com';
--
-- See docs/SETUP.md for the full first-run walkthrough.
-- ============================================================================
