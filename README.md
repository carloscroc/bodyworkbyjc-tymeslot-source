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
  5. `tests-addendum/` — the five test files from the gate build tree,
     published for audit completeness (see "Test suite addendum" below).
  6. `cascade-b2.patch` — couples cancel-cascade fix (t_de1bfe12 lineage),
     applied optionally with `COUPLES_APPLY_CASCADE=1` for the
     corrected/combined image line.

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
built 2026-12-06 from these sources). Rebuilding from the recipe reproduces
the build trees content-identically modulo line endings (the five reconciled
`references/` files remain byte-exact); the pinned image digest is
therefore not byte-reproducible.

### Corrected image (r3-sg1)

**Correction (2026-12-07):** the image previously documented here,
`tymeslot:t50c-ext-b1-1.48.0-r2-sg1` (Docker image id
`sha256:a1ea395c73eaad1c760a600a5b9dc5ede06f60d82840d96c5d2d5a089aa2ebf5`),
was produced from a **CRLF-contaminated working tree**, not from the
LF-forced recipe below. Its compiled email heredoc literals therefore carry
`\r\n`, which the pinned MJML engine (mrml 6.0.1) rejects on **every
transactional email** with `MJML compilation failed: "unexpected token in
root template at position 19:25"`.

The corrected production image is
`tymeslot:t50c-ext-b1-1.48.0-r3-sg1` (Docker image id
`sha256:bf80f4f9d732ebfaaee6001943fe823d5da94fa7137b887125c09892bcfcbbac`),
built 2026-12-07 from this published bundle with the canonical LF-forced
recipe — no source changes vs r2-sg1 (EOL normalization only) — and its
Frame/Stage email beams were verified LF-clean. It is exactly this published
bundle tree plus `stretch-guard.patch`, normalized to LF. To build it: apply
`stretch-guard.patch` to the bundle source tree, then run
`bash build-couples-image.sh` with the
`COUPLES_IMAGE_TAG=tymeslot:t50c-ext-b1-1.48.0-r3-sg1` override.

### Combined image (r4-sg1)

`tymeslot:t50c-ext-b1-1.48.0-r4-sg1` is ONE image carrying BOTH fixes: the
LF-clean email beams (the canonical LF-forced recipe documented above) and
the couples cancel-cascade code (`cascade-b2.patch`, t_de1bfe12 lineage —
cancelling either leg of a couples pair now cascades to both legs and
writes the couples_bookings envelope; single-meeting cancel surfaces and
external calendar deletion converge on the paired primitive). Build it with:

    COUPLES_IMAGE_TAG=tymeslot:t50c-ext-b1-1.48.0-r4-sg1 COUPLES_APPLY_STRETCH_GUARD=1 COUPLES_APPLY_CASCADE=1 bash build-couples-image.sh

The Docker image id is recorded in `REBASE-DECISIONS.md` post-build
(deploy-engineer fills in the measured id there after building).

Host-gate evidence on the assembled LF tree: the cascade regression suite
passes 6/6, the couples set passes 61/61, and format deviations are
identical to the reviewed baseline (`lib/tymeslot/bookings/cancel.ex` in
its LF form is formatter-clean).

## Test suite addendum

The gate build tree also contains five test files. They are not needed to
generate or run the image (`build-couples-image.sh` ignores this directory);
they are published under `tests-addendum/` for audit completeness, as
byte-exact sha256-pinned copies from the build tree:

    tests-addendum/test/tymeslot/bookings/couples_concurrency_test.exs
    tests-addendum/test/tymeslot/bookings/couples_idempotency_recovery_test.exs
    tests-addendum/test/tymeslot/bookings/couples_pair_reservation_test.exs
    tests-addendum/test/tymeslot_web/internal_api/couples_endpoint_auth_test.exs
    tests-addendum/test/tymeslot_web/internal_api/couples_stretch_guard_test.exs

`couples_stretch_guard_test.exs` is the red/green evidence test for the 422
`invalid_stretch` correction carried by `stretch-guard.patch`. To run them,
copy `tests-addendum/test/` over the assembled source tree's `test/`
directory (paths mirror the source tree) and run `mix test`.

## License

Upstream Tymeslot is licensed under the **GNU Affero General Public License
v3.0**; the upstream `LICENSE` and `COPYRIGHT` files are included unmodified.
This modified version — including all patches, the reconciled reference files
and the build script in this repository — is licensed under the same
**AGPL-3.0** terms. This repository constitutes the corresponding source
offered per AGPL-3.0 §13 for the version serving https://www.bodyworkbyjc.com/.

Copyright (C) 2026 Bodywork by JC — modifications; upstream copyright per
`COPYRIGHT`.
