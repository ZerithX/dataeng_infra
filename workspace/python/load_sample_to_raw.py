"""Load the dep_extract.py sample (dep_sample/) into raw.api_response for development and testing.

Not the production ingestion (that is the Hop pipeline driven by ops.endpoint_registry).
It lets the group build staging, quality and mart logic on real data now.

Inside the Workbench terminal:
    python /config/workspace/python/load_sample_to_raw.py /config/workspace/data/dep_sample
From the Windows laptop (DB on localhost:55432):
    set LAB_DB_HOST=localhost& set LAB_DB_PORT=55432& set LAB_DB_PASSWORD=<from .env>
    python load_sample_to_raw.py ..\\data\\dep_sample
Prepared with AI assistance (Claude); reviewed and owned by the group.
"""
import csv, glob, hashlib, json, os, re, sys
from collections import OrderedDict
from datetime import datetime, timezone
import psycopg

ROOT = sys.argv[1] if len(sys.argv) > 1 else "/config/workspace/data/dep_sample"
RUN_ID = "SAMPLE-" + datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
MANIFEST_FILE = {"PyPI": "requirements.txt", "npm": "package.json", "Packagist": "composer.json"}


def safe(name):                      # same file-name rule as dep_extract.py
    return re.sub(r"[^A-Za-z0-9_.@-]+", "_", name)[:150]


def rows():
    deps = list(csv.DictReader(open(os.path.join(ROOT, "csv", "dependency.csv"), encoding="utf-8")))
    # SRC-01 manifests, one payload per application (order kept for the OSV batch)
    projects = OrderedDict()
    for d in deps:
        p = projects.setdefault(d["project"], {"project": d["project"], "ecosystem": d["ecosystem"],
                                               "file": MANIFEST_FILE[d["ecosystem"]], "dependencies": {}})
        p["dependencies"][d["package"]] = d["version_used"]
    for name, p in projects.items():
        yield "MANIFEST", "manifest", name, None, None, p
    raw = os.path.join(ROOT, "raw")
    for f in sorted(glob.glob(os.path.join(raw, "pypi", "*.json"))):
        p = json.load(open(f, encoding="utf-8")); yield "PYPI", "package", p["info"]["name"], None, None, p
    for f in sorted(glob.glob(os.path.join(raw, "npm", "*.json"))):
        p = json.load(open(f, encoding="utf-8")); yield "NPM", "package", p["name"], None, None, p
    for f in sorted(glob.glob(os.path.join(raw, "packagist", "*.json"))):
        p = json.load(open(f, encoding="utf-8")); yield "PACKAGIST", "package", next(iter(p["packages"])), None, None, p
    for f in sorted(glob.glob(os.path.join(raw, "depsdev", "*.json"))):
        p = json.load(open(f, encoding="utf-8"))
        if os.path.basename(f).startswith("project_"):
            yield "DEPSDEV", "project", p["projectKey"]["id"], None, None, p
        else:
            k = p["versionKey"]; yield "DEPSDEV", "version", f'{k["system"].lower()}/{k["name"]}/{k["version"]}', None, None, p
    for f in sorted(glob.glob(os.path.join(raw, "osv", "*.json"))):
        p = json.load(open(f, encoding="utf-8"))
        if os.path.basename(f) == "querybatch.json":
            body = {"queries": [{"package": {"name": d["package"], "ecosystem": d["ecosystem"]},
                                 "version": re.sub(r"^v(?=\d)", "", d["version_used"])} for d in deps]}
            yield "OSV", "querybatch", "manifest-snapshot", "https://api.osv.dev/v1/querybatch", body, p
        else:
            yield "OSV", "vuln", p["id"], None, None, p
    # SRC-06 KEV catalog and SRC-07 EPSS batches, recorded from the live Hop ingestion (file name = request key)
    for f in sorted(glob.glob(os.path.join(raw, "kev", "*.json"))):
        yield "KEV", "catalog", "catalog", None, None, json.load(open(f, encoding="utf-8"))
    for f in sorted(glob.glob(os.path.join(raw, "epss", "*.json"))):
        yield "EPSS", "scores", os.path.basename(f)[:-5], None, None, json.load(open(f, encoding="utf-8"))
    requested = {(d.get("repo_depsdev") or d.get("repo_registry")) for d in deps} - {"", None}
    by_file = {safe(r): r for r in requested}
    found = set()
    for f in sorted(glob.glob(os.path.join(raw, "github", "*.json"))):
        stem = os.path.basename(f)[:-5]
        req = by_file.get(stem)
        if req:
            found.add(req)
            yield "GITHUB", "repo", req, None, None, json.load(open(f, encoding="utf-8"))
    for missing in sorted(requested - found):
        yield "GITHUB_NOT_FOUND", "repo", missing, None, None, None


