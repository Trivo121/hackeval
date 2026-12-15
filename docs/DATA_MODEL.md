# Data Model

Column-level reference for HackEval's two stores: Supabase Postgres (the system
of record) and Qdrant (derived vectors).

Executable DDL, including every constraint and RLS policy described here, is in
**[`db/schema.sql`](../db/schema.sql)**. That file was reconstructed from the
application code — see its header for what that does and does not guarantee.

- [Entity relationships](#entity-relationships)
- [Postgres tables](#postgres-tables)
- [Qdrant collection](#qdrant-collection)
- [Cross-store consistency](#cross-store-consistency)
- [Enumerated values](#enumerated-values)
- [Common queries](#common-queries)

---

## Entity relationships

```mermaid
erDiagram
    users ||--o{ projects : owns
    projects ||--o{ problem_statements : defines
    projects ||--o{ scoring_criteria : defines
    projects ||--o{ submissions : contains
    submissions ||--o{ submission_slides : "extracted into"
    submissions ||--o{ processing_jobs : "tracked by"
    submissions ||--o{ evaluation_scores : "graded by"
    scoring_criteria ||--o{ evaluation_scores : "scored on"
    problem_statements |o--o{ submissions : "detected as"
```

Ownership resolves through a single path: **`projects.owner_user_id`**. No
child table carries an owner column; every authorisation check walks up to the
owning project. This is why each RLS policy on a child table is an `EXISTS`
subquery against `projects`.

The one cycle in the graph — `submissions.detected_problem_statement_id`
pointing back at a sibling of its own parent — is why `schema.sql` adds that
foreign key in a separate `ALTER` after both tables exist.

---

## Postgres tables

### `users`

Mirrors `auth.users`. `user_id` **is** the Supabase auth id, not a separate
surrogate key — `services/auth.py` maps the JWT's `id` claim onto this column.

| Column | Type | Null | Notes |
| :--- | :--- | :--- | :--- |
| `user_id` | `uuid` | PK | FK to `auth.users(id)`, cascade delete |
| `email` | `text` | no | From the OAuth identity |
| `full_name` | `text` | yes | Falls back through `full_name` → `name` → local part of the email |
| `avatar_url` | `text` | yes | Falls back through `avatar_url` → `picture` |
| `google_sub` | `text` | yes | Google subject id, taken from the `google` entry in `user.identities` |
| `access_status` | `text` | no | `pending` \| `approved`. Default `pending` |
| `created_at` / `updated_at` | `timestamptz` | no | |

**`access_status` is the authorisation gate for the whole system.**
`require_approved_user` re-reads it on *every* request rather than trusting a
claim in the JWT, so revoking a user takes effect on their next call with no
token to wait out.

`sync_user_to_db` reads any existing row before upserting and carries the
current `access_status` forward. Without that, every sign-in would reset an
approved user to `pending`.

> There is no API that writes `approved`. Promotion is a service-role operation
> a maintainer performs in the Supabase console — see
> [SETUP.md](SETUP.md#6-approve-your-first-user).

---

### `projects`

| Column | Type | Null | Notes |
| :--- | :--- | :--- | :--- |
| `project_id` | `uuid` | PK | |
| `owner_user_id` | `uuid` | no | FK → `users`, cascade delete |
| `project_name` | `text` | no | Unique per owner |
| `drive_folder_id` | `text` | no | Extracted from the URL by regex at creation |
| `drive_folder_url` | `text` | no | Stored verbatim; re-parsed by `start-scan` |
| `status` | `text` | no | `draft` at creation; the extraction worker flips it to `active` |
| `submission_deadline` | `timestamptz` | yes | Stored but not enforced anywhere |
| `auto_categorization_enabled` | `boolean` | no | Stored; stage 4 does not currently read it |
| `plagiarism_detection_enabled` | `boolean` | no | Stored; no plagiarism stage exists |
| `created_at` / `updated_at` | `timestamptz` | no | |

**Fields the API accepts but never stores.** `ProjectCreateRequest` declares
`description`, `track_mode` (required!) and `theme_desc`. None appears in the
insert payload built by `services/projects.py`, so all three are validated and
then silently dropped. `track_mode` is the notable one: it is a required field
that has no effect. Tracked as [KNOWN_GAPS.md](KNOWN_GAPS.md) #6.

---

### `problem_statements`

The tracks a submission may be addressing. Embedded into Qdrant at project
creation time.

| Column | Type | Null | Notes |
| :--- | :--- | :--- | :--- |
| `statement_id` | `uuid` | PK | Reused verbatim as the Qdrant point id |
| `project_id` | `uuid` | no | FK → `projects`, cascade delete |
| `title` | `text` | no | |
| `description` | `text` | no | Only the first 200 chars are copied into the Qdrant payload |
| `tag` | `text` | yes | Read as `ps.get("tag", "")` and folded into the embedded text as "Focus Areas" |
| `qdrant_point_id` | `text` | yes | Always equals `statement_id` |
| `qdrant_indexed` | `boolean` | no | |
| `qdrant_indexed_at` | `timestamptz` | yes | |

`services/projects.py` wraps the insert in a `try`/`except` that logs and
continues — a project whose `problem_statements` insert fails is still created,
just without tracks. Stage 4 then finds no statement vectors and marks every
submission uncategorised rather than failing.

---

### `scoring_criteria`

| Column | Type | Null | Notes |
| :--- | :--- | :--- | :--- |
| `criterion_id` | `uuid` | PK | |
| `project_id` | `uuid` | no | FK → `projects`, cascade delete |
| `criterion_name` | `text` | no | Used **verbatim** as the rubric label in the grading prompt |
| `weight` | `integer` | no | Percentage, 0–100 |
| `description` | `text` | yes | **Always `NULL` today** — see below |
| `created_at` | `timestamptz` | no | |

**Weights must sum to exactly 100 per project.** That is a cross-row invariant
a `CHECK` cannot express, so it is enforced in `services/projects.py`, which
returns a 400 naming the actual sum.

Because `criterion_name` is interpolated straight into the Prometheus rubric
(`Score 1: Very poor {criterion_name}. … Score 5: Excellent and outstanding
{criterion_name}.`), it should read as a human evaluation dimension —
`Technical Depth`, not `technical_depth`.

**The `description` column is never populated, and that is a bug, not a
decision.** The chain breaks in three places at once:

1. The Groq parser is explicitly prompted to produce a ≥80-character
   description per criterion, and the SPA does send it in the create payload.
2. `ScoringCriterionRequest` declares only `name` and `weight`, so Pydantic
   silently discards the `description` key.
3. `services/projects.py` builds its insert from `{project_id, criterion_name,
   weight}` regardless.

So the richest part of the parsed rubric — the actual text describing what each
criterion measures — is generated, paid for, and thrown away. The judge sees
only `criterion_name` interpolated into a generic
`Score 1: Very poor {name} … Score 5: Excellent and outstanding {name}` rubric.
Wiring this through is the highest-leverage single change available to grading
quality. [KNOWN_GAPS.md](KNOWN_GAPS.md) #5.

The SPA also sends `max_score`, which no schema declares and nothing reads.

---

### `submissions`

One team's PDF deck.

| Column | Type | Null | Notes |
| :--- | :--- | :--- | :--- |
| `submission_id` | `uuid` | PK | |
| `project_id` | `uuid` | no | FK → `projects`, cascade delete |
| `team_name` | `text` | no | Inferred from the filename |
| `drive_file_id` | `text` | no | **UNIQUE** — the idempotency key for ingestion |
| `drive_file_name` | `text` | no | |
| `drive_file_url` | `text` | yes | Synthesised as `https://drive.google.com/file/d/{id}/view` |
| `file_size_bytes` | `bigint` | yes | `NULL` when Drive omits `size` |
| `processing_status` | `text` | no | See [state values](#enumerated-values) |
| `detected_problem_statement_id` | `uuid` | yes | FK → `problem_statements`, `ON DELETE SET NULL` |
| `detection_confidence` | `numeric(6,4)` | yes | Top-2 mean cosine similarity |
| `created_at` / `updated_at` | `timestamptz` | no | |

**`drive_file_id` being globally unique is what makes ingestion safe to repeat.**
`scan_and_store_submissions` upserts on it, so re-scanning a folder after teams
add files registers only the new ones.

It being *globally* unique rather than unique per project is a real constraint:
the same Drive file cannot be submitted to two projects. That matches the
current product (one folder per hackathon) but would need revisiting for shared
submission pools.

**`detection_confidence` is recorded even when no track matched.** Below the
0.45 threshold, `detected_problem_statement_id` stays `NULL` while the score is
still written, so a maintainer can audit near-misses and retune the threshold
without re-running the pipeline.

---

### `submission_slides`

One row per PDF page. All extracted content lives here; the PDF itself is
streamed into memory and never persisted.

| Column | Type | Null | Notes |
| :--- | :--- | :--- | :--- |
| `slide_id` | `uuid` | PK | Reused verbatim as the Qdrant point id |
| `submission_id` | `uuid` | no | FK → `submissions`, cascade delete |
| `project_id` | `uuid` | no | FK → `projects`. Denormalised so stage-3 payloads need no join |
| `slide_number` | `integer` | no | 1-indexed. Unique per submission |
| `text_content` | `text` | yes | `NULL` when PyMuPDF found no selectable text |
| `tables_data` | `jsonb` | yes | `[{ "markdown": "...", "csv": "..." }, …]` |
| `images_ocr_text` | `text` | yes | Populated **only** by the EasyOCR fallback |
| `element_counts` | `jsonb` | yes | `{ "text_blocks": n, "tables": n, "pictures": n }` |
| `complexity_score` | `numeric(6,4)` | yes | `min(1.0, (1·text + 3·tables + 2·pictures) / 25)` |
| `qdrant_point_id` | `text` | yes | Always equals `slide_id` |
| `qdrant_indexed` | `boolean` | no | Default `false`. **Stage-3 idempotency flag** |
| `qdrant_indexed_at` | `timestamptz` | yes | |
| `embedding_model` | `text` | yes | `all-MiniLM-L6-v2` |
| `embedding_version` | `integer` | yes | Currently always `1` |

**`text_content` and `images_ocr_text` are mutually exclusive in practice.** OCR
runs only for pages where native text extraction returned nothing, so a page has
one or the other, never both. Consumers concatenate both fields and let the
empty one contribute nothing.

**`embedding_model` / `embedding_version` exist for migration.** Nothing reads
them yet, but they are what makes it possible to re-embed only rows produced by
an older model.

`tables_data` carries each table twice on purpose: Markdown renders cleanly
inside an LLM prompt, CSV is what a future export or analysis step would want.

---

### `processing_jobs`

A durable progress ledger: one row per `(submission, pipeline stage)`.

| Column | Type | Null | Notes |
| :--- | :--- | :--- | :--- |
| `job_id` | `uuid` | PK | |
| `submission_id` | `uuid` | no | FK → `submissions`, cascade delete |
| `project_id` | `uuid` | no | FK → `projects`, cascade delete |
| `job_type` | `text` | no | `pdf_extraction` \| `embedding` \| `evaluation` |
| `status` | `text` | no | `queued` \| `running` \| `completed` \| `failed` |
| `progress_percentage` | `integer` | no | Only the evaluation stage reports granular progress (10 → 90) |
| `retry_count` | `integer` | no | Default 0. Read **unguarded** by `pdf_processor.py` |
| `max_retries` | `integer` | no | Default 3. Same |
| `error_message` | `text` | yes | |
| `started_at` / `completed_at` | `timestamptz` | yes | |
| `created_at` | `timestamptz` | no | |

**This table is not a queue.** Redis is the queue. Keeping the two separate
means progress survives a broker flush, and `/embedding-progress` can answer
from Postgres without reaching into Celery internals.

It is also the most useful operational artefact in the system — it is what
answers *"where is submission X stuck?"* in one query. See
[TROUBLESHOOTING.md](TROUBLESHOOTING.md).

**`retry_count` and `max_retries` must be `NOT NULL`.** `pdf_processor.py`
reads them as `job_res.data["retry_count"]` with no default, so a null would
raise inside the failure handler — the worst possible place.

Every writer addresses a job as `(submission_id, job_type)` and assumes at most
one row exists. `schema.sql` adds that as a unique constraint; without it, a
retry racing the insert creates duplicates and the progress counts drift.

---

### `evaluation_scores`

| Column | Type | Null | Notes |
| :--- | :--- | :--- | :--- |
| `score_id` | `uuid` | PK | |
| `submission_id` | `uuid` | no | FK → `submissions`, cascade delete |
| `criterion_id` | `uuid` | no | FK → `scoring_criteria`, cascade delete |
| `score` | `integer` | no | 1–5, clamped by the parser |
| `feedback` | `text` | yes | The judge's prose, with the `[RESULT]` tail stripped |
| `created_at` / `updated_at` | `timestamptz` | no | |

One row per `(submission, criterion)`: a project with five criteria produces
five rows per submission, each from an independent LLM call.

> **Duplication hazard.** `evaluation_service.py` does a plain `INSERT`, so a
> Celery retry writes a second row for the same criterion. `schema.sql` includes
> a unique constraint on `(submission_id, criterion_id)` to close this — but
> apply it **together with** switching the code to an upsert, or retries will
> start raising instead of double-writing. [KNOWN_GAPS.md](KNOWN_GAPS.md) #3.

> **Score `3` may not be a real judgement.** When the vLLM call fails,
> `evaluate_with_prometheus` returns `score=3` with the exception text as
> feedback, and the row is written as though it were a genuine grade. Treat a 3
> whose feedback begins *"Evaluation failed due to server error"* as missing
> data. [KNOWN_GAPS.md](KNOWN_GAPS.md) #1.

---

## Qdrant collection

A **single collection**, `slide_intelligence`, holds both slide and
problem-statement vectors, discriminated by the `granularity` payload field.

```python
vectors_config = {
    "text": VectorParams(size=384, distance=Distance.COSINE, on_disk=True)
}
```

| Property | Value | Why |
| :--- | :--- | :--- |
| Collection | `slide_intelligence` | One collection so slides and statements can be compared without cross-collection plumbing |
| Vector name | `"text"` | Named rather than default, leaving room for a future `"image"` vector on the same point |
| Dimensions | 384 | `all-MiniLM-L6-v2` output |
| Distance | Cosine | MiniLM embeddings are direction-meaningful, not magnitude-meaningful |
| Storage | `on_disk=True` | Vectors are append-mostly and read in bulk scrolls; trades RAM for disk |
| Point id | The Postgres row id | `slide_id` / `statement_id` verbatim, so the stores join with no mapping table |

### Payload schemas

**Slide points** (`granularity = "slide"`):

| Field | Type | Indexed | Source |
| :--- | :--- | :--- | :--- |
| `granularity` | keyword | yes | Literal `"slide"` |
| `project_id` | keyword | yes | `submission_slides.project_id` |
| `submission_id` | keyword | yes | `submission_slides.submission_id` |
| `slide_number` | integer | no | |
| `team_name` | keyword | no | Denormalised from `submissions` |
| `complexity_score` | float | no | |
| `indexed_at` | keyword | no | ISO 8601 UTC |

**Problem-statement points** (`granularity = "problem_statement"`):

| Field | Type | Indexed | Source |
| :--- | :--- | :--- | :--- |
| `granularity` | keyword | yes | Literal `"problem_statement"` |
| `project_id` | keyword | yes | |
| `statement_id` | keyword | yes | |
| `title` | keyword | no | |
| `description` | keyword | no | **Truncated to 200 characters** |
| `indexed_at` | keyword | no | ISO 8601 UTC |

### Payload indexes

`init_qdrant_collection` creates `KEYWORD` indexes on `granularity`,
`project_id`, `submission_id` and `statement_id`. These are not an
optimisation — **Qdrant Cloud rejects a filtered scroll on an unindexed
field**, and every categorisation query filters on these. Index creation is
attempted unconditionally and "already exists" errors are swallowed, which
makes startup idempotent.

### Embedded text

What actually gets encoded, per point type:

```
# slide
Slide {slide_number}
Content:
{text_content}
Visuals:
{images_ocr_text}

# problem statement
Problem Statement: {title}
Description: {description}
Focus Areas: {tag}
```

Both templates are fixed strings in `embedding_service.py`. Changing either
invalidates every existing vector's comparability, so a change should come with
an `embedding_version` bump and a re-embed.

---

## Cross-store consistency

Postgres is authoritative. Qdrant is **derived, rebuildable state**.

```mermaid
graph LR
    S["submission_slides row<br/>qdrant_indexed = false"]
    S -->|"stage 3 encodes it"| Q["Qdrant point<br/>id = slide_id"]
    Q -->|"on successful upsert"| M["qdrant_indexed = true<br/>qdrant_indexed_at = now()"]
```

The flag is written **after** the Qdrant upsert succeeds. The failure ordering
that gives you is deliberate:

- **Crash between upsert and flag update** → the vector exists but the row still
  says `false`. The next run re-upserts the same point id, which overwrites
  rather than duplicates. Harmless.
- **Crash before upsert** → nothing happened; the row is picked up next run.

Both directions are safe because point ids are Postgres row ids, making every
upsert idempotent. There is no path that produces a duplicate vector.

**To rebuild Qdrant from scratch:**

```sql
update public.submission_slides
   set qdrant_indexed = false,
       qdrant_indexed_at = null;

update public.problem_statements
   set qdrant_indexed = false,
       qdrant_indexed_at = null;
```

Then re-run stage 3 per submission. Nothing authoritative is lost.

---

## Enumerated values

None of these are Postgres `ENUM` types — they are `text` columns with `CHECK`
constraints, which keeps them alterable without a type migration.

### `users.access_status`

| Value | Meaning |
| :--- | :--- |
| `pending` | Signed in, not authorised. Every endpoint but `/auth/sync` returns 403 |
| `approved` | Full access |

### `projects.status`

| Value | Set by |
| :--- | :--- |
| `draft` | `create_project_in_db` at creation |
| `active` | The extraction worker, after processing any submission |
| `archived` | Nothing writes this; reserved |

### `submissions.processing_status`

| Value | Meaning |
| :--- | :--- |
| `pending` | Registered by `start-scan`, not yet picked up |
| `queued` | Permitted by the constraint; nothing writes it |
| `processing` | **Extraction, embedding *and* categorisation all live here** |
| `completed` | Only the evaluation task writes this |
| `failed` | Drive fetch failed, extraction produced nothing, or grading raised |

**There is no `extracted` state.** `pdf_processor.py` carries an explicit
comment about this: the constraint has no vocabulary for intermediate stages, so
a submission sits in `processing` from the moment extraction begins until
grading finishes. Finer-grained progress comes from `processing_jobs`.

### `processing_jobs.job_type`

| Value | Stage | Queue |
| :--- | :--- | :--- |
| `pdf_extraction` | 2 — extract | `extraction` |
| `embedding` | 3 — embed | `embedding` |
| `evaluation` | 5 — grade | `evaluation` |

Stage 4 (categorisation) is project-wide and has no job row of its own.

> The literal strings matter. An earlier iteration used
> `embed_submission_slides` as a `job_type` and was rejected by the `CHECK`
> constraint; `embedding_service.py` still carries comments marking the
> corrected values.

### `processing_jobs.status`

`queued` → `running` → `completed` | `failed`, with `failed` → `queued` while
`retry_count < max_retries`.

---

## Common queries

**Where is a project stuck?**

```sql
select s.team_name,
       s.processing_status,
       j.job_type,
       j.status,
       j.retry_count,
       j.error_message
  from public.submissions s
  left join public.processing_jobs j using (submission_id)
 where s.project_id = '<project_id>'
 order by s.team_name, j.job_type;
```

**Submissions that never produced slides:**

```sql
select s.submission_id, s.team_name, s.processing_status
  from public.submissions s
 where s.project_id = '<project_id>'
   and not exists (
       select 1 from public.submission_slides sl
        where sl.submission_id = s.submission_id
   );
```

This is the query that explains a project whose categorisation never fires: the
fan-in check stops at the first submission with no slides.

**Scores that are actually LLM failures:**

```sql
select s.team_name, sc.criterion_name, es.score
  from public.evaluation_scores es
  join public.submissions s      using (submission_id)
  join public.scoring_criteria sc using (criterion_id)
 where es.feedback like 'Evaluation failed due to server error%';
```

**Weighted leaderboard** — `schema.sql` ships this as the
`submission_leaderboard` view:

```sql
select team_name, total_score, criteria_scored
  from public.submission_leaderboard
 where project_id = '<project_id>'
 order by total_score desc nulls last;
```

**Orphaned vectors** (slides marked indexed whose submission is gone) — a
Postgres-side check only; reconciling against Qdrant needs a client script:

```sql
select sl.slide_id
  from public.submission_slides sl
 where sl.qdrant_indexed
   and not exists (
       select 1 from public.submissions s
        where s.submission_id = sl.submission_id
   );
```

Cascade deletes make this set normally empty. A non-empty result means rows were
removed in a way that bypassed the foreign keys.
