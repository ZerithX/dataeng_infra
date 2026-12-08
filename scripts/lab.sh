#!/usr/bin/env bash
# Dependency Risk Mart lab - Linux / Git Bash. Windows PowerShell: scripts/lab.ps1 (same commands).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# Git Bash on Windows rewrites /container/paths into C:/Program Files/Git/...; keep them as typed.
export MSYS_NO_PATHCONV=1
CMD="${1:-help}"
ARG="${2:-core}"
CORE=(postgres workbench cloudbeaver)
WF=/config/workspace/hop-project/workflows

secret() { od -An -N24 -tx1 /dev/urandom | tr -d ' \n'; }
compose() { docker compose -f compose.yaml "$@"; }
psql_lab() { compose exec -T postgres psql -v ON_ERROR_STOP=1 -U labuser -d labdata "$@"; }
check_ready() {
  if [[ ! -f .env ]]; then echo 'Missing .env: run init' >&2; exit 1; fi
  if ! docker info >/dev/null 2>&1; then echo 'Docker Engine is not running' >&2; exit 1; fi
}
services() {
  case "$1" in
    core) echo "${CORE[*]}" ;;
    orchestration) echo airflow ;;
    bi) echo superset ;;
    *) echo "Unknown module: $1 (use core, orchestration or bi)" >&2; exit 2 ;;
  esac
}

