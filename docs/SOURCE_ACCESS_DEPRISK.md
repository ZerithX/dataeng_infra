# Dependency Risk Mart — Source Access Plan (G2, EV-G2-04)

Version 0.1 · 12 November 2026 · prepared with AI assistance (Claude), reviewed by the group.

All sources are public or owned by the group. No production system, LABFIK data or personal data is accessed,
so Zabbix / OCS Inventory authorization does not apply. Approval_Status in the workbook = `N/A_PUBLIC`.
The independent case itself still needs written instructor approval (G2 gate).

## 1. Access per source

| ID | Source | Endpoint(s) | Auth | Throttle / limit | Feasibility evidence (EV-G1-01, 11 Nov 2026) |
| --- | --- | --- | --- | --- | --- |
| SRC-01 | Application lockfiles | Public: `GET https://raw.githubusercontent.com/{owner}/{repo}/{sha}/{file}` (3 RealWorld apps, `ops.app_inventory`). Private: local file `workspace/data/manifests/private/<pseudonym>/bun.lock`, read by Hop | None; no token for the private app (file copied by the permitted owner) | 1 s | G1: 3 sample manifests, 20 dependencies. WP2 (26 Nov 2026): 5 public files, 910 lockfile entries in 3 apps |
| SRC-02A | PyPI JSON API | `GET https://pypi.org/pypi/{name}/json` | None | 0.2 s between calls | 8 calls, 0 errors |
| SRC-02B | npm registry | `GET https://registry.npmjs.org/{name}` | None | **1 s** (crawler policy: 1 req/s or less) | 8 calls, 0 errors |
| SRC-02C | Packagist | `GET https://repo.packagist.org/p2/{vendor}/{package}.json` | None; **User-Agent with mailto required** | 0.2 s; max 10 concurrent; not at XX:00 | 4 calls, 0 errors |
| SRC-03 | OSV.dev | `POST https://api.osv.dev/v1/querybatch`, `GET /v1/vulns/{id}` | None | 0.2 s | 266 calls, 0 errors |
| SRC-04 | deps.dev | `GET https://api.deps.dev/v3/systems/{system}/packages/{name}/versions/{version}`, `GET /v3/projects/{id}` | None | 0.2 s | 32 calls, 0 errors; no Packagist coverage |
| SRC-05 | GitHub REST API | `GET https://api.github.com/repos/{owner}/{repo}` | Fine-grained token (optional for the sample) | 1 s; 60 req/h without token, 5,000 req/h with token; honour `retry-after` | 20 calls, 1 HTTP 404 (`substack/minimist`) |
| SRC-06 | CISA KEV catalog | `GET https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json` | None | One request per run | 26 Nov 2026 (`WP1-LIVE-1`): 1 call, catalog 2026.11.25, 1,805 CVEs |
| SRC-07 | FIRST EPSS API | `GET https://api.first.org/data/v1/epss?cve=<list>&limit=100` | None | 1 s; <= 80 CVEs per call (`cve` max 2,000 characters); no published rate limit | 26 Nov 2026 (`WP1-LIVE-1`): 3 calls, 179 of 180 CVEs scored |

## 2. Terms and licences (checked 12 November 2026)

Read on the providers' own pages on 12 November 2026. Each member should open the links once and confirm;
the Authorization_Ref column of workbook sheet **Sources** carries the same summary.

| Source | What the terms say | Consequence for this project | Reference |
| --- | --- | --- | --- |
| PyPI | API collection is not "scraping"; no "undue burden on our servers"; data may not be used for spam, personal data only for the purpose authorised | Allowed. Throttle kept; maintainer e-mails not staged (GOV-02) | [Acceptable Use Policy](https://policies.python.org/pypi.org/Acceptable-Use-Policy/), [Terms of Use](https://policies.python.org/pypi.org/Terms-of-Use/) |
| npm | Public metadata may be read; automated access at "1 request per second or less", else IP/user-agent may be banned | Allowed. **npm throttle raised from 0.2 s to 1 s** | [Crawler policy](https://docs.npmjs.com/policies/crawlers), [Open-Source Terms](https://docs.npmjs.com/policies/open-source-terms) |
| Packagist | p2 is "the preferred way"; send a User-Agent with `mailto=`; max 10 concurrent requests; avoid jobs at midnight or XX:00 | Allowed. **User-Agent `DEP_USER_AGENT` added; DAG moved to 03:17 WIB** | [API documentation](https://packagist.org/apidoc) |
| OSV.dev | Each source keeps its own licence: GitHub Advisory Database and PyPA advisory database are CC-BY 4.0 | Allowed with **attribution** in report and dashboard ("Vulnerability data: OSV.dev, GitHub Advisory Database, PyPA advisory database, CC-BY 4.0") | [OSV data sources](https://google.github.io/osv.dev/data) |
| deps.dev | API use subject to Google APIs Terms of Service; generated data CC-BY 4.0; caching "expressly permitted" | Allowed with attribution; storing responses in raw is permitted | [google/deps.dev](https://github.com/google/deps.dev) |
| GitHub | 60 req/h unauthenticated, 5,000 req/h with a personal token; secondary limit 900 points/min; continuing while limited "may result in the banning of your integration" | Allowed. 1 s throttle; Hop/Airflow must stop and wait on HTTP 403/429 using `retry-after` | [REST API rate limits](https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api) |
| RealWorld apps (gothinkster) | MIT licence (Node: declared in `package.json`; Flask and Laravel: repository licence, archived repositories) | Allowed; files read at a pinned commit, only package names and versions are staged | [node](https://github.com/gothinkster/node-express-realworld-example-app), [flask](https://github.com/gothinkster/flask-realworld-example-app), [laravel](https://github.com/gothinkster/laravel-realworld-example-app) |
| Private application (`app-private-01`) | Written permission of the owner, including sending package names and versions to OSV, npm, deps.dev, GitHub and EPSS | Allowed under that permission. Proof is kept outside the repository; the workbook Sources sheet holds the reference. Pseudonym in all outputs; lockfile never committed | — |
| CISA KEV | Distributed under Creative Commons 0 1.0; reuse does not authorise use of the CISA logo or DHS seal | Allowed; no logo used. Checked 26 Nov 2026 | [KEV licence](https://www.cisa.gov/sites/default/files/licenses/kev/license.txt), [kev-data](https://github.com/cisagov/kev-data) |
| FIRST EPSS | Free, no registration; attribution requested in publications and products; API is for lookup, bulk users should take the daily CSV | Allowed with **attribution** ("EPSS scores: FIRST.org"). Only CVEs of the exposures are requested (lookup, not bulk). Checked 26 Nov 2026 | [EPSS FAQ](https://www.first.org/epss/faq), [EPSS data](https://www.first.org/epss/data), [API](https://api.first.org/epss/) |

Open point: the OSV data sources page gives no licence for NVD-derived records. Exposure KPIs use the
GHSA/PyPA records; if NVD-only records appear, list them in the report as "licence to confirm".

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
