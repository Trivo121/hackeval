<div align="center">

# HackEval 🚀
### Intelligent Hackathon Submission Evaluation & Management System

[![CI](https://github.com/Trivo121/hackeval/actions/workflows/ci.yml/badge.svg)](https://github.com/Trivo121/hackeval/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![PRs Welcome](https://img.shields.io/badge/PRs-welcome-brightgreen.svg?style=flat-square)](CONTRIBUTING.md)
[![GitHub contributors](https://img.shields.io/github/contributors/Trivo121/hackeval)](https://github.com/Trivo121/hackeval/graphs/contributors)
[![GitHub issues](https://img.shields.io/github/issues/Trivo121/hackeval)](https://github.com/Trivo121/hackeval/issues)
[![GitHub stars](https://img.shields.io/github/stars/Trivo121/hackeval?style=social)](https://github.com/Trivo121/hackeval)
[![FastAPI](https://img.shields.io/badge/FastAPI-005571?style=flat&logo=fastapi)](https://fastapi.tiangolo.com)
[![React](https://img.shields.io/badge/React-20232A?style=flat&logo=react&logoColor=61DAFB)](https://react.dev)
[![Python](https://img.shields.io/badge/Python-3.10+-3776AB?style=flat&logo=python&logoColor=white)](https://www.python.org/)
[![Celery](https://img.shields.io/badge/Celery-37814A?style=flat&logo=celery&logoColor=white)](https://docs.celeryq.dev/)

<p align="center">
  <b>An open-source, asynchronous AI pipeline that turns a Drive folder of hackathon pitch decks into scored, auditable evaluations.</b>
</p>

[Documentation](docs/) • [Architecture](docs/SYSTEM_DESIGN.md) • [Quickstart](#-quickstart) • [Contribute](#-contributing) • [Known Gaps](docs/KNOWN_GAPS.md)

</div>

---

## 🌟 Open Source — Looking for Contributors!

> [!IMPORTANT]
> **We are actively welcoming contributors.** Typo fixes, refactors, a new LLM
> provider, UI polish, tests — every pull request is warmly appreciated.

- 🎯 **Beginner friendly** — [KNOWN_GAPS.md](docs/KNOWN_GAPS.md) lists eighteen
  verified, well-scoped issues with the file, the consequence and a suggested
  fix for each. Several are one-liners.
- 🤝 **Fast reviews** — PRs are reviewed promptly by the maintainer.
- 💡 **Shape the roadmap** — ideas for agentic judges, better rubrics or new
  integrations are very welcome.

👉 **[How to contribute](#-contributing)** · **[CONTRIBUTING.md](CONTRIBUTING.md)**

---

## 💡 What it does

Evaluating hundreds of hackathon decks by hand is slow, inconsistent between
reviewers, and impossible to audit afterwards. HackEval takes a Google Drive
folder of PDF submissions and a rubric, and produces a scored dataset.

Point it at a folder, define your criteria and problem statements, and it:

1. **Ingests** — enumerates every PDF and registers it as a submission
2. **Extracts** — pulls per-page text, tables and OCR from each deck
3. **Embeds** — maps every page into a shared 384-dimensional vector space
4. **Categorises** — infers which problem statement each team actually addressed
5. **Grades** — scores each submission against each rubric criterion with an LLM
   judge, storing a 1–5 score and written feedback per criterion

Every stage runs asynchronously, so one corrupt PDF cannot stall a batch of
three hundred.

---

## 🏛️ Architecture at a glance

```mermaid
graph LR
    U(["Organiser"]) --> SPA["React SPA"]
    SPA -->|"Bearer JWT"| API["FastAPI"]
    API --> PG[("Supabase<br/>Postgres + Auth")]
    API -->|enqueue| R[("Redis")]

    R --> W1["extraction<br/><i>PyMuPDF + EasyOCR</i>"]
    R --> W2["embedding<br/><i>MiniLM-L6-v2</i>"]
    R --> W3["evaluation<br/><i>Prometheus-7B</i>"]

    W1 --> D["Google Drive"]
    W1 & W2 & W3 --> PG
    W2 --> QD[("Qdrant")]
    W3 --> V["vLLM judge"]
```

Three tiers: a stateless API, three independently scalable worker pools — one
per pipeline stage — and two stores, where Postgres is authoritative and Qdrant
holds rebuildable derived vectors.

Authorisation is enforced by **Postgres Row Level Security**: the API passes the
caller's JWT through to the database, so the database decides which rows exist
rather than application code remembering to check.

📖 **[Full system design →](docs/SYSTEM_DESIGN.md)**

---

## 🛠️ Technology

| Layer | Stack |
| :--- | :--- |
| **Frontend** | React 18, Tailwind CSS, Lucide Icons |
| **API** | FastAPI (Python 3.10+), fully async |
| **Queue** | Celery + Redis, one queue per stage |
| **Database & Auth** | Supabase — Postgres with RLS, Google OAuth |
| **Vectors** | Qdrant (`all-MiniLM-L6-v2`, 384-d, cosine) |
| **Extraction** | PyMuPDF, with EasyOCR fallback for image-only pages |
| **Judge** | Prometheus-7B v2.0 via vLLM |
| **Rubric parsing** | Groq `llama-3.1-8b-instant` |

---

## 🚀 Quickstart

Full walkthrough — Supabase, Drive API key, schema, approving your first user —
is in **[docs/SETUP.md](docs/SETUP.md)**. The short version:

**1. Clone and create the database**

```powershell
git clone https://github.com/Trivo121/hackeval.git
cd hackeval
```

Apply [`db/schema.sql`](db/schema.sql) in your Supabase project's SQL Editor.

**2. Backend**

```powershell
cd backend; python -m venv venv; .\venv\Scripts\Activate.ps1; pip install -r requirements.txt
```

```powershell
copy .env.example .env
```

Fill in `SUPABASE_URL`, `SUPABASE_ANON_KEY`, `SUPABASE_SERVICE_KEY` and
`GOOGLE_API_KEY`.

**3. Redis and Qdrant**

```powershell
docker run -d -p 6379:6379 --name hackeval_redis redis:7-alpine
```

```powershell
docker run -d -p 6333:6333 -v hackeval_qdrant:/qdrant/storage --name hackeval_qdrant qdrant/qdrant
```

**4. API and workers**

```powershell
uvicorn app.main:app --reload --port 8000
```

```powershell
celery -A app.celery_app worker --loglevel=info -Q extraction,embedding,evaluation -P solo
```

> All three queues need a consumer. Omitting `evaluation` is the most common
> setup mistake — the pipeline runs to categorisation and then silently stops.

**5. Frontend**

```powershell
cd ../frontend; npm install; copy .env.example .env; npm start
```

Then **[approve your first user](docs/SETUP.md#6-approve-your-first-user)** —
sign-in creates a `pending` account and nothing in the product promotes it.

Swagger UI: <http://localhost:8000/docs> · App: <http://localhost:3000>

---

## 📚 Documentation

| Document | Contents |
| :--- | :--- |
| **[SYSTEM_DESIGN.md](docs/SYSTEM_DESIGN.md)** | Architecture, pipeline internals, concurrency, security model, design trade-offs, failure modes |
| **[SETUP.md](docs/SETUP.md)** | Local development from zero, environment reference, setup traps |
| **[API_REFERENCE.md](docs/API_REFERENCE.md)** | All fourteen endpoints with real request/response bodies |
| **[DATA_MODEL.md](docs/DATA_MODEL.md)** | Column-level schema, Qdrant payloads, diagnostic queries |
| **[DEPLOYMENT.md](docs/DEPLOYMENT.md)** | Topology, AWS sizing, running the judge, pre-flight checklist |
| **[TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md)** | Symptom-first guide to a stalled pipeline |
| **[KNOWN_GAPS.md](docs/KNOWN_GAPS.md)** | Eighteen verified gaps, each with a fix |
| **[`db/schema.sql`](db/schema.sql)** | Executable DDL with constraints and RLS policies |

---

## 📁 Repository layout

```
hackeval/
├── backend/
│   ├── app/
│   │   ├── main.py              FastAPI assembly, CORS, Qdrant bootstrap
│   │   ├── database.py          Supabase clients; RLS-scoped per-request client
│   │   ├── celery_app.py        Queue routing
│   │   ├── schemas.py           Pydantic contracts
│   │   ├── routes/              auth.py, projects.py
│   │   └── services/            Pipeline stages and business logic
│   ├── Dockerfile
│   ├── docker-compose.yml
│   └── requirements.txt
├── frontend/
│   └── src/
│       ├── App.js               Session bootstrap and page state machine
│       ├── pages/               Landing, Login, Homepage, CreateProject, …
│       ├── components/
│       └── services/            api.js, auth.js
├── db/
│   └── schema.sql               Tables, constraints, RLS policies
└── docs/                        Architecture and operations documentation
```

---

## 🤝 Contributing

Contributions of every size are welcome.

**Looking for something to work on?** [KNOWN_GAPS.md](docs/KNOWN_GAPS.md) is the
best starting point — eighteen verified issues, each with the file, the
user-visible consequence, and a suggested fix. Highlights:

- **[#9](docs/KNOWN_GAPS.md#9-the-evaluation-queue-has-no-consumer)** — the
  `evaluation` queue has no consumer in Compose or the docs *(one-liner)*
- **[#2](docs/KNOWN_GAPS.md#2-the-leaderboard-does-not-exist-end-to-end)** — the
  leaderboard page exists but its endpoint does not *(self-contained feature)*
- **[#5](docs/KNOWN_GAPS.md#5-criterion-descriptions-are-generated-then-discarded)** —
  rubric descriptions are generated, then discarded before the judge sees them
  *(biggest lever on grading quality)*
- **[#17](docs/KNOWN_GAPS.md#17-no-tests)** — no tests exist; several pure
  functions need no heavy dependencies to cover

Other welcome directions: multi-provider LLM fallback (OpenAI, Gemini, Claude,
Groq), a visual rubric builder, CSV/PDF export, and dark/light theming.

**Workflow**

```powershell
git checkout -b feat/my-new-feature
```

Commit with [Conventional Commits](https://www.conventionalcommits.org/), push
to your fork, and open a PR against `main` with the template filled in. If you
change behaviour the docs describe, please update the docs in the same PR.

Full conventions: **[CONTRIBUTING.md](CONTRIBUTING.md)**

---

## 👤 Maintainer

| Maintainer | GitHub | Role |
| :--- | :--- | :--- |
| **Viswa** | [@Trivo121](https://github.com/Trivo121) | Lead Architect & Maintainer |

Open an issue for questions, bugs or feature discussion.

---

## 🛡️ Code of Conduct

All contributors are expected to uphold our
[Code of Conduct](CODE_OF_CONDUCT.md).

## 📄 License

[MIT](LICENSE) — free to use, modify, distribute and build on.

---

<div align="center">
  <b>Made with ❤️ by <a href="https://github.com/Trivo121">Trivo121</a> and the Open Source Community.</b><br>
  <i>⭐ If you find HackEval useful, consider giving it a star.</i>
</div>
