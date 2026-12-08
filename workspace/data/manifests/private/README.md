# Private application lockfiles

Put one folder per private application here, named with a pseudonym, e.g.

    app-private-01/bun.lock

Supported files: `bun.lock`, `package-lock.json`, `Pipfile.lock` (+ `Pipfile`), `composer.lock` (+ `composer.json`).
`wf_01_repo_to_raw_manifest.hwf` reads them with Hop and lands them in `raw.api_response` (source MANIFEST).

Everything in this folder except this README is ignored by Git. Never commit a private lockfile,
never put the real repository name in a folder name, and use the pseudonym in reports and dashboards.
