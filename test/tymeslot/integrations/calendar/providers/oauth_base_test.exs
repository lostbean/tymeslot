defmodule Tymeslot.Integrations.Calendar.Providers.OAuthBaseTest do
  use Tymeslot.DataCase, async: true
  @moduletag :integrations

  alias Tymeslot.Integrations.Calendar.CalDAV.EventProcessor
  alias Tymeslot.Integrations.Calendar.Google.Provider, as: GoogleProvider
  alias Tymeslot.Integrations.Calendar.Outlook.Provider, as: OutlookProvider
  alias Tymeslot.Integrations.Calendar.Providers.OAuthBase
  alias Tymeslot.SyncLinkTestHelpers

  describe "validate_config/2" do
    test "validates required fields" do
      config = %{
        access_token: "at",
        refresh_token: "rt",
        token_expires_at: DateTime.utc_now(),
        oauth_scope: "scope"
      }

      assert :ok = OAuthBase.validate_config(config, fn _client -> :ok end)

      assert {:error, message} = OAuthBase.validate_config(%{}, fn _client -> :ok end)
      assert message =~ "Missing required fields"
    end

    test "calls scope validator if fields are present" do
      config = %{
        access_token: "at",
        refresh_token: "rt",
        token_expires_at: DateTime.utc_now(),
        oauth_scope: "scope"
      }

      assert {:error, "invalid scope"} =
               OAuthBase.validate_config(config, fn _client -> {:error, "invalid scope"} end)
    end
  end

  describe "handle_api_call/2" do
    test "handles ok results" do
      assert {:ok, "RESULT"} =
               OAuthBase.handle_api_call(fn -> {:ok, "result"} end, &String.upcase/1)

      assert :ok = OAuthBase.handle_api_call(fn -> :ok end)
    end

    test "handles error results" do
      assert {:error, "reason"} = OAuthBase.handle_api_call(fn -> {:error, "reason"} end)
    end

    # Callers above this layer dispatch on the atom: CalendarEventSync recreates
    # an event on :not_found, CalendarEventWorker discards on :unauthorized.
    # Returning the provider's message instead made those branches unreachable.
    # The shared response envelope carries a 429's Retry-After as
    # "retry_after:<n>"; the wait reaches CalendarEventWorker as seconds.
    test "keeps the wait a rate limit asked for" do
      assert {:error, {:rate_limited, 30}} =
               OAuthBase.handle_api_call(fn -> {:error, :rate_limited, "retry_after:30"} end)

      assert {:error, :rate_limited} =
               OAuthBase.handle_api_call(fn -> {:error, :rate_limited, "Too many requests"} end)
    end

    test "keeps the classification atom from a typed provider error" do
      assert {:error, :not_found} =
               OAuthBase.handle_api_call(fn -> {:error, :not_found, "Event not found"} end)

      assert {:error, :unauthorized} =
               OAuthBase.handle_api_call(fn ->
                 {:error, :unauthorized, "Token expired or invalid"}
               end)
    end
  end

  describe "handle_create/2" do
    # Google's `convert_event/1` keeps no etag, but its raw create response
    # carries one, and the sync-link engine needs it as the baseline it later
    # compares the target's cached etag against. Without the fallback every
    # Google placeholder was written with no baseline.
    test "keeps the raw response's etag when the conversion drops it" do
      raw = %{
        "id" => "evt1",
        "iCalUID" => "evt1@google.com",
        "etag" => "\"3574094576353854\"",
        "summary" => "Busy",
        "start" => %{"dateTime" => "2027-01-05T09:00:00Z"},
        "end" => %{"dateTime" => "2027-01-05T10:00:00Z"}
      }

      assert {:ok, created} =
               OAuthBase.handle_create(fn -> {:ok, raw} end, &GoogleProvider.convert_event/1)

      assert created.provider_event_id == "evt1"
      assert created.etag == "3574094576353854"
    end

    # Outlook's API module narrows Graph's body before it gets here, carrying
    # `@odata.etag` across as an atom `:etag` (`outlook_calendar_api.ex`), so
    # that is the shape this is handed — not the raw Graph key.
    test "reads the etag Outlook's API module carries as an atom key" do
      narrowed = SyncLinkTestHelpers.outlook_write_response()

      assert {:ok, created} =
               OAuthBase.handle_create(
                 fn -> {:ok, narrowed} end,
                 &OutlookProvider.convert_event/1
               )

      assert created.etag == EventProcessor.clean_etag(narrowed.etag)
    end
  end
end
