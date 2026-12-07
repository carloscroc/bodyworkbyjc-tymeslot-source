#!/usr/bin/env bash
#
# Build the couples-internal-API Tymeslot image:
#   pristine Tymeslot v1.48.0 (53aa906a5f3a1fa5e4ffb9a975193f4282f8b05f)
#   + tymeslot-internal-api.patch
#   + couples-b1.diff, rebased (5 reconciled files excluded from the diff and
#     replaced by byte-verified references/ copies — see REBASE-DECISIONS.md)
#   + runtime-delta.crlf.txt appended to config/runtime.exs.
#
# Resulting tag: tymeslot:t50c-ext-b1-1.48.0-r1 (default; override with COUPLES_IMAGE_TAG=<repo:tag>).
#
# Corrected/combined image (r4-sg1) — optional flag-gated layers:
#   COUPLES_APPLY_STRETCH_GUARD=1  apply stretch-guard.patch (hash-pinned)
#   COUPLES_APPLY_CASCADE=1        apply cascade-b2.patch (hash-pinned; LF-normalized)
# Combined-image build line:
#   COUPLES_IMAGE_TAG=tymeslot:t50c-ext-b1-1.48.0-r4-sg1 COUPLES_APPLY_STRETCH_GUARD=1 COUPLES_APPLY_CASCADE=1 bash build-couples-image.sh
# With neither flag set the recipe is exactly the r1 default below.
#
# AGPL-3.0: the built image is a modified work of AGPL software. Serving
# network traffic triggers AGPL §13 corresponding-source from the FIRST
# served request, so this script, tymeslot-internal-api.patch, couples-b1.diff,
# the references/ files, runtime-delta.crlf.txt and the upstream LICENSE (both
# LICENSE and COPYRIGHT are bundled in this directory) must be published
# BEFORE the image's first serving boot.
#
# Idempotent: each run clones into a fresh temp dir, so reruns never reuse
# stale state and never overwrite anything but the same image tag.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Native tools (git, docker) on Windows cannot open MSYS /c/... paths;
# convert to C:/ form once and use the native form for every native call.
NATIVE() { cygpath -m "$1" 2>/dev/null || echo "$1"; }
SCRIPT_DIR_NATIVE="$(NATIVE "$SCRIPT_DIR")"
TAG="v1.48.0"
EXPECTED_COMMIT="53aa906a5f3a1fa5e4ffb9a975193f4282f8b05f"
IMAGE="${COUPLES_IMAGE_TAG:-tymeslot:t50c-ext-b1-1.48.0-r1}"

# Build inside the bundle dir (untracked): one path convention that bash,
# native git, and docker all resolve identically. LOCALAPPDATA is NOT
# reliable in background shells on this host.
REPO_DIR_NATIVE="$(NATIVE "$(cd "$SCRIPT_DIR/.." && pwd)")"
BUILD_DIR="$REPO_DIR_NATIVE/.build-tymeslot-run-$$"
rm -rf "$BUILD_DIR" 2>/dev/null || true
mkdir -p "$BUILD_DIR"
trap 'rm -rf "$BUILD_DIR" 2>/dev/null || true' EXIT

fail() { echo "FATAL: $*" >&2; exit 1; }

# Verify file <-> expected sha256 (full 64-char hex).
check_hash() { # <file> <expected>
  local actual
  actual="$(sha256sum "$1" | awk '{print $1}')"
  [ "$actual" = "$2" ] || fail "$1 sha256 mismatch: got $actual expected $2"
}

echo "==> verifying bundle patch hashes"
check_hash "$SCRIPT_DIR_NATIVE/tymeslot-internal-api.patch" \
  db2f32ce0ff186e73fa1249bee8f336713c001cc8b44b35907cd27b91a8bd464
check_hash "$SCRIPT_DIR_NATIVE/couples-b1.diff" \
  6fb6fa4e0fd9bbd5d801aa5c36f7af54a94d43aaf37dc54431a96a3d216bf112
# CHECK line: sha256sum runtime-delta.crlf.txt prints the delivered prefix
# 51e62b2d; the script compares the FULL hash, computed in this workspace at
# authoring time.
check_hash "$SCRIPT_DIR_NATIVE/runtime-delta.crlf.txt" \
  51e62b2de87d544c01eb98e093722904719aae6be495607c900e29fa47172caa

echo "==> verifying references/ hashes (before any copy)"
check_hash "$SCRIPT_DIR_NATIVE/references/lib/tymeslot/meetings/scheduling.ex" \
  1b37564832a6fd7f320f41373b71942e1b2e0da442cf44b2fefc7778e62668b4
