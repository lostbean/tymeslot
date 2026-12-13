defmodule Tymeslot.Integrations.Calendar.Google.CalendarAPIInstanceIdTest do
  @moduledoc """
  Google expresses one occurrence of a recurring series as an instance id,
  `{masterId}_{YYYYMMDD}T{HHMMSS}Z`, and caches it as the iCalUID
  `{instanceId}@google.com`. A write to that occurrence has to address the
  instance id itself: hashing it, as an arbitrary UID is hashed, addresses an
  event that does not exist. The other id shapes are pinned in
  `EventMapperTest`.
  """
  use Tymeslot.DataCase, async: false

  @moduletag sync: :global_state

  @moduletag :integrations

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.Google.CalendarAPI
  alias Tymeslot.Integrations.Calendar.Google.EventMapper
  alias Tymeslot.Security.Encryption

  setup :verify_on_exit!

  # A real instance id, copied from the organiser's calendar.
  @instance_id "56km0ibouqobmlmh3g5ptdmp28_20260904T140000Z"

  test "uuid_to_google_event_id/1 strips the @google.com suffix from an instance iCalUID" do
    assert EventMapper.uuid_to_google_event_id("#{@instance_id}@google.com") == @instance_id
  end

  test "every write addresses a cached instance iCalUID by its instance id" do
    integration =
      insert(:calendar_integration,
        user: insert(:user),
        provider: "google",
        access_token_encrypted: Encryption.encrypt("valid_token"),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
      )

    ical_uid = "#{@instance_id}@google.com"

    expect(Tymeslot.HTTPClientMock, :request, 3, fn method, url, _body, _headers, _opts ->
      # The path alone: the query says nothing about which event is addressed.
      assert URI.parse(url).path == "/calendar/v3/calendars/primary/events/#{@instance_id}"

      case method do
        :delete -> {:ok, %Req.Response{status: 204, body: ""}}
        _write -> {:ok, %Req.Response{status: 200, body: Jason.encode!(%{"id" => @instance_id})}}
      end
    end)

    event_data = %{
      summary: "Busy",
      start_time: DateTime.utc_now(),
      end_time: DateTime.add(DateTime.utc_now(), 3600),
      timezone: "UTC"
    }

    assert :ok = CalendarAPI.delete_event(integration, "primary", ical_uid)
    assert {:ok, _event} = CalendarAPI.update_event(integration, "primary", ical_uid, event_data)

    assert {:ok, _event} =
             CalendarAPI.patch_event_colour(integration, "primary", ical_uid, "tomato")
  end
end
