# HackEval — System Design

> **Status:** reflects the implementation on `main` as of 2026-12-09.
> Every claim here is traceable to a file in this repository. Where the design
> intent and the current code diverge, that divergence is stated explicitly and
> tracked in [KNOWN_GAPS.md](KNOWN_GAPS.md) rather than glossed over.

---

## Table of contents

1. [Purpose and scope](#1-purpose-and-scope)
2. [System context](#2-system-context)
3. [Architecture overview](#3-architecture-overview)
4. [Component inventory](#4-component-inventory)
5. [Control and data flows](#5-control-and-data-flows)
6. [The evaluation pipeline](#6-the-evaluation-pipeline)
7. [Data model](#7-data-model)
8. [Vector store design](#8-vector-store-design)
9. [Execution and concurrency model](#9-execution-and-concurrency-model)
10. [State machines](#10-state-machines)
11. [Security model](#11-security-model)
12. [Design decisions and trade-offs](#12-design-decisions-and-trade-offs)
13. [Failure modes and resilience](#13-failure-modes-and-resilience)
14. [Performance and scaling](#14-performance-and-scaling)
15. [Observability](#15-observability)
16. [Glossary](#16-glossary)

---

## 1. Purpose and scope

### The problem

A hackathon organiser ends up with a Google Drive folder containing one PDF
pitch deck per team — often several hundred of them. Grading these by hand is
slow, inconsistent between reviewers, and impossible to audit after the fact.

### What HackEval does

HackEval turns that folder into a scored, auditable dataset. An organiser
points it at a Drive folder, defines a rubric and (optionally) a set of problem
statements, and the system:

1. enumerates every PDF in the folder and registers it as a *submission*;
2. extracts per-page text, tables and OCR text from each deck;
3. embeds each page into a shared vector space;
4. infers which problem statement each submission is actually addressing;
5. grades each submission against each rubric criterion with an LLM judge,
   storing a 1–5 integer score plus written feedback per criterion.

### Design goals

| Goal | How the architecture serves it |
| :--- | :--- |
| **Never block the HTTP request on ML work** | All extraction, embedding and grading run in Celery workers. API handlers only enqueue. |
| **Tolerate partial failure across hundreds of files** | Each submission is an independent unit of work with its own job rows and retry budget. One corrupt PDF cannot stall the batch. |
| **Make authorisation a database property, not an application convention** | Postgres Row Level Security is the enforcement point; the API passes the caller's JWT through to the database. |
| **Keep the expensive model off the critical path** | Text extraction uses a zero-ML parser first and only falls back to OCR for pages that genuinely need it. |
| **Scale each stage independently** | Each pipeline stage has its own Celery queue, so a GPU-bound stage can be scaled without over-provisioning cheap stages. |

### Explicit non-goals

- **Not multi-tenant beyond per-user ownership.** There is no organisation,
  team or role hierarchy. A project belongs to exactly one user.
- **Not a file host.** PDFs are streamed from Google Drive on demand and never
  persisted. Only extracted text reaches the database.
- **Not real-time.** The pipeline is throughput-oriented batch work. Clients
  poll for progress; nothing is pushed.
- **No human-in-the-loop override yet.** Scores are written by the judge and
  there is no endpoint to amend them.

---

## 2. System context

```mermaid
graph LR
    Organiser(["Organiser<br/>(hackathon judge)"])

    subgraph HackEval
        direction TB
        SPA["React SPA"]
        API["FastAPI service"]
        Workers["Celery workers"]
    end

    Google["Google OAuth<br/>(identity)"]
    Drive["Google Drive API<br/>(submission PDFs)"]
    Supabase["Supabase<br/>Postgres + Auth"]
    Qdrant["Qdrant<br/>vector store"]
    Redis["Redis<br/>broker"]
    Groq["Groq API<br/>rubric parsing"]
    vLLM["vLLM endpoint<br/>Prometheus-7B judge"]

    Organiser -->|browser| SPA
    SPA -->|OAuth redirect| Google
    SPA -->|"Bearer JWT (REST)"| API
    API --> Supabase
    API -->|enqueue| Redis
    Redis --> Workers
    Workers --> Supabase
    Workers --> Qdrant
    Workers -->|download PDF bytes| Drive
    API -->|list folder| Drive
    API -->|parse rubric text| Groq
    Workers -->|grade submission| vLLM
```

### External dependencies

| Dependency | Used for | Failure impact | Authentication |
| :--- | :--- | :--- | :--- |
| **Supabase Auth** | Google OAuth, JWT issuance, token verification | Total outage — nobody can sign in or call the API | Project anon key (client), service key (server) |
| **Supabase Postgres** | System of record for all relational state | Total outage | Same, via PostgREST |
| **Google Drive API** | Listing folders, streaming PDF bytes | Ingestion and extraction stop; already-extracted data unaffected | API key (`GOOGLE_API_KEY`); folders must be link-readable |
| **Qdrant** | Slide and problem-statement vectors | Embedding and categorisation stop; grading still runs uncategorised | Optional API key |
| **Redis** | Celery broker | No new background work is accepted | None by default |
| **Groq** | Parsing free-text rubrics into structured criteria | Rubric auto-parse returns 500; manual criteria entry still works | `GROQ_API` |
| **vLLM / Prometheus-7B** | The grading judge | Grading degrades silently to a default score — see [§13](#13-failure-modes-and-resilience) | None by default |

> **Note on Drive access.** HackEval authenticates to Drive with an **API key**,
> not OAuth, so it can only read folders shared as *"Anyone with the link can
> view"*. It never acts on behalf of the user's Drive account. This is a
> deliberate narrowing of scope: the system needs read access to one folder,
> not a Drive grant.

---

## 3. Architecture overview

```mermaid
graph TB
    subgraph client["Browser"]
        SPA["React 18 SPA<br/><i>state-machine routing, Tailwind</i>"]
    end

    subgraph api["API tier — stateless, horizontally scalable"]
        FA["FastAPI app<br/>app/main.py"]
        AuthR["Auth router<br/>routes/auth.py"]
        ProjR["Projects router<br/>routes/projects.py"]
        FA --> AuthR
        FA --> ProjR
    end

    subgraph broker["Broker"]
        QE["queue: extraction"]
        QM["queue: embedding"]
        QV["queue: evaluation"]
    end

    subgraph workers["Worker tier — scaled per queue"]
        W1["pdf_processor<br/><i>PyMuPDF + EasyOCR</i>"]
        W2["embedding_service<br/><i>all-MiniLM-L6-v2</i>"]
        W3["evaluation_service<br/><i>Prometheus-7B client</i>"]
    end

    subgraph state["Stateful services"]
        PG[("Supabase Postgres<br/><i>8 tables, RLS</i>")]
        QD[("Qdrant<br/><i>slide_intelligence</i>")]
    end

    SPA -->|"REST + Bearer JWT"| FA
    ProjR -->|send_task| QE
    QE --> W1
    W1 -->|send_task| QM
    QM --> W2
    W2 -->|send_task| QV
    QV --> W3

    AuthR --> PG
    ProjR --> PG
    W1 --> PG
    W2 --> PG
    W2 --> QD
    W3 --> PG
```

### Tier responsibilities

**Client tier** — `frontend/`. A Create React App SPA. Routing is a `useState`
page switch in `frontend/src/App.js`, not a router library; there are no URLs
for inner pages. Supabase's JS client owns the session and the SPA attaches
`session.access_token` as a Bearer token to every API call
(`frontend/src/services/api.js`).

**API tier** — `backend/app/`. Stateless FastAPI. Holds no in-process state
beyond module-level clients, so instances are interchangeable and can be scaled
behind a load balancer. Handlers are `async` and every database call is awaited
against Supabase's `AsyncClient`, so a slow query parks a coroutine rather than
occupying the event loop.

**Worker tier** — the same codebase, started as `celery -A app.celery_app
worker`. Workers are the only place heavyweight dependencies (PyTorch,
SentenceTransformers, EasyOCR) are actually exercised. They talk to Postgres
with the **service-role** client, because they act on behalf of the system
rather than a signed-in user and therefore sit outside RLS.

**Stateful tier** — Supabase Postgres is the system of record; Qdrant holds
derived vectors and is treated as a rebuildable cache. Losing Qdrant costs a
re-embed, not data.

---

## 4. Component inventory

### Backend

| Module | Lines | Responsibility |
| :--- | ---: | :--- |
| `app/main.py` | 35 | App assembly: HuggingFace cache env vars (set *before* model imports), CORS, router registration, Qdrant collection bootstrap on the lifespan hook, `GET /` health check. |
| `app/database.py` | 83 | Supabase client construction. Decodes both service JWTs at import time and asserts their `role` claims, so a mis-pasted key fails at boot instead of silently degrading. Exposes `get_user_client`, the per-request RLS-scoped client. |
| `app/celery_app.py` | 19 | Celery config: JSON-only serialisation, UTC, `worker_concurrency=4`, and the `task_routes` table that pins each task to its queue. |
| `app/schemas.py` | 64 | Pydantic request/response contracts. |
| `app/routes/auth.py` | 35 | `POST /auth/sync`, `PUT /auth/profile`. |
| `app/routes/projects.py` | 465 | All project, scan, processing and progress endpoints. The system's widest surface. |
| `app/services/auth.py` | 92 | Token verification (`get_current_user`), the approval gate (`require_approved_user`), and user upsert that preserves `access_status` across re-syncs. |
| `app/services/projects.py` | 99 | Project creation with three validation gates: name uniqueness, rubric weights summing to 100, and Drive URL shape. |
| `app/services/google_drive.py` | 169 | Drive folder listing, team-name inference from filenames, submission upsert, and PDF byte streaming in **both** async and sync variants. |
| `app/services/docling_extractor.py` | 380 | Stage 2. PyMuPDF text/table extraction with a cached, timeout-guarded EasyOCR fallback. Despite the filename it does **not** use Docling. |
| `app/services/pdf_processor.py` | 276 | The stage-2 Celery task: job bookkeeping, Drive fetch, extraction, and enqueueing of stage 3. |
| `app/services/embedding_service.py` | 424 | Stages 3 and 4: slide and problem-statement embedding, the fan-in check, and cosine categorisation. |
| `app/services/evaluation_service.py` | 197 | Stage 5: Prometheus prompt construction, vLLM call, `[RESULT]` parsing, per-criterion score persistence. |
| `app/services/qdrant_service.py` | 77 | Client construction, collection bootstrap with schema validation, payload index creation. |

### Frontend

| Module | Lines | Responsibility |
| :--- | ---: | :--- |
| `src/App.js` | 136 | Session bootstrap, auth-state subscription, and the page state machine. Blocks all rendering behind `authReady` so a signed-in user never flashes the landing page. |
| `src/services/auth.js` | 30 | Supabase client, Google OAuth initiation, sign-out. |
| `src/services/api.js` | 181 | Typed wrappers over every backend endpoint the SPA uses. |
| `src/pages/LandingPage.js` | 281 | Unauthenticated marketing page. |
| `src/pages/Login.js` | 198 | OAuth entry point. |
| `src/pages/PendingAccess.js` | 54 | Holding page for users whose `access_status` is still `pending`. |
| `src/pages/Homepage.js` | 244 | Project list, profile modal host. |
| `src/pages/CreateProject.js` | 807 | The project wizard: Drive URL validation, rubric paste-and-parse, problem statements, weights. Largest file in the repo. |
| `src/pages/Processing.js` | 330 | Pipeline progress view. **Currently animates a simulated progress bar** rather than polling the backend — see [KNOWN_GAPS.md](KNOWN_GAPS.md). |
| `src/pages/ProjectDetail.js` | 405 | Per-project submissions, slide drill-down. |
| `src/pages/Leaderboard.js` | 630 | Ranked results view. **Not reachable** — never imported by `App.js`, and the endpoint it calls does not exist. See [KNOWN_GAPS.md](KNOWN_GAPS.md). |
| `src/components/ProfileModal.js` | 171 | Profile editing. |
| `src/components/Logo.js` | 53 | Brand mark. |

---

## 5. Control and data flows

### 5.1 Sign-in and the approval gate

HackEval is invite-only by construction: authentication succeeds for anyone with
a Google account, but authorisation is withheld until a maintainer flips a
column. Signing in and being allowed in are separate events.

```mermaid
sequenceDiagram
    autonumber
    participant U as Organiser
    participant S as React SPA
    participant SB as Supabase Auth
    participant A as FastAPI
    participant DB as Postgres

    U->>S: Click "Sign in with Google"
    S->>SB: signInWithOAuth provider google
    SB-->>U: Google consent screen
    U->>SB: Approve
    SB-->>S: Redirect with session (JWT)
    S->>A: POST /auth/sync (Bearer JWT)
    A->>SB: auth.get_user(token)
    SB-->>A: user identity
    A->>DB: SELECT existing row (user-scoped client, RLS)
    DB-->>A: row or empty
    Note over A,DB: Existing access_status is read back and<br/>re-sent on upsert, so a re-sync can never<br/>silently downgrade an approved user.
    A->>DB: UPSERT users ON CONFLICT (user_id)
    A-->>S: UserResponse with access_status

    alt access_status is pending
        S->>U: PendingAccess screen
    else access_status is approved
        S->>U: Homepage
    end
```

Every endpoint except `POST /auth/sync` depends on `require_approved_user`,
which re-reads `users.access_status` on **each request**. Revocation is
therefore immediate — there is no cached claim to wait out.

> **Operational consequence.** There is no admin API for approving users.
> Promotion is a manual `UPDATE users SET access_status='approved'` in the
> Supabase console. See [SETUP.md](SETUP.md#6-approve-your-first-user).

### 5.2 Project creation and ingestion

```mermaid
sequenceDiagram
    autonumber
    participant S as SPA CreateProject
    participant A as FastAPI
    participant G as Groq
    participant D as Drive API
    participant DB as Postgres
    participant QD as Qdrant
    participant R as Redis

    opt Organiser pasted a free-text rubric
        S->>A: POST /projects/parse-rubric
        A->>G: llama-3.1-8b-instant, temperature 0.1
        G-->>A: JSON array of criteria
        A-->>S: criteria (organiser reviews and edits)
    end

    S->>A: GET /projects/scan-drive/{folder_id}
    A->>D: files.list (PDFs, non-trashed)
    D-->>A: file list
    A-->>S: preview count

    S->>A: POST /projects/create
    Note over A: Validate unique name,<br/>weights sum to 100,<br/>Drive URL shape
    A->>DB: INSERT projects status draft
    A->>DB: INSERT problem_statements
    A->>QD: upsert problem-statement vectors
    A->>DB: INSERT scoring_criteria
    A-->>S: project_id

    S->>A: POST /projects/{id}/start-scan
    A->>D: files.list
    A->>DB: UPSERT submissions ON CONFLICT (drive_file_id)
    A-->>S: stored, skipped, total_found

    S->>A: POST /projects/{id}/start-processing
    loop each pending submission
        A->>DB: UPSERT processing_jobs pdf_extraction queued
        A->>R: send_task to queue extraction
    end
    A-->>S: queued N
```

Three properties of this flow are worth calling out:

- **Scanning is idempotent.** `submissions` upserts on `drive_file_id`, so
  re-scanning a folder after teams add files registers only the new ones.
- **Rubric parsing is advisory.** The LLM proposes criteria; the organiser
  reviews them before `POST /projects/create` applies the hard
  weights-sum-to-100 check. The model is never trusted to be correct.
- **Problem-statement embedding is inline and synchronous.** It happens inside
  the create request (`services/projects.py` calls `embed_problem_statements`
  directly), which loads the SentenceTransformer model into the **API** process.
  This is the one place ML work sits on the request path, and it is a known
  wart — see [KNOWN_GAPS.md](KNOWN_GAPS.md).

### 5.3 The processing chain

Stages are not wired with Celery `chain`/`chord` primitives. Each task
enqueues its successor directly, and the fan-in before categorisation is done
by **querying Postgres** rather than by a barrier in the broker.

```mermaid
sequenceDiagram
    autonumber
    participant R as Redis
    participant W1 as Worker extraction
    participant W2 as Worker embedding
    participant W3 as Worker evaluation
    participant D as Drive
    participant DB as Postgres
    participant QD as Qdrant
    participant V as vLLM

    R->>W1: process_submission_task
    W1->>DB: submissions to processing; job to running
    W1->>D: GET files media
    D-->>W1: PDF bytes (BytesIO, never written to disk)
    W1->>W1: PyMuPDF per page; EasyOCR only if page has no text
    W1->>DB: bulk INSERT submission_slides
    W1->>DB: UPSERT processing_jobs embedding queued
    W1->>R: send_task to queue embedding

    R->>W2: embed_submission_slides_task
    W2->>DB: SELECT slides WHERE qdrant_indexed false
    W2->>W2: model.encode batch_size 5
    W2->>QD: upsert points named vector text 384-dim
    W2->>DB: mark slides indexed; job completed
    W2->>DB: fan-in check across the project

    alt all submissions ready
        W2->>R: send_task auto_categorize_project_task
        R->>W2: auto_categorize_project_task
        W2->>QD: scroll problem-statement vectors
        loop each submission
            W2->>QD: scroll that submission's slide vectors
            W2->>W2: cosine; score is mean of top 2; threshold 0.45
            W2->>DB: detected_problem_statement_id, detection_confidence
            W2->>R: send_task to queue evaluation
        end
    end

    R->>W3: evaluate_submission_task
    W3->>DB: SELECT scoring_criteria, slides, problem statement
    loop each criterion
        W3->>V: Prometheus absolute-grading prompt
        V-->>W3: Feedback text then RESULT n
        W3->>DB: INSERT evaluation_scores
        W3->>DB: job progress 10 to 90 percent
    end
    W3->>DB: submissions to completed
```

---

## 6. The evaluation pipeline

### Stage 1 — Ingest (`services/google_drive.py`, in-request)

Lists PDFs in the folder via `files.list` with
`q='<folder>' in parents and trashed = false and mimeType = 'application/pdf'`
and `pageSize=1000`.

Team names are inferred from filenames: strip `.pdf`, then collapse `_` and `-`
into spaces — `TeamAlpha_submission.pdf` becomes `TeamAlpha submission`. This is
crude but deliberately transparent; organisers can see exactly how a name was
derived and rename files to fix it.

> **Scale ceiling.** `pageSize=1000` with no pagination loop means folders with
> more than 1000 PDFs are silently truncated.

### Stage 2 — Extract (`services/docling_extractor.py`)

A two-tier strategy chosen because the overwhelming majority of hackathon decks
are PowerPoint exports that already carry a selectable text layer.

**Tier 1 — PyMuPDF** (`page.get_text("text")`). No ML, milliseconds per page.
Blank lines are collapsed and the surviving line count becomes `n_text`. Tables
come from `page.find_tables()`, each serialised to **both** Markdown and CSV via
pandas — Markdown for LLM prompts, CSV for any future structured consumer.
Images are counted but not extracted.

**Tier 2 — EasyOCR**, triggered *only* when a page yields zero native text.
The page is rendered at 1.5× via `fitz.Matrix(1.5, 1.5)` — a deliberate
quality-versus-memory compromise — and run through a process-wide reader cached
behind a `threading.Lock`, since initialisation is expensive. OCR runs on a
daemon thread with a **240-second join timeout** so one pathological page
cannot wedge a worker forever.

Each page yields a complexity score:

```
raw        = 1.0*text_lines + 3.0*tables + 2.0*pictures
complexity = min(1.0, raw / 25.0)      # clamped to [0.0, 1.0]
```

Tables are weighted highest because a table is the densest information carrier
on a slide. The score is stored and indexed but is not yet an input to grading.

> **Naming.** The module is called `docling_extractor.py` and `docling` is
> declared in `requirements.txt`, but nothing imports it — the implementation is
> PyMuPDF plus EasyOCR. The name is historical.

### Stage 3 — Embed (`services/embedding_service.py`)

Model: **`all-MiniLM-L6-v2`**, 384 dimensions, ~90 MB, CPU-viable. Chosen for
throughput per unit cost rather than peak retrieval quality; slide text is short
and topical, which is exactly where MiniLM holds up well.

Per slide the embedded text is:

```
Slide {n}
Content:
{text_content}
Visuals:
{images_ocr_text}
```

Encoding is batched at `batch_size=5` — small, because workers run alongside
EasyOCR and PyTorch in the same process and memory headroom matters more than
GPU saturation here.

Problem statements are embedded separately, as
`"Problem Statement: {title}\nDescription: {desc}\nFocus Areas: {keywords}"`,
so that a track and a slide land in comparable regions of the space.

Only slides with `qdrant_indexed = false` are fetched, making the task
**re-runnable without duplicating work**.

### Stage 4 — Categorise (`auto_categorize_project_task`)

Project-wide, runs once all submissions have slides.

For each `(submission, problem_statement)` pair, cosine similarity is computed
between every slide vector and the statement vector, then:

```
track_score = mean(top 2 slide similarities)
```

**Why top-2 rather than a centroid.** Averaging *all* slide vectors into one
submission centroid dilutes the signal: a 20-slide deck is mostly team intros,
architecture diagrams and thank-you slides, and only two or three slides
actually state the problem being solved. The centroid drowns those in noise.
Taking the mean of the two best-matching slides asks "does this deck contain
strong evidence of this track?" instead of "is this deck on average about this
track?". Because top-2 means are systematically higher than centroid
similarities, the acceptance threshold was recalibrated to **0.45**.

Below threshold, `detected_problem_statement_id` is left `NULL` — the
submission is treated as open innovation — while `detection_confidence` is
still recorded, so a maintainer can audit near-misses and retune.

Vector mathematics uses NumPy directly, with each vector's norm precomputed
once outside the per-statement loop.

### Stage 5 — Grade (`services/evaluation_service.py`)

Judge: **Prometheus-7B v2.0** behind an OpenAI-compatible vLLM endpoint
(`max_tokens=1024`, `temperature=0.1`, 120 s timeout).

Prometheus expects a specific *absolute grading* prompt — task description,
instruction, response, score rubric, then a trailing `###Feedback:`. The model
is instructed to answer as `Feedback: ... [RESULT] n`, and the parser extracts
`n` with `re.search(r"\[RESULT\]\s*(\d+)", content)`, clamping to 1–5.

Grading is **per criterion, not per submission**: a project with five rubric
criteria issues five independent LLM calls per submission. Each gets its own
narrow 1–5 rubric, which keeps the judge focused on one dimension at a time and
produces feedback a team can act on. The cost is linear fan-out in LLM calls.

The response under evaluation is the concatenation of every slide's text and
OCR, **truncated to 20 000 characters** to stay inside the model's context.

If a problem statement was detected in stage 4, its title and description are
injected into the instruction, so the judge grades against the track the team
actually targeted rather than in the abstract.

---

## 7. Data model

Eight tables in Supabase Postgres. Full column-level reference, including the
Qdrant payload schema, lives in **[DATA_MODEL.md](DATA_MODEL.md)**; executable
DDL is in **[`db/schema.sql`](../db/schema.sql)**.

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

    users {
        uuid user_id PK
        text email
        text access_status
    }
    projects {
        uuid project_id PK
        uuid owner_user_id FK
        text status
        text drive_folder_id
    }
    submissions {
        uuid submission_id PK
        text drive_file_id UK
        text processing_status
        uuid detected_problem_statement_id FK
        numeric detection_confidence
    }
    submission_slides {
        uuid slide_id PK
        int slide_number
        text text_content
        jsonb tables_data
        bool qdrant_indexed
    }
    processing_jobs {
        uuid job_id PK
        text job_type
        text status
        int retry_count
    }
    evaluation_scores {
        uuid score_id PK
        int score
        text feedback
    }
```

### Modelling notes

- **`submissions.drive_file_id` is the natural key for idempotency.** Upserting
  on it makes re-scanning a folder safe.
- **`processing_jobs` is a side-car progress ledger**, not a queue. Redis is the
  queue. This separation means progress survives a broker flush, and the
  `/embedding-progress` endpoint can answer from Postgres without touching
  Celery internals.
- **`submission_slides.qdrant_indexed` is the sync flag** between Postgres and
  Qdrant. It is what makes stage 3 idempotent.
- **`detected_problem_statement_id` is nullable by design.** `NULL` is a
  meaningful value: "no track matched above threshold".
- **`processing_status` has no `extracted` state.** A database `CHECK`
  constraint permits only `pending|queued|processing|completed|failed`, so
  post-extraction submissions stay in `processing` until grading completes.
  `pdf_processor.py` carries an explicit comment about this.

---

## 8. Vector store design

A **single Qdrant collection**, `slide_intelligence`, holds both slide vectors
and problem-statement vectors, discriminated by a `granularity` payload field.

```python
vectors_config = {
    "text": VectorParams(size=384, distance=Distance.COSINE, on_disk=True)
}
```

| Decision | Rationale |
| :--- | :--- |
| **One collection, not two** | Slides and problem statements are compared directly against each other. Co-locating them keeps categorisation a single filtered scroll per side instead of cross-collection plumbing. |
| **Named vector `"text"`** | Reserves room for a future `"image"` vector on the same point without a migration. |
| **`on_disk=True`** | Vectors are append-mostly and read in bulk scrolls, not latency-critical single lookups. Trading RAM for disk keeps the Qdrant node small. |
| **Cosine distance** | MiniLM embeddings are direction-meaningful, not magnitude-meaningful. |
| **Point ID = Postgres row ID** | `slide_id` / `statement_id` are reused verbatim as point IDs, so the two stores join without a mapping table. |
| **Keyword payload indexes** | `granularity`, `project_id`, `submission_id`, `statement_id`. Qdrant Cloud **requires** an index on any field used in a filtered scroll, and every categorisation query filters on these. |

The collection is bootstrapped on FastAPI's lifespan hook. `init_qdrant_collection`
is defensive: if a collection exists whose vector config lacks the `"text"`
named vector, it is **dropped and recreated** rather than left in a shape that
would fail at query time. Index creation is attempted unconditionally and
"already exists" errors are swallowed, which makes startup idempotent.

> Qdrant is derived state. If it is lost, clear `submission_slides.qdrant_indexed`
> and re-run stage 3; nothing authoritative is gone.

---

## 9. Execution and concurrency model

### Queue topology

`task_routes` in `app/celery_app.py` pins tasks to queues:

| Queue | Tasks | Bound by | Scaling note |
| :--- | :--- | :--- | :--- |
| `extraction` | `process_submission_task` | Network (Drive) + CPU (OCR) | OCR is the memory hog; keep concurrency low |
| `embedding` | `embed_submission_slides_task`, `auto_categorize_project_task` | CPU/GPU, ~90 MB resident model | Benefits from GPU; batch-friendly |
| `evaluation` | `evaluate_submission_task` | Latency of an external LLM | I/O-bound; safe to over-subscribe |

Separate queues exist precisely so these three very different cost profiles can
be scaled independently — a GPU box for `embedding` need not also absorb
`evaluation`'s idle waiting.

> **Operational trap.** The worker command in `docker-compose.yml` and in the
> README consumes only `-Q extraction,embedding`. The `evaluation` queue has no
> consumer in the default setup, so grading tasks accumulate unprocessed. Start
> a worker with `-Q evaluation` (or add it to the list) — see
> [KNOWN_GAPS.md](KNOWN_GAPS.md) and [TROUBLESHOOTING.md](TROUBLESHOOTING.md).

### The sync/async duality

The same business logic is reachable from two incompatible execution contexts,
and the codebase handles this by maintaining **parallel implementations** rather
than bridging with `asyncio.run()`:

| Concern | API tier (async) | Worker tier (sync) |
| :--- | :--- | :--- |
| Drive download | `stream_pdf_bytes` (`httpx.AsyncClient`) | `stream_pdf_bytes_sync` (`httpx.Client`) |
| Slide persistence | `_store_slides` (executor-wrapped) | `_store_slides_sync` (direct) |
| Supabase | `admin_supabase_async` / `get_user_client` | `admin_supabase` |

Celery tasks are synchronous callables. Calling `asyncio.run()` inside one
creates and tears down an event loop per task and interacts badly with
`prefork`; the duplication is the deliberately boring alternative. Commit
`7c92a8e` ("Eliminate FastAPI event loop starvation by converting DB operations
to async") is the other half of this story — the API side was moved *to* async
so blocking PostgREST calls stopped starving the loop.

### Worker pool choice

Both `docker-compose.yml` and the documented local command use `-P solo`.
PyTorch, SentenceTransformers and EasyOCR all hold non-fork-safe state;
`prefork` can deadlock or double-load models. `solo` trades intra-process
parallelism for predictability, and horizontal scaling comes from running more
worker *containers*. `TOKENIZERS_PARALLELISM=false` and `OMP_NUM_THREADS=1` are
set in compose for the same reason.

### Thread pools

`docling_extractor.py` keeps a module-level `ThreadPoolExecutor(max_workers=2)`
— intentionally small, because two concurrent OCR jobs can each hold hundreds of
megabytes of rendered bitmap.

---

## 10. State machines

### Submission lifecycle

```mermaid
stateDiagram-v2
    [*] --> pending: start-scan registers the Drive file
    pending --> processing: extraction task picks it up
    processing --> failed: Drive fetch failed
    processing --> failed: extraction produced no slides
    processing --> processing: slides stored, embedding queued
    processing --> processing: embedded, categorised
    processing --> completed: grading finished
    processing --> failed: grading raised
    failed --> pending: reset-submissions
    processing --> pending: recover-stuck after 30 min idle
    completed --> pending: reset-submissions
```

The self-loops on `processing` are the heart of the design: **extraction,
embedding and categorisation all leave the submission in `processing`**. Only
`evaluate_submission_task` promotes it to `completed`. Finer-grained progress is
read from `processing_jobs`, not from this column — the `CHECK` constraint
simply has no vocabulary for intermediate stages.

### Job lifecycle

```mermaid
stateDiagram-v2
    [*] --> queued
    queued --> running: worker claimed it
    running --> completed
    running --> failed: retries exhausted
    running --> queued: retry_count below max_retries
    failed --> queued: reset-submissions
```

Two retry mechanisms operate at once, at different layers:

- **Celery-level**: `max_retries=3` with explicit `self.retry(countdown=...)` —
  10 s for submission lookup, 20 s for fetch, 15 s for embedding, 30 s for
  grading. Backoff lengthens as the failed resource gets more expensive.
- **Row-level**: `processing_jobs.retry_count` versus `max_retries`, which
  survives a broker restart and is what the UI would read.

---

## 11. Security model

### Authentication

Supabase issues a JWT after Google OAuth. The SPA never sees a password.
`get_current_user` requires a literal `Bearer ` prefix and verifies the token by
calling `auth.get_user(token)` with the **service-role** client — remote
verification on every request. That costs a network round trip but means a
revoked session stops working immediately, with no local signature-only check to
go stale.

### Authorisation: two clients, two trust levels

This is the most important security property in the system.

```mermaid
graph TB
    subgraph req["Per-request path — RLS enforced"]
        JWT["Caller's JWT"] --> UC["AsyncClient with anon key<br/>postgrest.auth(token)"]
        UC --> RLS["Postgres evaluates<br/>RLS policies as this user"]
    end
    subgraph svc["Worker path — RLS bypassed"]
        SK["service_role key"] --> AC["admin_supabase"]
        AC --> NORLS["Full table access"]
    end
```

`get_user_client` builds a **fresh** client per request from the *anon* key and
injects the caller's JWT via `postgrest.auth(token)`. PostgREST then respects
RLS, and the database — not application code — decides what rows exist. Every
`routes/` handler takes this client.

Workers use `admin_supabase` (service role, RLS bypassed) because they act for
the system, not a user. The boundary is clean: **nothing that handles an HTTP
request from a browser uses the admin client for row access.**

Defence in depth sits on top of RLS: handlers still filter
`.eq("owner_user_id", current_user.id)`, so a mis-written policy does not
immediately become a data leak. `GET /submissions/{id}/slides` goes further and
resolves submission to project to owner explicitly before returning slides, an
IDOR guard called out in the code.

### Secrets and configuration

`database.py` base64-decodes both Supabase JWTs at import time and asserts
`role == "anon"` and `role == "service_role"` respectively, raising
`RuntimeError` on mismatch. Swapping the two keys — which would silently disable
RLS for every request — is caught at boot rather than in production. All secrets
come from the environment; `.env` is gitignored and excluded via
`.dockerignore`.

### Known weaknesses

| Weakness | Where | Impact |
| :--- | :--- | :--- |
| `allow_origins=["*"]` together with `allow_credentials=True` | `app/main.py` | Any origin may call the API. Browsers reject this combination for cookie-bearing requests, but the header is still wrong and must be pinned before production. |
| Drive folders must be world-readable by link | `services/google_drive.py` | Submission PDFs are public to anyone holding the folder link. A property of the API-key approach. |
| No rate limiting | API tier | `parse-rubric` proxies to a paid LLM with no per-user quota. |
| `print()` used for diagnostics in several modules | workers, services | Request-scoped values reach stdout unstructured; see [§15](#15-observability). |

---

## 12. Design decisions and trade-offs

| # | Decision | Alternative considered | Why this way | Cost accepted |
| :-- | :--- | :--- | :--- | :--- |
| 1 | **Celery + Redis** for all heavy work | FastAPI `BackgroundTasks` | Survives API restarts, retries, routes per queue, scales independently | A broker to operate |
| 2 | **Per-queue stages** | One general queue | Lets CPU, GPU and I/O-bound work scale separately | More worker configs to manage; easy to forget a queue ([§9](#9-execution-and-concurrency-model)) |
| 3 | **RLS via JWT pass-through** | Service key plus app-level checks | Authorisation becomes a database invariant, not a convention each new handler must remember | A client object per request; policies must be authored in SQL |
| 4 | **PyMuPDF first, OCR on demand** | OCR everything | Native text covers nearly all deck exports; OCR costs seconds and hundreds of MB per page | Two code paths; OCR quality varies |
| 5 | **MiniLM-L6-v2 (384-d)** | A larger embedding model | 90 MB, CPU-viable, strong on short topical text | Lower ceiling on retrieval nuance |
| 6 | **Top-2 slide mean** for categorisation | Submission centroid | A deck mentions its track on two or three slides; a centroid dilutes that signal with boilerplate | Threshold had to be recalibrated to 0.45; sensitive to very short decks |
| 7 | **Prometheus-7B** as judge | A general chat model | Purpose-trained for rubric grading; emits a parseable `[RESULT]` | Needs ~24 GB VRAM to self-host |
| 8 | **Per-criterion LLM calls** | One call scoring all criteria | Each call stays focused; feedback is per-dimension and actionable | Linear fan-out in LLM cost |
| 9 | **DB-polled fan-in** before categorisation | Celery `chord` | No result backend needed; survives broker restarts | Fan-in races; see [§13](#13-failure-modes-and-resilience) |
| 10 | **Parallel sync/async implementations** | `asyncio.run()` inside tasks | No per-task event loop, no prefork interaction | Duplicated logic that must be kept in step |
| 11 | **`-P solo` worker pool** | `prefork` | Torch/EasyOCR state is not fork-safe | No intra-process parallelism; scale by container |
| 12 | **No Drive OAuth** | Full Drive grant | Read access to one link-shared folder is all the system needs | Folders must be world-readable |
| 13 | **Qdrant as rebuildable derived state** | Treat vectors as authoritative | Postgres stays the single system of record | A rebuild costs a re-embed pass |

---

## 13. Failure modes and resilience

| Failure | Current behaviour | Severity | Mitigation |
| :--- | :--- | :--- | :--- |
| **Drive download fails** | `processing_jobs.retry_count` increments; re-queued while under `max_retries`, then `failed`. Submission goes `failed`. | Contained | Works as designed |
| **PDF has 0 pages / PyMuPDF cannot open it** | Extraction returns empty; submission goes `failed` | Contained | Works as designed |
| **A page hangs in OCR** | 240 s join timeout, page skipped, extraction continues | Contained | Works as designed |
| **Qdrant unavailable** | `embed_submission_slides_task` retries with 5 s backoff | Contained | Works as designed |
| **vLLM unreachable or erroring** | `evaluate_with_prometheus` catches everything and **returns `score=3`** with the error as feedback. The job is marked `completed`. | **High** | A fabricated mid-range score is written as though it were a real judgement. Should surface as a failed criterion instead. |
| **`evaluation` queue has no consumer** | Tasks sit in Redis; submissions stay `processing` forever | **High** | Run a worker with `-Q evaluation` |
| **Re-run of `evaluate_submission_task`** | `evaluation_scores` rows are plain `INSERT`s, so a retry **duplicates** scores for the same criterion | Medium | Needs a unique constraint on `(submission_id, criterion_id)` plus upsert |
| **Fan-in race** | `_check_all_indexed_and_trigger_categorize` runs after *every* submission finishes embedding. Concurrent workers can each observe "all ready" and enqueue `auto_categorize_project_task` more than once. | Medium | Idempotent writes make this survivable but wasteful; needs a guard |
| **Fan-in never fires** | The check `break`s on the first submission with no slides. A submission stuck between `pending` and extraction blocks categorisation for the entire project indefinitely. | Medium | `POST /projects/{id}/recover-stuck` re-queues submissions idle over 30 min — but no scheduler calls it, so it is manual today |
| **Worker dies mid-task** | Submission remains `processing`; no heartbeat | Medium | `recover-stuck`, invoked manually |
| **More than 1000 PDFs in a folder** | Silently truncated at `pageSize=1000` | Medium | Needs a pagination loop |
| **Supabase anon/service keys swapped** | `RuntimeError` at import — process will not start | Contained | Works as designed, and prevents a silent RLS bypass |

### The recurring theme

Failures in the **extraction** half of the pipeline are handled well: bounded
retries, explicit terminal states, timeouts on the operation most likely to
hang. Failures in the **grading** half degrade quietly — the default-to-3
fallback and the unconsumed `evaluation` queue both produce a system that looks
healthy while producing nothing trustworthy. That asymmetry is the single most
important thing to fix, and it is tracked at the top of
[KNOWN_GAPS.md](KNOWN_GAPS.md).

---

## 14. Performance and scaling

### Where the time goes

| Stage | Dominant cost | Rough order |
| :--- | :--- | :--- |
| Drive list | One API call per folder | sub-second |
| Drive download | Network, per file | ~1 s for a few MB |
| PyMuPDF extraction | CPU, per page | milliseconds |
| EasyOCR fallback | CPU, per *image-only* page | seconds; 240 s ceiling |
| Embedding | Model inference, batched at 5 | tens of ms per slide |
| Categorisation | NumPy cosine over scrolled vectors | sub-second per project |
| **Grading** | **External LLM, one call per criterion** | **seconds per call — dominates everything** |

The `/embedding-progress` endpoint estimates
`eta = 2*(total - extracted) + 2*(total - embedded)` seconds. That is a
deliberate placeholder: it ignores grading entirely, which is the only stage
that actually takes meaningful time.

### Scaling levers

```mermaid
graph LR
    LB["Load balancer"] --> A1["API 1"] & A2["API 2"] & A3["API N"]
    A1 & A2 & A3 --> R[("Redis")]
    R --> E1["extraction x N<br/><i>CPU, low concurrency</i>"]
    R --> M1["embedding x N<br/><i>GPU-friendly</i>"]
    R --> V1["evaluation x N<br/><i>I/O-bound</i>"]
    E1 & M1 & V1 --> PG[("Postgres")]
    M1 --> QD[("Qdrant")]
    V1 --> LLM["vLLM<br/><i>the real bottleneck</i>"]
```

- **API tier** is stateless — scale horizontally behind a load balancer.
- **Extraction workers** are memory-bound through OCR. Scale by container count,
  not by in-process concurrency.
- **Embedding workers** benefit from a GPU and from a larger `batch_size` than
  the current 5 once they are not sharing a process with OCR.
- **Evaluation workers** mostly wait on HTTP; they can be over-subscribed
  cheaply. The constraint is the vLLM endpoint's own throughput, which is where
  capacity planning should start.

### Reference deployment

See [DEPLOYMENT.md](DEPLOYMENT.md) for sizing. The headline is that the judge
needs ~24 GB VRAM (one `g5.xlarge`-class node) and everything else is modest by
comparison.

---

## 15. Observability

### What exists

- `GET /` — liveness.
- `GET /projects/{id}/embedding-progress` — per-project counts of extracted,
  embedded and categorised submissions, plus a naive ETA.
- `processing_jobs` as a durable audit trail: one row per
  `(submission, stage)` with status, timestamps, retry count and error message.
  This is the most useful operational artefact in the system — it answers
  "where is submission X stuck?" with a single query.
- Python `logging` in the service modules.

### What is missing

- **Logging is inconsistent.** `pdf_processor.py` and `google_drive.py` use
  `print()` heavily; `embedding_service.py` and `evaluation_service.py` use
  `logger`. Under a process manager the `print()` output is unstructured and
  loses level information.
- **No metrics.** No counters for submissions processed, retries, OCR
  fallback rate or LLM latency.
- **No tracing.** A submission's journey across three queues cannot be
  correlated except by querying `processing_jobs`.
- **No alerting** on the `failed` terminal states.

For day-to-day diagnosis, the `processing_jobs` queries in
[TROUBLESHOOTING.md](TROUBLESHOOTING.md) are the practical substitute.

---

## 16. Glossary

| Term | Meaning |
| :--- | :--- |
| **Project** | One hackathon or track collection. Owns problem statements, scoring criteria and submissions. |
| **Submission** | One team's PDF deck, identified by its Drive file ID. |
| **Slide** | One page of a submission PDF, with its extracted text, tables and OCR. |
| **Problem statement** | A track or challenge a team may be addressing. Embedded so submissions can be matched to it. |
| **Scoring criterion** | One rubric dimension with a percentage weight; weights must sum to 100. |
| **Processing job** | A durable row tracking one stage for one submission. |
| **Granularity** | Qdrant payload discriminator: `slide` or `problem_statement`. |
| **Judge** | The LLM that grades a submission against a criterion. |
| **Absolute grading** | Prometheus's mode of scoring one response against a rubric, with no reference answer. |
| **Fan-in** | The point where per-submission embedding work converges into one project-wide categorisation task. |

---

## Related documents

| Document | Contents |
| :--- | :--- |
| [SETUP.md](SETUP.md) | Local development from zero, including the env var reference |
| [DATA_MODEL.md](DATA_MODEL.md) | Column-level schema and Qdrant payloads |
| [API_REFERENCE.md](API_REFERENCE.md) | Every endpoint with request and response shapes |
| [DEPLOYMENT.md](DEPLOYMENT.md) | Docker Compose and AWS topology |
| [TROUBLESHOOTING.md](TROUBLESHOOTING.md) | Diagnosing a stuck pipeline |
| [KNOWN_GAPS.md](KNOWN_GAPS.md) | Verified gaps between design and implementation |
| [`db/schema.sql`](../db/schema.sql) | Executable DDL, constraints and RLS policies |
