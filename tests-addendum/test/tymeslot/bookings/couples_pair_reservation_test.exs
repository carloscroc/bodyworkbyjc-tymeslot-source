defmodule Tymeslot.Bookings.CouplesPairReservationTest do
  @moduledoc """
  Failing-first regression suite that pins the couples B1 paired-reservation
  behaviour of `Tymeslot.Bookings.Couples` at the domain surface:

  - (a) success commits BOTH meetings, their guest rows, exactly two
    "create" calendar jobs, the coupled parent identity and the durable
    idempotency state together; the envelope says
    `reserved_calendar_sync_pending` with `charged_cents` 0;
  - (b) a first-host AND a second-host local failure leave ZERO new
    meeting/guest/job rows, and the same key + same intent afterwards does
    not return a committed envelope;
  - (h) per-guest duration mapping: a one-guest stretch makes the stretched
    host longer by catalog while the other keeps its base length, both
    guests book the base lengths, and guest rows exist only when both
    attend;
  - (i) paired cancellation: both meetings cancelled, both "delete" jobs
    enqueued, parent cancelled, idempotent replay, `{:error, :not_found}`
    for an unknown id;
  - (j) the ordinary single-booking flow still works alongside a couples
    pair.

  Providers and SMTP are mocked (CalendarMock stubs, Swoosh test adapter);
  no test reaches a real calendar, email or payment service.
  """

  # async: false: the tests replace global config (`:couples_offers`).
  use Tymeslot.DataCase, async: false

  import Ecto.Query
  import Mox
  import Tymeslot.AvailabilityTestHelpers, only: [create_always_bookable_profile: 1]
  import Tymeslot.Factory

  alias Tymeslot.Bookings.Couples
  alias Tymeslot.Meetings.GuestSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  @moduletag :bookings
  @moduletag :couples

  @tz "America/New_York"

  setup do
    TestMocks.setup_email_mocks()

    # The availability pre-check reads calendars from inside an unlinked
    # task, which only stubs (never expects) can answer; the
    # meeting-attribute builder asks the same seam for the host's booking
    # integration.
    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _, _, _ -> {:ok, []} end)
    stub(Tymeslot.CalendarMock, :get_booking_integration_info, fn _ -> {:error, :no_integration} end)

    # Distinct stretch durations (90 vs 75) so the one-guest mapping can be
    # told apart per host.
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

    %{carlos: carlos, jasmine: jasmine, offers: offers}
  end

  # ---------------------------------------------------------------------------
  # (a) Atomic success
  # ---------------------------------------------------------------------------

  describe "create/1 atomic success" do
    test "both meetings, their guest rows, both create jobs, the parent and the ledger entry commit together",
         %{carlos: carlos, jasmine: jasmine} do
      input = valid_input(guest_count: 2, guests: [guest()])
      key = input.idempotency_key
      last_job_id = max_job_id()

      assert {:ok, envelope} = Couples.create(input)

      meetings = meetings_for_hosts([carlos.id, jasmine.id])
      assert length(meetings) == 2
      assert Enum.all?(meetings, &(&1.status == :confirmed))
      assert Enum.map(meetings, & &1.start_time) |> Enum.uniq() |> length() == 1

      # One guest row per meeting for the partner (both guests attend).
      guest_rows =
        Repo.all(from g in GuestSchema, where: g.meeting_id in ^Enum.map(meetings, & &1.id))

      assert length(guest_rows) == 2

      # Exactly two create jobs, persisted as the durable outbox.
      assert length(jobs_after(last_job_id, "create")) == 2

      parent = Repo.get_by(Couples.Parent, intent_key: key)
      assert parent.status == :reserved
      assert parent.price_total_cents == 260
      assert parent.amount_charged_cents == 0
      assert Enum.sort([parent.first_organizer_user_id, parent.second_organizer_user_id]) ==
               Enum.sort([carlos.id, jasmine.id])

      assert Enum.sort([parent.first_meeting_id, parent.second_meeting_id]) ==
               meetings |> Enum.map(& &1.id) |> Enum.sort()

      intent = Repo.get_by(Couples.BookingIntent, key: key)
      assert intent.state == :committed
      assert intent.parent_id == parent.id

      assert envelope["couples_booking_id"] == parent.id
      assert envelope["status"] == "reserved_calendar_sync_pending"
      assert envelope["idempotent_replay"] == false
      assert envelope["price"] == %{
               "total_cents" => 260,
               "travel_fee_included" => true,
               "charged_cents" => 0
             }

      assert length(envelope["meetings"]) == 2
    end
  end

  # ---------------------------------------------------------------------------
  # (b) Local failure on either host
  # ---------------------------------------------------------------------------

  describe "create/1 local failure on either host" do
    test "a first-host conflict leaves zero new rows and no committed replay afterwards",
         %{carlos: carlos} do
      start = default_start()

      insert(:meeting,
        organizer_user_id: carlos.id,
        start_time: DateTime.add(start, -900, :second),
        end_time: DateTime.add(start, 5400, :second),
        status: :confirmed
      )

      assert_nothing_committed()
    end

    test "a second-host conflict leaves zero new rows and no committed replay afterwards",
         %{jasmine: jasmine} do
      start = default_start()

      insert(:meeting,
        organizer_user_id: jasmine.id,
        start_time: DateTime.add(start, -900, :second),
        end_time: DateTime.add(start, 5400, :second),
        status: :confirmed
      )

      assert_nothing_committed()
    end
  end

  # ---------------------------------------------------------------------------
  # (h) Per-guest duration mapping
  # ---------------------------------------------------------------------------

  describe "per-guest duration mapping" do
    test "a one-guest stretch makes the stretched host longer by catalog and the other keeps its base",
         %{carlos: carlos, jasmine: jasmine} do
      # A 90-minute stretched session quantises the slot grid by its own
      # length while the other host stays on its 60-minute grid: noon in the
      # hosts' timezone, 17:00 UTC, sits on both grids at once.
      start = DateTime.new!(Date.add(Date.utc_today(), 5), ~T[17:00:00], "Etc/UTC")

      input =
        valid_input(
          offer_key: "couples_520",
          starts_at: start,
          stretch_recipient: "host_a"
        )

      assert {:ok, envelope} = Couples.create(input)

      durations = Enum.into(envelope["meetings"], %{}, &{&1["organizer_user_id"], &1["duration_minutes"]})
      assert durations[carlos.id] == 90
      assert durations[jasmine.id] == 60

      assert envelope["price"]["total_cents"] == 520
      assert envelope["price"]["charged_cents"] == 0

      # One guest only: no guest rows at all.
      assert guest_row_count() == 0
    end

    test "two guests book the base durations on both hosts, with one guest row per meeting",
         %{carlos: carlos, jasmine: jasmine} do
      input = valid_input(guest_count: 2, guests: [guest()])
      assert {:ok, envelope} = Couples.create(input)

      durations = Enum.into(envelope["meetings"], %{}, &{&1["organizer_user_id"], &1["duration_minutes"]})
      assert durations[carlos.id] == 60
      assert durations[jasmine.id] == 60

      assert guest_row_count() == 2
    end
  end

  # ---------------------------------------------------------------------------
  # (i) Paired cancellation
  # ---------------------------------------------------------------------------

  describe "cancel/1 paired cancellation" do
    test "one command cancels both meetings and enqueues both deletions", %{
      carlos: carlos,
      jasmine: jasmine
    } do
      assert {:ok, envelope} = Couples.create(valid_input())
      parent_id = envelope["couples_booking_id"]
      last_job_id = max_job_id()

      assert {:ok, cancelled} = Couples.cancel(parent_id)

      assert cancelled["status"] == "cancelled"
      assert Enum.all?(cancelled["meetings"], &(&1["status"] == "cancelled"))
      assert Enum.all?(cancelled["meetings"], &(&1["calendar_sync"] == "delete_pending"))

      assert meetings_for_hosts([carlos.id, jasmine.id]) |> Enum.all?(&(&1.status == :cancelled))

      assert length(jobs_after(last_job_id, "delete")) == 2

      parent = Repo.get!(Couples.Parent, parent_id)
      assert parent.status == :cancelled
      assert parent.cancelled_at
    end

    test "cancellation is idempotent and replays without new delete jobs" do
      assert {:ok, envelope} = Couples.create(valid_input())
      parent_id = envelope["couples_booking_id"]

      assert {:ok, first} = Couples.cancel(parent_id)
      last_job_id = max_job_id()
      assert {:ok, second} = Couples.cancel(parent_id)

      assert second["couples_booking_id"] == first["couples_booking_id"]
      assert second["status"] == "cancelled"
      assert second["idempotent_replay"] == true
      assert jobs_after(last_job_id, "delete") == []
    end

    test "cancelling an unknown parent id is not_found" do
      assert {:error, :not_found} = Couples.cancel(Ecto.UUID.generate())
    end
  end

  # ---------------------------------------------------------------------------
  # (j) The ordinary single-booking path is preserved
  # ---------------------------------------------------------------------------

  describe "single-booking path preserved" do
    test "the ordinary public flow still books one host alongside a couples pair", %{
      carlos: carlos
    } do
      assert {:ok, _envelope} = Couples.create(valid_input())

      meeting_type = insert(:meeting_type, user: carlos, duration_minutes: 30)

      params = %{
        date: Date.add(Date.utc_today(), 2),
        time: "14:00",
        duration: "30min",
        user_timezone: @tz,
        organizer_user_id: carlos.id,
        meeting_type_id: meeting_type.id
      }

      form_data = %{"name" => "Solo Booker", "email" => "solo@example.com", "message" => nil}

      assert {:ok, %MeetingSchema{}} = Tymeslot.Bookings.Create.execute(params, form_data)
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # The whole failed attempt commits nothing: no new meeting or guest rows,
  # no calendar job, no parent, no ledger entry - and the same key + same
  # intent afterwards still does not return a committed envelope. The
  # caller must already have made the default start conflict on one host.
  defp assert_nothing_committed do
    key = valid_input().idempotency_key

    meetings_before = Repo.aggregate(MeetingSchema, :count)
    guests_before = Repo.aggregate(GuestSchema, :count)
    last_job_id = max_job_id()

    assert {:error, :slot_taken} = Couples.create(valid_input(idempotency_key: key))

    assert Repo.aggregate(MeetingSchema, :count) == meetings_before
    assert Repo.aggregate(GuestSchema, :count) == guests_before
    assert jobs_after(last_job_id, "create") == []
    assert Repo.all(Couples.Parent) == []
    assert Repo.all(Couples.BookingIntent) == []

    assert {:error, :slot_taken} = Couples.create(valid_input(idempotency_key: key))
  end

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

  defp valid_input(overrides \\ []) do
    %{
      idempotency_key: "b1-pair-key-" <> Base.encode16(:crypto.strong_rand_bytes(6)),
      offer_key: "couples_260",
      starts_at: default_start(),
      user_timezone: @tz,
      guest_count: 1,
      stretch_recipient: nil,
      attendee: %{"name" => "Test Couple", "email" => "attendee@example.com"},
      guests: []
    }
    |> Map.merge(Map.new(overrides))
  end

  defp guest do
    %{"name" => "Partner Person", "email" => "partner@example.com"}
  end

  defp guest_row_count do
    Repo.aggregate(GuestSchema, :count)
  end

  defp meetings_for_hosts(user_ids) do
    Repo.all(from m in MeetingSchema, where: m.organizer_user_id in ^user_ids)
  end

  defp max_job_id, do: Repo.aggregate(Oban.Job, :max, :id) || 0

  defp jobs_after(id, action) do
    Repo.all(
      from j in Oban.Job,
        where: j.id > ^id and j.queue == "calendar_events",
        where: fragment("?->>'action' = ?", j.args, ^action)
    )
  end
end
