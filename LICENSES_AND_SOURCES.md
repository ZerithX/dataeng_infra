# License, Image and Source Provenance

This package distributes original Compose, scripts, SQL, examples and
configuration. It does **not** redistribute font files, container image layers,
Apache Hop binaries, vendor source code or Docker images. The sample under
`workspace/data/dep_sample` holds public API responses: OSV/GitHub Advisory/PyPA
and deps.dev data are CC-BY 4.0 (attribution in report and dashboard); the CISA KEV
catalog is CC0 1.0; FIRST EPSS scores are free to use with attribution requested.

All applications are downloaded by the user's Docker Engine at image-pull/build
execution. Their project/vendor licenses apply independently:

- Apache Hop — Apache License 2.0, 2.19 release
- Apache Airflow, Superset — Apache 2.0 projects
- VSCodium — official VSCodium repository and component licenses
- CloudBeaver Community — DBeaver Community distribution licenses
- PostgreSQL — PostgreSQL License
- LinuxServer Webtop — LinuxServer distribution and component terms

Official references (versions checked in October 2026):
- https://hop.apache.org/download/
- https://hop.apache.org/manual/latest/
- https://vscodium.com/install
- https://repo.vscodium.dev/
- https://docs.linuxserver.io/images/docker-webtop/
- https://github.com/dbeaver/cloudbeaver/wiki/CloudBeaver-Community-deployment-from-docker-image
- https://airflow.apache.org/docs/
- https://superset.apache.org/docs/

Before classroom deployment, independently confirm support/security status of
pinned dependencies. This is a teaching sample and not a production system.
