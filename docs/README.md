# HackEval Documentation

Everything about how HackEval works, how to run it, and where it falls short.

These documents describe the system **as implemented**, not as aspired to. Where
code and intent diverge, the divergence is stated and tracked rather than
smoothed over.

---

## Start here

| If you want to… | Read |
| :--- | :--- |
| Run it on your machine | **[SETUP.md](SETUP.md)** |
| Understand how it works | **[SYSTEM_DESIGN.md](SYSTEM_DESIGN.md)** |
| Call the API | **[API_REFERENCE.md](API_REFERENCE.md)** |
| Know the schema | **[DATA_MODEL.md](DATA_MODEL.md)** |
| Fix a stalled pipeline | **[TROUBLESHOOTING.md](TROUBLESHOOTING.md)** |
| Deploy it | **[DEPLOYMENT.md](DEPLOYMENT.md)** |
| Find something to work on | **[KNOWN_GAPS.md](KNOWN_GAPS.md)** |

---

## The documents

### [SYSTEM_DESIGN.md](SYSTEM_DESIGN.md)

The main architecture document. System context, the three tiers, a
component-by-component inventory, control and data flows as sequence diagrams,
the five pipeline stages in detail, the vector store design, the execution and
concurrency model, both state machines, the security model, a table of design
decisions with the trade-off each one accepted, failure modes, and scaling
characteristics.

Read §5 (control and data flows) and §6 (the pipeline) first if you only read
two sections.

### [SETUP.md](SETUP.md)

Local development from a fresh clone: Supabase project, database schema, Google
Drive API key, backend, workers, frontend, and approving your first user. Ends
with a complete environment variable reference and nine setup traps that each
cost someone an afternoon.

### [API_REFERENCE.md](API_REFERENCE.md)

All fourteen endpoints with real request and response bodies, auth level,
error cases, and the behaviour Swagger does not show — several handlers return
bare dicts that no Pydantic model documents. Also records the one endpoint the
frontend calls that does not exist.

### [DATA_MODEL.md](DATA_MODEL.md)

Column-level reference for all eight Postgres tables and both Qdrant payload
schemas, including which columns are written but never read, how the two stores
stay consistent, every enumerated value, and a set of diagnostic queries.

### [DEPLOYMENT.md](DEPLOYMENT.md)

Reference topology, the three changes `docker-compose.yml` needs before it
works, AWS sizing, running the judge, and a pre-flight checklist of things to
settle before real users.

### [TROUBLESHOOTING.md](TROUBLESHOOTING.md)

Organised by symptom, starting with one query that tells you which stage a
submission died in. Covers startup failures, auth, Drive scanning, extraction,
embedding, categorisation and grading, plus recovery actions.

### [KNOWN_GAPS.md](KNOWN_GAPS.md)

Eighteen verified gaps between documentation and implementation, each with the
file, the consequence and a fix. Two are critical. Several are good first
issues.

---

## Elsewhere in the repository

| Path | Contents |
| :--- | :--- |
| [`db/schema.sql`](../db/schema.sql) | Executable DDL: tables, constraints, indexes, triggers, RLS policies, leaderboard view |
| [`../CONTRIBUTING.md`](../CONTRIBUTING.md) | Branch naming, commit conventions, PR process |
| [`../CODE_OF_CONDUCT.md`](../CODE_OF_CONDUCT.md) | Contributor Covenant |
| [`../.github/workflows/ci.yml`](../.github/workflows/ci.yml) | Lint, byte-compile, frontend build |

---

## Reading order for a new contributor

1. [SETUP.md](SETUP.md) — get it running, including a real submission end to end
2. [SYSTEM_DESIGN.md §5–6](SYSTEM_DESIGN.md#5-control-and-data-flows) — follow a
   submission through the pipeline
3. [KNOWN_GAPS.md](KNOWN_GAPS.md) — pick something
4. [DATA_MODEL.md](DATA_MODEL.md) and [API_REFERENCE.md](API_REFERENCE.md) — as
   reference while you work

---

## A note on accuracy

Every factual claim in these documents was checked against the source on `main`.
Where something is unverified or reconstructed rather than observed — notably
[`db/schema.sql`](../db/schema.sql), which was rebuilt from the application's
Supabase calls because the repository contains no migrations — the document says
so at the point it matters.

If you change behaviour these documents describe, please update them in the same
pull request. A doc that is wrong is worse than one that is missing.
