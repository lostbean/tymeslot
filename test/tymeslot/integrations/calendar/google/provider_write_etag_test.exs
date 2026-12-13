defmodule Tymeslot.Integrations.Calendar.Google.ProviderWriteEtagTest do
  @moduledoc """
  The etag a create answers with, and whether it survives the conversion.

  `create_event/2` is the wrapper the mirror path calls. It routes through
  `OAuthBase.handle_create/2`, which builds the `CreatedEvent` and, because
  `convert_event/1` names no etag key, falls back to the raw body's own. That
  etag is the placeholder's version marker *as written*, and the only moment
  it exists outside the provider — every etag-based conflict kind is switched
  off for a placeholder recorded without one.

  An update has no counterpart: `Calendar.Events.update_event/3` answers a
  bare `:ok` whatever the provider returned, so a rewritten placeholder's
  baseline is cleared rather than refreshed, and nothing here can pin one.

  Asserting against a real provider body rather than handing the engine a
  pre-etagged map is what makes this real. Removing the fallback left all 610
  sync-link tests green, because each supplied the etag itself in a shape the
  write path never produces.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :integrations

  import Tymeslot.Factory
  import Mox

  alias Tymeslot.Integrations.Calendar.Google.Provider

  setup :verify_on_exit!

  describe "write wrappers keep the provider's etag" do
    setup do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "google",
          default_booking_calendar_id: nil
        )

      attrs = %{
        summary: "Busy",
        start_time: ~U[2026-07-03 09:00:00Z],
        end_time: ~U[2026-07-03 10:00:00Z]
      }

      %{integration: integration, attrs: attrs}
    end

    # A real Google write answers with the raw body, string-keyed, etag quoted.
    defp google_body do
      %{
        "id" => "abc123",
        "iCalUID" => "abc123@google.com",
        "etag" => "\"3573625707763998\"",
        "summary" => "Busy",
        "status" => "confirmed",
        "start" => %{"dateTime" => "2026-07-03T09:00:00Z"},
        "end" => %{"dateTime" => "2026-07-03T10:00:00Z"}
      }
    end

    test "create_event carries the etag through onto the created event", %{
      integration: integration,
      attrs: attrs
    } do
      expect(GoogleCalendarAPIMock, :create_event, fn _int, "primary", _attrs ->
        {:ok, google_body()}
      end)

      assert {:ok, created} = Provider.create_event(integration, attrs)

      # Google's own id is what it minted, and `iCalUID` is not that id: the
      # next inbound sync caches
      # `iCalUID || id` instead — the suffixed form — which is exactly why the
      # mirror set has to carry both and why matching on `target_uid` alone
      # recognised none of its own placeholders.
      assert created.provider_event_id == "abc123"

      # De-quoted by `EventProcessor.clean_etag/1`, so it compares equal against the
      # cache column the same function populates.
      assert created.etag == "3573625707763998"
    end

    test "a provider response carrying no etag leaves the created event without one", %{
      integration: integration,
      attrs: attrs
    } do
      expect(GoogleCalendarAPIMock, :create_event, fn _int, "primary", _attrs ->
        {:ok, Map.delete(google_body(), "etag")}
      end)

      assert {:ok, created} = Provider.create_event(integration, attrs)

      # Nil rather than invented: a fabricated baseline compares unequal to
      # every real etag and would turn every sweep into a conflict.
      assert created.etag == nil
    end
  end
end
