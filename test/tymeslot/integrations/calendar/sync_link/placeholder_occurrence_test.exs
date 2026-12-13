defmodule Tymeslot.Integrations.Calendar.SyncLink.PlaceholderOccurrenceTest do
  @moduledoc """
  An occurrence of a placeholder *series* is still a placeholder.

  Before mirroring went per occurrence, a recurring source was mirrored as one
  recurring placeholder. Those series stay on target calendars, and the cache
  now holds each of their occurrences as its own row, keyed
  `<series iCalUID>_<original start>` (`Google.EventNormaliser.cache_uid/1`).
  No mirror row names that uid, so the uid-only check read every occurrence as
  an ordinary event and the reverse link mirrored it: 106 copies on the first
  reconcile after deploying.

  What ties an occurrence to its series is `recurring_event_id`, which carries
  the provider's id for the series, the id the mirror row records.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :sync_links

  import Tymeslot.SyncLinkTestHelpers

  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorQueries
  alias Tymeslot.Integrations.Calendar.SyncReconciliation

  setup do
    pair = linked_pair()

    mirror_for_link(pair.link,
      source_uid: "real-weekly-standup",
      target_uid: "tymeslot-mirror-series",
      target_provider_event_id: "vsd20bev1jbf3kkk93fcet6ftv6lcp4n",
      target_cache_uid: "vsd20bev1jbf3kkk93fcet6ftv6lcp4n@google.com"
    )

    pair
  end

  defp occurrence(integration_id, attrs) do
    starts = upcoming(~T[09:00:00])

    defaults = %{
      calendar_integration_id: integration_id,
      provider: :google,
      provider_calendar_id: "primary",
      summary: "Busy",
      all_day: false,
      start_at: starts,
      end_at: DateTime.add(starts, 3600, :second),
      synced_at: DateTime.utc_now()
    }

    CalendarEvent.new!(Map.merge(defaults, Map.new(attrs)))
  end

  defp stamp(event), do: Calendar.strftime(event.start_at, "%Y%m%dT%H%M%SZ")

  test "the loop-prevention set names a placeholder's provider id alongside its cache uid",
       ctx do
    mirrors = CalendarSyncMirrorQueries.mirror_uids_for_sync(ctx.target.id)

    assert MapSet.member?(mirrors, {ctx.target.id, "vsd20bev1jbf3kkk93fcet6ftv6lcp4n"})
    assert MapSet.member?(mirrors, {ctx.target.id, "vsd20bev1jbf3kkk93fcet6ftv6lcp4n@google.com"})
  end

  test "an occurrence of a placeholder series is not mirrored", ctx do
    base =
      occurrence(ctx.target.id,
        uid: "placeholder-occurrence",
        provider_event_id: "vsd20bev1jbf3kkk93fcet6ftv6lcp4n_20270113T200000Z",
        recurring_event_id: "vsd20bev1jbf3kkk93fcet6ftv6lcp4n"
      )

    placeholder_occurrence = %{
      base
      | uid: "vsd20bev1jbf3kkk93fcet6ftv6lcp4n@google.com_#{stamp(base)}"
    }

    assert SyncReconciliation.filter_mirrorable(ctx.target.id, [placeholder_occurrence], []) ==
             []
  end

  test "an occurrence of an organiser's own series is still mirrored", ctx do
    base =
      occurrence(ctx.target.id,
        uid: "own-occurrence",
        provider_event_id: "ownseries_20270113T200000Z",
        recurring_event_id: "ownseries"
      )

    own = %{base | uid: "ownseries@google.com_#{stamp(base)}"}

    assert [%{uid: uid}] = SyncReconciliation.filter_mirrorable(ctx.target.id, [own], [])
    assert uid == own.uid
  end
end
