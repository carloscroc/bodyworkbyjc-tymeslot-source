defmodule Tymeslot.Bookings.CouplesIdempotencyRecoveryTest do
  @moduledoc """
  Failing-first regression suite that pins the durable idempotency and
  honest-recovery behaviour of `Tymeslot.Bookings.Couples`:

  - (e) same key + same intent replays the SAME couples_booking_id and
    meetings with `idempotent_replay: true` and creates no new rows or
    jobs; same key + changed intent (different starts_at) is
    `{:error, :idempotency_conflict}` with the database unchanged;
  - (f) timeout-after-commit and process restart: a replay issued from a
    fresh process returns the committed pair without duplication, and a
    staged durable in-progress intent with no committed parent fails closed
    (`{:error, :intent_unresolved}`) instead of blind-creating;
  - (g) honest sync states: a fresh commit reports per-host
    `calendar_sync: "pending"` with jobs persisted and providers never
    called inline; a staged terminal-failed create job surfaces that host
    "failed" while the other stays "pending" with the parent committed, and
    `retry_failed_sync/2` re-arms only that host; retry on a non-failed
    meeting is `{:error, :not_failed}`; cancellation surfaces per-host
    deletion states, so one staged failed delete job shows that host failed
    instead of claiming both external calendars are clean.

  Staged durable transitions (failed Oban job rows, a lone in-progress
  intent row) are direct `Repo` writes on existing rows - test staging
  only; all assertions stay on the pinned public surface. Providers and
  SMTP are mocked; no test reaches a real service.
  """

  # async: false: the tests replace global config (`:couples_offers`).
  use Tymeslot.DataCase, async: false

  import Ecto.Query
  import Mox
  import Tymeslot.AvailabilityTestHelpers, only: [create_always_bookable_profile: 1]
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.Bookings.Couples
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  @moduletag :bookings
  @moduletag :couples

  @tz "America/New_York"

  setup do
    TestMocks.setup_email_mocks()
    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _, _, _ -> {:ok, []} end)
    stub(Tymeslot.CalendarMock, :get_booking_integration_info, fn _ -> {:error, :no_integration} end)

    %{user: carlos} = create_always_bookable_profile(timezone: @tz)
    %{user: jasmine} = create_always_bookable_profile(timezone: @tz)

    type_carlos =
      insert(:meeting_type, user: carlos, duration_minutes: 60, name: "Couples 60", allow_guests: true)

    type_jasmine =
      insert(:meeting_type, user: jasmine, duration_minutes: 60, name: "Couples 60", allow_guests: true)

    offers = build_offers(carlos.id, jasmine.id, type_carlos.id, type_jasmine.id)

    Application.put_env(:tymeslot, :couples_offers, offers)

    on_exit(fn ->
      Application.delete_env(:tymeslot, :couples_offers)
    end)

    %{carlos: carlos, jasmine: jasmine}
  end

  # ---------------------------------------------------------------------------
  # (e) Same-key replay and changed-intent conflict
  # ---------------------------------------------------------------------------

  describe "same-key idempotency" do
    test "same key + same intent replays the same pair with no new rows or jobs" do
      input = valid_input()

      assert {:ok, first} = Couples.create(input)

      meeting_count = Repo.aggregate(MeetingSchema, :count)
      parent_count = Repo.aggregate(Couples.Parent, :count)
      intent_count = Repo.aggregate(Couples.BookingIntent, :count)
      last_job_id = max_job_id()

      assert {:ok, second} = Couples.create(input)

      assert second["couples_booking_id"] == first["couples_booking_id"]
      assert second["meetings"] == first["meetings"]
      assert second["idempotent_replay"] == true

      assert Repo.aggregate(MeetingSchema, :count) == meeting_count
      assert Repo.aggregate(Couples.Parent, :count) == parent_count
      assert Repo.aggregate(Couples.BookingIntent, :count) == intent_count
      assert jobs_after(last_job_id, "create") == []
    end

    test "same key + changed intent conflicts and leaves the database unchanged" do
      input = valid_input()
      assert {:ok, _first} = Couples.create(input)

      meeting_count = Repo.aggregate(MeetingSchema, :count)
      parent_count = Repo.aggregate(Couples.Parent, :count)
      intent_count = Repo.aggregate(Couples.BookingIntent, :count)
      last_job_id = max_job_id()

      changed =
        valid_input(idempotency_key: input.idempotency_key, starts_at: other_start())

      assert {:error, :idempotency_conflict} = Couples.create(changed)

      assert Repo.aggregate(MeetingSchema, :count) == meeting_count
      assert Repo.aggregate(Couples.Parent, :count) == parent_count
      assert Repo.aggregate(Couples.BookingIntent, :count) == intent_count
      assert jobs_after(last_job_id, "create") == []
    end
  end

  # ---------------------------------------------------------------------------
  # (f) Lost response, restart, and unresolved durable intent
  # ---------------------------------------------------------------------------

  describe "timeout-after-commit and restart recovery" do
    test "a replay from a fresh process resolves the committed pair without duplication" do
      input = valid_input()

      assert {:ok, first} = Couples.create(input)

      meeting_count = Repo.aggregate(MeetingSchema, :count)
      parent_count = Repo.aggregate(Couples.Parent, :count)
      last_job_id = max_job_id()

      # Nothing process-local exists to consult: a brand-new process must
      # read the same durable committed outcome.
      assert {:ok, replay} = Task.async(fn -> Couples.create(input) end) |> Task.await()

      assert replay["couples_booking_id"] == first["couples_booking_id"]
      assert replay["meetings"] == first["meetings"]
      assert replay["idempotent_replay"] == true

      assert Repo.aggregate(MeetingSchema, :count) == meeting_count
      assert Repo.aggregate(Couples.Parent, :count) == parent_count
      assert jobs_after(last_job_id, "create") == []
    end

    test "a staged durable in-progress intent fails closed instead of blind-creating" do
      input = valid_input()

      # Test staging only: the atomic design commits an in-progress claim
      # only together with its outcome, so a lone in-progress row is manual
      # damage - and the API must refuse, never re-create.
      struct(Couples.BookingIntent, %{
        key: input.idempotency_key,
        intent_hash: Couples.Intent.hash_of(Couples.canonical_intent(input)),
        state: :in_progress
      })
      |> Repo.insert!()

      assert {:error, :intent_unresolved} = Couples.create(input)

      assert Repo.aggregate(MeetingSchema, :count) == 0
      assert Repo.all(Couples.Parent) == []
    end
  end

  # ---------------------------------------------------------------------------
  # (g) Honest per-host sync states
  # ---------------------------------------------------------------------------

  describe "honest per-host sync states" do
    test "a fresh commit reports per-host pending with persisted jobs and no inline provider calls" do
      stub(Tymeslot.CalendarMock, :create_event, fn _, _ ->
        flunk("provider create attempted outside the durable job path")
      end)

      assert {:ok, envelope} = Couples.create(valid_input())

      assert envelope["status"] == "reserved_calendar_sync_pending"
      assert Enum.all?(envelope["meetings"], &(&1["calendar_sync"] == "pending"))

      jobs = Repo.all(from j in Oban.Job, where: j.queue == "calendar_events")
      assert length(jobs) == 2
      assert Enum.all?(jobs, &(&1.state in ["available", "scheduled"]))
    end

    test "a staged terminal-failed create job surfaces that host failed and the other still pending" do
      input = valid_input()
      assert {:ok, _envelope} = Couples.create(input)

      [first, second] = meetings_by_id()

      # Test staging only: move one host's create job to a terminal Oban
      # state, as a terminal provider refusal would.
      create_job_for(first) |> Changeset.change(state: "discarded") |> Repo.update!()

      envelope = Couples.status(input.idempotency_key)
      assert envelope["status"] == "reserved_calendar_sync_pending"
      assert envelope["couples_booking_id"]

      statuses = by_meeting(envelope)
      assert statuses[first] == "failed"
      assert statuses[second] == "pending"
    end

    test "retry_failed_sync re-arms only the failed host and refuses a non-failed one" do
      input = valid_input()
      assert {:ok, envelope} = Couples.create(input)
      parent_id = envelope["couples_booking_id"]

      [first, second] = meetings_by_id()

      create_job_for(first) |> Changeset.change(state: "discarded") |> Repo.update!()
      assert by_meeting(Couples.status(input.idempotency_key))[first] == "failed"

      assert :ok = Couples.retry_failed_sync(parent_id, first)

      # A new executable create job exists for the failed host only.
      assert length(executable_create_jobs(first)) == 1
      assert length(create_jobs_for(second)) == 1
      assert by_meeting(Couples.status(input.idempotency_key))[first] == "pending"

      assert {:error, :not_failed} = Couples.retry_failed_sync(parent_id, second)
      assert {:error, :not_found} = Couples.retry_failed_sync(parent_id, Ecto.UUID.generate())
    end

    test "a staged failed delete job surfaces that host failed and never claims a clean pair" do
      input = valid_input()
      assert {:ok, envelope} = Couples.create(input)

      assert {:ok, cancelled} = Couples.cancel(envelope["couples_booking_id"])
      assert Enum.all?(cancelled["meetings"], &(&1["calendar_sync"] == "delete_pending"))

      [first, second] = meetings_by_id()

      # Test staging only: one host's deletion is terminally refused.
      delete_job_for(first) |> Changeset.change(state: "discarded") |> Repo.update!()

      envelope = Couples.status(input.idempotency_key)

      assert envelope["status"] == "cancelled"
      assert by_meeting(envelope)[first] == "failed"
      assert by_meeting(envelope)[second] == "delete_pending"
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp build_offers(carlos_id, jasmine_id, type_carlos_id, type_jasmine_id) do
    hosts = [
      %{
        key: "host_a",
        organizer_user_id: carlos_id,
        meeting_type_id: type_carlos_id,
        duration_minutes: 60,
        stretch_duration_minutes: 90
      },
      %{
        key: "host_b",
        organizer_user_id: jasmine_id,
        meeting_type_id: type_jasmine_id,
        duration_minutes: 60,
        stretch_duration_minutes: 75
      }
    ]

    for {key, cents} <- [{"couples_260", 260}, {"couples_390", 390}, {"couples_520", 520}],
        into: %{} do
      {key, %{hosts: hosts, price_total_cents: cents, travel_fee_included: true}}
    end
  end

  defp default_start do
    DateTime.new!(Date.add(Date.utc_today(), 5), ~T[18:00:00], "Etc/UTC")
  end

  defp other_start do
    DateTime.new!(Date.add(Date.utc_today(), 5), ~T[20:00:00], "Etc/UTC")
  end

  defp valid_input(overrides \\ []) do
    %{
      idempotency_key: "b1-recovery-key-" <> Base.encode16(:crypto.strong_rand_bytes(6)),
      offer_key: "couples_260",
      starts_at: default_start(),
      user_timezone: @tz,
      guest_count: 1,
      stretch_recipient: nil,
      attendee: %{"name" => "Recovery Couple", "email" => "recovery@example.com"},
      guests: []
    }
    |> Map.merge(Map.new(overrides))
  end

  # Both hosts' meeting ids from the committed pair, lowest first (the
  # parent couples them in the same order).
  defp meetings_by_id do
    MeetingSchema
    |> Repo.all()
    |> Enum.map(& &1.id)
    |> Enum.sort()
  end

  defp max_job_id, do: Repo.aggregate(Oban.Job, :max, :id) || 0

  defp jobs_after(id, action) do
    Repo.all(
      from j in Oban.Job,
        where: j.id > ^id and j.queue == "calendar_events",
        where: fragment("?->>'action' = ?", j.args, ^action)
    )
  end

  defp create_jobs_for(meeting_id) do
    jobs_for(meeting_id, "create")
  end

  defp create_job_for(meeting_id), do: create_jobs_for(meeting_id) |> List.last()

  defp delete_job_for(meeting_id) do
    jobs_for(meeting_id, "delete") |> List.last()
  end

  defp executable_create_jobs(meeting_id) do
    Enum.filter(create_jobs_for(meeting_id), &(&1.state in ["available", "scheduled"]))
  end

  defp jobs_for(meeting_id, action) do
    Repo.all(
      from j in Oban.Job,
        where: j.queue == "calendar_events",
        where: fragment("?->>'action' = ?", j.args, ^action),
        where: fragment("?->>'meeting_id' = ?", j.args, ^meeting_id),
        order_by: [asc: j.id]
    )
  end

  defp by_meeting(envelope) do
    Enum.into(envelope["meetings"], %{}, &{&1["meeting_id"], &1["calendar_sync"]})
  end
end
