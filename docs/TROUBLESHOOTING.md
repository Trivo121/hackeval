# Troubleshooting

Diagnosing HackEval when the pipeline stalls or produces wrong results.

The progress UI cannot be trusted — `Processing.js` animates a timer rather than
polling the backend — so **the database is the source of truth**. Nearly every
answer here comes from one query against `processing_jobs`.

- [First: where is it stuck?](#first-where-is-it-stuck)
- [Startup failures](#startup-failures)
- [Authentication and access](#authentication-and-access)
- [Drive scanning](#drive-scanning)
- [Extraction](#extraction)
- [Embedding and categorisation](#embedding-and-categorisation)
- [Grading](#grading)
- [Recovery actions](#recovery-actions)

---

## First: where is it stuck?

Run this before anything else. It shows every submission in a project with the
state of each pipeline stage:

```sql
select s.team_name,
       s.processing_status                        as submission,
       j.job_type,
       j.status                                   as job,
       j.retry_count || '/' || j.max_retries      as retries,
       left(coalesce(j.error_message, ''), 80)    as error
  from public.submissions s
  left join public.processing_jobs j using (submission_id)
 where s.project_id = '<project_id>'
 order by s.team_name,
          array_position(array['pdf_extraction','embedding','evaluation'], j.job_type);
```

Read it like this:

| What you see | Stage reached | Go to |
| :--- | :--- | :--- |
| No submission rows at all | Ingestion never ran | [Drive scanning](#drive-scanning) |
| `pending`, no job rows | Never queued | [Nothing is processing](#nothing-is-processing) |
| `pdf_extraction` stuck `queued` | No extraction worker | [Nothing is processing](#nothing-is-processing) |
| `pdf_extraction` `failed` | Fetch or parse failed | [Extraction](#extraction) |
| `embedding` stuck `queued` | No embedding worker, or Qdrant down | [Embedding](#embedding-and-categorisation) |
| All `embedding` `completed`, no `evaluation` rows | Fan-in never fired | [Categorisation never runs](#categorisation-never-runs) |
| `evaluation` stuck `queued` | **No worker on the `evaluation` queue** | [Grading](#grading) |
| `evaluation` `completed`, every score is 3 | Judge unreachable | [Every score is 3](#every-score-is-3) |

### Check the queues directly

```powershell
docker exec hackeval_redis redis-cli llen extraction
```

```powershell
docker exec hackeval_redis redis-cli llen embedding
```

```powershell
docker exec hackeval_redis redis-cli llen evaluation
```

A non-zero length that never falls means nothing is consuming that queue. Also
useful:

```powershell
celery -A app.celery_app inspect active_queues
```

If `evaluation` is absent from that output, you have found the single most
common cause of a stalled pipeline.

---

## Startup failures

### `RuntimeError: SUPABASE_ANON_KEY is invalid or mismatched. Expected role 'anon', got 'service_role'.`

The two Supabase keys are swapped. This check exists precisely to catch it —
running with them reversed would silently disable Row Level Security on every
request.

Fix in `backend/.env`: the `anon` `public` key goes in `SUPABASE_ANON_KEY`, the
`service_role` `secret` key in `SUPABASE_SERVICE_KEY`.

### `RuntimeError: ... Expected role 'anon', got 'decoding_failed'.`

The value is not a JWT. Usually a truncated paste, or the project *URL* pasted
into a key field. Keys are three dot-separated base64 segments beginning
`eyJ`.

### `RuntimeError: SUPABASE_URL environment variable is missing or empty.`

No `.env`, or uvicorn started from the wrong directory. `python-dotenv` loads
relative to the working directory — run from `backend/`.

### API starts but logs `[Qdrant] Failed to initialize Qdrant client`

Qdrant is not reachable at `QDRANT_URL`. The API still serves — only embedding
breaks. Start it:

```powershell
docker run -d -p 6333:6333 -v hackeval_qdrant:/qdrant/storage --name hackeval_qdrant qdrant/qdrant
```

Note that `backend/docker-compose.yml` does **not** include a Qdrant service.

### `ModuleNotFoundError: No module named 'fitz'`

PyMuPDF is missing: `pip install pymupdf`. The package installs as `pymupdf`
but imports as `fitz`.

### Worker exits immediately, or hangs loading a model

Almost always the pool. Use `-P solo` — PyTorch, SentenceTransformers and
EasyOCR hold non-fork-safe state and `prefork` can deadlock or double-load.

---

## Authentication and access

### Every request returns `403 "User account is pending approval"`

Working as designed. Signing in creates a `pending` row and nothing in the
product promotes it:

```sql
update public.users set access_status = 'approved' where email = 'you@example.com';
```

Takes effect on the next request — `require_approved_user` re-reads the column
every time, so no sign-out is needed.

### Signing in lands on the pending screen even though the user is approved

The SPA **fails closed**: if `POST /auth/sync` throws, it routes to `pending`
regardless of the real status. So this usually means the sync call failed, not
that approval is missing.

Check the browser console for the sync error and confirm `REACT_APP_API_URL`
points at a running backend. The fallback in `services/api.js` is port **8001**,
which matches nothing else in the project — a missing variable looks exactly
like a dead backend.

### `401 "Invalid token format"`

The `Authorization` header lacks the literal `Bearer ` prefix. If you are
calling the API by hand, the token is the `access_token` from the Supabase
session, not the refresh token or the anon key.

### Login redirects to a blank page or the wrong host

Check **Supabase → Authentication → URL Configuration → Site URL**. For local
development it must be `http://localhost:3000`. The app passes
`redirectTo: window.location.origin`, which Supabase validates against that
setting.

---

## Drive scanning

### Scan reports `total_files: 0` for a folder that has PDFs

Three distinct causes produce this identical response, because the Drive error
is logged server-side and swallowed:

1. **`GOOGLE_API_KEY` is not set.** The most common cause, because the variable
   is absent from `.env.example` in released versions. Check the API log for
   `ERROR: GOOGLE_API_KEY is not set`.
2. **The folder is not link-shared.** An API key carries no user identity, so a
   private folder is simply invisible. Set *Anyone with the link → Viewer*.
3. **The Drive API is not enabled** on the Google Cloud project, or the key is
   restricted to other APIs.

The server log distinguishes them — look for `Drive API Status:` and the
following `Drive API Error:` line.

### Only some PDFs were registered

- **Non-PDF files are excluded by design.** The query filters
  `mimeType = 'application/pdf'`; a `.pptx` or a Google Slides document is not
  picked up. Teams must export to PDF.
- **Files in sub-folders are excluded.** The query matches direct parents only.
- **Over 1000 files are silently truncated.** `pageSize=1000` with no
  pagination loop. There is no error for this — check `total_found` against what
  you expect.

### Team names are wrong

They are derived from filenames: strip `.pdf`, then replace `_` and `-` with
spaces. `TeamAlpha_submission.pdf` becomes `TeamAlpha submission`. Rename the
files in Drive and re-scan, or update `team_name` directly:

```sql
update public.submissions set team_name = 'Team Alpha' where submission_id = '<id>';
```

### Re-scanning does not pick up new files

It should — the upsert keys on `drive_file_id`. Confirm `start-scan` is being
called against the project (not `scan-drive`, which is a read-only preview that
writes nothing).

---

## Extraction

### Nothing is processing

Submissions sit at `pending` with no job rows, or jobs sit at `queued`.

1. **Is a worker running, and on the right queue?**
   ```powershell
   celery -A app.celery_app inspect active_queues
   ```
2. **Is the broker reachable?** Both the API and the worker must agree on
   `CELERY_BROKER_URL` — `redis://localhost:6379/0` outside Docker,
   `redis://redis:6379/0` inside.
3. **Were the tasks enqueued at all?** `start-processing` only picks up
   submissions in `pending`. For `completed` or `failed` ones, use
   `reset-submissions`.

### `pdf_extraction` failed with "Failed to download PDF from Drive"

The file was listed but could not be fetched. Usually the file's own sharing is
narrower than the folder's, or it was deleted between scan and processing. The
download has a 120-second timeout, so a very large PDF on a slow link can also
hit it.

### Submission is `failed` with slides = 0

PyMuPDF could not open the file, or it has zero pages. Check the worker log for
`PyMuPDF failed to open PDF`. Confirm the file is a real PDF:

```powershell
python -c "import fitz; d = fitz.open('deck.pdf'); print(len(d))"
```

### Extraction is extremely slow

The EasyOCR fallback is running, which means pages have no selectable text —
typically a deck exported as images, or a scan. OCR costs seconds per page with
a 240-second ceiling, versus milliseconds for native text.

Confirm:

```sql
select slide_number,
       text_content is not null      as native_text,
       images_ocr_text is not null   as used_ocr
  from public.submission_slides
 where submission_id = '<id>'
 order by slide_number;
```

A column of `used_ocr = true` explains the time. The first OCR page in a worker
also downloads ~100 MB of model weights.

### Worker killed during extraction (OOM)

OCR holds rendered bitmaps. The thread pool is capped at 2 for this reason, but
large pages can still exhaust a small container. Give the extraction worker more
memory, or run it with no other queues attached.

---

## Embedding and categorisation

### `embedding` jobs stuck at `queued`

Either no worker consumes the `embedding` queue, or Qdrant is unreachable — the
task retries with a 5-second backoff and logs
`[WorkflowB] Qdrant Client not available.`

### Slides stay `qdrant_indexed = false`

```sql
select count(*) filter (where qdrant_indexed)     as indexed,
       count(*) filter (where not qdrant_indexed) as pending
  from public.submission_slides
 where submission_id = '<id>';
```

If `pending` never falls, check the worker log for the upsert error. On Qdrant
Cloud, a missing payload index causes filtered queries to fail — the API creates
them at startup, so confirm the API booted against the same Qdrant instance the
worker uses.

### Categorisation never runs

The classic stall. Stage 4 is gated behind a fan-in check that requires **every**
non-failed submission in the project to have at least one slide. The check
`break`s on the first submission that does not, so one stuck submission blocks
the whole project indefinitely.

Find the blockers:

```sql
select s.submission_id, s.team_name, s.processing_status
  from public.submissions s
 where s.project_id = '<project_id>'
   and s.processing_status <> 'failed'
   and not exists (
       select 1 from public.submission_slides sl
        where sl.submission_id = s.submission_id
   );
```

Any row returned is holding up categorisation. Either push it through:

```http
POST /projects/{project_id}/recover-stuck
```

or mark it failed so the check skips it:

```sql
update public.submissions set processing_status = 'failed' where submission_id = '<id>';
```

Then re-trigger categorisation from a Python shell in `backend/`:

```python
from app.services.embedding_service import auto_categorize_project_task
auto_categorize_project_task.delay("<project_id>")
```

### Everything is uncategorised (`detected_problem_statement_id` is NULL)

Check the confidences first:

```sql
select team_name, detection_confidence, detected_problem_statement_id
  from public.submissions
 where project_id = '<project_id>'
 order by detection_confidence desc nulls last;
```

- **Confidences present but all below 0.45** — the threshold rejected them. Decks
  genuinely may not match any track. The threshold is a constant,
  `SIMILARITY_THRESHOLD`, in `embedding_service.py`.
- **All confidences NULL** — no problem-statement vectors were found. Either the
  project has no problem statements, or their embedding failed at creation
  (`services/projects.py` logs and continues on failure, so the project exists
  without them):

  ```sql
  select statement_id, title, qdrant_indexed from public.problem_statements
   where project_id = '<project_id>';
  ```

  `qdrant_indexed = false` means the vectors were never written. The log line is
  `[Project Create] Embedding workflow failed:`.

---

## Grading

### `evaluation` jobs stuck at `queued`

**Check this first — it is the most common failure in the whole system.** The
worker command in both the README and `docker-compose.yml` is:

```
-Q extraction,embedding
```

The `evaluation` queue has no consumer, so grading tasks accumulate in Redis and
submissions stay in `processing` forever. Start a worker that consumes it:

```powershell
celery -A app.celery_app worker --loglevel=info -Q extraction,embedding,evaluation -P solo
```

The queued tasks are still in Redis and will drain once a consumer appears.

### Every score is 3

The judge is unreachable. `evaluate_with_prometheus` catches every exception and
returns `score=3` with the error text as feedback — then writes it exactly like
a real grade.

Confirm:

```sql
select s.team_name, sc.criterion_name, es.score, left(es.feedback, 120) as feedback
  from public.evaluation_scores es
  join public.submissions s       using (submission_id)
  join public.scoring_criteria sc using (criterion_id)
 where es.feedback like 'Evaluation failed due to server error%';
```

Any rows returned are **not real judgements**. Causes:

1. **`PROMETHEUS_URL` points at the API's own port.** The default is
   `http://localhost:8000/v1`, which is where uvicorn usually runs. The call
   hits FastAPI, gets a 404, and falls through to the default.
2. **No vLLM instance is running.**
3. **Timeout.** The client allows 120 s; a loaded or undersized GPU exceeds it.

Test the endpoint directly:

```powershell
curl "$env:PROMETHEUS_URL/models"
```

Delete the placeholder rows and re-run once the judge is up:

```sql
delete from public.evaluation_scores
 where feedback like 'Evaluation failed due to server error%';
```

### Submission completed but has no scores

The project has no scoring criteria. `evaluate_submission_task` logs
`No scoring criteria for project ...`, marks the submission `completed` and
returns.

```sql
select criterion_name, weight from public.scoring_criteria where project_id = '<project_id>';
```

Empty means the criteria insert failed at creation — `services/projects.py` logs
and continues, so the project was created without them. Insert them manually
(weights summing to 100) and re-run grading.

### Duplicate scores for the same criterion

A Celery retry re-ran the task, and the insert is a plain `INSERT` with no
uniqueness. Find them:

```sql
select submission_id, criterion_id, count(*)
  from public.evaluation_scores
 group by submission_id, criterion_id
having count(*) > 1;
```

Keep the newest of each:

```sql
delete from public.evaluation_scores a
 using public.evaluation_scores b
 where a.submission_id = b.submission_id
   and a.criterion_id  = b.criterion_id
   and a.created_at    < b.created_at;
```

Then apply the unique constraint from `db/schema.sql` **and** switch the code to
an upsert. Applying the constraint alone turns retries into hard failures.

Note that `reset-submissions` does **not** clear scores, so a re-run appends a
second set alongside the first.

### Feedback is generic or ignores the rubric

Expected, and it is the known weak point. The judge receives only
`criterion_name` interpolated into a generic scaffold
(`Score 1: Very poor {name} … Score 5: Excellent and outstanding {name}`).

The criterion `description` — which the Groq parser is explicitly asked to
produce at ≥80 characters — is dropped at the API boundary and never reaches the
database, let alone the prompt. Wiring it through is the highest-leverage change
available to grading quality. [KNOWN_GAPS.md](KNOWN_GAPS.md) #5.

Also check the deck actually extracted: the judge sees slide text truncated to
20 000 characters, and an empty extraction becomes the literal string
`"No content could be extracted from this submission."`

---

## Recovery actions

### Re-queue stuck submissions

```http
POST /projects/{project_id}/recover-stuck
```

Resets submissions in `processing` with `updated_at` older than 30 minutes back
to `pending` and re-queues extraction. Nothing schedules this — it runs only
when called.

### Full reprocess

```http
POST /projects/{project_id}/reset-submissions
POST /projects/{project_id}/start-processing
```

Deletes all slides and job rows, resets submissions to `pending`, and re-queues.

> **What it does not do:** it leaves `evaluation_scores` in place and does not
> remove Qdrant points. Because new extraction mints new `slide_id`s, the old
> vectors are orphaned. Clear scores first if you want a clean grade:
> ```sql
> delete from public.evaluation_scores
>  where submission_id in (
>      select submission_id from public.submissions where project_id = '<project_id>'
>  );
> ```

### Re-run one stage for one submission

From a Python shell in `backend/` with the venv active:

```python
from app.services.pdf_processor import process_submission_task
from app.services.embedding_service import embed_submission_slides_task, auto_categorize_project_task
from app.services.evaluation_service import evaluate_submission_task

process_submission_task.delay("<submission_id>", "<project_id>")
embed_submission_slides_task.delay("<submission_id>")
auto_categorize_project_task.delay("<project_id>")
evaluate_submission_task.delay("<submission_id>")
```

### Rebuild Qdrant

```sql
update public.submission_slides  set qdrant_indexed = false, qdrant_indexed_at = null;
update public.problem_statements set qdrant_indexed = false, qdrant_indexed_at = null;
```

Then re-run embedding per submission. Point ids are Postgres row ids, so every
upsert is idempotent and a rebuild cannot duplicate vectors.

### Reading the logs

Workers mix `print()` and `logger` output, so levels are unreliable. The strings
worth grepping:

| Marker | Stage |
| :--- | :--- |
| `[Step1/Fetch]` | Drive download |
| `[Step2/Extract]` | PyMuPDF / EasyOCR |
| `[WorkflowA]` | Problem-statement embedding |
| `[WorkflowB]` | Slide embedding |
| `[AutoCat]` | Categorisation |
| `[EvaluationService]` | Grading |
| `[Scan]` | Drive ingestion |

---

## Still stuck?

Open an issue with: the `processing_jobs` query output from the top of this
page, the worker log around the failure, and which of the queues
`inspect active_queues` reports. Those three together identify nearly every
problem in one pass.
