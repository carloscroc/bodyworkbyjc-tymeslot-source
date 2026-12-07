# Rebase decisions — couples B1 onto pristine v1.48.0 + internal-api extension

## Overview

The combined tree deployed by `build-couples-image.sh` is:

- pristine **Tymeslot v1.48.0**, commit `53aa906a5f3a1fa5e4ffb9a975193f4282f8b05f`
- plus the internal-api extension patch `tymeslot-internal-api.patch`
- plus the couples B1 patch `couples-b1.diff`, **rebased** onto that combination

Resulting image tag: `tymeslot:t50c-ext-b1-1.48.0-r1`, built with the stock
`Dockerfile.docker` and its **default** final stage (no `--target` flag — the
default final stage is the embedded-Postgres release image, required by the
production data volume).

Three source pins (full sha256):

| Source | sha256 |
|---|---|
| `tymeslot-internal-api.patch` | `db2f32ce0ff186e73fa1249bee8f336713c001cc8b44b35907cd27b91a8bd464` |
| `couples-b1.diff` | `6fb6fa4e0fd9bbd5d801aa5c36f7af54a94d43aaf37dc54431a96a3d216bf112` |
| `runtime-delta.crlf.txt` (43 lines) | `51e62b2de87d544c01eb98e093722904719aae6be495607c900e29fa47172caa` (delivered as prefix `51e62b2d`) |

A raw `git apply` of `couples-b1.diff` onto pristine+extension **fails for 5
files**. The decisions below document what was done for each and why.

## Rebase decisions

### 1. `lib/tymeslot/meetings/scheduling.ex`

B1's hunk #3 old-side lacks 5 pristine comment lines, so the hunk cannot apply.
Decision: byte-adopt the delivered full file
(`references/lib/tymeslot/meetings/scheduling.ex`, sha256
`1b37564832a6fd7f320f41373b71942e1b2e0da442cf44b2fefc7778e62668b4`). The B1
extraction adds `create_meeting_conflict_checked_in_tx/2` +
`locked_conflict_checked_write/4` plus the behavior-preserving
`conflict_checked_transaction/4` wrapper; the single-booking public API is
unchanged.
WHY: the conflict of the hunk is a missing-context artifact, not a logic
conflict; byte-adopting the S1-verified delivered file pins exactly the verified
bytes instead of reconstructing a patch by hand.

### 2. `lib/tymeslot_web/router.ex`

Constructed as pristine + B1 couples scope (line 20: `POST
/internal-api/couples-bookings` and `POST /internal-api/couples-bookings/:id/cancel`)
+ extension forward `"/internal-api"` (line 504). Ordering is 20 < 504 < 506,
i.e. the couples routes sit before the username catch-all comment at line 506.
`references/lib/tymeslot_web/router.ex`, sha256
`86541b3ed30015073c6d931a17773dc1b23803059b9a94c1a563ee9bafba0895`.
WHY: the delivered B1 hunks assumed an upstream layout without the extension
forward; route matching order must put the specific couples routes ahead of the
catch-all, so the file is constructed in the verified combined order rather
than patched blindly.

### 3. `mix.exs`

Restored to PRISTINE upstream content (upstream shape re-restored at line 163).
`references/mix.exs`, sha256
`36bae1c29b68e3feabb1ec104d237a7489bfb9ae8b6b8eb294b08938fe9826df`.
WHY: the only B1 delta was disabling the `{:image, "~> 0.72"}` dependency for
Windows; nothing else differed, so the pristine upstream content is already
correct for the Linux image build and the diff hunk for this file is skipped
entirely (`--exclude=mix.exs` in `build-couples-image.sh`).

### 4. `config/test.exs`

Delivered content kept: the `TEST_DB_PORT` knob and the ephemeral per-run
bearer token, plus a NEW explicit test-env catalog
`config :tymeslot, :couples_offers` holding dummy fixture values in the exact
`Catalog.resolve/1` shape.
`references/config/test.exs`, sha256
`e5a6f971bb6ab248b814e5e283ce9b552f1b45c2cb417620f7d7d0d06064abb4`.
WHY: the test environment must not depend on deployment env vars; the explicit
catalog makes couples tests deterministic while production stays fail-closed on
`COUPLES_OFFERS_JSON`.

### 5. `lib/tymeslot_web.ex`

Delivered copy byte-adopted; it adds only the `:internal_api` pipeline.
`references/lib/tymeslot_web.ex`, sha256
`d05fede562a28349fa052723696deaf191d380164360a8aa442dce2a94660950`.
WHY: the diff's only hunk for this file adds that same pipeline, but its
context lines carry CRLF (B1-tree lineage; `couples-b1.diff` holds 482 CR
bytes), so it does not apply onto the LF-forced clone — `git apply`
fails with `patch failed: lib/tymeslot_web.ex:101` while
`git apply --check --ignore-whitespace` succeeds, proving the difference
is EOL-only, not semantic (caught by the first end-to-end repro run).
The file is therefore excluded from the diff like the other reconciled
files and the verified reference copy is the sole source, pinning exactly
the S1-verified bytes.

