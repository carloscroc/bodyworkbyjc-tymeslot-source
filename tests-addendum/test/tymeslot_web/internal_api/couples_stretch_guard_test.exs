defmodule TymeslotWeb.InternalAPI.CouplesStretchGuardTest do
  @moduledoc """
  Stretch-semantics regressions for the couples reservation endpoint: a
  `stretch_recipient` is honoured only when the named host's offer actually
  defines a longer stretch — a base-only offer, an unknown key, or a
  two-guest request all answer 422 `invalid_stretch` and write nothing,
  while the legitimate single-guest stretch and the plain two-guest pair
  keep booking 201.

  Mirrors `TymeslotWeb.InternalAPI.CouplesBookingsControllerTest` (setup,
  helpers, assertion styles); the domain-level claims live in
  `Tymeslot.Bookings.CouplesTest`.
  """

  use TymeslotWeb.ConnCase, async: false
  @moduletag :couples

  import Mox
  import Tymeslot.AvailabilityTestHelpers, only: [create_always_bookable_profile: 1]
  import Tymeslot.Factory
  import Tymeslot.TestMocks

  alias Tymeslot.Bookings.Couples
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  @tz "America/New_York"

  setup do
    TestMocks.setup_email_mocks()
    TestMocks.stub_no_calendar_events()
    stub(Tymeslot.CalendarMock, :get_booking_integration_info, fn _ -> {:error, :no_integration} end)

    %{user: carlos} = create_always_bookable_profile(timezone: @tz)
    %{user: jasmine} = create_always_bookable_profile(timezone: @tz)
    type_carlos = insert(:meeting_type, user: carlos, duration_minutes: 60, allow_guests: true)
    type_jasmine = insert(:meeting_type, user: jasmine, duration_minutes: 60, allow_guests: true)

    put_stretch_catalog([
      %{
        key: "host_a",
        organizer_user_id: carlos.id,
        meeting_type_id: type_carlos.id,
        duration_minutes: 60,
        stretch_duration_minutes: 90
      },
      %{
        key: "host_b",
        organizer_user_id: jasmine.id,
        meeting_type_id: type_jasmine.id,
        duration_minutes: 60,
        stretch_duration_minutes: 75
      }
    ])

    on_exit(fn ->
      Application.delete_env(:tymeslot, :couples_offers)
    end)

    %{
      conn: put_req_header(build_conn(), "content-type", "application/json"),
      carlos: carlos,
      jasmine: jasmine,
      type_carlos: type_carlos,
      type_jasmine: type_jasmine
    }
  end

  describe "POST /internal-api/couples-bookings stretch semantics" do
    test "a base-only offer rejects a stretch recipient and writes nothing", %{
      conn: conn,
      carlos: carlos,
      jasmine: jasmine,
      type_carlos: type_carlos,
      type_jasmine: type_jasmine
    } do
      put_base_only_catalog(carlos, jasmine, type_carlos, type_jasmine)

      before_parents = Repo.all(Couples.Parent) |> length()
      before_intents = Repo.all(Couples.BookingIntent) |> length()

      conn =
        authenticated(conn)
        |> put_req_header("idempotency-key", String.duplicate("k", 24))
        |> post("/internal-api/couples-bookings", one_guest_body()
             |> Map.put("stretch_recipient", "host_a"))

      assert json_response(conn, 422)["error"] == "invalid_stretch"

      # A refused stretch request must not even claim the idempotency key.
      assert Repo.all(Couples.Parent) |> length() == before_parents
      assert Repo.all(Couples.BookingIntent) |> length() == before_intents
    end

    test "an unknown stretch recipient answers 422 invalid_stretch", %{conn: conn} do
      conn =
        authenticated(conn)
        |> put_req_header("idempotency-key", String.duplicate("k", 24))
        |> post("/internal-api/couples-bookings", one_guest_body()
             |> Map.put("stretch_recipient", "not-a-host-key"))

      assert json_response(conn, 422)["error"] == "invalid_stretch"
    end

    test "two guests naming a stretch recipient answer 422 invalid_stretch", %{conn: conn} do
      conn =
        authenticated(conn)
        |> put_req_header("idempotency-key", String.duplicate("k", 24))
        |> post("/internal-api/couples-bookings", Map.put(valid_body(), "stretch_recipient", "host_a"))

      assert json_response(conn, 422)["error"] == "invalid_stretch"
    end

    test "a base-only pair without a stretch recipient still books", %{
      conn: conn,
      carlos: carlos,
      jasmine: jasmine,
      type_carlos: type_carlos,
      type_jasmine: type_jasmine
    } do
      put_base_only_catalog(carlos, jasmine, type_carlos, type_jasmine)

      conn =
        authenticated(conn)
        |> put_req_header("idempotency-key", String.duplicate("k", 24))
        |> post("/internal-api/couples-bookings", valid_body())

      body = json_response(conn, 201)

      assert body["status"] == "reserved_calendar_sync_pending"
      assert body["price"] == %{"total_cents" => 260, "travel_fee_included" => true, "charged_cents" => 0}
      assert body["idempotent_replay"] == false
      assert length(body["meetings"]) == 2

      assert Enum.all?(body["meetings"], fn m ->
               m["meeting_id"] && m["uid"] && m["status"] == "confirmed" &&
                 m["calendar_sync"] == "pending"
             end)

      assert Repo.all(Couples.Parent) |> length() == 1
    end

    test "a legitimate stretch on a single-guest request still books", %{conn: conn} do
      conn =
        authenticated(conn)
        |> put_req_header("idempotency-key", String.duplicate("k", 24))
        |> post("/internal-api/couples-bookings", one_guest_body()
             |> Map.put("stretch_recipient", "host_a")
             |> Map.put("starts_at", DateTime.to_iso8601(stretch_start())))

      body = json_response(conn, 201)

      assert body["status"] == "reserved_calendar_sync_pending"
      assert body["price"] == %{"total_cents" => 260, "travel_fee_included" => true, "charged_cents" => 0}
      assert body["idempotent_replay"] == false
      assert length(body["meetings"]) == 2

      assert Enum.all?(body["meetings"], fn m ->
               m["meeting_id"] && m["uid"] && m["status"] == "confirmed" &&
                 m["calendar_sync"] == "pending"
             end)

      assert Repo.all(Couples.Parent) |> length() == 1
    end
  end

  # The bearer value is the ephemeral per-run token the test config
  # generated (config/test.exs); it exists only in memory.
  defp authenticated(conn) do
    token = Application.fetch_env!(:tymeslot, :internal_api_token)
    put_req_header(conn, "authorization", "Bearer " <> token)
  end

  defp put_stretch_catalog(hosts) do
    Application.put_env(:tymeslot, :couples_offers, %{
      "couples_260" => %{hosts: hosts, price_total_cents: 260, travel_fee_included: true}
    })
  end

  # Exactly the owner-confirmed O-2 shape: both hosts offer the base
  # duration only, so no stretch can ever be honoured. (Env cleanup is the
  # setup's on_exit.)
  defp put_base_only_catalog(carlos, jasmine, type_carlos, type_jasmine) do
    put_stretch_catalog([
      %{
        key: "host_a",
        organizer_user_id: carlos.id,
        meeting_type_id: type_carlos.id,
        duration_minutes: 60,
        stretch_duration_minutes: 60
      },
      %{
        key: "host_b",
        organizer_user_id: jasmine.id,
        meeting_type_id: type_jasmine.id,
        duration_minutes: 60,
        stretch_duration_minutes: 60
      }
    ])
  end

  defp valid_body do
    %{
      "offer_key" => "couples_260",
      "starts_at" => DateTime.to_iso8601(default_start()),
      "user_timezone" => @tz,
      "guest_count" => 2,
      "guests" => [%{"name" => "Partner", "email" => "partner@example.com"}],
      "attendee" => %{"name" => "Wire Couple", "email" => "wire@example.com"}
    }
  end

  # A single guest attends, so no guests array is sent (the wire layer
  # requires an empty guest list to be absent, not []).
  defp one_guest_body do
    valid_body() |> Map.drop(["guests"]) |> Map.put("guest_count", 1)
  end

  defp default_start do
    DateTime.new!(Date.add(Date.utc_today(), 5), ~T[18:00:00], "Etc/UTC")
  end

  # A stretched session is 90 minutes, and the schedule check quantises the
  # slot grid by the session's own length: the start must sit on the 60-minute
  # grid AND the 90-minute grid — noon in the hosts' timezone, 17:00 UTC here.
  defp stretch_start do
    DateTime.new!(Date.add(Date.utc_today(), 5), ~T[17:00:00], "Etc/UTC")
  end
end