case "$CMD" in
  init)
    if [[ -f .env ]]; then echo 'Refusing to overwrite existing .env' >&2; exit 1; fi
    while IFS= read -r line || [[ -n "$line" ]]; do
      if [[ "$line" == *=__GENERATE__ ]]; then printf '%s=%s\n' "${line%%=*}" "$(secret)"
      else printf '%s\n' "$line"; fi
    done < .env.example > .env
    echo 'Created .env with generated lab-only secrets. Do not commit or publish it.'
    ;;
  up|start)
    # No --build: an image is built only when it does not exist yet. Use `build` to rebuild.
    check_ready
    compose up -d "${CORE[@]}"
    # Register the Hop project once the workbench answers (creates /config/hop-config; idempotent)
    for i in $(seq 1 30); do
      compose exec -T -u abc workbench test -d /config/workspace >/dev/null 2>&1 && break
      sleep 2
    done
    compose exec -T -u abc workbench /usr/local/bin/hop-setup >/dev/null       && compose exec -T -u abc workbench bash -lc 'cd /opt/hop && ./hop-conf.sh --default-project=capstone-local --default-environment=docker-local >/dev/null'       && echo 'Hop project capstone-local / environment docker-local ready'       || echo 'WARNING: hop-setup failed; run: bash scripts/lab.sh hop-setup' >&2
    if [[ "$ARG" != core ]]; then
      read -r -a targets <<< "$(services "$ARG")"
      compose --profile "$ARG" up -d "${targets[@]}"
    fi
    ;;
  build)
    check_ready
    if [[ "$ARG" == core ]]; then compose build workbench
    else compose --profile orchestration --profile bi build "$ARG"; fi
    ;;
  stop)
    check_ready
    read -r -a targets <<< "$(services "$ARG")"
    compose --profile orchestration --profile bi stop "${targets[@]}"
    ;;
  status|ps) check_ready; compose --profile orchestration --profile bi ps -a ;;
  preflight)
    check_ready
    echo '--- Containers ---'
    compose ps
    echo '--- DepRisk objects (expected: endpoints 9, raw rows >= 0) ---'
    psql_lab -Atc "SELECT 'endpoints ' || count(*) FROM ops.endpoint_registry;
                   SELECT 'raw rows  ' || count(*) FROM raw.api_response;
                   SELECT 'ingest view ' || CASE WHEN to_regclass('ops.v_ingest_request') IS NULL
                          THEN 'MISSING: run apply-sql' ELSE 'ok' END;"
    echo '--- Workbench tools ---'
    compose exec -T workbench bash -lc 'python --version && java -version 2>&1 | head -n 1 && test -f /opt/hop/hop-gui.sh && echo "Apache Hop: present"'
    echo 'Workbench https://localhost:3001 (self-signed), CloudBeaver http://localhost:8978'
    ;;
  apply-sql)
    # Re-run every init script (all idempotent): needed when the PostgreSQL volume already existed.
    check_ready
    for f in sql/postgres-init/*.sql; do
      echo "== $(basename "$f")"
      psql_lab -q -f "/docker-entrypoint-initdb.d/$(basename "$f")"
    done
    ;;
  hop-setup)
    check_ready
    compose exec -T -u abc workbench /usr/local/bin/hop-setup
    # also in docker/workbench/hop-setup; repeated here so older images get it without a rebuild
    compose exec -T -u abc workbench bash -lc 'cd /opt/hop && ./hop-conf.sh --default-project=capstone-local --default-environment=docker-local >/dev/null'
    echo 'Hop GUI default: project capstone-local, environment docker-local'
    ;;
  load-sample)
    # Feasibility sample (EV-G1-01) -> raw.api_response, for development and tests
    check_ready
    compose exec -T -u abc workbench python /config/workspace/python/load_sample_to_raw.py /config/workspace/data/dep_sample
    ;;
  ingest)
    # lab.sh ingest [all|registry|osv|depsdev|github|kev|epss|manifest | SOURCE_SYSTEM e.g. PYPI or "PYPI;NPM"] [RUN_ID]
    check_ready
    src="${2:-all}"
    run="${3:-MANUAL-$(date -u +%Y%m%dT%H%M%SZ)}"
    echo "Ingest $src as RUN_ID=$run"
    case "$src" in
      manifest)                   # lockfiles: GitHub (public apps) + workspace/data/manifests/private
        compose exec -T -u abc workbench hop-run -j capstone-local -e docker-local -r local \
          -f "$WF/wf_01_repo_to_raw_manifest.hwf" -p "RUN_ID=$run" ;;
      all|registry|osv|depsdev|github|kev|epss)   # per-source workflow wf_01_api_to_raw_<name>.hwf
        compose exec -T -u abc workbench hop-run -j capstone-local -e docker-local -r local \
          -f "$WF/wf_01_api_to_raw_$src.hwf" -p "RUN_ID=$run" ;;
      *)                          # generic workflow for one or more SOURCE_SYSTEMs
        compose exec -T -u abc workbench hop-run -j capstone-local -e docker-local -r local \
          -f "$WF/wf_01_api_to_raw.hwf" -p "RUN_ID=$run,SOURCE_SYSTEM=$src" ;;
    esac
    psql_lab -c "SELECT run_ref, source_system, status, message FROM ops.pipeline_runs WHERE run_ref = '$run' ORDER BY run_id"
    ;;
  backup)
    check_ready
    mkdir -p backups
    stamp="$(date +%Y%m%d_%H%M%S)"
    compose exec -T postgres pg_dump -U labuser -d labdata --no-owner --no-privileges > "backups/labdata_${stamp}.sql"
    echo "Saved backups/labdata_${stamp}.sql"
    ;;
  logs) check_ready; compose --profile orchestration --profile bi logs --tail=120 "$ARG" ;;
  shell) check_ready; compose exec -u abc workbench bash ;;
  config) check_ready; compose --profile orchestration --profile bi config --quiet && echo 'compose.yaml OK' ;;
  destroy)
    check_ready
    read -r -p 'Type DELETE to remove containers AND ALL PERSISTENT NAMED VOLUMES: ' confirm
    [[ "$confirm" == DELETE ]] || { echo 'Cancelled'; exit 1; }
    compose --profile orchestration --profile bi down --volumes --remove-orphans
    ;;
  help|-h|--help)
    cat <<'EOF'
Dependency Risk Mart lab - Linux / Git Bash
  bash scripts/lab.sh init                    create .env with random passwords
  bash scripts/lab.sh up [core|orchestration|bi]   start (builds an image only if missing)
  bash scripts/lab.sh build [workbench|airflow|superset]   rebuild an image on purpose
  bash scripts/lab.sh stop [core|orchestration|bi]
  bash scripts/lab.sh status / preflight / logs <service> / shell / config
  bash scripts/lab.sh apply-sql               re-run sql/postgres-init/*.sql (existing volume)
  bash scripts/lab.sh hop-setup               register Hop project capstone-local (once)
  bash scripts/lab.sh load-sample             load the feasibility sample into raw
  bash scripts/lab.sh ingest [all|registry|osv|depsdev|github|kev|epss|manifest|PYPI] [RUN_ID]   API -> raw (default all)
  bash scripts/lab.sh backup
  bash scripts/lab.sh destroy                 DESTRUCTIVE: removes all volumes (asks DELETE)
EOF
    ;;
  *) echo "Unknown command $CMD (see: bash scripts/lab.sh help)" >&2; exit 2 ;;
esac
