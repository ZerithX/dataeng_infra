# Dependency Risk Mart — Source Access Plan (G2, EV-G2-04)

Version 0.1 · 12 November 2026 · prepared with AI assistance (Claude), reviewed by the group.

All sources are public or owned by the group. No production system, LABFIK data or personal data is accessed,
so Zabbix / OCS Inventory authorization does not apply. Approval_Status in the workbook = `N/A_PUBLIC`.
The independent case itself still needs written instructor approval (G2 gate).

## 1. Access per source

| ID | Source | Endpoint(s) | Auth | Throttle / limit | Feasibility evidence (EV-G1-01, 11 Nov 2026) |
| --- | --- | --- | --- | --- | --- |
| SRC-01 | Application manifests | Files in the group's repositories | None | n/a | 3 manifests, 20 dependencies |
| SRC-02 | PyPI JSON API | `GET https://pypi.org/pypi/{name}/json` | None | 0.2 s between calls | 8 calls, 0 errors |
| SRC-02 | npm registry | `GET https://registry.npmjs.org/{name}` | None | 0.2 s | 8 calls, 0 errors |
| SRC-02 | Packagist | `GET https://repo.packagist.org/p2/{vendor}/{package}.json` | None | 0.2 s | 4 calls, 0 errors |
| SRC-03 | OSV.dev | `POST https://api.osv.dev/v1/querybatch`, `GET /v1/vulns/{id}` | None | 0.2 s | 266 calls, 0 errors |
| SRC-04 | deps.dev | `GET https://api.deps.dev/v3/systems/{system}/packages/{name}/versions/{version}`, `GET /v3/projects/{id}` | None | 0.2 s | 32 calls, 0 errors; no Packagist coverage |
| SRC-05 | GitHub REST API | `GET https://api.github.com/repos/{owner}/{repo}` | Fine-grained token (optional for the sample) | 1 s; about 60 req/h without token, 5,000 req/h with token | 20 calls, 1 HTTP 404 (`substack/minimist`) |

## 2. Terms and licences to record before G2 sign-off

The rows below are what the group must check on each provider's own pages and record in workbook sheet
**Sources** (column Authorization_Ref). Nothing here has been confirmed yet.

| Source | What to check | Where |
| --- | --- | --- |
| PyPI | API usage policy, acceptable use | pypi.org documentation |
| npm | Registry acceptable use / rate guidance | docs.npmjs.com |
| Packagist | Metadata API usage notes | packagist.org/apidoc |
| OSV.dev | Data licence of each contributing database (e.g. GitHub Advisory Database, PyPA advisory database) | osv.dev documentation, each database's licence file |
| deps.dev | API terms of service | deps.dev / docs.deps.dev |
| GitHub | API terms, rate limits, token scopes | docs.github.com (REST API, fine-grained tokens) |

## 3. Secrets

- `GITHUB_TOKEN` lives only in `.env` (git-ignored). `compose.yaml` passes it to the Workbench and Airflow containers.
- Each member creates their own fine-grained token: **public repositories, read-only**, no other permissions, short expiry.
- The token is never printed in logs, workbook, report or screenshots. Rotate it if exposed.

## 4. Database access (least privilege)

| Role | Can | Cannot | Test |
| --- | --- | --- | --- |
| `dep_loader` | INSERT into `raw`, write `ops` | Read or write `stg`, `mart` | TEST-SEC-03 (planned) |
| `dep_transformer` | Read `raw`; write `stg`, `mdm`, `dq`, `mart`, `ops`; create views in `semantic` | — | — |
| `analyst_ro` | SELECT on `semantic` | Any other schema | Tested 12 Nov 2026: denied on `raw` and `mart` |

Roles are created without passwords by `05-dep-mart.sql`; set passwords by hand (`ALTER ROLE ... PASSWORD`) and never commit them.

## 5. Personal data and minimisation

- PyPI `author_email` / `maintainer_email` and npm `maintainers[].email` exist in raw responses. They are **not staged**.
- Raw responses are kept until project closure, then deleted with the database volume.
