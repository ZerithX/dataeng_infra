-- =====================================================================
-- Dependency Risk Mart - 01: schemas and the shared run log
-- Layers: raw -> stg -> mdm -> dq -> mart -> semantic; ops = operations metadata.
-- Tables per layer are created in 03-06. Idempotent: safe to run again.
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS raw;
CREATE SCHEMA IF NOT EXISTS stg;
CREATE SCHEMA IF NOT EXISTS mdm;
CREATE SCHEMA IF NOT EXISTS dq;
CREATE SCHEMA IF NOT EXISTS mart;
CREATE SCHEMA IF NOT EXISTS semantic;
CREATE SCHEMA IF NOT EXISTS ops;

-- One row per pipeline/workflow run (03-dep-core.sql adds DepRisk columns)
CREATE TABLE IF NOT EXISTS ops.pipeline_runs (
  run_id         bigserial PRIMARY KEY,
  pipeline_name  text        NOT NULL,
  started_at     timestamptz NOT NULL DEFAULT now(),
  completed_at   timestamptz,
  status         text        NOT NULL,
  rows_processed bigint,
  message        text
);
