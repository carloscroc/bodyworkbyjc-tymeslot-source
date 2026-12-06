defmodule TymeslotWeb.InternalAPI.CouplesEndpointAuthTest do
  @moduledoc """
  Failing-first regression suite that pins the bearer-authenticated
  `POST /internal-api/couples-bookings` wire surface:

  - (k) a missing bearer answers 401 `unauthorized`, a wrong bearer answers
    401, and an unset token keeps the endpoint closed even with the correct
    bearer; a correct bearer reaches the endpoint and answers 201 with the
    full envelope (both meetings, per-host `calendar_sync: "pending"`, the
    price block, `status: "reserved_calendar_sync_pending"`); client-supplied
    forbidden identity/price fields answer 400 `invalid_request`; an unknown
    offer key answers 422 `invalid_offer`; the same Idempotency-Key replays
    201 with the same couples_booking_id and `idempotent_replay: true`; a
    changed intent with the same key answers 422 `idempotency_conflict`; a
    definitive local conflict answers 409 `slot_taken`; the cancel endpoint
    answers 200 with the cancelled envelope and 404 `not_found` for an
    unknown id.

  The bearer token is read at RUNTIME (`Application.get_env`), installed by
  this suite with `Application.put_env` and restored in `on_exit`; it is
  never literalized. Providers and SMTP are mocked.
  """

  use TymeslotWeb.ConnCase, async: false

  @moduletag :couples

  import Mox
  import Tymeslot.AvailabilityTestHelpers, only: [create_always_bookable_profile: 1]
  import Tymeslot.Factory

  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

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

    host_a = %{
      key: "host_a",
      organizer_user_id: carlos.id,
      meeting_type_id: type_carlos.id,
      duration_minutes: 60,
      stretch_duration_minutes: 90
    }

    host_b = %{
      key: "host_b",
      organizer_user_id: jasmine.id,
      meeting_type_id: type_jasmine.id,
      duration_minutes: 60,
      stretch_duration_minutes: 75
    }

    Application.put_env(:tymeslot, :couples_offers, %{
      "couples_260" => %{hosts: [host_a, host_b], price_total_cents: 260, travel_fee_included: true}
    })

    # The bearer token is runtime configuration: install an ephemeral,
    # in-memory value for this module and restore whatever preceded it.
    prior_token = Application.get_env(:tymeslot, :internal_api_token)

    Application.put_env(
      :tymeslot,
      :internal_api_token,
      "b1-endpoint-test-" <> Base.encode16(:crypto.strong_rand_bytes(8))
    )

    on_exit(fn ->
      if prior_token do
        Application.put_env(:tymeslot, :internal_api_token, prior_token)
      else
        Application.delete_env(:tymeslot, :internal_api_token)
      end

      Application.delete_env(:tymeslot, :couples_offers)
    end)

    %{
      conn: put_req_header(build_conn(), "content-type", "application/json"),
      carlos: carlos,
      jasmine: jasmine
    }
  end

  # ---------------------------------------------------------------------------
  # Bearer authentication
  # ---------------------------------------------------------------------------

  describe "bearer authentication" do
    test "rejects a request without a bearer token", %{conn: conn} do
      conn =
        conn
        |> put_req_header("idempotency-key", idempotency_key())
        |> post("/internal-api/couples-bookings", valid_body())

      assert json_response(conn, 401)["error"] == "unauthorized"
    end

    test "rejects a wrong bearer token", %{conn: conn} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer not-the-token")
        |> put_req_header("idempotency-key", idempotency_key())
        |> post("/internal-api/couples-bookings", valid_body())

      assert json_response(conn, 401)["error"] == "unauthorized"
    end

    test "an unset token keeps the endpoint closed even with the correct bearer", %{conn: conn} do
      # Read the setup-installed token before closing the endpoint, so the
      # presented credential is the correct one and only the configuration
      # is unset.
      token = Application.fetch_env!(:tymeslot, :internal_api_token)
      Application.delete_env(:tymeslot, :internal_api_token)

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> token)
        |> put_req_header("idempotency-key", idempotency_key())
        |> post("/internal-api/couples-bookings", valid_body())

      assert json_response(conn, 401)["error"] == "unauthorized"
    end
  end

  # ---------------------------------------------------------------------------
  # POST /internal-api/couples-bookings
  # ---------------------------------------------------------------------------

  describe "POST /internal-api/couples-bookings" do
    test "a correct bearer answers 201 with the full durable envelope", %{conn: conn, carlos: carlos, jasmine: jasmine} do
      # The reservation owes its delivery to the persisted jobs, never to a
      # synchronous provider write.
      stub(Tymeslot.CalendarMock, :create_event, fn _, _ ->
        flunk("provider create attempted outside the durable job path")
      end)

      conn =
        conn
        |> authenticated()
        |> put_req_header("idempotency-key", idempotency_key())
        |> post("/internal-api/couples-bookings", valid_body())

      body = json_response(conn, 201)

      assert body["status"] == "reserved_calendar_sync_pending"
      assert is_binary(body["couples_booking_id"])
      assert body["idempotent_replay"] == false
      assert body["price"] == %{
               "total_cents" => 260,
               "travel_fee_included" => true,
               "charged_cents" => 0
             }

      assert length(body["meetings"]) == 2

      assert Enum.all?(body["meetings"], fn meeting ->
               meeting["meeting_id"] && meeting["uid"] && meeting["status"] == "confirmed" &&
                 meeting["duration_minutes"] == 60 && meeting["calendar_sync"] == "pending"
             end)

      assert body["meetings"] |> Enum.map(& &1["organizer_user_id"]) |> Enum.sort() ==
               Enum.sort([carlos.id, jasmine.id])
    end

    test "client-supplied host identity fields are rejected with 400 invalid_request", %{conn: conn} do
      conn =
        conn
        |> authenticated()
        |> put_req_header("idempotency-key", idempotency_key())
        |> post("/internal-api/couples-bookings", Map.put(valid_body(), "organizer_user_id", 42))

      assert json_response(conn, 400)["error"] == "invalid_request"
    end

    test "client-supplied price and payment fields are rejected with 400 invalid_request", %{conn: conn} do
      body =
        valid_body()
        |> Map.put("price_cents", 1)
        |> Map.put("charge", true)

      conn =
        conn
        |> authenticated()
        |> put_req_header("idempotency-key", idempotency_key())
        |> post("/internal-api/couples-bookings", body)

      assert json_response(conn, 400)["error"] == "invalid_request"
    end

    test "an unknown offer key answers 422 invalid_offer", %{conn: conn} do
      conn =
        conn
        |> authenticated()
        |> put_req_header("idempotency-key", idempotency_key())
        |> post("/internal-api/couples-bookings", %{valid_body() | "offer_key" => "not_in_catalog"})

      assert json_response(conn, 422)["error"] == "invalid_offer"
    end

    test "the same Idempotency-Key replays the same couples_booking_id", %{conn: conn} do
      key = idempotency_key()
      body = valid_body()

      first =
        conn
        |> authenticated()
        |> put_req_header("idempotency-key", key)
        |> post("/internal-api/couples-bookings", body)
        |> json_response(201)

      second =
        conn
        |> authenticated()
        |> put_req_header("idempotency-key", key)
        |> post("/internal-api/couples-bookings", body)
        |> json_response(201)

      assert second["couples_booking_id"] == first["couples_booking_id"]
      assert second["idempotent_replay"] == true
    end

    test "the same key with a changed intent answers 422 idempotency_conflict", %{conn: conn} do
      key = idempotency_key()

      conn
      |> authenticated()
      |> put_req_header("idempotency-key", key)
      |> post("/internal-api/couples-bookings", valid_body())

      conn =
        conn
        |> authenticated()
        |> put_req_header("idempotency-key", key)
        |> post("/internal-api/couples-bookings", %{
          valid_body()
          | "attendee" => %{"name" => "Different Couple", "email" => "different@example.com"}
        })

      assert json_response(conn, 422)["error"] == "idempotency_conflict"
    end

    test "a definitive local conflict answers 409 slot_taken", %{conn: conn, carlos: carlos} do
      # One host is busy at the requested time.
      insert(:meeting,
        organizer_user_id: carlos.id,
        start_time: DateTime.add(default_start(), -900, :second),
        end_time: DateTime.add(default_start(), 5400, :second),
        status: :confirmed
      )

      conn =
        conn
        |> authenticated()
        |> put_req_header("idempotency-key", idempotency_key())
        |> post("/internal-api/couples-bookings", valid_body())

      assert json_response(conn, 409)["error"] == "slot_taken"
    end
  end

  # ---------------------------------------------------------------------------
  # POST /internal-api/couples-bookings/:id/cancel
  # ---------------------------------------------------------------------------

  describe "POST /internal-api/couples-bookings/:id/cancel" do
    test "a correct bearer answers 200 with the cancelled envelope", %{conn: conn} do
      created =
        conn
        |> authenticated()
        |> put_req_header("idempotency-key", idempotency_key())
        |> post("/internal-api/couples-bookings", valid_body())
        |> json_response(201)

      conn =
        conn
        |> authenticated()
        |> post("/internal-api/couples-bookings/#{created["couples_booking_id"]}/cancel", %{})

      body = json_response(conn, 200)

      assert body["status"] == "cancelled"
      assert Enum.all?(body["meetings"], &(&1["status"] == "cancelled"))
      assert Enum.all?(body["meetings"], &(&1["calendar_sync"] == "delete_pending"))
    end

    test "cancelling an unknown id answers 404 not_found", %{conn: conn} do
      conn =
        conn
        |> authenticated()
        |> post("/internal-api/couples-bookings/#{Ecto.UUID.generate()}/cancel", %{})

      assert json_response(conn, 404)["error"] == "not_found"
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp authenticated(conn) do
    # Runtime configuration only: the setup-installed token is read back,
    # never literalized.
    token = Application.fetch_env!(:tymeslot, :internal_api_token)
    put_req_header(conn, "authorization", "Bearer " <> token)
  end

  defp idempotency_key do
    "b1-endpoint-key-" <> Base.encode16(:crypto.strong_rand_bytes(6))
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

  defp default_start do
    DateTime.new!(Date.add(Date.utc_today(), 5), ~T[18:00:00], "Etc/UTC")
  end
end
