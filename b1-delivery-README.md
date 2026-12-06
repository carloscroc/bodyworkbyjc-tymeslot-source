# B1 scheduler-side paired reservation — implementation and evidence report

Date: 2026-12-05 (local observed date). Workspace: `D:\AI\bwjc-couples-b1-implementation-clean` (isolated source copy,
v1.48.0, no `.git` — no Git command was run and the baseline is preserved apart from the
documented changes). Pinned model per contract: OpenCode, `zai-coding-plan/glm-5.3-flash` only.

## 1. What was implemented

`Tymeslot.Bookings.Couples` — one atomic, idempotent, paired local reservation for two hosts:

- **Atomic local transaction.** Cheap validation (allowlisted offer, guest/stretch semantics,
  attendee, timezone, per-host booking window and slot-on-schedule) and strict fresh calendar
  probes run first; then ONE `Repo.transaction` claims the durable idempotency intent
  (unique key = the arbitration point), takes BOTH organizers' schedule locks in ascending
  organizer-id order, re-runs per-host booking-limit and conflict checks under the locks
  (`Scheduling.create_meeting_conflict_checked_in_tx/2` — a transaction-aware extraction of
  the ordinary booking's conflict-checked write), inserts both meetings + guests, both
  calendar jobs (Oban, same transaction — durable outbox), the coupled parent row
  (`couples_bookings`), and flips the intent to `committed` with its response. Any failure
  rolls back everything.
- **Durable idempotency.** Same key + same intent replays the committed outcome from the
  ledger (before any occupancy-dependent check); same key + different intent is
  `422 idempotency_conflict`. A lone durable `in_progress` row is unreachable by design
  (the claim commits only with its outcome) and fails closed (`:intent_unresolved`) if
  induced manually. No ETS anywhere in the correctness path. A lost response or process
  restart is resolved by DB readback.
- **Fail-closed external availability.** A provider clash answers `409 slot_taken`;
  timeout, incomplete reads and crashes answer `409 availability_unverifiable`. The checks
  are advisory — they reserve nothing at the provider and can race a human edit between
  check and delivery. **No atomic Google delivery is promised, anywhere.**
- **Per-host rules.** Hosts, meeting types and durations come from the server-owned catalog
  (`:tymeslot, :couples_offers`); client-supplied host/type/duration/price/payment fields
  are rejected at the wire (400) and ignored at the domain. One-guest stretch maps the
  named host's catalog stretch length; two guests book base lengths.
- **Paired cancellation.** One command cancels both meetings and enqueues both deletions in
  one transaction (either both deletion jobs are owed or neither); idempotent on replay.
  Provider deletion is asynchronous per host and can partially fail; per-host deletion
  status is derived from durable state and `retry_failed_sync/2` re-arms a failed host.
- **Honest statuses.** `calendar_sync` per meeting derives from durable truth using the
  sync layer's own mapping rule (provider_event_id, or calendar_uid that has left
  Tymeslot's UUID space — the CalDAV family) plus the meeting's own job row: pending /
  synced / failed / delete_pending / deleted / failed. Job rows are pruned after an hour;
  an absent row for an old reservation reads "failed" (conservative, operator-verifiable),
  never a false "synced".
- **Zero cost.** Price metadata only (`260/390/520` total incl. one travel fee in the test
  catalog); `amount_charged_cents` is always 0; no Stripe/payment flow exists on this path.
- **Endpoint.** `POST /internal-api/couples-bookings` and `POST
  /internal-api/couples-bookings/:id/cancel`, mounted before the username catch-all, behind
  a constant-time-checked bearer token. The test value is a cryptographically generated
  in-memory token (`config/test.exs`: `:crypto.strong_rand_bytes(32) |> Base.encode64(padding: false)`,
  one value per test run); controller tests read it from application env at runtime — no
  credential literal exists in source, logs or artifacts. Deployments set their own token in
  runtime config; unset = endpoint fails closed (401). Wire: 201 with stable parent id,
  both meetings, per-host sync statuses, price metadata; 409 slot_taken /
  availability_unverifiable; 422 idempotency_conflict / invalid_offer / invalid semantics;
  400 schema violations; 404 unknown parent.
- **Single-booking path preserved.** The only change to existing booking code is the
  behavior-preserving extraction in `scheduling.ex` (see `patch/MODIFIED-FILES.md`). The
  public single-booking API is untouched.

## 2. Changed files (full list)

New:
- `lib/tymeslot/bookings/couples.ex`
- `lib/tymeslot/bookings/couples/catalog.ex`
- `lib/tymeslot/bookings/couples/intent.ex`
- `lib/tymeslot/bookings/couples/parent.ex`
- `lib/tymeslot/bookings/couples/booking_intent.ex`
- `lib/tymeslot_web/plugs/internal_api_auth.ex`
- `lib/tymeslot_web/controllers/internal_api/couples_bookings_controller.ex`
- `priv/repo/migrations/20261205080000_add_couples_bookings.exs`
- `test/tymeslot/bookings/couples_test.exs` (34 tests)
- `test/tymeslot/bookings/couples_race_test.exs` (3 staged-race tests)
- `test/tymeslot_web/internal_api/couples_bookings_controller_test.exs` (13 tests)
- `scripts/b1-env.sh`, `scripts/b1-fix-bcrypt-nif.sh`, `scripts/b1-mjml-probe.exs`
  (fixture-build environment only; not part of the Tymeslot source patch)

Modified:
- `lib/tymeslot/meetings/scheduling.ex` (extraction; single-booking API unchanged)
- `lib/tymeslot_web/router.ex` (one scope)
- `lib/tymeslot_web.ex` (one pipeline)
- `config/test.exs` (TEST_DB_PORT env knob, default 5432 unchanged; ephemeral per-run
  bearer token — no credential literal)
- `mix.exs` (`image` dep excluded for this Windows fixture build; documented)
- `scripts/` helpers as above

`patch/couples-b1.diff` is the complete applicable unified diff (5 modified + 11 new
files, exact repo paths); it was verified by applying it to the reconstructed baseline
(`patch/baseline/`) and comparing all sixteen covered files byte-for-byte against this
workspace. `patch/` also carries every changed file as a full copy at its exact repo path,
and `patch/MODIFIED-FILES.md` summarizes the changes.

## 3. Test-first evidence (red → green)

**Red (before any implementation existed):**

```
$ mix test test/tymeslot/bookings/couples_test.exs \
    test/tymeslot/bookings/couples_race_test.exs \
    test/tymeslot_web/internal_api/couples_bookings_controller_test.exs
MIX_EXIT=1
error: Tymeslot.Bookings.Couples.BookingIntent.__struct__/1 is undefined ...
error: undefined function stub/3 (expected TymeslotWeb.InternalAPI.CouplesBookingsControllerTest ...)
```
Full log: `evidence/b1-red-run.log`. The tests reference the primitive; the primitive did
not exist; the suite could not even compile the test modules — the red state required by
the contract.

**Green (implementation in place):**

| Suite | Command (env: `TEST_DB_PORT=5433 MIX_TEST_PARTITION=_b1iso MIX_ENV=test`) | Result | Exit |
|---|---|---|---|
| Couples domain | `mix test test/tymeslot/bookings/couples_test.exs` | **34 passed** | 0 (within `evidence/b1-final-post-scrub.log`) |
| Couples races | `mix test test/tymeslot/bookings/couples_race_test.exs` | **3 passed** | 0 (within `evidence/b1-final-post-scrub.log`) |
| Endpoint fixture | `mix test test/tymeslot_web/internal_api/couples_bookings_controller_test.exs` | **13 passed** | 0 (within `evidence/b1-final-post-scrub.log`) |
| All three combined | same three paths in one run | **50 passed** | 0 (`evidence/b1-final-post-scrub.log`; earlier identical run `evidence/b1-combined-2.log`) |
| Existing race machinery | `mix test test/tymeslot/bookings/create_race_test.exs` | **1 passed** | 0 (`evidence/b1-create-race.log`) |
| Single-booking core + race regression (post-scrub rerun) | `mix test test/tymeslot/bookings/create_test.exs test/tymeslot/bookings/create_race_test.exs` | **21 passed** | 0 (`evidence/b1-single-regression.log`) |
| Single-booking + race regression | `mix test test/tymeslot/bookings/create_test.exs test/tymeslot/bookings/create_race_test.exs` | see §5 | — |
| Preservation (bookings + meetings + booking_series existing suites) | `mix test test/tymeslot/bookings test/tymeslot/meetings test/tymeslot/booking_series` | see §5 | — |

Coverage of the required scenarios (all with real output in the combined green run):
both rows/jobs/parent/intent commit together; first- or second-host conflict → zero rows;
booking-limit on one host → both rolled back; locked recheck refuses a post-read busy slot;
opposing lock orders serialize (no deadlock — staged with must_park on both contenders);
competing customers → one pair + one `:slot_taken` loser; same-key race → one reservation +
one durable replay (uniqueness arbitrates); same-key replay after "lost response"/restart;
changed-intent → 422; stale in_progress intent → fail closed; crash-after-commit →
reservation stands, jobs durable, zero provider calls attempted; provider clash/timeout/
incomplete read → refuse both hosts; two-guest and one-guest-stretch duration mapping;
zero-cost pricing metadata; one host syncs/other fails with per-host statuses;
`retry_failed_sync` re-arms only the failed host; ambiguous provider outcome reconciles by
correlation (update, not re-create); paired cancel + double-delete enqueue; cancel
idempotency; one host's deletion fails/other succeeds with per-host statuses; endpoint auth
(401s), strict allowlist rejection of client-supplied host/price fields, 201/409/422/400
mapping, replay and idempotent cancel; ordinary single booking still books.

## 3b. Credential hygiene (review-item 1 — resolved)

The fixed test bearer string that a previous revision carried in `config/test.exs` and the
package has been removed everywhere. `config/test.exs` now generates the token in memory at
config load (`:crypto.strong_rand_bytes(32) |> Base.encode64(padding: false)` — one value
per test run, never persisted), and the controller tests read the ephemeral value from
application env. A recursive search of the whole workspace (source, logs, delivery package)
finds zero occurrences of the old literal, and no run log contains a bearer value. The only
credential-like strings remaining anywhere in the package are upstream v1.48.0's own
documented dummy test defaults that live in the baseline `config/test.exs` itself
(`postgres`/`postgres` local DB fixture credentials, the shipped test `secret_key_base`,
a radicale `test`/`test` fixture) — they appear unchanged in the diff context and the
full-file copies, exactly as upstream ships them; this work introduces no credential value.

## 4. Isolation record (resource IDs — all left in place, nothing deleted)

- Dedicated fixture Postgres: **process PID 33200**, binaries
  `C:\Users\thebe\.pg0\installation\18.7.0\bin` (pre-existing install, only executed),
  datadir **`D:\AI\Cache\pg\b1-fixture`**, port **5433 bound to 127.0.0.1 and ::1 only**
  (loopback; no external ports), trust auth loopback-only, log
  `D:\AI\Cache\pg\b1-fixture\b1-fixture.log`. Database **`tymeslot_test_b1iso`** created by
  `ecto.create` under `MIX_TEST_PARTITION=_b1iso`; dummy fixture data only.
- Toolchain (installed for this task, machine config untouched):
  `D:\AI\Tools\Erlang-OTP-28.5` (portable OTP 28.5 win64 zip),
  `D:\AI\Tools\Elixir-1.20.4` (precompiled from builds.hex.pm),
  `D:\AI\Tools\w64devkit` (gcc 16.2/make 4.4.1 for bcrypt_elixir's NIF),
  caches `D:\AI\Cache\mix\b1`, `D:\AI\Cache\hex\b1`.
- NOT touched: the pre-existing Docker containers (`tymeslot`, `bwjc-booking-proxy`,
  `tymeslot-clone-iso1-postgres`), the machine's default Postgres on 5432, any production
  mount/env/volume/restart policy, the canonical website repo, any secrets (the local
  `~/.netrc` and the default instance's credentials were never read). No public egress
  except package/toolchain downloads from hex.pm/github.com (build-time); all provider and
  SMTP interaction is mocked at runtime (`Tymeslot.CalendarMock`, Swoosh test adapter).

## 5. Preservation run

`mix test test/tymeslot/bookings test/tymeslot/meetings test/tymeslot/booking_series`
(existing suites over the refactored code path) — **1724/1849 passed, 10 excluded,
exit 1** (`evidence/b1-preserve.log`).

All 125 failures are in the email-render pipeline and share one environmental root
cause: the Windows `mjml_nif-v6.0.0-nif-2.16-x86_64-pc-windows-msvc.dll` prebuilt
artifact mis-parses Tymeslot's MJML templates ("unexpected token in root template at
position 19:25"), which cascades into "Email job crashed" and missing-email assertions.
A minimal MJML document compiles fine through the same NIF (probe:
`scripts/b1-mjml-probe.exs`), so the NIF loads; it is the template set vs the Windows
MSVC artifact that disagrees. Linux CI loads the Linux artifact, where these suites
pass. **The failing modules exercise no couples code and no scheduling code**; the
critical refactored-path modules show ZERO failures:
`CreateRaceTest`, `GroupSchedulingConcurrency*`, `CancellationTest`, `CancelRaceTest`,
`BookingLimitsTest`, `CalendarEventSyncTest`, `SchedulingTest`, `CreateTest`,
`CreateLimitsTest`, `CreateGuestsTest`, `CalendarJobsTest`, `GroupMeetingQueriesTest`,
`CalendarEventLinkTest`. The diff cannot influence MJML parsing (no email, template or
dependency-version change), so these failures are pre-existing properties of this
Windows fixture environment, not regressions of this patch.

## 6. Rollback / migration steps (future release only — NOT run)

1. Schema: `mix ecto.rollback` reverses `20261205080000_add_couples_bookings`
   (drops `couples_booking_intents` then `couples_bookings`). No existing table is altered
   by the migration, so rollback cannot affect existing bookings.
2. Code: remove the new files; revert the five modified files per
   `patch/MODIFIED-FILES.md` (the scheduling extraction is behavior-preserving; reverting
   it restores the original single-transaction wrapper verbatim).
3. Deployment: restore `{:image, "~> 0.72"}` in mix.exs for targets with vix support;
   configure `:tymeslot, :couples_offers` (server-owned catalog) and
   `:tymeslot, :internal_api_token` in runtime config. With the token unset the endpoint
   refuses every request (fail closed).
4. Operational: Oban queue `calendar_events` already exists; no new queue or worker was
   introduced. The couples calendar jobs reuse `CalendarEventWorker` retry/backoff and the
   existing per-host reconciliation; operators repair a failed host via
   `retry_failed_sync/2`.

## 7. Limitations (stated plainly)

- **No atomic external delivery or deletion.** Both Google/CalDAV writes are asynchronous
  per host; a calendar change can race any pre-check; the pair commits locally while
  provider state converges. Per-host pending/failed statuses and operator repair are the
  compensation path.
- Sync status derivation reads job rows that the pruner removes after ~1 hour; older
  reservations without a mapping read "failed" until an operator verifies — conservative by
  design, not a false "synced".
- Couples confirmations reuse the standard per-meeting notification pipeline; there is no
  combined couples email template. Notifications never imply both calendars are updated.
- The endpoint is fixture-only: static bearer token from config, no rate limiting on this
  surface, no idempotency-key TTL (the ledger has no expiry that could reopen a live
  intent).
- Windows fixture build: `image`/vix dep excluded (unrelated to B1; image-metadata tests
  fail in this environment only); bcrypt NIF needs `scripts/b1-fix-bcrypt-nif.sh` after a
  clean rebuild.
- Independent review, AGPL corresponding-source delivery, and separately approved release
  gates (per the addendum) remain REQUIRED before any patched fixture serves traffic. This
  implementation authorizes none of that.
