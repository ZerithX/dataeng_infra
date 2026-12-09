"""Static checks for the Dependency Risk Mart lab (no Docker needed).

Run from the repo root:  python tests/validate_package.py   (needs PyYAML)
Runtime checks are separate: scripts/lab.ps1 preflight and scripts/lab.ps1 ingest.
"""
from pathlib import Path
import json, re, subprocess, xml.etree.ElementTree as ET
try:
    import yaml
except ImportError:
    raise SystemExit('Install PyYAML to validate Compose YAML: python -m pip install pyyaml')

ROOT = Path(__file__).resolve().parents[1]
required = [
    'compose.yaml', '.env.example', 'scripts/lab.ps1', 'scripts/lab.sh',
    'docker/workbench/Dockerfile', 'docker/airflow/Dockerfile', 'docker/superset/Dockerfile',
    'sql/postgres-init/01-create.sql', 'sql/postgres-init/03-dep-core.sql',
    'sql/postgres-init/04-dep-staging.sql', 'sql/postgres-init/05-dep-mart.sql',
    'sql/postgres-init/06-dep-ingest.sql',
    'modules/airflow/dags/dep_risk_dag.py',
    'workspace/hop-project/project-config.json',
    'workspace/hop-project/environments/docker-local.json',
    'workspace/hop-project/metadata/rdbms/lab-postgres.json',
    'workspace/hop-project/metadata/pipeline-run-configuration/local.json',
    'workspace/hop-project/metadata/workflow-run-configuration/local.json',
    'workspace/hop-project/workflows/wf_01_api_to_raw.hwf',
    'workspace/hop-project/pipelines/pl_01_api_to_raw_rest.hpl',
    'workspace/hop-project/pipelines/pl_01_api_to_raw_osv_querybatch.hpl',
    'workspace/hop-project/workflows/wf_01_api_to_raw_registry.hwf',
    'workspace/hop-project/workflows/wf_01_api_to_raw_osv.hwf',
    'workspace/hop-project/workflows/wf_01_api_to_raw_depsdev.hwf',
    'workspace/hop-project/workflows/wf_01_api_to_raw_all.hwf',
    'workspace/hop-project/workflows/wf_01_api_to_raw_github.hwf',
    'workspace/hop-project/workflows/wf_01_api_to_raw_kev.hwf',
    'workspace/hop-project/workflows/wf_01_repo_to_raw_manifest.hwf',
    'workspace/hop-project/pipelines/pl_01_file_to_raw_manifest.hpl',
    'workspace/hop-project/workflows/wf_01_api_to_raw_epss.hwf',
    'workspace/hop-project/pipelines/pl_01_api_to_raw_github.hpl',
    'workspace/hop-project/workflows/wf_05_stg_to_mart.hwf',
    'workspace/hop-project/workflows/wf_06_reconcile.hwf',
    'workspace/hop-project/pipelines/pl_05_dim_package_scd2.hpl',
    'workspace/python/verify_kpis.py', 'tests/run_mart_tests.sh',
    'tests/mart_test_helpers.sh', 'tests/mart_regressions.sql',
    'tests/test_mart_test_helpers.sh', 'tests/test_verify_kpis.py',
    'workspace/python/load_sample_to_raw.py',
]
for rel in required:
    assert (ROOT / rel).is_file(), f'Missing {rel}'

compose = yaml.safe_load((ROOT / 'compose.yaml').read_text(encoding='utf-8'))
services = compose['services']
assert set(services) == {'postgres', 'workbench', 'cloudbeaver', 'airflow', 'superset'}, sorted(services)
for name, info in services.items():
    for p in info.get('ports', []):
        assert str(p).startswith('127.0.0.1:'), f'{name} publishes a non-localhost port: {p}'
    if 'build' in info:
        assert 'image' in info, f'{name}: built images need a fixed image name so up reuses them'
        assert (ROOT / info['build']['context'] / 'Dockerfile').is_file(), f'{name}: Dockerfile missing'

# Every required secret in compose.yaml must exist in .env.example
text = (ROOT / 'compose.yaml').read_text(encoding='utf-8')
expected = set(re.findall(r'\$\{([A-Za-z_][A-Za-z0-9_]*):\?', text))
actual = set(re.findall(r'^([A-Za-z_][A-Za-z0-9_]*)=', (ROOT / '.env.example').read_text(encoding='utf-8'), flags=re.M))
assert expected <= actual, 'Missing .env keys: ' + str(sorted(expected - actual))

for f in ROOT.rglob('*.json'):
    if '.git' not in f.parts:
        json.loads(f.read_text(encoding='utf-8'))
for f in list(ROOT.rglob('*.hpl')) + list(ROOT.rglob('*.hwf')):
    ET.parse(f)

# The Airflow DAG may only call Hop files that exist (missing ones are listed as TODO)
dag = (ROOT / 'modules/airflow/dags/dep_risk_dag.py').read_text(encoding='utf-8')
called = sorted(set(re.findall(r'"(wf_\d\d_\w+\.hwf)"', dag)))
missing = [wf for wf in called if not (ROOT / 'workspace/hop-project/workflows' / wf).is_file()]

# No .env variant (.env, .env.backup, ...) may be committed; only the template
tracked = set(subprocess.run(['git', 'ls-files', '.env*'], cwd=ROOT, capture_output=True, text=True).stdout.split())
assert tracked <= {'.env.example'}, 'tracked secret files, remove with git rm --cached: ' + ', '.join(sorted(tracked - {'.env.example'}))

print('STATIC CHECKS: PASS')
print('Hop workflows called by the DAG but not built yet:', ', '.join(missing) or 'none')
