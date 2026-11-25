# Data Governance and Security Boundaries

1. **Learning use only:** all browser UI ports bind to `127.0.0.1`, not LAN.
   No reverse proxy/public ingress or real production secrets are supplied.
2. **Authorized data:** only public package/vulnerability metadata (PyPI, npm,
   Packagist, OSV, deps.dev, GitHub) and the group's own manifests are used; see
   `SOURCE_ACCESS_DEPRISK.md` for terms, throttles and attribution.
3. **Least privilege:** use dedicated read-only source users/API tokens with
   limited hosts/items, rate limits, query windows, and metadata scopes.
4. **Credential handling:** `.env` is gitignored; do not commit it or put
   credentials in reports, screenshot URLs, student submissions, or `.hpl` files.
5. **Privacy:** strip/alias host IPs, usernames, employee names, hardware serials,
   and authentication tokens when not needed for an approved analytic purpose.
6. **Retention:** document dataset snapshot date, refresh cadence, retention,
   archive and secure disposal; do not assume indefinite retention is permitted.
7. **Ownership:** the group names an owner/steward per dataset and DQ rule
   (workbook `Rule_Owner`).
8. **Validation:** scanner output, a dashboard, or a successful SQL result does
   not prove compliance; retain accepted/rejected tests and residual risks.
9. **Network/desktop:** do not expose Webtop to untrusted networks: it provides
   a terminal and elevated rights inside its container. Basic authentication
   over self-signed localhost HTTPS is not adequate for remote Internet access.
10. **Non-production setup:** Airflow standalone and Superset with SQLite
    metadata are suitable only for controlled local machines.

## Incident log

| ID | Detected | What happened | Impact | Containment and recovery | Open |
| --- | --- | --- | --- | --- | --- |
| INC-01 | 2026-11-19 | `.env.backup` with local lab passwords was committed and pushed (commit `4818079`), because `.gitignore` covered only `.env` | Private repository; `GITHUB_TOKEN` empty in the file; local-only services on 127.0.0.1 | 2026-11-25: file removed from tracking, `.gitignore` now covers `.env*`, `tests/validate_package.py` fails on any tracked `.env*` except the template | Owner of the file rotates the passwords; the file is still in git history |
