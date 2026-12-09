# Synthetic lockfiles for tests

Small, hand-written lockfiles (one per supported format) used by `tests/run_mart_tests.sh`
to test `wf_01_repo_to_raw_manifest.hwf` and the parsers in `stg.manifest_entries()` offline.
They are not taken from any real application. Each covers: runtime vs dev, direct vs transitive,
a nested second version, an alias, and an entry that is not on a registry.