check_hash "$SCRIPT_DIR_NATIVE/references/lib/tymeslot_web/router.ex" \
  86541b3ed30015073c6d931a17773dc1b23803059b9a94c1a563ee9bafba0895
check_hash "$SCRIPT_DIR_NATIVE/references/mix.exs" \
  36bae1c29b68e3feabb1ec104d237a7489bfb9ae8b6b8eb294b08938fe9826df
check_hash "$SCRIPT_DIR_NATIVE/references/config/test.exs" \
  e5a6f971bb6ab248b814e5e283ce9b552f1b45c2cb417620f7d7d0d06064abb4
check_hash "$SCRIPT_DIR_NATIVE/references/lib/tymeslot_web.ex" \
  d05fede562a28349fa052723696deaf191d380164360a8aa442dce2a94660950

echo "==> cloning upstream $TAG into $BUILD_DIR/src"
# Force LF: a Windows clone with autocrlf would give shell scripts CRLF
# endings, and '#!/bin/bash\r' makes exec fail with "no such file or dir".
git -c core.autocrlf=false clone --quiet --depth 1 --branch "$TAG" \
  https://github.com/Tymeslot/tymeslot "$BUILD_DIR/src"
find "$BUILD_DIR/src" -type f -name '*.sh' -exec sed -i 's/\r$//' {} +

COMMIT="$(git -C "$BUILD_DIR/src" rev-parse HEAD)"
if [ "$COMMIT" != "$EXPECTED_COMMIT" ]; then
  fail "$TAG resolved to $COMMIT, expected $EXPECTED_COMMIT"
fi

echo "==> applying tymeslot-internal-api.patch"
git -C "$BUILD_DIR/src" apply --whitespace=nowarn \
  "$SCRIPT_DIR_NATIVE/tymeslot-internal-api.patch"

echo "==> applying couples-b1.diff (5 reconciled files excluded)"
# The 5 excluded files cannot take a clean hunk on pristine+ext; they are
# replaced below by the verified references/ copies (REBASE-DECISIONS.md).
# mix.exs is excluded because the pristine upstream content is ALREADY
# correct — the only B1 delta was disabling the {:image, "~> 0.72"} dep for
# Windows, and the pristine upstream shape is re-restored at line 163.
# lib/tymeslot_web.ex is excluded because its only hunk adds the
# :internal_api pipeline with CRLF context (the B1 tree lineage;
# couples-b1.diff holds 482 CR bytes) and cannot match the LF-forced
# clone — content-equivalent modulo EOL (`git apply --check
# --ignore-whitespace` succeeds). Caught by the first repro run
# (repro-check-try1-fail.log); the reference copy below is the sole
# source for the file.
git -C "$BUILD_DIR/src" apply --whitespace=nowarn \
  --exclude=lib/tymeslot/meetings/scheduling.ex \
  --exclude=config/test.exs \
  --exclude=lib/tymeslot_web/router.ex \
  --exclude=mix.exs \
  --exclude=lib/tymeslot_web.ex \
  "$SCRIPT_DIR_NATIVE/couples-b1.diff"

echo "==> copying verified references/ over the cloned tree"
# All 5 excluded files — including lib/tymeslot_web.ex — are replaced by
# their verified references/ copies, so the tree ends byte-identical to
# the S1-verified reference set.
copy_ref() { # <path-under-references> <path-under-src>
  mkdir -p "$BUILD_DIR/src/$(dirname "$2")"
  cp "$SCRIPT_DIR_NATIVE/references/$1" "$BUILD_DIR/src/$2"
}
copy_ref lib/tymeslot/meetings/scheduling.ex lib/tymeslot/meetings/scheduling.ex
copy_ref lib/tymeslot_web/router.ex         lib/tymeslot_web/router.ex
copy_ref mix.exs                            mix.exs
copy_ref config/test.exs                    config/test.exs
copy_ref lib/tymeslot_web.ex                lib/tymeslot_web.ex

echo "==> appending runtime delta to config/runtime.exs"
# The delivered delta file carries ONLY the 43 CRLF lines; the blank line
# separating it from the pristine 930 LF lines exists only in the assembled
# tree. Insert the CRLF blank line here so the total is 930 + 1 + 43 = 974.
printf '\r\n' >> "$BUILD_DIR/src/config/runtime.exs"
cat "$SCRIPT_DIR_NATIVE/runtime-delta.crlf.txt" >> "$BUILD_DIR/src/config/runtime.exs"
# runtime.exs is CRLF-uniform and the delta appends CRLF lines. Verify the
# last bytes are exactly `end` + CRLF (65 6e 64 0d 0a) and the total line
# count is 974.
LAST5="$(tail -c 5 "$BUILD_DIR/src/config/runtime.exs" | od -An -tx1 | tr -d ' \n')"
[ "$LAST5" = "656e640d0a" ] \
  || fail "runtime.exs does not end with 'end' + CRLF (tail bytes: $LAST5)"
