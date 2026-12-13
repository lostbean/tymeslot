defmodule Tymeslot.Migrations.BackfillCalendarSyncMirrorTargetCacheUidsTest do
  @moduledoc """
  Value-correctness regression for
  `20261213120100_backfill_calendar_sync_mirror_target_cache_uids`, which
  records the uid each existing placeholder is cached under on its target.

  Driven from `priv` with `MigrationRunner.replay!/2`, since `down/0` is a
  no-op and `up/0` is safe to re-apply.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :database
  @moduletag :sync_links
  @moduletag :migrations
  @moduletag sync: :migrations

  import Tymeslot.Factory
  import Tymeslot.SyncLinkTestHelpers

  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_213_120_100

  setup do
    linked_pair()
  end

  defp cache_on(target, uid),
    do: insert(:provider_calendar_event, calendar_integration: target, uid: uid)

  defp cache_uid(mirror), do: Repo.reload!(mirror).target_cache_uid

  test "takes the uid each placeholder is cached under on its target", %{
    link: link,
    target: target
  } do
    google =
      mirror_for_link(link, target_uid: "tymeslot-1", target_provider_event_id: "gpid1")

    caldav =
      mirror_for_link(link, target_uid: "tymeslot-2", target_provider_event_id: "tymeslot-2")

    outlook =
      mirror_for_link(link, target_uid: "tymeslot-3", target_provider_event_id: "graph-id")

    recorded =
      mirror_for_link(link,
        target_uid: "tymeslot-4",
        target_provider_event_id: "gpid4",
        target_cache_uid: "already-recorded"
      )

    cache_on(target, "gpid1@google.com")
    cache_on(target, "tymeslot-2")
    cache_on(target, "040000008200E00074C5B7101A82E008")
    cache_on(target, "gpid4@google.com")

    MigrationRunner.replay!(@version)

    assert cache_uid(google) == "gpid1@google.com"
    assert cache_uid(caldav) == "tymeslot-2"
    assert cache_uid(outlook) == nil
    assert cache_uid(recorded) == "already-recorded"
  end

  test "reads only the placeholder's own target integration", %{link: link, user: user} do
    mirror = mirror_for_link(link, target_uid: "tymeslot-5", target_provider_event_id: "gpid5")
    elsewhere = insert(:calendar_integration, user: user, provider: "google")
    cache_on(elsewhere, "gpid5@google.com")

    MigrationRunner.replay!(@version)

    assert %CalendarSyncMirrorSchema{target_cache_uid: nil} = Repo.reload!(mirror)
  end
end
