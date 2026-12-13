defmodule Tymeslot.Integrations.Calendar.SyncLink.EngineAdoptionTest do
  @moduledoc """
  The 409 create→update fallback, and the identifier it records.

  Google reserves a deleted event's id, so a placeholder that was withdrawn
  leaves a tombstone and recreating it under the same deterministic id answers
  409 forever. The recovery is to update the id that already exists — but the
  update has to record the identifier the *provider* filed the event under, and
  the two provider families disagree about what that is.

  Getting it wrong is not cosmetic, and both consequences were live: 49 mapping
  rows recorded our internal uid where Google holds a hash of it, which left
  loop prevention unable to recognise the placeholder (so a real event grew a
  fresh "Busy" block on every sweep) and teardown unable to delete it.
  """
  use Tymeslot.DataCase, async: false

  @moduletag sync: :global_state

  @moduletag :calendar
  @moduletag :sync_links

  import Mox
  import Tymeslot.Factory
  import Tymeslot.SyncLinkTestHelpers

  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorQueries
  alias Tymeslot.Integrations.Calendar.Google.EventMapper
  alias Tymeslot.Integrations.Calendar.SyncLink.Engine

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

  describe "mirror/3 — adopting a placeholder whose identifier is taken" do
    test "records the id Google filed the event under, not our internal uid", %{
      user: user,
      source: source,
      target: target,
      link: link
    } do
      target_uid = Engine.target_uid_for(link.id, "source-uid-1")
      google_id = EventMapper.uuid_to_google_event_id(target_uid)

      expect(Tymeslot.CalendarMock, :create_event, fn _data, _context ->
        {:error, :already_exists}
      end)

      # Google filed the placeholder under the hashed form of `target_uid`.
      expect(Tymeslot.CalendarMock, :update_event, fn _uid, _data, context ->
        assert context == {target.id, user.id}
        :ok
      end)

      assert :ok == Engine.mirror(link, source_event(source), user.id)

      assert {:ok, mirror} =
               CalendarSyncMirrorQueries.get_by_link_and_source_uid(link.id, "source-uid-1")

      assert mirror.target_provider_event_id == google_id
      refute mirror.target_provider_event_id == target_uid
      assert mirror.target_uid == target_uid
      assert mirror.state == "active"
    end

    # The constraint the fix must not break. The CalDAV family stores the UID it
    # is handed and answers a bare `:ok`, so there is no provider id to read
    # back — `target_uid` genuinely is the handle, and recording it is correct
    # here for exactly the reason it is wrong for Google.
    test "a CalDAV target, which keeps the caller's uid, still records the right id", %{
      user: user
    } do
      source = insert(:calendar_integration, user: user, provider: "google")
      target = insert(:calendar_integration, user: user, provider: "caldav")

      link =
        insert(:calendar_sync_link,
          user_id: user.id,
          source_integration_id: source.id,
          target_integration_id: target.id
        )

      target_uid = Engine.target_uid_for(link.id, "source-uid-1")

      expect(Tymeslot.CalendarMock, :create_event, fn _data, _context ->
        {:error, :already_exists}
      end)

      expect(Tymeslot.CalendarMock, :update_event, fn _uid, _data, _context -> :ok end)

      assert :ok == Engine.mirror(link, source_event(source), user.id)

      assert {:ok, mirror} =
               CalendarSyncMirrorQueries.get_by_link_and_source_uid(link.id, "source-uid-1")

      assert mirror.target_provider_event_id == target_uid
    end
  end
end
