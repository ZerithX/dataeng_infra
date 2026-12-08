"""Independent check of KPI-01, KPI-03 and KPI-06: recompute them from raw JSON only.

No staging table, SQL function or mart table is used for the expected values, so an error in
the pipeline cannot hide in both sides:
  - vulnerabilities are merged with union-find over ids and aliases (the mart uses mdm.vuln_key)
  - libyears come from the registry documents themselves
  - KPI-06 raises a vulnerability to P1 when any CVE of its merged group is in the KEV catalog or has
    EPSS >= 0.1, read from the KEV and EPSS raw responses
The observed values are read from semantic.v_kpi (latest snapshot of each application).

Inside the Workbench terminal (exit code 1 when a KPI differs):
    python /config/workspace/python/verify_kpis.py
Scope: direct dependencies of the manifests in raw; dev dependencies are skipped when the manifest
payload lists them under "dev" (the G1 sample has none).
Prepared with AI assistance (Claude); reviewed and owned by the group.
"""
import os, re, sys
from collections import defaultdict
from datetime import datetime

TOLERANCE = {"KPI-01": 0, "KPI-03": 0.05, "KPI-06": 0}
RANK = {"CRITICAL": 4, "HIGH": 3, "MODERATE": 2, "MEDIUM": 2, "LOW": 1}
strip_v = lambda v: re.sub(r"^v(?=\d)", "", v)


def pkg(eco, name):
    name = name.lower()
    return eco.upper() + ":" + (re.sub(r"[-_.]+", "-", name) if eco == "PyPI" else name)


