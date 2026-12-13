defmodule Tymeslot.Integrations.Calendar.SyncLink.TargetCacheUidTest do
  @moduledoc """
  The uid a placeholder is cached under, recorded from the create's answer
  rather than guessed. Outlook caches under the Graph `iCalUId`, which no guess
  from the id or our UID reaches.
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
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Integrations.Calendar.SyncLink.Engine
  alias Tymeslot.Integrations.Calendar.SyncLink.ProviderEventId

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
      start_at: upcoming(~T[09:00:00]),
      end_at: upcoming(~T[10:00:00]),
      synced_at: DateTime.utc_now()
    })
  end

  test "a create records the uid the target caches the placeholder under", ctx do
    expect(Tymeslot.CalendarMock, :create_event, fn _event_data, _context ->
      {:ok,
       CreatedEvent.provider_minted("graph-id-1", ical_uid: "040000008200E00074C5B7101A82E008")}
    end)

    assert :ok = Engine.mirror(ctx.link, source_event(ctx.source), ctx.user.id)

    assert {:ok, mirror} =
             CalendarSyncMirrorQueries.get_by_link_and_source_uid(ctx.link.id, "source-uid-1")

    assert mirror.target_cache_uid == "040000008200E00074C5B7101A82E008"
  end

  test "loop prevention recognises a placeholder by its recorded cache uid", ctx do
    mirror_for_link(ctx.link,
      source_uid: "real-uid",
      target_provider_event_id: "graph-id-2",
      target_cache_uid: "040000008200E00074C5B7101A82E009"
    )

    assert MapSet.member?(
             CalendarSyncMirrorQueries.mirror_uids_for_sync(ctx.target.id),
             {ctx.target.id, "040000008200E00074C5B7101A82E009"}
           )
  end

  describe "ProviderEventId.cache_identities/3" do
    test "answers the recorded cache uid alone" do
      assert ProviderEventId.cache_identities("tymeslot-uid", "pid", "recorded") == ["recorded"]
    end

    test "falls back to the guesses when none was recorded" do
      assert ProviderEventId.cache_identities("tymeslot-uid", "pid", nil) ==
               ProviderEventId.cache_identities("tymeslot-uid", "pid")
    end
  end
end
