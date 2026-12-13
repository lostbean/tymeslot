defmodule Tymeslot.Integrations.Calendar.SyncLink.Engine do
  @moduledoc """
  Writes one placeholder onto a target calendar and keeps the mapping row that
  records where it went.

  The worker owns the when (dispatch, retries, backoff); this module owns the
  domain operation and decides what `:ok | {:error, term()} | {:discard,
  term()}` means, so the worker can pass the result straight through.

  ## Deterministic target UIDs

  A placeholder's UID is derived from `{sync_link_id, source_uid}`. CalDAV's
  PUT is idempotent on a caller-supplied UID, so a write repeated after a lost
  response converges on one event, and a lost mapping row can be rebuilt by
  recomputing the UID. The link id is in the hash so two links mirroring the
  same source onto one calendar do not collide.

  ## Deleting

  The provider delete goes first and the mapping row is dropped only once it
  succeeds: the row holds the `target_uid`, and dropping it first would strand
  a busy block nothing owns. A failed delete leaves the row in
  `pending_delete` for the reconcile sweep. A 404 is read as "already gone",
  which is only sound because every call names the placeholder's own calendar;
  see `CalendarSyncMirrorSchema.target_calendar_opts/2`.

  ## Conflicts

  Each resolution that destroys organiser work leaves a row in
  `calendar_sync_conflicts`. The evidence exists only inside the branch that
  decided, so it is recorded there. `SyncLink.ConflictLog` classifies; this
  module decides when to ask, so the update, delete and failure paths cannot
  record one divergence twice.

  ## The mapping row, after the write

  `mark_row/2` logs and swallows its failures: by then the placeholder is
  correct on the target, and a retry would rewrite it only to fix bookkeeping
  the reconcile sweep corrects anyway. Dropping a row ends a withdrawal, so its
  failure is surfaced.

  ## The attempt count

  A retryable error is a write still in flight, not a resolution, so the caller
  passes `final?` and only the final attempt records `write_failed`.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalDAV.EventProcessor
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarSyncLinkSchema
  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorQueries
  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorSchema
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Integrations.Calendar.SyncLink.Capability
  alias Tymeslot.Integrations.Calendar.SyncLink.ConflictLog
  alias Tymeslot.Integrations.Calendar.SyncLink.Eligibility
  alias Tymeslot.Integrations.Calendar.SyncLink.MirrorPayload
  alias Tymeslot.Integrations.Calendar.SyncLink.ProviderEventId

  @uid_prefix "tymeslot-mirror-"

  # Attributes because `update_mirror/6` matches `@state_pending_delete` in a
  # function head. A misspelt literal there would fall through to the rewrite
  # clause and resurrect a placeholder being withdrawn; a misspelt attribute
  # does not compile.
  @state_active CalendarSyncMirrorSchema.state_active()
  @state_pending_delete CalendarSyncMirrorSchema.state_pending_delete()
  @state_failed CalendarSyncMirrorSchema.state_failed()

  @typedoc "What the worker maps straight onto Oban's return vocabulary."
  @type result :: :ok | {:error, term()} | {:discard, term()}

  @typedoc """
  `final?: false` marks a write the caller will retry, so a provider failure is
  left alone rather than recorded as a conflict. Defaults to `true`: a caller
  outside Oban has no retry pending.
  """
  @type opts :: [final?: boolean()]

  @doc """
  Creates or updates the placeholder for one source event on this link's target.

  The mapping row, not a provider lookup, decides create versus update: a
  lookup would cost a round trip per event on every sync.

  Eligibility is *not* re-checked here. `Eligibility.mirror_source?/3` is the
  single gate every caller passes first; a second check could disagree.
  """
  @spec mirror(CalendarSyncLinkSchema.t(), map(), integer(), opts()) :: result()
  def mirror(%CalendarSyncLinkSchema{} = link, source_event, user_id, opts \\ [])
      when is_integer(user_id) and is_list(opts) do
    if Eligibility.target_writable?(link, user_id) do
      do_mirror(link, source_event, user_id, opts)
    else
      {:discard, :target_unavailable}
    end
  end

  # Each occurrence of a recurring series is its own cache row, so each is
  # mirrored as a single placeholder.
  defp do_mirror(link, source_event, user_id, opts) do
    source_uid = source_event.uid
    target_uid = target_uid_for(link.id, source_uid)
    final? = final_attempt?(opts)

    case CalendarSyncMirrorQueries.get_by_link_and_source_uid(link.id, source_uid) do
      {:ok, mirror} ->
        update_mirror(link, mirror, source_event, target_uid, user_id, final?)

      {:error, :not_found} ->
        create_mirror(link, source_event, target_uid, user_id, final?)
    end
  end

  @doc """
  Withdraws the placeholder for a source event that is gone, or that has stopped
  being an eligible source.

  A source that was never mirrored is `:ok`: callers do not check for a
  mapping first, and nothing to withdraw is the same outcome as withdrawn. A
  caller already holding the mapping row passes it instead of the source UID.
  """
  @spec unmirror(
          CalendarSyncLinkSchema.t(),
          String.t() | CalendarSyncMirrorSchema.t(),
          integer(),
          opts()
        ) :: :ok | {:error, term()}
  def unmirror(link, source_uid_or_mirror, user_id, opts \\ [])

  def unmirror(
        %CalendarSyncLinkSchema{} = link,
        %CalendarSyncMirrorSchema{} = mirror,
        user_id,
        opts
      )
      when is_integer(user_id) and is_list(opts),
      do: delete_mirror(link, mirror, user_id, final_attempt?(opts))

  def unmirror(%CalendarSyncLinkSchema{} = link, source_uid, user_id, opts)
      when is_binary(source_uid) and is_integer(user_id) and is_list(opts) do
    case CalendarSyncMirrorQueries.get_by_link_and_source_uid(link.id, source_uid) do
      {:error, :not_found} -> :ok
      {:ok, mirror} -> delete_mirror(link, mirror, user_id, final_attempt?(opts))
    end
  end

  @doc "The prefix every placeholder UID carries; see `SyncLink.OrphanScan`."
  @spec uid_prefix() :: String.t()
  def uid_prefix, do: @uid_prefix

  @doc """
  The UID a placeholder carries on the target, derived from the link and the
  source event.

  The same pair always yields the same UID, valid on every provider whatever
  the source UID's length or characters. Google re-hashes anything that is not
  base32hex, so the readable prefix is for a person reading a raw iCalendar
  body.
  """
  @spec target_uid_for(integer(), String.t()) :: String.t()
  def target_uid_for(sync_link_id, source_uid)
      when is_integer(sync_link_id) and is_binary(source_uid) do
    digest =
      :sha256
      |> :crypto.hash("#{sync_link_id}\0#{source_uid}")
      |> Base.encode32(case: :lower, padding: false)
      |> String.slice(0, 32)

    @uid_prefix <> digest
  end

  defp create_mirror(link, source_event, target_uid, user_id, final?) do
    payload = payload_for(link, source_event, target_uid)

    case CalendarEvents.create_event(payload, {link.target_integration_id, user_id}) do
      {:ok, %CreatedEvent{} = created} ->
        provider_id = CreatedEvent.local_uid(created)
        persist_or_compensate(link, source_event, target_uid, provider_id, created, user_id)

      # The id is taken by a placeholder of ours: Google reserves a deleted
      # event's id, so a mirror rewritten under the same deterministic id
      # collides with its own tombstone. No retry frees it, and the event it
      # names is the one this write wants, so the write becomes an update.
      {:error, :already_exists} ->
        adopt_existing_placeholder(link, source_event, target_uid, user_id, final?)

      {:error, reason} ->
        record_write_failure(link, source_event.uid, :create, reason, final?)
        {:error, reason}
    end
  end

  defp adopt_existing_placeholder(link, source_event, target_uid, user_id, final?) do
    payload = payload_for(link, source_event, target_uid)

    case CalendarEvents.update_event(
           target_uid,
           payload,
           {link.target_integration_id, user_id}
         ) do
      # Google files the event under a hash of `target_uid`; CalDAV keeps
      # `target_uid`. `ProviderEventId` holds the rule.
      :ok ->
        provider_id = ProviderEventId.for_update(target_uid, target_provider(link))

        # An update reports no etag, so the row records none until a later
        # write reports one.
        persist_or_compensate(link, source_event, target_uid, provider_id, nil, user_id)

      {:error, reason} ->
        record_write_failure(link, source_event.uid, :create, reason, final?)
        {:error, reason}
    end
  end

  # The provider event exists from here on; if its row cannot be written, the
  # event goes before the error does. See `delete_orphan/4`.
  defp persist_or_compensate(link, source_event, target_uid, provider_id, created, user_id) do
    attrs = %{
      sync_link_id: link.id,
      source_uid: source_event.uid,
      target_integration_id: link.target_integration_id,
      # Captured at write time: a link re-pointed later leaves this placeholder
      # here. See `CalendarSyncMirrorSchema`.
      target_calendar_id: link.target_calendar_id,
      target_uid: target_uid,
      target_provider_event_id: provider_id,
      target_cache_uid: cache_uid(created),
      # From the write's own response; `nil` for a provider that reports none,
      # which turns the etag-based conflict kinds off for it.
      target_etag: write_etag(created),
      source_updated_at: Map.get(source_event, :provider_updated_at),
      source_etag: Map.get(source_event, :etag),
      last_synced_at: DateTime.utc_now(),
      state: @state_active
    }

    case CalendarSyncMirrorQueries.create(attrs) do
      {:ok, _mirror} ->
        :ok

      {:error, reason} ->
        delete_orphan(
          link,
          target_uid,
          user_id,
          CalendarSyncMirrorSchema.link_calendar_opts(link)
        )

        {:error, reason}
    end
  end

  # A placeholder being withdrawn (`pending_delete`) is not rewritten. An
  # ordinary sync can still enqueue an upsert for its unchanged source, and
  # writing it would resurrect the mapping while the sweep deletes it, the two
  # paths fighting for as long as both run. Discard, not error: nothing is
  # broken, and the teardown's decision outranks a sync that has not noticed.
  defp update_mirror(
         _link,
         %CalendarSyncMirrorSchema{state: @state_pending_delete},
         _source_event,
         _target_uid,
         _user_id,
         _final?
       ),
       do: {:discard, :mirror_pending_delete}

  defp update_mirror(link, mirror, source_event, target_uid, user_id, final?) do
    payload = payload_for(link, source_event, target_uid)

    case CalendarEvents.update_event(target_uid, payload, {link.target_integration_id, user_id}) do
      :ok ->
        # Recorded only once the overwrite has landed: a failed write resolved
        # nothing, and logging first would append a row per retry. The evidence
        # (the cached target state) is untouched by this write.
        ConflictLog.record_overwrite(mirror, source_event)

        provider_id = ProviderEventId.for_update(target_uid, target_provider(link))

        # An update reports no etag, so the baseline is cleared: a stale one
        # would report an edit nobody made.
        mark_row(mirror, %{
          state: @state_active,
          last_synced_at: DateTime.utc_now(),
          target_etag: nil,
          target_provider_event_id: provider_id,
          source_updated_at: Map.get(source_event, :provider_updated_at),
          source_etag: Map.get(source_event, :etag)
        })

        :ok

      # The placeholder is gone, usually deleted by hand. The source still
      # occupies the time, so it is written again: leaving it would keep the
      # slot bookable while the mapping claims it is covered. The deterministic
      # `target_uid` makes the replacement carry the identity the row names.
      {:error, :not_found} ->
        recreate_missing(link, mirror, source_event, target_uid, user_id)

      {:error, reason} ->
        # Marked so the reconcile sweep finds it after Oban gives up.
        mark_row(mirror, %{state: @state_failed})
        record_write_failure(link, mirror.source_uid, :update, reason, final?)
        {:error, reason}
    end
  end

  # The mapping row survives: dropping and re-creating it would lose the state
  # the conflict log compares against, and race the sweep, which reads a
  # missing mapping as "never mirrored".
  defp recreate_missing(link, mirror, source_event, target_uid, user_id) do
    payload = payload_for(link, source_event, target_uid)

    case CalendarEvents.create_event(payload, {link.target_integration_id, user_id}) do
      {:ok, %CreatedEvent{} = created} ->
        # Re-baselined, or the deleted placeholder's etag would read as an edit
        # of the replacement.
        mark_row(mirror, %{
          state: @state_active,
          last_synced_at: DateTime.utc_now(),
          target_etag: write_etag(created),
          target_provider_event_id: CreatedEvent.local_uid(created),
          target_cache_uid: CreatedEvent.cache_uid(created),
          source_updated_at: Map.get(source_event, :provider_updated_at),
          source_etag: Map.get(source_event, :etag)
        })

        :ok

      {:error, reason} ->
        mark_row(mirror, %{state: @state_failed})
        {:error, reason}
    end
  end

  defp delete_mirror(link, mirror, user_id, final?) do
    mirror = consume_delete_race(mirror)

    case CalendarEvents.delete_event(
           mirror.target_uid,
           {link.target_integration_id, user_id},
           CalendarSyncMirrorSchema.target_calendar_opts(mirror, link)
         ) do
      :ok ->
        drop_row(mirror)

      # Already gone; keeping the row would make the sweep retry forever. See
      # the moduledoc's "Deleting".
      {:error, :not_found} ->
        drop_row(mirror)

      {:error, reason} ->
        record_write_failure(link, mirror.source_uid, :delete, reason, final?)
        mark_row(mirror, %{state: @state_pending_delete})
        {:error, reason}
    end
  end

  # Recorded before the provider delete, then the baseline is consumed, so a
  # failed delete's retry finds nothing to compare and one race is one row.
  defp consume_delete_race(mirror) do
    case ConflictLog.record_delete_race(mirror) do
      :recorded -> mark_row(mirror, %{target_etag: ConflictLog.consumed_baseline()})
      :nothing_to_record -> mirror
    end
  end

  defp final_attempt?(opts), do: Keyword.get(opts, :final?, true)

  defp record_write_failure(_link, _source_uid, _operation, _reason, false), do: :ok

  defp record_write_failure(link, source_uid, operation, reason, true),
    do: ConflictLog.record_write_failure(link.id, source_uid, operation, reason)

  # The privacy tier decides the content; the link decides where it lands and
  # its colour.
  defp payload_for(link, source_event, target_uid) do
    source_event
    |> MirrorPayload.build(target_uid, link)
    |> then(&Enum.into(CalendarSyncMirrorSchema.link_calendar_opts(link), &1))
    |> put_colour(link)
  end

  # Only where the target keeps a per-event colour: the CalDAV family would
  # write `COLOR` into the placeholder's iCalendar instead.
  defp put_colour(payload, %CalendarSyncLinkSchema{mirror_colour: colour} = link)
       when is_binary(colour) and colour != "" do
    if Capability.supports?(target_provider(link), :per_event_colour),
      do: Map.put(payload, :colour, colour),
      else: payload
  end

  defp put_colour(payload, _link), do: payload

  # Needed to derive the id an update files under (see `ProviderEventId`).
  # The worker's link has its target preloaded; other callers may not, and a
  # `nil` here would record our UID as Google's id.
  defp target_provider(%CalendarSyncLinkSchema{target_integration: %{provider: provider}}),
    do: provider

  defp target_provider(%CalendarSyncLinkSchema{target_integration_id: id, user_id: user_id}) do
    case CalendarIntegrationQueries.provider_for_owner(id, user_id) do
      {:ok, provider} -> provider
      {:error, :not_found} -> nil
    end
  end

  # The etag a create reported, already de-quoted by the provider layer; one
  # cleaned down to nothing is no baseline at all.
  defp cache_uid(nil), do: nil
  defp cache_uid(%CreatedEvent{} = created), do: CreatedEvent.cache_uid(created)

  defp write_etag(nil), do: nil

  defp write_etag(%CreatedEvent{etag: etag}) do
    case EventProcessor.clean_etag(etag) do
      cleaned when is_binary(cleaned) and cleaned != "" -> cleaned
      _none -> nil
    end
  end

  # Answers the updated row, or the row as it was when the update fails: never
  # an error, since by now the placeholder on the target is already right.
  defp mark_row(mirror, attrs) do
    case CalendarSyncMirrorQueries.update(mirror, attrs) do
      {:ok, updated} ->
        updated

      {:error, changeset} ->
        Logger.warning("Failed to update mirror mapping state",
          sync_link_id: mirror.sync_link_id,
          source_uid: mirror.source_uid,
          reason: LogFormat.reason(changeset.errors)
        )

        mirror
    end
  end

  defp drop_row(mirror) do
    case CalendarSyncMirrorQueries.delete(mirror) do
      {:ok, _deleted} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # The orphan hazard: the provider create succeeded but the mapping insert
  # failed, so the placeholder exists with nothing pointing at it. The retry
  # would find no mapping and create a second one, and Google and Outlook,
  # which assign ids server-side, cannot tell they hold the first. So the event
  # is deleted before the error surfaces. Best-effort and always `:ok`: the
  # caller surfaces the original error, which is the one the retry acts on.
  defp delete_orphan(link, target_uid, user_id, calendar_opts) do
    Logger.warning(
      "Mirror mapping persistence failed after create; deleting orphaned placeholder to keep the retry idempotent",
      sync_link_id: link.id,
      target_integration_id: link.target_integration_id,
      target_uid: target_uid
    )

    case CalendarEvents.delete_event(
           target_uid,
           {link.target_integration_id, user_id},
           calendar_opts
         ) do
      :ok ->
        :ok

      {:error, :not_found} ->
        :ok

      other ->
        Logger.error("Failed to delete orphaned mirror placeholder after persistence failure",
          sync_link_id: link.id,
          target_integration_id: link.target_integration_id,
          target_uid: target_uid,
          result: LogFormat.reason(other)
        )

        :ok
    end
  end
end
