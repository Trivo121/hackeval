# Local Development Setup

Getting HackEval running on your machine from a fresh clone.

Budget 30–45 minutes the first time, most of it waiting on `pip install` —
`sentence-transformers` pulls PyTorch, and `easyocr` pulls its own model
weights.

- [Prerequisites](#prerequisites)
- [1. Clone](#1-clone)
- [2. Create the Supabase project](#2-create-the-supabase-project)
- [3. Apply the database schema](#3-apply-the-database-schema)
- [4. Get a Google Drive API key](#4-get-a-google-drive-api-key)
- [5. Configure and start the backend](#5-configure-and-start-the-backend)
- [6. Approve your first user](#6-approve-your-first-user)
- [7. Start the frontend](#7-start-the-frontend)
- [8. Run a submission end to end](#8-run-a-submission-end-to-end)
- [Environment variable reference](#environment-variable-reference)
- [Known setup traps](#known-setup-traps)

---

## Prerequisites

| Tool | Version | Notes |
| :--- | :--- | :--- |
| Python | 3.10+ | 3.11 is what CI and the Dockerfile use |
| Node.js | 18+ | 20 is what CI uses |
| Docker | any recent | For Redis and Qdrant |
| A Supabase account | free tier | Postgres + Google OAuth |
| A Google Cloud project | free | For a Drive API key |

Optional, and only for real grading:

| Tool | For |
| :--- | :--- |
| A Groq API key | Auto-parsing pasted rubrics. Free tier is plenty |
| A vLLM endpoint serving Prometheus-7B | The grading judge. Needs ~24 GB VRAM |

You can complete setup and run stages 1–4 without either. Without a judge,
grading writes a placeholder score of 3 for every criterion — see
[trap 2](#known-setup-traps).

---

## 1. Clone

```powershell
git clone https://github.com/Trivo121/hackeval.git
cd hackeval
```

---

## 2. Create the Supabase project

1. Create a project at [supabase.com](https://supabase.com).
2. **Settings → API** — copy three values:
   - Project URL → `SUPABASE_URL`
   - `anon` `public` key → `SUPABASE_ANON_KEY`
   - `service_role` `secret` key → `SUPABASE_SERVICE_KEY`
3. **Authentication → Providers → Google** — enable it, and paste in a Google
   OAuth client ID and secret from
   [Google Cloud Console](https://console.cloud.google.com/apis/credentials)
   (create an *OAuth client ID* of type *Web application*).
4. In that same Google OAuth client, add Supabase's callback as an authorised
   redirect URI. Supabase shows the exact value on the provider page; it looks
   like `https://<project-ref>.supabase.co/auth/v1/callback`.
5. **Authentication → URL Configuration** — set *Site URL* to
   `http://localhost:3000` so the post-login redirect lands back on the dev
   server.

> **Do not swap the two keys.** The backend decodes both JWTs at import and
> asserts their `role` claims, so a swap fails at boot with a clear error rather
> than silently disabling Row Level Security. That check is the reason this
> mistake is recoverable.

---

## 3. Apply the database schema

The repository ships the schema the application requires at
[`db/schema.sql`](../db/schema.sql).

**Supabase Studio → SQL Editor → New query** → paste the file → **Run**.

It creates eight tables, their constraints and indexes, the `updated_at`
triggers, every RLS policy, and the `submission_leaderboard` view. It is
written to be safe to re-run (`create table if not exists`, `drop policy if
exists`).

> That file was reconstructed by reading every Supabase call in the backend. If
> you are pointing at a project that already has these tables, diff before
> applying rather than running it blind. See the header comment in the file.

Confirm with:

```sql
select table_name
  from information_schema.tables
 where table_schema = 'public'
 order by table_name;
```

You should see `evaluation_scores`, `problem_statements`, `processing_jobs`,
`projects`, `scoring_criteria`, `submission_slides`, `submissions`, `users`.

---

## 4. Get a Google Drive API key

HackEval reads Drive with an **API key**, not OAuth — it only ever reads
link-shared folders and never touches a user's own Drive.

1. [Google Cloud Console](https://console.cloud.google.com/) → your project.
2. **APIs & Services → Library** → enable **Google Drive API**.
3. **APIs & Services → Credentials → Create credentials → API key**.
4. Restrict it: **API restrictions → Google Drive API**. Leave application
   restrictions unset for local development.

This becomes `GOOGLE_API_KEY`.

> **Any folder you point HackEval at must be shared as "Anyone with the link can
> view".** An API key carries no user identity, so a private folder returns an
> empty list — which the API reports as `total_files: 0` rather than an error.

---

## 5. Configure and start the backend

```powershell
cd backend
```

### Virtual environment

```powershell
python -m venv venv
.\venv\Scripts\Activate.ps1
```

On Linux or macOS: `python3 -m venv venv && source venv/bin/activate`

### Dependencies

```powershell
pip install -r requirements.txt
```

This is the slow step. To keep PyTorch CPU-only and save several GB, install it
first:

```powershell
pip install torch torchvision --index-url https://download.pytorch.org/whl/cpu
```

### Environment file

```powershell
copy .env.example .env
```

Fill in `SUPABASE_URL`, `SUPABASE_ANON_KEY`, `SUPABASE_SERVICE_KEY` and
`GOOGLE_API_KEY`. See the [full reference](#environment-variable-reference).

### Redis and Qdrant

```powershell
docker run -d -p 6379:6379 --name hackeval_redis redis:7-alpine
```

```powershell
docker run -d -p 6333:6333 -v hackeval_qdrant:/qdrant/storage --name hackeval_qdrant qdrant/qdrant
```

> `backend/docker-compose.yml` starts Redis, the API and one worker — but **not
> Qdrant**, despite the README implying otherwise. Run the container above
> whichever path you take.

### API server

```powershell
uvicorn app.main:app --reload --port 8000
```

Swagger UI: <http://localhost:8000/docs>. A successful boot logs the Qdrant
collection bootstrap; `GET /` should return `{"status":"ok"}`.

### Celery workers

Each pipeline stage has its own queue, and **all three need a consumer**:

```powershell
celery -A app.celery_app worker --loglevel=info -Q extraction,embedding,evaluation -P solo
```

> The command in the README and in `docker-compose.yml` lists only
> `extraction,embedding`. With that command, grading tasks pile up in Redis
> unconsumed and submissions sit in `processing` forever. Use the line above.

`-P solo` is deliberate: PyTorch, SentenceTransformers and EasyOCR hold
non-fork-safe state, and the `prefork` pool can deadlock or double-load models.
Scale with more worker processes, not more concurrency.

To run the stages separately — closer to production, and useful because
extraction is memory-hungry:

```powershell
celery -A app.celery_app worker --loglevel=info -Q extraction -P solo -n extract@%h
```

```powershell
celery -A app.celery_app worker --loglevel=info -Q embedding,evaluation -P solo -n embed@%h
```

---

## 6. Approve your first user

HackEval is invite-only by construction. Signing in creates a `pending` row;
nothing in the product promotes it.

1. Start the frontend ([step 7](#7-start-the-frontend)) and sign in with Google
   once. You will land on the "pending access" screen — that is correct.
2. In **Supabase Studio → SQL Editor**:

```sql
update public.users
   set access_status = 'approved'
 where email = 'you@example.com';
```

3. Reload the app. You should now reach the homepage.

Approval is checked on every request, so this takes effect immediately with no
sign-out needed.

---

## 7. Start the frontend

```powershell
cd ../frontend
```

```powershell
npm install
```

```powershell
copy .env.example .env
```

```
REACT_APP_API_URL=http://localhost:8000
REACT_APP_SUPABASE_URL=https://<project-ref>.supabase.co
REACT_APP_SUPABASE_ANON_KEY=<anon key>
```

Use the **anon** key here, never the service key — this file is compiled into
the browser bundle.

```powershell
npm start
```

Opens <http://localhost:3000>.

> Set `REACT_APP_API_URL` explicitly. The fallback baked into
> `src/services/api.js` is port **8001**, which does not match anything else in
> the project; a missing variable produces connection errors that look like a
> dead backend.

---

## 8. Run a submission end to end

1. Put two or three PDF decks in a Google Drive folder.
2. Share the folder: **Anyone with the link → Viewer**.
3. In the app: **Create Project**.
   - Paste the folder URL and wait for verification.
   - Choose a track mode and add a problem statement or two.
   - Paste a rubric and let it parse, or enter criteria by hand. **Weights must
     total exactly 100** or creation fails with a 400.
4. Launch. The wizard calls `create` → `start-scan` → `start-processing`.
5. Watch the worker log. You should see, per submission:
   `Step1/Fetch` → `Step2/Extract` → `WorkflowB` embedding → `AutoCat` →
   `EvaluationService`.

> The progress screen is **not** connected to the backend — it animates a timer
> with random increments. Trust the worker log and the database, not the bar.

Verify in SQL:

```sql
select s.team_name,
       s.processing_status,
       count(sl.slide_id) as slides,
       s.detection_confidence
  from public.submissions s
  left join public.submission_slides sl using (submission_id)
 group by s.submission_id, s.team_name, s.processing_status, s.detection_confidence
 order by s.team_name;
```

And the scores:

```sql
select * from public.submission_leaderboard order by total_score desc nulls last;
```

---

## Environment variable reference

### Backend — `backend/.env`

| Variable | Required | Default | Purpose |
| :--- | :--- | :--- | :--- |
| `SUPABASE_URL` | **yes** | — | Project URL. Boot fails if absent |
| `SUPABASE_ANON_KEY` | **yes** | — | Must decode to `role: "anon"` |
| `SUPABASE_SERVICE_KEY` | **yes** | — | Must decode to `role: "service_role"` |
| `GOOGLE_API_KEY` | **yes** | `""` | Drive listing and downloads. Absent → every scan silently returns zero files |
| `CELERY_BROKER_URL` | no | `redis://localhost:6379/0` | `redis://redis:6379/0` inside Compose |
| `QDRANT_URL` | no | `http://localhost:6333` | |
| `QDRANT_API_KEY` | no | `""` | Only for Qdrant Cloud |
| `PROMETHEUS_URL` | no | `http://localhost:8000/v1` | vLLM base URL. **The default collides with the API's own port** |
| `VLLM_MODEL` | no | `prometheus-eval/prometheus-7b-v2.0` | |
| `GROQ_API` | no | — | Rubric auto-parse. Absent → that endpoint 500s; manual entry still works |
| `HF_HOME` | no | `D:/hf_cache` | Model cache. **The default is a hardcoded Windows path** |
| `HF_HUB_DISABLE_SYMLINKS_WARNING` | no | `1` | Set in `main.py` |

`GOOGLE_API_KEY` is **missing from `.env.example`** in released versions — if
your `.env.example` has no such line, add it.

`HF_HOME` is set with `os.environ.setdefault` in `app/main.py`, before any model
import, so your own value always wins. On Linux or macOS, or on Windows without
a `D:` drive, set it explicitly:

```
HF_HOME=/home/you/.cache/huggingface
```

### Frontend — `frontend/.env`

| Variable | Required | Fallback | Purpose |
| :--- | :--- | :--- | :--- |
| `REACT_APP_API_URL` | **effectively** | `http://localhost:8001` | Backend base URL. The fallback is wrong — always set this |
| `REACT_APP_SUPABASE_URL` | **yes** | — | Same project as the backend |
| `REACT_APP_SUPABASE_ANON_KEY` | **yes** | — | **anon** key only |

Create React App inlines these at build time, so changing `.env` requires
restarting `npm start`. Everything here ships to the browser.

---

## Known setup traps

**1. The `evaluation` queue has no consumer in the documented command.**
The README and `docker-compose.yml` both start a worker with
`-Q extraction,embedding`. Extraction and embedding then work, submissions
reach `processing`, and nothing ever completes. Include `evaluation` in `-Q`.

**2. `PROMETHEUS_URL` defaults to the API's own port.**
The default `http://localhost:8000/v1` is where you are probably running
uvicorn. The judge call then hits FastAPI, gets a 404, and the error path
returns a **score of 3** with the exception text as feedback — written to the
database as though it were a real grade. If you have no judge, expect every
score to be 3 and check the feedback text before believing any of it.

**3. `GOOGLE_API_KEY` is absent from `.env.example`.**
Without it, `list_files_in_folder` logs an error and returns `[]`. The API
reports `total_files: 0`, which looks identical to an empty folder.

**4. Compose does not start Qdrant.**
Run the Qdrant container separately whichever path you choose.

**5. A private Drive folder looks like an empty one.**
Share as *Anyone with the link → Viewer*.

**6. `HF_HOME` defaults to `D:/hf_cache`.**
Set it explicitly on any machine without a `D:` drive.

**7. Scoring weights must sum to exactly 100.**
Not ~100. The 400 response names the sum it computed.

**8. First run downloads models.**
`all-MiniLM-L6-v2` (~90 MB) on the first embedding task, and EasyOCR weights
(~100 MB) the first time a page has no selectable text. Both are cached under
`HF_HOME` afterwards.

**9. Project creation is not transactional.**
If the `scoring_criteria` insert fails, the project is still created and
returns 200 — then grades nothing, because stage 5 skips submissions with no
criteria. Check the criteria landed:

```sql
select criterion_name, weight from public.scoring_criteria where project_id = '<id>';
```

---

## Docker Compose

```powershell
cd backend
```

```powershell
docker-compose up --build
```

Starts Redis, the API on `:8000`, and one Celery worker. Note before relying on
it:

- **No Qdrant service** — run the container yourself.
- **The worker omits the `evaluation` queue** — edit the `command:` in
  `docker-compose.yml` to `-Q extraction,embedding,evaluation`.
- **No frontend service** — there is no `frontend/Dockerfile`; run `npm start`
  locally.
- It reads `backend/.env` via `env_file`, so complete that first.
- A named volume keeps the HuggingFace cache across restarts, so only the first
  run pays the model download.

---

## Next steps

- [SYSTEM_DESIGN.md](SYSTEM_DESIGN.md) — how the pieces fit together
- [API_REFERENCE.md](API_REFERENCE.md) — every endpoint
- [TROUBLESHOOTING.md](TROUBLESHOOTING.md) — when the pipeline stalls
- [KNOWN_GAPS.md](KNOWN_GAPS.md) — verified gaps, several of them good first issues
- [CONTRIBUTING.md](../CONTRIBUTING.md) — branch naming, commits, PRs
