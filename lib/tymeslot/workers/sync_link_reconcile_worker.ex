defmodule Tymeslot.Workers.SyncLinkReconcileWorker do
  @moduledoc """
  Re-diffs one link's entire mirroring state and enqueues whatever the push path
  missed.

  The push path (`Sync.post_commit_reconciliation/2`) is best-effort: an
  enqueue failure is swallowed, a webhook can be dropped, and some inbound
  paths bypass it (below). This sweep re-derives the answer from state, so no
  missed signal leaves a link permanently wrong.

  Nothing here calls a provider: the diff only enqueues
  `SyncLinkWriteBackWorker` jobs, so a slow target cannot stall it. `unique` on
  `[:sync_link_id]` keeps two reconciles of one link from running at once.

  ## The sync window, and the deletion it must not cause

  Sources are read from now to the far end of `Calendar.Sync.window/1`, the
  range every provider fetch caches. A windowed read sees part of the
  calendar, so absence from it is never evidence of deletion: otherwise every
  mirror for an event outside the window would be torn down on the first
  sweep. A mapping is withdrawn only when `CacheQueries.existing_uids/2` finds
  no cached row for its source at any date, or the source is cached but no
  longer eligible. A mapping whose source lies outside the window is left
  alone, and only events inside it are created or updated. Ended events are
  treated as outside the window; see `Eligibility.ended?/2`. So is an uncached
  source whose mapping was last written before the cache's past window: the
  cache prune dropped it, and the event it stood for has ended.

  ## What the diff produces

  - an eligible source with no mapping → `:upsert`
  - a mapping whose source is absent from the cache entirely → `:delete`,
    unless the mapping was last written before the cache's past window
  - a mapping whose source is cached but no longer eligible → `:delete`
  - a mapping whose source `provider_updated_at` is newer than its
    `source_updated_at` → `:upsert`, only when both are present
  - a mapping in `pending_delete` → `:delete`, checked first so an edit to the
    source cannot resurrect it

  `last_reconciled_at` is stamped on completion; the sweep filters on it.

  ## Inbound paths that bypass the push hook

  These write the cache without `Sync.post_commit_reconciliation/2`, so this
  sweep picks up their changes:

  - **ICS feed refresh** (`SyncIcsCalendarWorker`) replaces the feed wholesale
    and cannot tell changed events from unchanged, so a hook would enqueue a
    write for every event every refresh. The cost is up to 30 minutes of extra
    staleness for subscription-sourced mirrors.
  - **Outlook delta sweep** (`Outlook.DeltaSync.apply_delta/3`) routes
    deletions through `Sync.reconcile_deletions/2`; hooking only the changed
    half would send one delta's halves down different paths.
  - **Outlook bootstrap** (`GraphSubscription.bootstrap_sync/1`) runs before
    any link can name the integration.
  """
  use Oban.Worker,
    queue: :calendar_integrations,
    max_attempts: 3,
    priority: 5,
    unique: [
      keys: [:sync_link_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  require Logger

  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.CalendarEventQueries
  alias Tymeslot.Integrations.Calendar.CalendarSyncLinkQueries
  alias Tymeslot.Integrations.Calendar.CalendarSyncLinkSchema
  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorQueries
  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorSchema
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.SyncLink.CacheQueries
  alias Tymeslot.Integrations.Calendar.SyncLink.Eligibility
  alias Tymeslot.Workers.SyncLinkWriteBackWorker

  # An attribute because `reconcile_mapped/3` matches it in a function head; a
  # misspelt literal would fall through and re-enqueue an upsert.
  @state_pending_delete CalendarSyncMirrorSchema.state_pending_delete()

  @typedoc "What Oban is handed back, unchanged from the other sync-link workers."
  @type result :: :ok | {:error, term()} | {:discard, term()}

  @impl Oban.Worker
  @spec perform(Oban.Job.t()) :: result()
  def perform(%Oban.Job{args: %{"sync_link_id" => sync_link_id}}) do
    case CalendarSyncLinkQueries.get(sync_link_id) do
      # A paused link gets no new writes, but its unfinished teardown
      # withdrawals are still finished. See
      # `CalendarSyncLinkQueries.list_due_for_reconcile/1`.
      {:ok, %CalendarSyncLinkSchema{enabled: false} = link} ->
        finish_withdrawals(link)

      {:ok, link} ->
        reconcile(link)

      {:error, :not_found} ->
        {:discard, :link_not_found}
    end
  end

  defp finish_withdrawals(link) do
    case CalendarSyncMirrorQueries.list_pending_delete_for_link(link.id) do
      [] ->
        {:discard, :link_disabled}

      mirrors ->
        Enum.each(mirrors, &SyncLinkWriteBackWorker.enqueue(link.id, &1.source_uid, :delete))
        :ok
    end
  end

  defp reconcile(%CalendarSyncLinkSchema{} = link) do
    mappings = CalendarSyncMirrorQueries.list_for_link(link.id)
    {in_window, sources} = window_events(link)

    enqueue_missing_and_stale(link, sources, mappings)
    enqueue_withdrawals(link, sources, in_window, mappings)

    stamp(link)
  end

  # `sources` is the eligible subset; `in_window` is every UID read, eligible or
  # not, which tells a source read and rejected from one never read at all.
  # The mirror set keeps placeholders on the source calendar from being
  # mirrored back; see `CalendarSyncMirrorQueries.mirror_uids_for_sync/1`.
  defp window_events(link) do
    mirrors = CalendarSyncMirrorQueries.mirror_uids_for_sync(link.source_integration_id)

    # The read matches by overlap, so an event in progress is read. Ended
    # events are dropped here, so their mappings take the out-of-window path.
    now = Clock.utc_now()
    {_window_start, window_end} = Sync.window(now)

    events =
      [link.source_integration_id]
      |> CalendarEventQueries.in_range({now, window_end})
      |> Enum.reject(&Eligibility.ended?(&1, now))

    sources =
      events
      |> Enum.filter(&Eligibility.mirror_source?(&1, mirrors, now))
      |> Map.new(&{&1.uid, &1})

    {MapSet.new(events, & &1.uid), sources}
  end

  defp enqueue_missing_and_stale(link, sources, mappings) do
    by_uid = Map.new(mappings, &{&1.source_uid, &1})

    Enum.each(sources, fn {uid, event} ->
      case Map.get(by_uid, uid) do
        nil -> SyncLinkWriteBackWorker.enqueue(link.id, uid, :upsert)
        mapping -> reconcile_mapped(link, mapping, event)
      end
    end)
  end

  # A teardown in progress outranks any edit to the source.
  defp reconcile_mapped(link, %{state: @state_pending_delete, source_uid: uid}, _event),
    do: SyncLinkWriteBackWorker.enqueue(link.id, uid, :delete)

  defp reconcile_mapped(link, mapping, event) do
    if stale?(mapping, event) do
      SyncLinkWriteBackWorker.enqueue(link.id, mapping.source_uid, :upsert)
    else
      :ok
    end
  end

  # No timestamp means unchanged: otherwise every such mapping would be
  # re-enqueued on every sweep. The push path still catches real edits.
  defp stale?(_mapping, %{provider_updated_at: nil}), do: false

  # No baseline is the same absence of evidence. Reading it as stale would
  # re-mirror every such mapping at once; the next write records a baseline.
  defp stale?(%{source_updated_at: nil}, _event), do: false

  defp stale?(%{source_updated_at: mapped}, %{provider_updated_at: source}),
    do: DateTime.compare(source, mapped) == :gt

  # The dangerous half of the diff; see the moduledoc's window section.
  defp enqueue_withdrawals(link, sources, in_window, mappings) do
    unmatched = Enum.reject(mappings, &Map.has_key?(sources, &1.source_uid))

    # A source read and rejected is already a withdrawal; only the rest need
    # the extra read.
    unexplained = Enum.reject(unmatched, &MapSet.member?(in_window, &1.source_uid))

    still_cached =
      CacheQueries.existing_uids(
        link.source_integration_id,
        Enum.map(unexplained, & &1.source_uid)
      )

    pruned_before = DateTime.add(Clock.utc_now(), -Sync.window_past_days(), :day)

    {out_of_window, withdrawn} =
      Enum.split_with(unmatched, fn mapping ->
        MapSet.member?(still_cached, mapping.source_uid) or
          (not MapSet.member?(in_window, mapping.source_uid) and
             written_before?(mapping, pruned_before))
      end)

    Enum.each(withdrawn, &SyncLinkWriteBackWorker.enqueue(link.id, &1.source_uid, :delete))

    log_out_of_window(link, out_of_window)
  end

  # A source missing from the cache may have been pruned rather than deleted.
  # A placeholder is written only for an upcoming event and rewritten when it
  # changes, so one last written before the cache's past window is for an event
  # that has ended, and an ended event keeps its placeholder.
  defp written_before?(mapping, cutoff) do
    case mapping.last_synced_at || mapping.updated_at do
      %DateTime{} = written -> DateTime.before?(written, cutoff)
      nil -> false
    end
  end

  defp log_out_of_window(_link, []), do: :ok

  defp log_out_of_window(link, mappings) do
    Logger.debug("Reconcile left out-of-window mirror mappings untouched",
      sync_link_id: link.id,
      count: length(mappings)
    )
  end

  defp stamp(link) do
    case CalendarSyncLinkQueries.mark_reconciled(link) do
      {:ok, _updated} ->
        :ok

      {:error, changeset} ->
        # The diff is enqueued; surfaced so Oban retries rather than leaving the
        # link looking overdue.
        {:error, changeset}
    end
  end
end
