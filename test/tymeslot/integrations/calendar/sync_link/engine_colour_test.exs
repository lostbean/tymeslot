defmodule Tymeslot.Integrations.Calendar.SyncLink.EngineColourTest do
  @moduledoc """
  A link's `mirror_colour` travels on the placeholder's own write, and only to
  a target that keeps a per-event colour. Elsewhere it is left off the payload:
  CalDAV would write it as `COLOR`, and Microsoft Graph has no such field.
  """
  use Tymeslot.DataCase, async: false

  @moduletag sync: :global_state

  @moduletag :calendar
  @moduletag :sync_links

  import Mox
  import Tymeslot.Factory
  import Tymeslot.SyncLinkTestHelpers

  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CalendarSyncLinkQueries
  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorSchema
  alias Tymeslot.Integrations.Calendar.SyncLink.Engine
  alias Tymeslot.Repo

  setup :verify_on_exit!

  setup do
    linked_pair()
  end

  defp source_event(source) do
    CalendarEvent.new!(%{
      uid: "source-uid-1",
      calendar_integration_id: source.id,
      provider: :google,
      provider_calendar_id: "primary",
      provider_event_id: "source-pid-1",
      summary: "Board meeting",
      all_day: false,
      start_at: ~U[2026-07-03 09:00:00Z],
      end_at: ~U[2026-07-03 10:00:00Z],
      synced_at: ~U[2026-07-01 00:00:00Z]
    })
  end

  # Re-read the way the worker does, so `target_integration` is preloaded.
  defp link_to(user, source, provider, colour) do
    target = insert(:calendar_integration, user: user, provider: provider)

    link =
      insert(:calendar_sync_link,
        user_id: user.id,
        source_integration_id: source.id,
        target_integration_id: target.id,
        mirror_colour: colour
      )

    {:ok, loaded} = CalendarSyncLinkQueries.get(link.id)
    loaded
  end

  describe "mirror/3 on a Google target" do
    setup %{link: link} do
      {:ok, loaded} = CalendarSyncLinkQueries.get(link.id)
      %{link: loaded}
    end

    test "the create carries the colour, with no second call", %{
      user: user,
      source: source,
      link: link
    } do
      link = %{link | mirror_colour: "peacock"}

      # No `update_event` expectation: `verify_on_exit!` fails on a colour patch.
      expect(Tymeslot.CalendarMock, :create_event, fn event_data, _context ->
        assert event_data.colour == "peacock"
        oauth_write_response("target-pid-1")
      end)

      assert :ok == Engine.mirror(link, source_event(source), user.id)
    end

    test "the update carries the colour, so a colour change reaches an existing placeholder",
         %{user: user, source: source, link: link} do
      link = %{link | mirror_colour: "grape"}

      mirror_for_link(link,
        source_uid: "source-uid-1",
        target_uid: Engine.target_uid_for(link.id, "source-uid-1"),
        target_provider_event_id: "target-pid-1"
      )

      expect(Tymeslot.CalendarMock, :update_event, fn _uid, event_data, _context ->
        assert event_data.colour == "grape"
        refute Map.has_key?(event_data, :colour_only)
        :ok
      end)

      assert :ok == Engine.mirror(link, source_event(source), user.id)
    end

    test "a link with no colour sends none", %{user: user, source: source, link: link} do
      for colour <- [nil, ""] do
        expect(Tymeslot.CalendarMock, :create_event, fn event_data, _context ->
          refute Map.has_key?(event_data, :colour)
          oauth_write_response("target-pid-1")
        end)

        assert :ok ==
                 Engine.mirror(%{link | mirror_colour: colour}, source_event(source), user.id)

        Repo.delete_all(CalendarSyncMirrorSchema)
      end
    end
  end

  describe "mirror/3 on a target without per-event colour" do
    test "leaves the colour off a CalDAV and an Outlook write", %{user: user, source: source} do
      for provider <- ["caldav", "outlook"] do
        link = link_to(user, source, provider, "peacock")

        expect(Tymeslot.CalendarMock, :create_event, fn event_data, _context ->
          refute Map.has_key?(event_data, :colour)
          oauth_write_response("target-pid-#{provider}")
        end)

        assert :ok == Engine.mirror(link, source_event(source), user.id)
      end
    end
  end
end
