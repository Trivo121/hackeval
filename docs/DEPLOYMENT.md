# Deployment

Running HackEval beyond a laptop.

This describes a reference topology and the changes the current code needs
before it is production-ready. It is a deployment *guide*, not a record of a
running production system — read the [pre-flight checklist](#pre-flight-checklist)
before pointing real users at it.

- [Topology](#topology)
- [Docker Compose](#docker-compose)
- [AWS reference sizing](#aws-reference-sizing)
- [The judge](#the-judge)
- [Pre-flight checklist](#pre-flight-checklist)
- [Scaling](#scaling)
- [Backup and recovery](#backup-and-recovery)

---

## Topology

```mermaid
graph TB
    U["Organisers"] --> CDN["Static host / CDN<br/><i>CRA production build</i>"]
    U --> LB["HTTPS load balancer"]

    LB --> API1["FastAPI :8000"]
    LB --> API2["FastAPI :8000"]

    API1 & API2 --> R[("Redis<br/><i>broker</i>")]
    API1 & API2 --> SB[("Supabase<br/><i>Postgres + Auth</i>")]
    API1 & API2 --> QD[("Qdrant")]

    R --> WE["Workers: extraction<br/><i>CPU + memory</i>"]
    R --> WM["Workers: embedding<br/><i>CPU or GPU</i>"]
    R --> WV["Workers: evaluation<br/><i>I/O-bound</i>"]

    WE & WM & WV --> SB
    WM --> QD
    WE --> GD["Google Drive API"]
    WV --> VL["vLLM<br/><i>Prometheus-7B, GPU</i>"]
```

Five things to deploy: the static frontend, the API, three worker pools, Redis,
and Qdrant. Supabase is managed. The judge is either managed or a GPU node you
own.

The frontend is a static bundle — `npm run build` produces `frontend/build/`,
which goes on any static host (S3 + CloudFront, Netlify, Vercel, nginx). It
needs no Node runtime. Remember that `REACT_APP_*` values are inlined at build
time, so a config change means a rebuild.

---

## Docker Compose

`backend/docker-compose.yml` is the quickest path to a single-host deployment,
but it is incomplete as shipped. Three changes are needed:

**1. Add Qdrant.** The compose file has no Qdrant service, so `QDRANT_URL`
resolves to nothing and embedding fails.

```yaml
  qdrant:
    image: qdrant/qdrant:latest
    container_name: hackeval_qdrant
    ports:
      - "6333:6333"
    volumes:
      - qdrant_data:/qdrant/storage
    restart: unless-stopped
```

Add `qdrant_data:` under `volumes:`, set `QDRANT_URL=http://qdrant:6333` in the
`api` and `celery_worker` environments, and add `qdrant` to both `depends_on`
lists.

**2. Consume the `evaluation` queue.** The worker command is

```yaml
command: celery -A app.celery_app worker --loglevel=info -Q extraction,embedding -P solo
```

which leaves grading tasks unconsumed forever. Change it to:

```yaml
command: celery -A app.celery_app worker --loglevel=info -Q extraction,embedding,evaluation -P solo
```

**3. Pin the image tags.** `redis:7-alpine` is fine; `qdrant/qdrant:latest`
should be pinned to a release before production.

The `version: '3.8'` key at the top is obsolete in Compose v2 and emits a
warning. Harmless, but safe to delete.

### Notes on the Dockerfile

`backend/Dockerfile` installs CPU-only PyTorch *before* `requirements.txt`, so
pip resolves the already-satisfied dependency and skips the multi-gigabyte CUDA
wheels. Keep that ordering if you edit it.

It defines no `CMD` — the command comes from Compose. Running the image
directly does nothing useful, which is intentional given that the same image
serves as both API and worker.

It also copies the whole build context after dependency installation, so
`backend/.dockerignore` is what keeps `.env` and `venv/` out of the image.
Verify it is present before building.

---

## AWS reference sizing

Indicative starting points, not measured capacity. The judge dominates both
cost and latency; everything else is modest.

| Component | Role | Suggested instance | Why |
| :--- | :--- | :--- | :--- |
| **API** | FastAPI, behind an ALB | `t3.large` ×2 | Burst-capable; the tier is stateless so two small nodes beat one large |
| **Extraction workers** | PDF fetch, PyMuPDF, EasyOCR | `c6i.xlarge` | CPU and memory bound. OCR holds large bitmaps; prefer more nodes over more concurrency |
| **Embedding workers** | MiniLM inference | `g4dn.xlarge` | A T4 accelerates batch encoding. `c6i.xlarge` is adequate at small scale |
| **Evaluation workers** | vLLM client | `t3.medium` | Almost entirely HTTP wait |
| **Redis** | Broker | ElastiCache `cache.t3.micro` | Task payloads are two UUIDs |
| **Qdrant** | Vectors | `m5.large` + EBS gp3 | `on_disk=True` trades RAM for disk |
| **Judge** | Prometheus-7B via vLLM | `g5.xlarge` | 24 GB A10G is the practical floor for a 7B at low latency |
| **Postgres + Auth** | Supabase | managed | |

### Cost shape

At rest the judge is the whole bill — a `g5.xlarge` costs more per hour than
every other component combined. Because grading is queue-driven and bursty,
the single biggest saving is **not running the judge continuously**: scale the
`evaluation` worker pool and the GPU node to zero between hackathons and bring
them up for a grading run. The pipeline tolerates this natively, since tasks
simply wait in Redis.

If you would rather not operate a GPU at all, the natural alternative is to
point `PROMETHEUS_URL` at a hosted OpenAI-compatible endpoint. The client in
`evaluation_service.py` speaks plain `/chat/completions`, so any compatible
provider works — but the `[RESULT]` parsing expects Prometheus's absolute-grading
output format, so a general chat model needs a prompt and parser change too.
Multi-provider support is an open contribution area.

---

## The judge

`evaluation_service.py` posts to `{PROMETHEUS_URL}/chat/completions` with
`max_tokens=1024`, `temperature=0.1` and a 120-second timeout.

Minimal self-hosted setup:

```bash
pip install vllm
python -m vllm.entrypoints.openai.api_server \
  --model prometheus-eval/prometheus-7b-v2.0 \
  --port 8001 \
  --max-model-len 4096
```

Then `PROMETHEUS_URL=http://<host>:8001/v1`.

> **Never leave this pointing at port 8000 on a host that also runs the API.**
> The grading call then hits FastAPI, receives a 404, and the error handler
> writes **`score=3`** with the exception text as feedback — stored exactly like
> a genuine grade. See [KNOWN_GAPS.md](KNOWN_GAPS.md) #1.

**Sizing the context.** Submission text is truncated to 20 000 characters, which
is roughly 5–6k tokens, plus the rubric scaffold. `--max-model-len 4096` will
truncate mid-prompt on long decks; 8192 is a safer floor if VRAM allows.

**Throughput.** One call per criterion per submission. A 300-submission event
with 5 criteria is 1 500 calls. At ~4 s each that is well over an hour
serialised — vLLM's continuous batching is what makes it tractable, so give the
`evaluation` pool enough workers to keep the batch full.

---

## Pre-flight checklist

Work through this before real users. Each item is a verified property of the
current code, not speculation.

- [ ] **Pin CORS.** `app/main.py` sets `allow_origins=["*"]` with
      `allow_credentials=True`. Replace the wildcard with your frontend origin.
- [ ] **Add a worker for the `evaluation` queue.** Otherwise nothing is ever
      graded.
- [ ] **Point `PROMETHEUS_URL` at a real judge**, or accept that every score is
      a placeholder 3.
- [ ] **Set `HF_HOME`** to a real path on a volume that survives restarts.
      The code default is `D:/hf_cache`.
- [ ] **Confirm `GOOGLE_API_KEY` is set** — a missing key makes every scan
      return zero files with no error.
- [ ] **Restrict the Drive API key** to the Drive API, and ideally by IP.
- [ ] **Verify RLS is enabled** on all eight tables. The API is only as safe as
      its policies:
      ```sql
      select tablename, rowsecurity from pg_tables where schemaname = 'public';
      ```
- [ ] **Never ship the service key to the browser.** Only `REACT_APP_*`
      variables reach the bundle, and only the anon key belongs there.
- [ ] **Add the unique constraint on `evaluation_scores`** *together with* the
      code change to upsert, or retries will duplicate scores.
- [ ] **Put a rate limit in front of `/projects/parse-rubric`** — it proxies to
      a paid LLM with no per-user quota.
- [ ] **Replace `print()` with structured logging** in `pdf_processor.py` and
      `google_drive.py` if you want usable production logs.
- [ ] **Schedule `recover-stuck`**, or accept manual intervention when a worker
      dies mid-task.
- [ ] **Decide what happens to Drive folders after an event.** Submissions stay
      world-readable by link for as long as the folder does.

---

## Scaling

The queue split is the scaling story: each stage has a different cost profile
and scales independently.

| Queue | Bound by | Scale by | Watch |
| :--- | :--- | :--- | :--- |
| `extraction` | Memory (OCR bitmaps), Drive latency | More worker containers, concurrency 1–2 | RSS during OCR-heavy batches |
| `embedding` | Model inference | GPU, or more containers; raise `batch_size` above 5 once OCR is not co-resident | Queue depth |
| `evaluation` | External LLM latency | Many workers per GPU; the judge is the real limit | vLLM queue time |

Two code-level constants currently cap throughput:

- `worker_concurrency=4` in `celery_app.py` is overridden by `-P solo` in every
  documented command, so effective in-process concurrency is 1.
- `batch_size=5` in the embedding call is small because workers share a process
  with PyTorch and EasyOCR. Dedicated embedding workers can go far higher.

**Database.** The heaviest read is `GET /projects/{id}/details`, which issues
one slide-count query per submission. That N+1 is what will bite first at a few
hundred submissions.

**A hard ceiling worth knowing:** `list_files_in_folder` requests
`pageSize=1000` and does not paginate, so a folder with more than 1000 PDFs is
silently truncated. Above that, submissions go missing with no error anywhere.

---

## Backup and recovery

**Postgres is the only authoritative store.** Supabase provides automated
backups on paid plans; verify the retention matches your needs, since
everything else can be rebuilt from it.

**Qdrant is derived state.** To rebuild after a loss:

```sql
update public.submission_slides set qdrant_indexed = false, qdrant_indexed_at = null;
update public.problem_statements  set qdrant_indexed = false, qdrant_indexed_at = null;
```

Then re-run stage 3 per submission. Because Qdrant point ids are Postgres row
ids, every upsert is idempotent and a rebuild cannot duplicate vectors.

**Redis holds no durable state.** A flush loses only in-flight tasks; the
`processing_jobs` rows survive and `recover-stuck` re-queues the affected
submissions.

**PDFs are never stored.** They are streamed from Drive into memory per task.
That keeps the system free of file storage, but it also means **the Drive folder
is part of your recovery story** — if a team deletes their file, that submission
cannot be re-extracted. Only the already-extracted text remains.

---

## Related

- [SETUP.md](SETUP.md) — local development, environment variables
- [SYSTEM_DESIGN.md](SYSTEM_DESIGN.md#14-performance-and-scaling) — where time
  goes and why the stages are split
- [TROUBLESHOOTING.md](TROUBLESHOOTING.md) — diagnosing a stalled pipeline
- [KNOWN_GAPS.md](KNOWN_GAPS.md) — the gaps this checklist refers to
