# Bodywork by JC — modified Tymeslot source (AGPL-3.0)

This repository publishes the complete corresponding source for the modified
Tymeslot image serving **www.bodyworkbyjc.com** booking, as required by the
GNU Affero General Public License v3.0 (§13).

## What this is

- **Upstream project:** [Tymeslot](https://github.com/Tymeslot/tymeslot)
- **Upstream release:** tag `v1.48.0`, commit `53aa906a5f3a1fa5e4ffb9a975193f4282f8b05f`
- **Modifications by Bodywork by JC:**
  1. `tymeslot-internal-api.patch` — an internal booking API extension
     (token-authenticated `/internal-api` endpoints) added on top of upstream.
  2. `couples-b1.diff` — paired (couples) reservation support, rebased onto
     upstream + the internal API extension. Five files that could not take the
     rebased diff hunks cleanly are instead delivered as byte-verified copies
     under `references/` — see `REBASE-DECISIONS.md` for the exact decisions
     and provenance.
  3. `runtime-delta.crlf.txt` — a 43-line block appended to
     `config/runtime.exs` (couples offers catalog + internal API token
     configuration).
  4. `stretch-guard.patch` — an additional correction patch layered on top
     of the r1 sources (see "Corresponding image" below).

Every file's sha256 is pinned in `MANIFEST.sha256`:

    sha256sum -c MANIFEST.sha256

## How to build the image

Requires `git` and `docker`. From this directory:

    bash build-couples-image.sh

The script clones upstream at the pinned tag (forcing LF), verifies patch and
reference hashes, applies the patches (excluding the 5 reconciled files, which
it copies from `references/`), appends the runtime delta, and runs
`docker build` (no `--target`; the default final stage is the
embedded-Postgres release image). Override the produced tag with
`COUPLES_IMAGE_TAG=<repo:tag>`.

## Corresponding image

This source corresponds to the production image
`tymeslot:t50c-ext-b1-1.48.0-r1` (Docker image id
`sha256:90393db425a3b1e3de7e28ce042e6195862c8f3d9a5b6e0ca0e2ea4a8654dd76`,
built 2026-12-06 from exactly these sources).

### Corrected image (r2-sg1)

This repository also corresponds to the corrected image
`tymeslot:t50c-ext-b1-1.48.0-r2-sg1` (Docker image id
`sha256:a1ea395c73eaad1c760a600a5b9dc5ede06f60d82840d96c5d2d5a089aa2ebf5`).
That image is exactly this published bundle tree plus `stretch-guard.patch`.
To build it: apply `stretch-guard.patch` to the bundle source tree, then run
`bash build-couples-image.sh` with the
`COUPLES_IMAGE_TAG=tymeslot:t50c-ext-b1-1.48.0-r2-sg1` override.

## License

Upstream Tymeslot is licensed under the **GNU Affero General Public License
v3.0**; the upstream `LICENSE` and `COPYRIGHT` files are included unmodified.
This modified version — including all patches, the reconciled reference files
and the build script in this repository — is licensed under the same
**AGPL-3.0** terms. This repository constitutes the corresponding source
offered per AGPL-3.0 §13 for the version serving https://www.bodyworkbyjc.com/.

Copyright (C) 2026 Bodywork by JC — modifications; upstream copyright per
`COPYRIGHT`.
