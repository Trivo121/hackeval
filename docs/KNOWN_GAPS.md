# Known Gaps

Verified divergences between what HackEval is documented to do and what the code
on `main` actually does.

Everything here was confirmed by reading the source, not inferred from issues or
guessed at. Each entry names the file, explains the user-visible consequence,
and sketches a fix.

**The numbers are stable identifiers, not a ranking** — other documents link to
them. Entries are grouped by severity.

| | |
| :--- | :--- |
| **Critical** | [#9](#9-the-evaluation-queue-has-no-consumer) · [#1](#1-a-failed-judge-writes-a-fabricated-score) |
| **High** | [#5](#5-criterion-descriptions-are-generated-then-discarded) · [#3](#3-grading-retries-duplicate-scores) · [#2](#2-the-leaderboard-does-not-exist-end-to-end) |
| **Medium** | [#7](#7-the-progress-screen-is-simulated) · [#10](#10-categorisation-can-stall-forever-on-one-submission) · [#4](#4-model-inference-on-the-request-path) · [#6](#6-required-request-fields-that-are-silently-discarded) · [#8](#8-n1-query-in-project-details) · [#11](#11-drive-listing-truncates-at-1000-files) |
| **Low / hygiene** | [#12](#12-docling-is-a-declared-dependency-that-is-never-imported) · [#13](#13-hardcoded-windows-path-as-a-default) · [#14](#14-wildcard-cors-with-credentials) · [#15](#15-inconsistent-logging) · [#16](#16-stray-files) · [#17](#17-no-tests) · [#18](#18-stored-but-unused-feature-flags) |

---

## Critical

### #9 · The `evaluation` queue has no consumer

**Where:** `backend/docker-compose.yml`, `README.md`

`app/celery_app.py` routes `evaluate_submission_task` to a queue named
`evaluation`. Every documented way of starting a worker consumes only two
queues:

```
celery -A app.celery_app worker --loglevel=info -Q extraction,embedding -P solo
```

**Consequence.** Extraction and embedding work. Categorisation works.
Submissions reach `processing`. Then every grading task sits in Redis
unconsumed, forever, and no submission ever reaches `completed`. The system
looks healthy — workers are running, no errors are logged — and produces no
scores at all. For a new contributor following the README, the pipeline simply
stops two-thirds of the way through with no diagnostic.

**Fix.** Add the queue in both places:

```
-Q extraction,embedding,evaluation
```

Queued tasks already in Redis drain as soon as a consumer appears. A guard
against regressions would be a startup check that warns when a routed queue has
no worker.

---

### #1 · A failed judge writes a fabricated score

**Where:** `backend/app/services/evaluation_service.py` — `evaluate_with_prometheus`

```python
except Exception as e:
    logger.error(f"vLLM API Error: {e}")
    return {"score": 3, "feedback": f"Evaluation failed due to server error: {e}", "raw": ""}
```

Every failure — connection refused, timeout, 404, malformed response —
returns a mid-range score of **3**. The caller cannot distinguish it from a real
grade, writes it to `evaluation_scores`, marks the job `completed` and promotes
the submission to `completed`.

**Consequence.** A misconfigured or down judge produces a complete,
plausible-looking set of grades that are entirely fictional. This is worse than
failing: a visible failure gets fixed, whereas a leaderboard of 3s looks like a
tightly-clustered field. It compounds with the default `PROMETHEUS_URL` of
`http://localhost:8000/v1`, which is where uvicorn usually runs — so the
out-of-the-box configuration *reliably* produces fake scores.

Affected rows are identifiable, which is the one saving grace:

```sql
select * from public.evaluation_scores
 where feedback like 'Evaluation failed due to server error%';
```

**Fix.** Raise instead of defaulting, and let the task's existing
`self.retry(countdown=30)` handle it. On exhaustion, mark the job `failed` and
leave the criterion unscored. A nullable `score` with an `error` column
distinguishes "not graded" from "graded badly". Also change the default
`PROMETHEUS_URL` to a port that is not the API's own.

---

## High

### #5 · Criterion descriptions are generated, then discarded

**Where:** `backend/app/schemas.py`, `backend/app/services/projects.py`,
`backend/app/services/evaluation_service.py`

The chain breaks in three places:

1. `POST /projects/parse-rubric` prompts Groq for a description of **at least 80
   characters** per criterion, and the SPA sends it in the create payload.
2. `ScoringCriterionRequest` declares only `name` and `weight`, so Pydantic
   silently drops `description`.
3. `create_project_in_db` builds its insert from
   `{project_id, criterion_name, weight}` anyway.

Meanwhile the judge receives only the criterion *name*, interpolated into a
generic scaffold:

```
Score 1: Very poor {criterion_name}.
...
Score 5: Excellent and outstanding {criterion_name}.
```

**Consequence.** The most informative part of the rubric — the text actually
describing what a criterion measures — is generated, paid for, and thrown away.
The judge grades "Technical Depth" with no idea what this hackathon means by it.
This is the largest single lever on grading quality in the codebase.

**Fix.** Add `description` to `ScoringCriterionRequest`, persist it, and use it
as the rubric body in `build_prometheus_prompt`. Prometheus's absolute-grading
format expects exactly this — a real rubric description per score level is
better still.

---

### #3 · Grading retries duplicate scores

**Where:** `backend/app/services/evaluation_service.py`

Scores are written with a plain `INSERT` and no uniqueness constraint on
`(submission_id, criterion_id)`. The task carries `max_retries=3`, so any
mid-run failure appends a second partial set of scores.

`POST /projects/{id}/reset-submissions` compounds it: it deletes slides and job
rows but **leaves `evaluation_scores` untouched**, so a re-run adds a complete
second set alongside the first.

**Consequence.** Weighted totals silently double-count. Find duplicates:

```sql
select submission_id, criterion_id, count(*)
  from public.evaluation_scores
 group by submission_id, criterion_id having count(*) > 1;
```

**Fix.** `db/schema.sql` already contains the unique constraint — but apply it
**with** the code change to upsert on `(submission_id, criterion_id)`, or
retries become hard failures instead of double-writes. Also have
`reset-submissions` clear scores, or document that it does not.

---

### #2 · The leaderboard does not exist end to end

**Where:** `frontend/src/pages/Leaderboard.js`, `backend/app/routes/projects.py`

`Leaderboard.js` is 630 lines — search, sorting, podium view, expandable score
breakdowns. It is:

- **never imported** by `App.js`, so it cannot be reached; and
- fetching `GET /projects/{projectId}/leaderboard`, which **does not exist** in
  the backend.

**Consequence.** The headline feature — ranked results — is absent, and because
the page is unreachable the missing endpoint produces no visible error. The
landing page advertises "Live Leaderboard".

**Fix.** Implement the endpoint returning `{ project, leaderboard[] }`, then
wire the page into the router. `db/schema.sql` ships a `submission_leaderboard`
view that computes the weighted 0–100 total, so the handler is a thin read over
one relation.

---

## Medium

### #7 · The progress screen is simulated

**Where:** `frontend/src/pages/Processing.js`

```js
// --- SIMULATION LOGIC ---
const newProgress = prev + (Math.random() * 1.5);
```

The progress bar, the stage transitions, the log lines and the statistics are
all generated client-side from a `setInterval`. The page calls no API, and
fires `onComplete()` when the fake counter reaches 100.

`GET /projects/{id}/embedding-progress` exists, works, and is called by nothing.

**Consequence.** Users are shown fabricated progress and told the run finished
when it may not have started. Contributors debugging a stall will trust the bar
over the database.

**Fix.** Poll `/embedding-progress` on an interval and drive the UI from
`total_submissions`, `extraction_complete`, `embedding_complete` and
`categorization_complete`. Note that endpoint's own caveats
([API_REFERENCE.md](API_REFERENCE.md#get-projectsproject_idembedding-progress)) —
failed submissions count as extracted, and its ETA ignores grading.

---

### #10 · Categorisation can stall forever on one submission

**Where:** `backend/app/services/embedding_service.py` —
`_check_all_indexed_and_trigger_categorize`

Stage 4 is gated behind a fan-in check that requires every non-failed submission
in the project to have at least one slide. The loop `break`s on the first one
that does not.

**Consequence.** One submission stuck between `pending` and extraction blocks
categorisation — and therefore grading — for the *entire project*, with no
timeout and no diagnostic. `recover-stuck` is the remedy, but nothing schedules
it.

There is a second, milder problem in the same function: it runs after *every*
submission finishes embedding, so concurrent workers can each observe "all
ready" and enqueue `auto_categorize_project_task` more than once. Idempotent
writes make that survivable but wasteful.

**Fix.** Replace the DB-polled fan-in with a Celery `chord`, or add a
`last_progress_at` watchdog that proceeds without stalled submissions after a
deadline. For the race, take an advisory lock or a `projects.categorized_at`
guard before enqueueing.

---

### #4 · Model inference on the request path

**Where:** `backend/app/services/projects.py`

`create_project_in_db` calls `embed_problem_statements()` directly, which calls
`get_model()` and loads `all-MiniLM-L6-v2` into the **API** process.

**Consequence.** The first project creation after a restart blocks on a ~90 MB
model load, and every API instance carries the model in memory for the life of
the process — defeating the stated goal that only workers touch ML. On a small
instance this is the difference between a 200 ms and a multi-second response,
and it breaks the clean separation the rest of the architecture maintains.

**Fix.** Make it a Celery task on the `embedding` queue, as slide embedding
already is. The `qdrant_indexed` flags on `problem_statements` already exist to
track it asynchronously.

---

### #6 · Required request fields that are silently discarded

**Where:** `backend/app/schemas.py`, `backend/app/services/projects.py`

`ProjectCreateRequest` declares `track_mode` as **required** and accepts
`description` and `theme_desc`. None of the three appears in the insert payload.
The SPA additionally sends `max_score`, which no schema declares at all.

**Consequence.** A caller must supply `track_mode` for the request to validate,
and it then has no effect. A project description typed by the organiser is
accepted and vanishes. Theme-mode projects lose the theme text that defines
them, so theme mode is effectively unimplemented.

**Fix.** Either persist them — add the columns and include them in the insert —
or remove them from the schema. The current state is the worst of both: the API
contract promises something the system does not keep.

---

### #8 · N+1 query in project details

**Where:** `backend/app/routes/projects.py` — `get_project_details`

```python
for sub in submissions:
    slides_res = await db_client.table("submission_slides") \
        .select("slide_id", count="exact") \
        .eq("submission_id", sub["submission_id"]).execute()
```

One count query per submission, serially awaited.

**Consequence.** A 300-submission project issues 301 round trips to Supabase on
every page load. This is the endpoint that will degrade first at real event
scale.

**Fix.** A single grouped query, or a view exposing `slide_count` per
submission — the same approach `submission_leaderboard` takes in
`db/schema.sql`.

---

### #11 · Drive listing truncates at 1000 files

**Where:** `backend/app/services/google_drive.py` — `list_files_in_folder`

`pageSize=1000` with no `pageToken` loop.

**Consequence.** Folders with more than 1000 PDFs are silently truncated.
Submissions go missing with no error anywhere — `total_found` just reports a
number smaller than reality.

**Fix.** Loop on `nextPageToken` until exhausted.

---

## Low / hygiene

### #12 · `docling` is a declared dependency that is never imported

`backend/requirements.txt` lists `docling`, a large package pulling its own ML
stack. Nothing imports it: `backend/app/services/docling_extractor.py` uses
PyMuPDF and EasyOCR. The README's tech stack lists "PyMuPDF + EasyOCR +
Docling".

**Consequence.** Install time and image size for nothing, and a filename that
misleads every reader about how extraction works.

**Fix.** Drop the dependency, rename the module to `pdf_extractor.py`, and
correct the README. Or actually adopt Docling for table extraction, which is
what it is good at.

---

### #13 · Hardcoded Windows path as a default

`backend/app/main.py`:

```python
os.environ.setdefault("HF_HOME", "D:/hf_cache")
```

On Linux, macOS, or Windows without a `D:` drive, the cache lands somewhere
unintended or fails. `setdefault` means an explicit value wins, so it is easily
worked around — but the default should not assume one developer's drive letter.

**Fix.** Default to the platform cache directory, or omit it and let HuggingFace
decide.

---

### #14 · Wildcard CORS with credentials

`backend/app/main.py` sets `allow_origins=["*"]` together with
`allow_credentials=True`. Browsers reject that combination for
credential-bearing requests, so it is partly self-defeating, but the header is
wrong and the inline comment already says it should be pinned.

**Fix.** Read allowed origins from the environment.

---

### #15 · Inconsistent logging

`pdf_processor.py` and `google_drive.py` use `print()`, including decorative
banner lines and emoji; `embedding_service.py` and `evaluation_service.py` use
`logger`. Under a process manager the `print()` output has no level, no
timestamp and no structure.

**Fix.** Standardise on `logging` with a configured formatter.

---

### #16 · Stray files

| Path | Issue |
| :--- | :--- |
| `GRPO/main.py` | 7 bytes, effectively empty. Added by an "Add files via upload" commit; nothing references it |
| `backend/trigger_test.py` | Dev scratch script with a **hardcoded submission UUID** from someone's database. Not a test despite the name |

**Fix.** Delete `GRPO/`. Either delete `trigger_test.py` or move it to
`backend/scripts/` taking the id as an argument.

---

### #17 · No tests

There are no test files anywhere in the repository. CI runs `ruff` with a
narrow rule set (`E9,F63,F7,F82`), `compileall`, and a frontend production
build — valuable as a syntax gate, but it cannot catch any of the gaps above.

The CI workflow notes that runtime dependencies are deliberately not installed
because they are multi-gigabyte, so even import-level testing is absent.

**Fix.** The highest-value first targets need no heavy dependencies:
`_parse_team_name`, the complexity-score formula, the `[RESULT]` parser, the
weights-sum validation, and the Drive URL regex are all pure functions.

---

### #18 · Stored but unused feature flags

| Field | State |
| :--- | :--- |
| `projects.auto_categorization_enabled` | Stored; stage 4 never reads it, so categorisation always runs |
| `projects.plagiarism_detection_enabled` | Stored; no plagiarism stage exists |
| `projects.submission_deadline` | Stored; never enforced anywhere |
| `submission_slides.complexity_score` | Computed, stored, indexed into Qdrant; nothing consumes it |
| `submission_slides.embedding_model` / `embedding_version` | Written; nothing reads them |

Not bugs — the last two are sensible forward-looking columns — but the two
booleans are surfaced in the UI as toggles that do nothing, which is a
functional gap.

---

## Also worth knowing

Not defects, but they surprise people:

- **`backend/docker-compose.yml` has no Qdrant service**, despite the README
  listing Docker as the way to run "Redis and Qdrant". Run it separately.
- **`frontend/src/services/api.js` falls back to port 8001** while everything
  else uses 8000. Always set `REACT_APP_API_URL`.
- **`submissions.drive_file_id` is globally unique**, not per project, so the
  same Drive file cannot be submitted to two projects.
- **`processing_status` has no `extracted` state** — a DB `CHECK` constraint
  allows only `pending|queued|processing|completed|failed`, so submissions sit
  in `processing` from extraction until grading completes.
- **`GOOGLE_API_KEY` was missing from `.env.example`** in released versions. A
  missing key makes every folder scan return zero files with no error.

---

## Contributing a fix

Several of these are well-scoped first issues — **#9** and **#13** are
one-liners, **#11** and **#15** are mechanical, **#17** needs no heavy
dependencies, and **#5** and **#2** are self-contained features with real user
impact.

Please reference the gap number in the PR title, e.g.
`fix(#9): consume the evaluation queue in compose and docs`.

See [CONTRIBUTING.md](../CONTRIBUTING.md) for branch naming and commit
conventions.
