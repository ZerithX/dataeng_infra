"""Dependency Risk Mart - Airflow 3 DAG that schedules Apache Hop workflows.

Airflow only schedules, retries and records history. All data work happens in
Hop workflows (.hwf) under workspace/hop-project/workflows, which call the SQL
functions in sql/postgres-init/04-dep-staging.sql.

Workflows the group still has to build in Hop GUI (G3-G6):
  wf_01_repo_to_raw_manifest.hwf  DONE  lockfiles: public apps from GitHub (ops.app_inventory), private apps from local files
  wf_01_api_to_raw.hwf     DONE  generic GET ingestion driven by ops.v_ingest_request (param SOURCE_SYSTEM)
  wf_01_api_to_raw_registry/_osv/_depsdev/_github/_kev/_epss.hwf  DONE  per-source workflows (OSV: querybatch POST, GitHub: token header)
  wf_02_raw_to_stg.hwf    SELECT * FROM stg.refresh_all()
  wf_03_stg_to_mdm.hwf  SELECT mdm.refresh_package_identity(), mdm.refresh_vuln_identity()
  wf_04_dq_quality_gate.hwf  DONE  dq.run_checks (evidence committed), then dq.assert_gate fails on CRITICAL
  wf_05_stg_to_mart.hwf      DONE  dims (SCD2 dim_package in Hop) then facts; semantic.* are views
  wf_06_reconcile.hwf        DONE  ops.reconcile, ops.reconcile_mart, freshness -> evidence

Retries live HERE only (2x, 5 min apart); Hop workflows must not retry themselves.
hop-run -p splits on commas, so list parameters use semicolons.
Prepared with AI assistance (Claude); reviewed and owned by the group.
"""
from datetime import datetime, timedelta
from airflow.sdk import DAG
from airflow.providers.standard.operators.bash import BashOperator

HOP = (
    "cd /opt/hop && ./hop-run.sh -j capstone-local -e docker-local -r local "
    "-f /opt/lab/workspace/hop-project/workflows/{wf} "
    "-p RUN_ID={{{{ run_id }}}}{extra}"
)
# DagRun start_date is UTC and stays fixed across task retries; Jakarta is UTC+7.
SNAPSHOT = ",SNAPSHOT_DATE={{ (dag_run.start_date + macros.timedelta(hours=7)).strftime('%Y-%m-%d') }}"


def hop(task_id, wf, extra="", timeout_min=60):
    return BashOperator(
        task_id=task_id,
        bash_command=HOP.format(wf=wf, extra=extra),
        execution_timeout=timedelta(minutes=timeout_min),
    )


with DAG(
    dag_id="dep_risk",
    description="Manifests + PyPI/npm/Packagist + OSV + deps.dev + GitHub + KEV + EPSS -> raw -> stg -> mdm -> dq -> mart -> semantic",
    start_date=datetime(2026, 11, 1),
    schedule="17 20 * * *",      # 20:17 UTC = 03:17 WIB daily; off the hour as Packagist asks
    catchup=False,
    max_active_runs=1,
    default_args={"retries": 2, "retry_delay": timedelta(minutes=5)},
    tags=["capstone", "dependency-risk", "apache-hop"],
) as dag:
    manifests = hop("load_manifests", "wf_01_repo_to_raw_manifest.hwf")
    registry = hop("ingest_registry", "wf_01_api_to_raw_registry.hwf")   # PyPI, npm, Packagist
    osv = hop("ingest_osv", "wf_01_api_to_raw_osv.hwf")                  # querybatch POST + changed advisories
    depsdev = hop("ingest_depsdev", "wf_01_api_to_raw_depsdev.hwf")      # versions, then their projects
    github = hop("ingest_github", "wf_01_api_to_raw_github.hwf")          # token from .env (optional), 1 s throttle
    kev = hop("ingest_kev", "wf_01_api_to_raw_kev.hwf")                   # one catalog file, no upstream
    epss = hop("ingest_epss", "wf_01_api_to_raw_epss.hwf")                # CVEs come from the OSV advisories
    staging = hop("raw_to_staging", "wf_02_raw_to_stg.hwf")
    crosswalk = hop("identity_crosswalk", "wf_03_stg_to_mdm.hwf")
    quality = hop("quality_gate", "wf_04_dq_quality_gate.hwf")
    mart = hop("build_mart", "wf_05_stg_to_mart.hwf", extra=SNAPSHOT)
    reconcile = hop("reconcile_and_freshness", "wf_06_reconcile.hwf", extra=SNAPSHOT)

    manifests >> [registry, osv]
    registry >> depsdev >> github       # GitHub needs repo URLs from BOTH registries and deps.dev (ADR-04)
    osv >> epss
    [github, kev, epss] >> staging >> crosswalk >> quality >> mart >> reconcile