## EOL policy

- The **12 new files** are LF.
- The **5 pre-existing files** stay CRLF-uniform: `scheduling.ex`, `router.ex`,
  `mix.exs`, `test.exs` and `tymeslot_web.ex` — preserved by byte-adoption of
  the `references/` copies.
- `config/runtime.exs` is CRLF-uniform, and the couples delta
  (`runtime-delta.crlf.txt`, 43 CRLF-terminated lines) appends CRLF lines,
  preserving uniformity. `build-couples-image.sh` verifies the appended file
  ends with `end` + CRLF and totals 974 lines.

## Reproducing the tree

Follow `build-couples-image.sh`, which encodes exactly these steps:

1. **clone** — LF-forced clone of tag `v1.48.0` into a fresh temp dir; HEAD is
   verified against the pinned commit.
2. **verify** — sha256 check of the two patches and the runtime delta, then
   sha256 check of all five `references/` files (before any copy).
3. **patch** — apply `tymeslot-internal-api.patch`, then `couples-b1.diff`
   excluding the 5 reconciled files (`scheduling.ex`, `test.exs`, `router.ex`,
   `mix.exs`, `tymeslot_web.ex`).
4. **references** — copy the 5 verified `references/` files over the cloned
   tree paths (this includes `lib/tymeslot_web.ex`, per decision 5).
5. **delta** — insert the CRLF blank separator line, then append
   `runtime-delta.crlf.txt` to `config/runtime.exs` (the separator exists
   only in the assembled tree, not in the delivered delta file — the
   script's `printf '\r\n'` provides it); verify the `end` + CRLF tail and
   the 974-line total.
6. **LF guard** — verify email sources are LF-only before docker build:
   no file under `lib/tymeslot/emails` may contain a carriage return (added
   2026-12-07 after the CRLF contamination documented in the addendum
   below).
7. **build** — `docker build` with the default final stage (no `--target`).

## Provenance

- S1 gate evidence: `D:/AI/bwjc-couples-s1-gate-t2f22a9d6/evidence/opencode-report.md`,
  per-file table.
- Test lanes: 31 / 50 / 21 / 152.
- Caveat: **the patches alone are not sufficient without the reference files.**
  A raw `git apply` of `couples-b1.diff` onto pristine+extension fails for 5
  files, and the reconciled content of those files exists only in `references/`
  (with `mix.exs` restoring pristine upstream). Skipping the reference copies
  cannot produce the S1-verified tree, and every sha256 in this document pins
  the exact bytes the image must be built from.

## Addendum — CRLF image contamination (2026-12-07)

### Root cause

Production images r1/r2-sg1/r3-cc1 were built from a **CRLF-contaminated
source tree** (a working tree with CRLF line endings, not the LF-forced
clone this script prescribes). Every Elixir heredoc literal in the compiled
beams therefore carries `\r\n` — including the MJML scaffold produced by
`Frame.wrap` in `lib/tymeslot/emails/shared/frame.ex`. The pinned MJML
engine (mrml 6.0.1) rejects the CRLF head of the document: the
`\r\n    ` whitespace token between `<mj-head>` and `<mj-title>` spans
exactly bytes 19..25, so **every transactional email** crashes with
`MJML compilation failed: "unexpected token in root template at position
19:25"`.

### Affected images (byte-verified via the Frame beam `<mjml>` literal)

| Image | sha256 | EOL state |
|---|---|---|
| `tymeslot:t50c-ext-b1-1.48.0-r1` | `90393db425a3b1e3de7e28ce042e6195862c8f3d9a5b6e0ca0e2ea4a8654dd76` | CRLF-contaminated (emails broken since r1) |
| `tymeslot:t50c-ext-b1-1.48.0-r2-sg1` | `a1ea395c73eaad1c760a600a5b9dc5ede06f60d82840d96c5d2d5a089aa2ebf5` | CRLF-contaminated (was live at the time of diagnosis) |
| `tymeslot:t50c-ext-b1-1.48.0-r3-cc1` | `b1a08414839421a15748933bb1b53b6e13371eda9c8cd92e6f7948685cf51a65` | CRLF-contaminated (built 2026-12-07T05:22Z for the cancel-cascade lane; would NOT have fixed emails) |
| `tymeslot:t50c-ext-b1-1.48.0-r3-sg1` | `bf80f4f9d732ebfaaee6001943fe823d5da94fa7137b887125c09892bcfcbbac` | **LF-clean** (Frame beam literal 39 LF / 0 CRLF; Stage beam 42 LF / 0 CRLF) |

`r3-sg1` was built 2026-12-07 with the canonical recipe
(`bash build-couples-image.sh` with
`COUPLES_IMAGE_TAG=tymeslot:t50c-ext-b1-1.48.0-r3-sg1`) from a fresh
LF-forced clone; full probe validation on the assembled tree passed 9/9
email renders. It is the corrected production image (no source changes vs
r2-sg1 — EOL normalization only).

### Exact reproduction

Converting this bundle's `lib/tymeslot/emails/shared/frame.ex` (or any
email heredoc source) to CRLF and rebuilding reproduces the failure: the
compiled MJML scaffold fails with the same `unexpected token in root
template at position 19:25` error. The LF control (unmodified file) compiles
and renders cleanly — proving the EOL bytes alone are the cause.

