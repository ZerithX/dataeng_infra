# Troubleshooting (Windows + Linux)

| Symptom | Diagnosis | Action |
| --- | --- | --- |
| Docker Engine unavailable | `docker info` | Start Docker Desktop/Engine; WSL2 backend must be running |
| Long first build | Hop zip, VSCodium repository, apt and Python packages | Only the first `up` builds (images have fixed names). Rebuild only with `lab.ps1 build <service>` |
| WSL2 low memory | Docker Desktop resource limits | Stop optional profiles; raise limits if hardware allows |
| 3001 HTTPS certificate warning | Local Webtop self-signed TLS | Verify URL is localhost, accept exception for local lab only |
| Webtop black screen | Desktop/browser caching and shm | Check workbench logs; refresh, use supported Chrome/Firefox, `shm_size: 1gb` |
| Cannot login Workbench | `.env` WEBTOP_USER/PASSWORD | Check exact generated credentials, restart workbench |
| Port conflict | `docker compose ps`, Windows `netstat -ano`, Linux `ss -ltnp` | Change `*_PORT` in .env; preserve `127.0.0.1:` binding |
| CloudBeaver DB timeout | `postgres` health, wrong hostname | Use `postgres:5432` inside CloudBeaver |
| Hop connection missing | project not registered / metadata missing | `lab.ps1 hop-setup`; ensure JSON in `hop-project/metadata/rdbms` and environment values |
| `Workflow run configuration 'local' could not be found` | run configuration metadata missing | Files `hop-project/metadata/*-run-configuration/local.json` must exist |
| Hop: `password authentication failed for user "labuser"` | Hop does not read OS env vars | `HOP_OPTIONS` with `-DLAB_DB_PASSWORD` in `compose.yaml`; recreate with `lab.ps1 up core` |
| `hop-gui`: `Parent directory file:///config/hop-config does not exist!` | `hop-setup` never ran on this workbench volume | `lab.ps1 hop-setup` (now also run by `lab.ps1 up core`) |
| Hop GUI run: `No database connection is defined` | GUI is in project `default`, which has no `lab-postgres` | Select project `capstone-local` (top-left dropdown); `lab.ps1 hop-setup` makes it the default |
| Hop GUI: `Unable to write event to filename './audit/...'` | audit folder defaults to `/opt/hop/audit` (owned by root) | `HOP_AUDIT_FOLDER` in `compose.yaml`; recreate with `lab.ps1 up core` |
| GitHub: all repos `FAILED HTTP 401` | `GITHUB_TOKEN` in `.env` is wrong/expired, or container still has old `HOP_OPTIONS` | Fix the token, then `lab.ps1 up core` (and `up orchestration`); empty token = anonymous calls (60/h) |
| GitHub: `FAILED HTTP 403 ratelimit-remaining=0` | anonymous limit 60 requests/hour per IP | Wait (see `retry-after`/reset) or set a fine-grained token in `.env` |
| `ops.v_ingest_request` missing / ingest fails on SQL | existing volume created before `06-dep-ingest.sql` | `lab.ps1 apply-sql` |
| PostgreSQL password changed after first boot | Named volume retains original role password | Restore old `.env` or alter database credentials deliberately; `.env` does not rotate volume users automatically |
| Airflow DAG not visible | Airflow init, DAG import errors | Logs `airflow`; verify mounted `modules/airflow/dags` and Airflow 3 imports |
| Docker volume cleanup unexpectedly deletes data | `down -v` or `destroy` used | Backup/restores are responsibility of operator; never use on assessed coursework |

On Linux, `docker` group membership is security-sensitive. Windows Docker Desktop
manages its own WSL2 distribution and filesystem; prefer local directories to
OneDrive/network drive for bind-mounted workspaces.