def ts(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


def connect():
    import psycopg

    return psycopg.connect(host=os.environ.get("LAB_DB_HOST", "postgres"), port=os.environ.get("LAB_DB_PORT", "5432"),
                           dbname=os.environ.get("LAB_DB_NAME", "labdata"), user=os.environ.get("LAB_DB_USER", "labuser"),
                           password=os.environ["LAB_DB_PASSWORD"])


def latest(cur, source, endpoint):
    """Newest HTTP 200 payload per key; keys compared case-insensitively."""
    cur.execute("SELECT request_key, request_body, payload FROM raw.api_response WHERE source_system = %s AND endpoint = %s"
                " AND COALESCE(http_status, 200) = 200 ORDER BY fetched_at, response_id", (source, endpoint))
    out = {}
    for key, body, payload in cur.fetchall():
        out[key.lower()] = (body, payload)
    return out


class Merge(dict):
    def find(self, x):
        self.setdefault(x, x)
        while self[x] != x:
            x = self[x]
        return x

    def join(self, a, b):
        self[self.find(a)] = self.find(b)


def registry_dates(cur):
    """package -> (release date per version, latest stable version)"""
    rel, newest = defaultdict(dict), {}
    for _, p in latest(cur, "PYPI", "package").values():
        k = pkg("PyPI", p["info"]["name"])
        rel[k] = {v: min(ts(f["upload_time_iso_8601"]) for f in files) for v, files in p["releases"].items() if files}
        newest[k] = p["info"]["version"]
    for _, p in latest(cur, "NPM", "package").values():
        k = pkg("npm", p["name"])
        rel[k] = {v: ts(t) for v, t in p["time"].items() if v not in ("created", "modified")}
        newest[k] = p["dist-tags"]["latest"]
    for _, p in latest(cur, "PACKAGIST", "package").values():
        for name, versions in p["packages"].items():
            k, cur_v, stable = pkg("Packagist", name), {}, []
            for item in versions:                       # Composer v2 metadata is minified: carry values forward
                for a, b in item.items():
                    cur_v.pop(a, None) if b == "__unset" else cur_v.__setitem__(a, b)
                v = strip_v(cur_v["version"])
                if cur_v.get("time"):
                    rel[k].setdefault(v, ts(cur_v["time"]))
                if re.fullmatch(r"\d+(\.\d+)*", v):
                    stable.append((tuple(int(x) for x in v.split(".")), v))
            newest[k] = max(stable)[1]
    return rel, newest


def verify_observed(expected, rows):
    """Compare the complete application/KPI matrix, including missing and duplicate rows."""
    required = {(app, kpi) for app, values in expected.items() for kpi in values}
    if not required:
        print("FAIL: no applications to verify in the raw manifests")
        return 1
    bad, seen = 0, set()
    print(f"{'KPI':8}{'application':28}{'snapshot':12}{'expected':>10}{'observed':>10}{'delta':>8}  result")
    for kpi, app, day, value in rows:
        if kpi not in TOLERANCE:
            continue
        pair = (app, kpi)
        if pair not in required or pair in seen:
            print(f"FAIL: {'DUPLICATE' if pair in seen else 'UNEXPECTED'} {app} {kpi}")
            bad += 1
            continue
        seen.add(pair)
        e, o = expected[app][kpi], None if value is None else float(value)
        delta = None if e is None or o is None else o - e
        ok = e is None and o is None if delta is None else abs(delta) <= TOLERANCE[kpi]
        bad += not ok
        print(f"{kpi:8}{app:28}{day!s:12}{str(e):>10}{str(o):>10}{str(None if delta is None else round(delta, 2)):>8}  {'PASS' if ok else 'FAIL'}")
    for app, kpi in sorted(required - seen):
        print(f"FAIL: MISSING {app} {kpi}")
        bad += 1
    return bad


def main():
    with connect() as con, con.cursor() as cur:
        apps = {}
        for _, m in latest(cur, "MANIFEST", "manifest").values():
            apps[m["project"]] = {(pkg(m["ecosystem"], n), strip_v(v)) for n, v in m["dependencies"].items()}

        body, res = latest(cur, "OSV", "querybatch")["manifest-snapshot"]
        exposed = defaultdict(set)
        for q, r in zip(body["queries"], res["results"]):
            exposed[(pkg(q["package"]["ecosystem"], q["package"]["name"]), q["version"])] |= {v["id"] for v in r.get("vulns", [])}

        merge, sev, withdrawn = Merge(), {}, set()
        for _, p in latest(cur, "OSV", "vuln").values():
            for a in p.get("aliases", []):
                merge.join(p["id"], a)
            sev[p["id"]] = RANK.get((p.get("database_specific") or {}).get("severity", "").upper(), 0)
            if p.get("withdrawn"):
                withdrawn.add(p["id"])
        worst = defaultdict(int)
        for i, r in sev.items():
            worst[merge.find(i)] = max(worst[merge.find(i)], r)

        kev = set()
        for _, p in latest(cur, "KEV", "catalog").values():
            kev |= {v["cveID"].strip() for v in p.get("vulnerabilities", [])}
        epss = {}                                       # newest score per CVE over all batch responses
        for _, p in latest(cur, "EPSS", "scores").values():
            for s in p.get("data", []):
                day, cve = s.get("date") or s.get("created") or "", s["cve"].upper()
                try:
                    score = float(s["epss"])
                except (TypeError, ValueError):
                    continue
                if 0 <= score <= 1 and day >= epss.get(cve, ("", 0))[0]:
                    epss[cve] = (day, score)
        exploited = defaultdict(bool)
        for node in list(merge):
            if node in kev or epss.get(node, ("", 0))[1] >= 0.1:
                exploited[merge.find(node)] = True

        rel, newest = registry_dates(cur)
        expected = {}
        for app, deps in apps.items():
            unique, p1, years, dated = set(), 0, 0.0, 0
            for dep in deps:
                groups = {merge.find(i) for i in exposed[dep] - withdrawn}
                unique |= groups
                p1 += sum(worst[g] >= 3 or exploited[g] for g in groups)
                k, v = dep
                if v in rel[k] and newest[k] in rel[k]:
                    years += max(0.0, (rel[k][newest[k]] - rel[k][v]).total_seconds() / 86400 / 365.25)
                    dated += 1
            expected[app] = {"KPI-01": len(unique), "KPI-03": round(years, 2) if dated else None, "KPI-06": p1}

        cur.execute("SELECT kpi_id, application, snapshot_date, value FROM semantic.v_kpi k WHERE snapshot_date ="
                    " (SELECT max(snapshot_date) FROM semantic.v_kpi x WHERE x.application = k.application) ORDER BY 1, 2")
        sys.exit(1 if verify_observed(expected, cur.fetchall()) else 0)


if __name__ == "__main__":
    main()