### Build guard

`build-couples-image.sh` now verifies, after the runtime-delta step and
before `docker build`, that no file under
`$BUILD_DIR/src/lib/tymeslot/emails` contains a carriage return, failing
with `CRLF found in email sources — MJML heredocs would crash mrml (root
cause of the 2026-12-07 t_c690450f email outage)`. This is step 6 of
"Reproducing the tree" above.

## Addendum — Combined image r4-sg1 (2026-12-07, t_c690450f rework)

### Decision

ONE combined image — the canonical LF recipe + `stretch-guard.patch` +
`cascade-b2.patch` — instead of sequencing r3-sg1 into production and
re-adding the cascade code later. (Review round 1 DEFECT 1; owner-approved
preferred option.) Sequencing would either leave the cascade fix silently
reverted (swapping in r3-sg1, which lacks it) or require a second
contamination-prone hand-edit later; the combined line produces one image
that has both fixes from the canonical recipe.

### Patch provenance

`cascade-b2.patch` carries the t_de1bfe12 couples cancel-cascade fix
(OpenCode-authored, worker-verified in t_de1bfe12: regression suite red
3/6 → green 6/6, couples set 61/61, zero-regression preservation diff).
It was re-proven on the LF form in t_c690450f's host gate: cascade
regression 6/6, couples set 61/61, format deviations byte-identical to the
reviewed baseline — and the LF form of `cancel.ex` is formatter-clean
whereas the lineage CRLF form was not.

Scope of the patch: `lib/tymeslot/bookings/cancel.ex` (`parent_for_meeting/1`
usage in pair routing in `execute/2` and `execute_external/1`, after
unchanged policy validation), `lib/tymeslot/bookings/couples.ex`
(`parent_for_meeting/1`), and the new regression suite
`test/tymeslot/bookings/couples_cascade_test.exs` (6 tests).

### EOL semantics

`cascade-b2.patch` is all-LF against the canonical LF tree. The script
applies it with plain `git apply` — the host's global core.autocrlf=true
strips CR when matching the CRLF-context patches and smudges written lines
to CRLF — and then normalizes the three touched files to LF, enforcing the
LF-canonical corrected-image line. In the
b2 source tree `cancel.ex` was kept CRLF (lineage convention); the
canonical bundle line keeps it LF — content-equal modulo EOL.

### Scope / scope-proof

- vs the r2-sg1 tree, exactly 3 files differ — the cascade scope above.
- The assembled LF tree is content-equal modulo EOL to the b2-verified tree
  over `lib/`, `config/`, `test/`.
- The 5 test-only extras in the b2 tree are exactly the published
  `tests-addendum/` copies.
- The lineage `mix.lock` differs from the canonical upstream lock ONLY by
  CRLF line endings — same 100 pins.

### Expected image verification (coordinator)

- Frame/Stage email beams LF-clean (as in r3-sg1).
- `Elixir.Tymeslot.Bookings.Cancel.beam` and `Elixir.Tymeslot.Bookings.Couples.beam`
  carry `cancel_pair_or_meeting` / `cancel_external_pair_or_meeting` /
  `parent_for_meeting`.
- Full `ebin` diff vs r3-sg1 must be EXACTLY those two beams.

Docker image id: `sha256:42dbedcbac2c5ce47fb3313267e09cb59f23c33ad8afafde14630dc897d3f57e`
(tag `tymeslot:t50c-ext-b1-1.48.0-r4-sg1`, built 2026-12-07 via the flag-gated recipe at
this commit by deploy-engineer; Frame/Stage beams LF-clean, Cancel/Couples beams byte-identical
to the live-verified r3-cc1 beams, ebin diff vs r3-sg1 confined to those two beams plus the three
known compile-nondeterministic TymeslotWeb modules).

### Fresh-clone byte fidelity

`.gitattributes` now disables all EOL conversion (`* -text`), so a fresh
clone on any platform checks out byte-identical to the committed blobs and
`sha256sum -c MANIFEST.sha256` verifies (and rebuilds) byte-exactly. The
intentionally-CRLF committed blobs (`runtime-delta.crlf.txt`, the
`references/` as-built copies) are unaffected — `-text` preserves their
committed bytes as-is.
