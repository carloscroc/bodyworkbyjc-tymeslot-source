defmodule Tymeslot.Bookings.CouplesConcurrencyTest do
  @moduledoc """
  Failing-first, staged concurrency regressions for the couples reservation
  primitive, run by `Tymeslot.Test.RaceConductor` on real, committing
  connections (see its moduledoc for why this module is synchronous and why
  `on_exit` deletes what it committed).

  Pinned here:

  - **Opposing request orders over non-overlapping slots both complete.**
    Two offers naming the same host pair in opposite host order, booked for
    non-overlapping slots, must both commit without any
    `{:raised, deadlock}` result: the ascending organizer-id lock order
    works from both directions.
  - **Competing customers.** Two different customers submit the same slot
    pair with different idempotency keys: exactly one pair commits, the
    loser gets a definitive `:slot_taken` (never an ambiguous commit) and
    leaves zero rows for its key.
  """

  # async: false: the tests replace global config (`:couples_offers`) and
  # stage races on real connections, which only a synchronous module may do.
  use Tymeslot.DataCase, async: false

  import Ecto.Query
  import Mox
  import Tymeslot.AvailabilityTestHelpers, only: [create_always_bookable_profile: 1]
  import Tymeslot.Factory
  import Tymeslot.Test.RaceConductor, only: [race: 1, unboxed: 1]

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Bookings.Couples
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.RaceConductor
  alias Tymeslot.TestMocks

  @moduletag :bookings
  @moduletag :couples

  @tz "America/New_York"

  setup do
    # The contenders run on RaceConductor's own tasks, outside this test
    # process's Mox ownership chain, so the mock is shared globally for the
    # module (the module is synchronous, so nothing else runs concurrently).
    Mox.set_mox_global()

    TestMocks.setup_email_mocks()
    TestMocks.stub_no_calendar_events()
    stub(Tymeslot.CalendarMock, :get_booking_integration_info, fn _ -> {:error, :no_integration} end)

    # Fixtures are created on a real, committing connection (like the
    # contenders will use): sandboxed rows are invisible to an unboxed
    # contender's own connection.
    {carlos, jasmine, type_carlos, type_jasmine} =
      unboxed(fn ->
        %{user: carlos} = create_always_bookable_profile(timezone: @tz)
        %{user: jasmine} = create_always_bookable_profile(timezone: @tz)
        type_carlos = insert(:meeting_type, user: carlos, duration_minutes: 60)
        type_jasmine = insert(:meeting_type, user: jasmine, duration_minutes: 60)
        {carlos, jasmine, type_carlos, type_jasmine}
      end)

    # Two catalog entries for the same host pair, named in opposite orders.
    # Resolution must derive the lock order from the organizer ids, not from
    # this listing order.
    host_carlos = %{
      key: "host_a",
      organizer_user_id: carlos.id,
      meeting_type_id: type_carlos.id,
      duration_minutes: 60,
      stretch_duration_minutes: 90
    }

    host_jasmine = %{
      key: "host_b",
      organizer_user_id: jasmine.id,
      meeting_type_id: type_jasmine.id,
      duration_minutes: 60,
      stretch_duration_minutes: 75
    }

    offers = %{
      "carlos_first" => %{hosts: [host_carlos, host_jasmine], price_total_cents: 260, travel_fee_included: true},
      "jasmine_first" => %{hosts: [host_jasmine, host_carlos], price_total_cents: 260, travel_fee_included: true}
    }

    Application.put_env(:tymeslot, :couples_offers, offers)

    user_ids = [carlos.id, jasmine.id]
    last_job_id = unboxed(fn -> Repo.aggregate(Oban.Job, :max, :id) || 0 end)

    RaceConductor.attach_parking()

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(j in Oban.Job, where: j.id > ^last_job_id))

        # The couples schemas exist only where the primitive is implemented;
        # a pre-patch baseline never committed any couples row.
        if Code.ensure_loaded?(Couples.BookingIntent) do
          # Intents reference parents: delete children first.
          Repo.delete_all(from(i in Couples.BookingIntent))
          Repo.delete_all(from(p in Couples.Parent))
        end

        Repo.delete_all(from(m in MeetingSchema, where: m.organizer_user_id in ^user_ids))
        Repo.delete_all(from(u in UserSchema, where: u.id in ^user_ids))
      end)

      Application.delete_env(:tymeslot, :couples_offers)
    end)

    %{carlos: carlos, jasmine: jasmine}
  end

  test "opposing host orders over non-overlapping slots both commit without deadlocking", %{
    carlos: carlos,
    jasmine: jasmine
  } do
    # Each contender parks at its first advisory lock. With ascending-order
    # locking both queue on the SAME lock (the lower organizer id), so each
    # waits its turn and both commit; with request-order locking they would
    # hold different locks and deadlock - surfaced as {:raised, ...} in the
    # results, which this test refuses. The slots are an hour apart, so no
    # conflict check can decide this: only the lock order can.
    results =
      race([
        fn hold ->
          RaceConductor.arm(hold, RaceConductor.advisory_lock(), must_park: true)
          Couples.create(input("opposing-pair-key-1-long", "carlos_first", default_start()))
        end,
        fn hold ->
          RaceConductor.arm(hold, RaceConductor.advisory_lock(), must_park: true)
          Couples.create(input("opposing-pair-key-2-long", "jasmine_first", second_start()))
        end
      ])

    assert Enum.count(results, &match?({:ok, _envelope}, &1)) == 2
    assert Enum.count(results, &match?({:raised, _}, &1)) == 0

    assert unboxed(fn ->
             Repo.aggregate(from(m in MeetingSchema, where: m.organizer_user_id in ^[carlos.id, jasmine.id]), :count)
           end) == 4

    assert unboxed(fn -> Repo.aggregate(Couples.Parent, :count) end) == 2
  end

  test "two competing customers for the same slot pair: exactly one pair commits", %{
    carlos: carlos,
    jasmine: jasmine
  } do
    # The winner parks at its first schedule lock, so it holds the pair's
    # locks while staged; the loser queues on that lock, and after the
    # release finds the winner's committed meetings in its own conflict
    # recheck.
    results =
      race([
        fn hold ->
          RaceConductor.arm(hold, RaceConductor.advisory_lock(), must_park: true)
          Couples.create(input("competing-customer-1-long", "carlos_first", default_start()))
        end,
        fn hold ->
          RaceConductor.arm(hold, RaceConductor.advisory_lock(), must_park: true)
          Couples.create(input("competing-customer-2-long", "carlos_first", default_start()))
        end
      ])

    assert Enum.count(results, &match?({:ok, _envelope}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :slot_taken})) == 1

    assert unboxed(fn ->
             Repo.aggregate(from(m in MeetingSchema, where: m.organizer_user_id in ^[carlos.id, jasmine.id]), :count)
           end) == 2

    assert unboxed(fn -> Repo.aggregate(Couples.Parent, :count) end) == 1

    # The loser's claim rolled back with its transaction: of the two
    # competing keys, only the winner's is durable.
    assert unboxed(fn ->
             Repo.all(
               from(i in Couples.BookingIntent,
                 where: i.key in ^["competing-customer-1-long", "competing-customer-2-long"]
               )
             )
             |> length()
           end) == 1
  end

  defp input(key, offer_key, starts_at) do
    %{
      idempotency_key: key,
      offer_key: offer_key,
      starts_at: starts_at,
      user_timezone: @tz,
      guest_count: 1,
      stretch_recipient: nil,
      attendee: %{"name" => "Racing Couple", "email" => "race@example.com"},
      guests: []
    }
  end

  defp default_start do
    DateTime.new!(Date.add(Date.utc_today(), 5), ~T[18:00:00], "Etc/UTC")
  end

  # One hour after the default start: an entirely separate interval, so the
  # opposing-order race is decided by the lock order alone.
  defp second_start do
    DateTime.new!(Date.add(Date.utc_today(), 5), ~T[20:00:00], "Etc/UTC")
  end
end