LINES="$(awk 'END{print NR}' "$BUILD_DIR/src/config/runtime.exs")"
[ "$LINES" = "974" ] || fail "runtime.exs has $LINES lines, expected 974"

# ---- optional layers (r4-sg1 combined image) — no effect unless flagged ----
if [ "${COUPLES_APPLY_STRETCH_GUARD:-0}" = "1" ]; then
  echo "==> applying stretch-guard.patch (COUPLES_APPLY_STRETCH_GUARD=1)"
  check_hash "$SCRIPT_DIR_NATIVE/stretch-guard.patch" \
    9905a258e403af4ce5a4f308e5ad2f42e1c017a5537176f2c5dd18e039d0e76c
  git -C "$BUILD_DIR/src" -c core.autocrlf=false apply --whitespace=nowarn \
    "$SCRIPT_DIR_NATIVE/stretch-guard.patch"
fi
if [ "${COUPLES_APPLY_CASCADE:-0}" = "1" ]; then
  echo "==> applying cascade-b2.patch (COUPLES_APPLY_CASCADE=1)"
  check_hash "$SCRIPT_DIR_NATIVE/cascade-b2.patch" \
    3d640acf902da1b6c08f968cddae7f2eac41d848558882da6fe46ed1f902c1c6
  # This host runs core.autocrlf=true globally and `git apply` smudges LF→CRLF
  # on write; the corrected-image line is LF-canonical, so normalize the three
  # touched files to LF right after the apply and assert they are CR-free.
  git -C "$BUILD_DIR/src" -c core.autocrlf=false apply --whitespace=nowarn \
    "$SCRIPT_DIR_NATIVE/cascade-b2.patch"
  sed -i 's/\r$//' \
    "$BUILD_DIR/src/lib/tymeslot/bookings/cancel.ex" \
    "$BUILD_DIR/src/lib/tymeslot/bookings/couples.ex" \
    "$BUILD_DIR/src/test/tymeslot/bookings/couples_cascade_test.exs"
  for f in lib/tymeslot/bookings/cancel.ex \
           lib/tymeslot/bookings/couples.ex \
           test/tymeslot/bookings/couples_cascade_test.exs; do
    if grep -q $'\r' "$BUILD_DIR/src/$f"; then
      fail "CRLF still present in $f after LF normalization"
    fi
  done
fi

echo "==> verifying email sources are LF-only"
# CRLF in the email sources would put \r\n inside the Elixir heredoc literals
# (e.g. Frame.wrap's MJML scaffold), which the pinned mrml 6.0.1 tokenizer
# rejects — root cause of the 2026-12-07 t_c690450f email outage.
if grep -rlI $'\r' "$BUILD_DIR/src/lib/tymeslot/emails" >/dev/null 2>&1; then
  fail "CRLF found in email sources — MJML heredocs would crash mrml (root cause of the 2026-12-07 t_c690450f email outage)"
fi
# Cascade-touched sources must also be CR-free — flag-gated on
# COUPLES_APPLY_CASCADE because the as-built r1 lineage carries couples.ex
# as CRLF (delivered inside couples-b1.diff); only the cascade line
# normalizes it. The post-normalization assertion inside the
# COUPLES_APPLY_CASCADE block above already guarantees LF for the r4 build.
if [ "${COUPLES_APPLY_CASCADE:-0}" = "1" ]; then
  for f in lib/tymeslot/bookings/cancel.ex \
           lib/tymeslot/bookings/couples.ex \
           test/tymeslot/bookings/couples_cascade_test.exs; do
    [ -f "$BUILD_DIR/src/$f" ] || continue
    if grep -qI $'\r' "$BUILD_DIR/src/$f"; then
      fail "CRLF found in $f — cascade sources must be LF-canonical"
    fi
  done
fi

echo "==> docker build ($IMAGE)"
# NO --target flag is intentional: the Dockerfile.docker default final stage
# is the embedded-Postgres release image, which the production data volume
# requires.
docker build -f "$BUILD_DIR/src/Dockerfile.docker" -t "$IMAGE" "$BUILD_DIR/src"

echo "==> image id:"
docker image inspect --format '{{.Id}}' "$IMAGE"
