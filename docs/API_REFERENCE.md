# API Reference

Every endpoint the FastAPI service exposes, as implemented in
`backend/app/routes/`.

Interactive Swagger UI is served at `http://localhost:8000/docs` when the API is
running — but it is generated from decorators and Pydantic models only, so it
omits the actual response shapes of handlers that return bare dicts. This
document records what the handlers really return.

- [Conventions](#conventions)
- [Authentication](#authentication)
- [Health](#health)
- [Auth endpoints](#auth-endpoints)
- [Project endpoints](#project-endpoints)
- [Submission endpoints](#submission-endpoints)
- [Operational endpoints](#operational-endpoints)
- [Endpoints the frontend expects but which do not exist](#endpoints-the-frontend-expects-but-which-do-not-exist)
- [Typical call sequence](#typical-call-sequence)

---

## Conventions

**Base URL** — `http://localhost:8000` in development. The SPA reads
`REACT_APP_API_URL`.

**Content type** — `application/json` throughout.

**Errors** — FastAPI's standard shape:

```json
{ "detail": "Project not found or access denied." }
```

| Status | When |
| :--- | :--- |
| `400` | Validation failed — duplicate project name, weights not summing to 100, malformed Drive URL |
| `401` | Missing, malformed or rejected token |
| `403` | Token valid but `access_status != 'approved'`, or the caller does not own the resource |
| `404` | Resource absent, **or** present but owned by someone else |
| `500` | Unhandled error, or a missing server-side configuration key |

`404` and `403` are not used consistently for ownership failures. Most project
handlers return `404 "Project not found or access denied."` — deliberately
ambiguous, so a caller cannot probe for the existence of other users' projects.
`GET /submissions/{id}/slides` instead returns an explicit `403`.

**Trailing-slash and casing** are exact; there is no redirect middleware.

---

## Authentication

All endpoints except `GET /` require:

```
Authorization: Bearer <supabase_access_token>
```

The token is the `access_token` from the Supabase JS session. Two dependency
levels guard the routes:

| Dependency | Checks | Used by |
| :--- | :--- | :--- |
| `get_current_user` | Token is valid (verified remotely via `auth.get_user`) | `POST /auth/sync` only |
| `require_approved_user` | Valid **and** `users.access_status == 'approved'` | Everything else |

`require_approved_user` re-reads `access_status` from the database on **every
request**. There is no caching, so revoking a user takes effect immediately.

> `POST /auth/sync` deliberately sits at the weaker level: it is the call that
> *creates* the `pending` row, so requiring approval would make approval
> unreachable.

A request from a signed-in but unapproved user gets:

```
HTTP/1.1 403 Forbidden
{ "detail": "User account is pending approval" }
```

---

## Health

### `GET /`

No authentication. Liveness only — it does not check Postgres, Redis or Qdrant.

```json
{ "status": "ok", "message": "Backend is running" }
```

---

## Auth endpoints

### `POST /auth/sync`

Called by the SPA immediately after the OAuth redirect. Creates or refreshes the
caller's row in `public.users` and returns their profile including
`access_status`, which the SPA uses to decide between the homepage and the
pending screen.

**Auth:** `get_current_user` · **Body:** none

**200:**

```json
{
  "user_id": "8f14e45f-ceea-467a-9f1b-2c8d5e4f1a20",
  "email": "organiser@example.com",
  "full_name": "Alex Organiser",
  "avatar_url": "https://lh3.googleusercontent.com/a/...",
  "access_status": "pending",
  "google_sub": "100429384756102938475"
}
```

Idempotent: upserts on `user_id` and carries any existing `access_status`
forward, so re-syncing never downgrades an approved user.

`500 "Failed to sync user to database"` if the upsert fails.

---

### `PUT /auth/profile`

**Auth:** `require_approved_user`

**Body** — both fields optional; only the keys present are written
(`exclude_unset=True`):

```json
{ "full_name": "Alex O.", "avatar_url": "https://example.com/me.png" }
```

**200:** the updated `UserResponse`.
**404:** `"User not found or update failed"` — also what an empty body returns,
since no-op updates produce no rows.

---

## Project endpoints

### `GET /projects`

Projects owned by the caller, newest first.

**Auth:** `require_approved_user`

```json
{
  "projects": [
    {
      "project_id": "3f2b...",
      "project_name": "Hack the North 2026",
      "owner_user_id": "8f14...",
      "drive_folder_id": "1AbCdEfG...",
      "drive_folder_url": "https://drive.google.com/drive/folders/1AbCdEfG...",
      "status": "active",
      "submission_deadline": null,
      "auto_categorization_enabled": true,
      "plagiarism_detection_enabled": true,
      "created_at": "2026-11-02T09:14:22.108Z",
      "updated_at": "2026-11-02T11:02:55.900Z"
    }
  ]
}
```

Returns `{"projects": []}` rather than a 404 when the caller has none.

---

### `GET /projects/{project_id}/details`

The project plus all its submissions, each annotated with a slide count.

**Auth:** `require_approved_user`

```json
{
  "project": { "project_id": "3f2b...", "project_name": "Hack the North 2026", "status": "active" },
  "submissions": [
    {
      "submission_id": "c10b...",
      "team_name": "TeamAlpha submission",
      "drive_file_id": "1XyZ...",
      "drive_file_name": "TeamAlpha_submission.pdf",
      "file_size_bytes": 2481923,
      "processing_status": "completed",
      "detected_problem_statement_id": "7d41...",
      "detection_confidence": 0.5213,
      "slide_count": 14,
      "created_at": "2026-11-02T09:20:01.442Z"
    }
  ]
}
```

**404:** `"Project not found."`

> **N+1.** `slide_count` is produced by a separate `count="exact"` query **per
> submission**, inside a Python loop. A project with 300 submissions issues 301
> queries and the endpoint becomes the slowest read in the system. It wants a
> single grouped query or a view. [KNOWN_GAPS.md](KNOWN_GAPS.md) #8.

---

### `POST /projects/create`

**Auth:** `require_approved_user`

**Body:**

```json
{
  "project_name": "Hack the North 2026",
  "description": "Autumn flagship event",
  "drive_folder_url": "https://drive.google.com/drive/folders/1AbCdEfG...",
  "track_mode": "ps",
  "theme_desc": null,
  "problem_statements": [
    { "title": "Climate resilience", "description": "Tools that help communities adapt to..." }
  ],
  "scoring_criteria": [
    { "name": "Technical Depth", "weight": 40 },
    { "name": "Real-world Impact", "weight": 35 },
    { "name": "Presentation Quality", "weight": 25 }
  ],
  "auto_categorization_enabled": true,
  "plagiarism_detection_enabled": true,
  "submission_deadline": null
}
```

| Field | Required | Persisted | Notes |
| :--- | :--- | :--- | :--- |
| `project_name` | yes | yes | Must be unique for this owner |
| `drive_folder_url` | yes | yes | Must match `drive.google.com/drive/folders/<id>` |
| `track_mode` | **yes** | **no** | Declared required, then discarded |
| `description` | no | **no** | Discarded |
| `theme_desc` | no | **no** | Discarded |
| `problem_statements[]` | no | yes | Also embedded into Qdrant synchronously |
| `scoring_criteria[].name` | no | yes | Stored as `criterion_name` |
| `scoring_criteria[].weight` | no | yes | Must sum to exactly 100 across all criteria |
| `scoring_criteria[].description` | — | **no** | Not declared on the model; Pydantic drops it |
| `auto_categorization_enabled` | no | yes | Stored, not read by stage 4 |
| `plagiarism_detection_enabled` | no | yes | Stored; no such stage exists |
| `submission_deadline` | no | yes | Stored, never enforced |

**201/200:**

```json
{
  "project_id": "3f2b...",
  "project_name": "Hack the North 2026",
  "status": "created",
  "message": "Project created. Ready to scan Drive folder."
}
```

**400** — one of:
- `"A project with the name '<name>' already exists."`
- `"Scoring criteria weights must sum to 100. Current sum: 95"`
- `"Invalid Google Drive URL. Must be a folder link."`

> **Partial-success behaviour.** The `problem_statements` and
> `scoring_criteria` inserts are each wrapped in their own `try`/`except` that
> logs and continues. A project whose criteria insert fails is still created and
> returns 200 — and then grades nothing, because stage 5 skips submissions with
> no criteria. The create path is not a transaction.

> **Blocking work.** Problem-statement embedding runs inline here, loading the
> SentenceTransformer model into the **API** process. This is the only place ML
> work sits on the request path. [KNOWN_GAPS.md](KNOWN_GAPS.md) #4.

---

### `GET /projects/scan-drive/{folder_id}`

A dry-run preview used by the create wizard to validate a folder before the
project exists. Reads Drive only; writes nothing.

**Auth:** `require_approved_user`

```json
{
  "total_files": 42,
  "files": [
    { "id": "1XyZ...", "name": "TeamAlpha_submission.pdf", "mimeType": "application/pdf", "size": "2481923" }
  ]
}
```

Returns `{"total_files": 0, "files": []}` for a folder that is missing,
private, or genuinely empty — the Drive error is logged server-side but not
surfaced, so the three cases are indistinguishable to the caller.

Takes a raw `folder_id`, not a URL. The SPA extracts it client-side.

---

### `POST /projects/parse-rubric`

Turns pasted free-text rubric prose into structured criteria using Groq's
`llama-3.1-8b-instant` at `temperature=0.1`.

**Auth:** `require_approved_user`

```json
{ "raw_text": "Projects are judged on technical depth (40%), impact (35%) and presentation (25%)..." }
```

**200 — note the shape:**

```json
{ "content": "[{\"name\": \"Technical Depth\", \"description\": \"...\", \"weight\": 40}]" }
```

`content` is the model's **raw string**, passed through unparsed. The caller
must parse it. The SPA strips Markdown fences before `JSON.parse`:

```js
const clean = data.content.replace(/```json|```/g, '').trim();
const parsed = JSON.parse(clean);
```

The prompt instructs the model to return only a JSON array with no markdown, but
the client defends against fences anyway — correctly, since nothing validates
the output server-side. A malformed response reaches the browser as a parse
error, not an API error.

The prompt also constrains: 2–7 criteria, weights summing to 100, no "Total"
row, descriptions of at least 80 characters. **Those descriptions are then
discarded** by the create endpoint — see the table above.

**500:** `"GROQ_API key not configured."` or `"Request to Groq failed: ..."`.
Upstream non-200s are passed through with Groq's own status code.

---

### `POST /projects/{project_id}/start-scan`

Enumerates the project's Drive folder and persists every PDF as a `pending`
submission. Re-runnable: upserts on `drive_file_id`, so only new files are
added.

**Auth:** `require_approved_user` · **Body:** none

```json
{
  "message": "Scan complete. 42 submission(s) stored.",
  "project_id": "3f2b...",
  "stored": 42,
  "skipped": 0,
  "total_found": 42
}
```

`skipped` counts rows whose upsert raised. `stored` counts successes — note
that an unchanged, previously-seen file counts as `stored`, not `skipped`.

**400:** `"Project has no valid Drive folder URL."`
**404:** `"Project not found or access denied."`

---

### `POST /projects/{project_id}/start-processing`

Queues stage 2 for every `pending` submission: creates or resets a
`pdf_extraction` job row, then sends a Celery task to the `extraction` queue.

**Auth:** `require_approved_user` · **Body:** none

```json
{
  "message": "Processing started for 42 submission(s).",
  "project_id": "3f2b...",
  "queued": 42
}
```

With nothing pending:

```json
{ "message": "No pending submissions to process.", "project_id": "3f2b...", "queued": 0 }
```

Returns as soon as the tasks are enqueued — it does not wait for processing.
Only `pending` submissions are picked up; to reprocess `completed` or `failed`
ones, use `reset-submissions`.

Job-row upsert failures are caught and logged per submission, and the Celery
task is still sent. A submission can therefore be processing with no job row to
track it.

---

## Submission endpoints

### `GET /submissions/{submission_id}/slides`

Extracted page content, ordered by `slide_number`.

**Auth:** `require_approved_user`, plus an explicit submission → project → owner
check.

```json
{
  "slides": [
    {
      "slide_id": "a91c...",
      "submission_id": "c10b...",
      "slide_number": 1,
      "text_content": "FloodWatch\nEarly warning for riverine communities",
      "tables_data": null,
      "images_ocr_text": null,
      "element_counts": { "text_blocks": 2, "tables": 0, "pictures": 1 },
      "complexity_score": 0.16,
      "qdrant_indexed": true,
      "embedding_model": "all-MiniLM-L6-v2"
    }
  ]
}
```

**404:** `"Submission not found."`
**403:** `"You do not have permission to access this submission's slides."`

This is the one handler that returns an explicit `403` for an ownership
failure. The code calls it out as an IDOR fix: because the path takes a
submission id and submissions carry no owner column, the handler resolves the
parent project and compares `owner_user_id` before returning anything.

---

## Operational endpoints

Neither of these is called by the SPA today. Both are reachable with a token and
are the practical recovery tools when a pipeline wedges — see
[TROUBLESHOOTING.md](TROUBLESHOOTING.md).

### `GET /projects/{project_id}/embedding-progress`

**Auth:** `require_approved_user`

```json
{
  "total_submissions": 42,
  "extraction_complete": 42,
  "embedding_complete": 40,
  "categorization_complete": 0,
  "eta_seconds": 4
}
```

| Field | Derivation |
| :--- | :--- |
| `total_submissions` | `count(submissions)` for the project |
| `extraction_complete` | submissions with `processing_status != 'pending'` |
| `embedding_complete` | `processing_jobs` rows with `job_type='embedding'` and `status='completed'` |
| `categorization_complete` | submissions with `processing_status = 'completed'` |
| `eta_seconds` | `2·(total − extracted) + 2·(total − embedded)` |

Two caveats worth knowing before building a UI on this:

- `extraction_complete` counts anything past `pending`, so a **failed**
  submission counts as extracted.
- `categorization_complete` is really "fully graded", since `completed` is only
  written by the evaluation task. It reports 0 for a project that has been
  categorised but not yet graded.
- `eta_seconds` ignores grading entirely — the only stage that takes meaningful
  time. Treat it as a placeholder.

With no submissions, returns all zeros and omits `eta_seconds`.

---

### `POST /projects/{project_id}/recover-stuck`

Finds submissions in `processing` whose `updated_at` is more than **30 minutes**
old, resets them to `pending`, and re-queues extraction.

**Auth:** `require_approved_user` · **Body:** none

```json
{ "requeued": 3, "project_id": "3f2b..." }
```

This is the manual remedy for a worker that died mid-task, and for the fan-in
stall described in [SYSTEM_DESIGN.md](SYSTEM_DESIGN.md#13-failure-modes-and-resilience).
Nothing schedules it — it only runs when someone calls it.

---

### `POST /projects/{project_id}/reset-submissions`

Full reprocess. Destructive.

**Auth:** `require_approved_user` · **Body:** none

In order, it:

1. collects every `submission_id` in the project;
2. **deletes all `submission_slides`** for them;
3. **deletes all `processing_jobs`** for them, so progress starts clean;
4. resets every submission to `pending`;
5. creates fresh `pdf_extraction` jobs and queues stage 2.

```json
{
  "message": "Reset complete. 42 submission(s) queued for re-processing.",
  "project_id": "3f2b...",
  "queued": 42
}
```

> **What survives.** `evaluation_scores` rows are **not** deleted, and Qdrant
> points are **not** removed. So a reset re-extracts and re-embeds, then —
> because `evaluation_service.py` uses a plain `INSERT` — appends a *second* set
> of scores alongside the originals. Deleting the slides also orphans their
> Qdrant points, since the new extraction mints new `slide_id`s. Reset is best
> treated as "re-run extraction", not "start over".
> [KNOWN_GAPS.md](KNOWN_GAPS.md) #3.

The SPA's "re-evaluate" button calls this and then `start-processing`
(`reEvaluate` in `services/api.js`), ignoring the reset response.

---

## Endpoints the frontend expects but which do not exist

### `GET /projects/{project_id}/leaderboard` — **not implemented**

`frontend/src/pages/Leaderboard.js` fetches this and expects:

```json
{ "project": { }, "leaderboard": [ ] }
```

No such route exists in `backend/app/routes/`. The page is also never imported
by `App.js`, so nothing currently calls it and the missing endpoint produces no
visible error — the ranked-results feature is simply absent end to end.

`db/schema.sql` ships a `submission_leaderboard` view that computes the weighted
0–100 total this endpoint needs, so implementing it is a thin read over one
relation. [KNOWN_GAPS.md](KNOWN_GAPS.md) #2.

---

## Typical call sequence

What the SPA actually does, in order:

```mermaid
sequenceDiagram
    participant S as SPA
    participant A as API

    Note over S,A: after the Google OAuth redirect
    S->>A: POST /auth/sync
    A-->>S: access_status

    Note over S,A: create wizard
    S->>A: POST /projects/parse-rubric
    S->>A: GET /projects/scan-drive/{folder_id}
    S->>A: POST /projects/create
    S->>A: POST /projects/{id}/start-scan
    S->>A: POST /projects/{id}/start-processing

    Note over S,A: monitoring — currently simulated client-side
    S--xA: GET /projects/{id}/embedding-progress

    Note over S,A: results
    S->>A: GET /projects/{id}/details
    S->>A: GET /submissions/{id}/slides
```

The dashed call is the gap: `Processing.js` animates a progress bar from a
`setInterval` with random increments rather than polling
`/embedding-progress`. The endpoint exists and works; nothing calls it.
[KNOWN_GAPS.md](KNOWN_GAPS.md) #7.

### With curl

```bash
TOKEN="<supabase access_token>"
API="http://localhost:8000"

curl -s "$API/" | jq

curl -s -X POST "$API/auth/sync" -H "Authorization: Bearer $TOKEN" | jq

curl -s "$API/projects" -H "Authorization: Bearer $TOKEN" | jq '.projects[].project_name'

curl -s "$API/projects/$PROJECT_ID/embedding-progress" -H "Authorization: Bearer $TOKEN" | jq
```

To get a token without the UI, sign in through the app and read
`localStorage` — the Supabase client stores the session under a key ending in
`-auth-token`.