def main():
    conn = psycopg.connect(host=os.environ.get("LAB_DB_HOST", "postgres"), port=os.environ.get("LAB_DB_PORT", "5432"),
                           dbname=os.environ.get("LAB_DB_NAME", "labdata"), user=os.environ.get("LAB_DB_USER", "labuser"),
                           password=os.environ.get("LAB_DB_PASSWORD"))
    seen = inserted = 0
    with conn, conn.cursor() as cur:
        for src, endpoint, key, url, body, payload in rows():
            if src == "GITHUB_NOT_FOUND":      # the sample run got HTTP 404: record it, as ingestion would
                cur.execute("""INSERT INTO ops.load_log (source_system, endpoint, request_key, status, last_run_id, message)
                               VALUES ('GITHUB','repo',%s,'NOT_FOUND',%s,'HTTP 404 in sample run')
                               ON CONFLICT (source_system, endpoint, request_key) DO UPDATE SET status='NOT_FOUND', last_run_id=EXCLUDED.last_run_id""",
                            (key, RUN_ID))
                continue
            text = json.dumps(payload, sort_keys=True, ensure_ascii=False)
            cur.execute("""INSERT INTO raw.api_response (run_id, source_system, endpoint, request_key, request_url, request_body,
                                                         http_status, payload, payload_sha256)
                           VALUES (%s,%s,%s,%s,%s,%s::jsonb,200,%s::jsonb,%s)
                           ON CONFLICT (source_system, endpoint, request_key, payload_sha256) DO NOTHING
                           RETURNING response_id""",
                        (RUN_ID, src, endpoint, key, url or "file://dep_sample", json.dumps(body) if body else None, text,
                         hashlib.sha256(text.encode("utf-8")).hexdigest()))
            seen += 1
            got = cur.fetchone()
            inserted += 1 if got else 0
            cur.execute("""INSERT INTO ops.load_log (source_system, endpoint, request_key, status, last_response_id, last_run_id, last_success_at)
                           VALUES (%s,%s,%s,'SUCCESS',%s,%s,now())
                           ON CONFLICT (source_system, endpoint, request_key) DO UPDATE SET status='SUCCESS',
                             last_response_id=COALESCE(EXCLUDED.last_response_id, ops.load_log.last_response_id),
                             last_run_id=EXCLUDED.last_run_id, last_success_at=now(), attempts=ops.load_log.attempts+1""",
                        (src, endpoint, key, got[0] if got else None, RUN_ID))
        # Loading the sample means analysing it: switch the three sample applications on (ops.app_inventory)
        cur.execute("UPDATE ops.app_inventory SET active = true WHERE source_kind = 'SAMPLE'")
        cur.execute("""INSERT INTO ops.pipeline_runs (pipeline_name, status, completed_at, rows_processed, message, run_ref, source_system)
                       VALUES ('load_sample_to_raw','SUCCESS',now(),%s,%s,%s,'ALL')""",
                    (inserted, f"{seen} payloads read, {inserted} new raw rows", RUN_ID))
    print(f"{RUN_ID}: {seen} payloads read, {inserted} new rows in raw.api_response")


if __name__ == "__main__":
    main()
