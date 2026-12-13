defmodule Tymeslot.Integrations.Calendar.SyncLink.ConflictLog do
  @moduledoc """
  Decides which divergence the engine is looking at, and records exactly one
  account of it.

  Detection and recording are one decision reached from three paths (update,
  delete, terminal failure); keeping it here stops them classifying the same
  evidence differently. The engine keeps the write.

  ## Why the placeholder's current state comes from the cache

  The placeholder is an ordinary event on the target, so the target's own
  inbound sync has already cached it with its etag. Reading it there costs one
  indexed lookup instead of a provider round trip per event. A direct edit is
  therefore noticed on the pass after the target next syncs, which is fine:
  the source overwrites it either way. The cache row is found through
  `ProviderEventId.cache_identities/3`.

  ## Why absence of evidence is never a conflict

  A missing etag on either side, or a missing cache row, records nothing.
  Providers differ in what they report, and reading "cannot tell" as
  "diverged" would append a row per pass per event. A conflict is logged only
  when two values were compared and found to differ.

  ## The etag-based kinds

  `mirror_edited`, `both_changed` and `delete_race` need a stored
  `target_etag` describing the placeholder as written. A create records the
  etag from its response; an update answers a bare `:ok` and records `nil`.
  So the kinds can fire only between a create and the next rewrite, and only
  where both sides report an etag:

  - **Google** reports an etag on create and in the cache, so all three fire.
  - **Outlook** reports one on write, but its normaliser caches no `etag` and
    no `provider_updated_at`, so the kinds stay off.
  - **The CalDAV family** does not surface the PUT's ETag, so it records `nil`.

  A `nil` baseline turns the kinds off by design: under-reporting is better
  than a log filled with the engine reporting its own writes. `write_failed`
  needs no baseline and fires for every provider.

  Two shortcuts are wrong:

  - **Reading the baseline from the cache.** The cache holds the placeholder
    from *before* our write, so our own change would read as a stranger's edit.
  - **Comparing change timestamps.** The provider stamps `provider_updated_at`
    when it applies our write, necessarily after we stamped the row, so our
    write would read as "changed after our write". `changed_after_write?/2`
    compares *observation* time instead.

  Retired kinds: see `CalendarSyncConflictSchema`.

  ## Why a failed append is swallowed

  Every call sits beside a provider write that already happened or already
  failed. Failing the operation because the audit row failed would retry and
  rewrite a placeholder that is already correct, so the append failure is
  logged and the operation's outcome stands.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalDAV.EventProcessor
  alias Tymeslot.Integrations.Calendar.CalendarSyncConflictQueries
  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorSchema
  alias Tymeslot.Integrations.Calendar.SyncLink.CacheQueries
  alias Tymeslot.Integrations.Calendar.SyncLink.ProviderEventId

  # Written into `target_etag` once a divergence has been logged, so the retry
  # does not log it again. No provider can produce it, and it is not `nil`
  # ("no baseline yet"). Public because the engine stamps it.
  @consumed_baseline "tymeslot:recorded"

  @typedoc "The provider write a terminal failure was attempting."
  @type operation :: :create | :update | :delete

  @doc "The sentinel a recorded divergence leaves in place of a baseline."
  @spec consumed_baseline() :: String.t()
  def consumed_baseline, do: @consumed_baseline

  @doc """
  Records the divergence an about-to-be-overwritten placeholder represents, if
  there is one.

  The source overwrites the placeholder either way. The caller re-stamps the
  baseline right after, so the same divergence cannot be appended twice.
  """
  @spec record_overwrite(CalendarSyncMirrorSchema.t(), map()) :: :ok
  def record_overwrite(%CalendarSyncMirrorSchema{} = mirror, source_event) do
    observed = observed_placeholder(mirror)

    if observed && mirror_edited?(mirror, observed) do
      log_divergence(mirror, source_event, observed)
    else
      :ok
    end
  end

  @doc """
  Records a source deletion that raced an edit to the placeholder.

  The deletion wins regardless; this decides only whether the organiser is
  told their edit was destroyed. Answers whether a row was written, so the
  caller can consume the baseline and a retried delete records nothing more.
  """
  @spec record_delete_race(CalendarSyncMirrorSchema.t()) :: :recorded | :nothing_to_record
  def record_delete_race(%CalendarSyncMirrorSchema{} = mirror) do
    observed = observed_placeholder(mirror)

    if observed && mirror_edited?(mirror, observed) do
      append(mirror, "delete_race", "deletion_won", %{
        "target_etag_written" => mirror.target_etag,
        "target_etag_observed" => observed.etag,
        "target_updated_at" => iso8601(observed.provider_updated_at),
        "last_synced_at" => iso8601(mirror.last_synced_at)
      })

      :recorded
    else
      :nothing_to_record
    end
  end

  @doc """
  Records a provider write that has run out of attempts.

  Called only for the last attempt; see `SyncLink.Engine`.
  """
  @spec record_write_failure(integer(), String.t(), operation(), term()) :: :ok
  def record_write_failure(sync_link_id, source_uid, operation, reason)
      when is_integer(sync_link_id) and is_binary(source_uid) do
    append_attrs(
      %{
        sync_link_id: sync_link_id,
        source_uid: source_uid,
        kind: "write_failed",
        resolution: "skipped",
        detail: %{
          "operation" => Atom.to_string(operation),
          "error" => describe(reason)
        }
      },
      sync_link_id,
      source_uid
    )
  end

  # The placeholder has moved; whether the source moved too decides the name,
  # here and only here, so one divergence is never appended under both.
  defp log_divergence(mirror, source_event, observed) do
    if source_changed?(mirror, source_event) do
      append(
        mirror,
        "both_changed",
        "source_won",
        Map.merge(comparison(mirror, source_event, observed), %{
          "target_etag_written" => mirror.target_etag,
          "target_etag_observed" => observed.etag
        })
      )
    else
      append(mirror, "mirror_edited", "source_won", %{
        "target_etag_written" => mirror.target_etag,
        "target_etag_observed" => observed.etag,
        "target_updated_at" => iso8601(observed.provider_updated_at),
        "last_synced_at" => iso8601(mirror.last_synced_at)
      })
    end
  end

  # The winner is recorded although the source overwrites either way: a newer
  # target means the resolution destroyed the organiser's work.
  defp comparison(mirror, source_event, observed) do
    source_at = Map.get(source_event, :provider_updated_at)
    target_at = observed.provider_updated_at

    base = %{
      "source_updated_at" => iso8601(source_at),
      "target_updated_at" => iso8601(target_at),
      "last_synced_at" => iso8601(mirror.last_synced_at)
    }

    case {source_at, target_at} do
      {%DateTime{}, %DateTime{}} ->
        Map.merge(base, %{
          "compared_by" => "provider_updated_at",
          "winner" => winner(source_at, target_at)
        })

      # Etags say both moved but not which moved last.
      _no_timestamp ->
        Map.merge(base, %{
          "compared_by" => "etag",
          "winner" => "unknown",
          "source_etag_written" => mirror.source_etag,
          "source_etag_observed" => Map.get(source_event, :etag),
          "target_etag_written" => mirror.target_etag,
          "target_etag_observed" => observed.etag
        })
    end
  end

  defp winner(source_at, target_at) do
    case DateTime.compare(source_at, target_at) do
      :lt -> "target"
      _source_at_least_as_new -> "source"
    end
  end

  # The placeholder as the target's own sync last cached it, or `nil` if it has
  # not synced since. All identities are read in one query, and the first in
  # `ProviderEventId.cache_identities/3` order wins.
  defp observed_placeholder(%CalendarSyncMirrorSchema{} = mirror) do
    identities =
      ProviderEventId.cache_identities(
        mirror.target_uid,
        mirror.target_provider_event_id,
        mirror.target_cache_uid
      )

    cached =
      mirror.target_integration_id
      |> CacheQueries.list_by_uids(identities)
      |> Map.new(&{&1.uid, &1})

    Enum.find_value(identities, &Map.get(cached, &1))
  end

  # Both etags must be present to differ, and the observation must postdate our
  # write. A consumed baseline is a divergence already recorded.
  defp mirror_edited?(%{target_etag: @consumed_baseline}, _observed), do: false

  defp mirror_edited?(%{target_etag: written} = mirror, %{etag: observed} = placeholder)
       when is_binary(written) and is_binary(observed),
       do: etags_differ?(written, observed) and changed_after_write?(mirror, placeholder)

  defp mirror_edited?(_mirror, _observed), do: false

  # The two etags arrive in different forms: `OAuthBase.handle_create/2` cleans
  # the written one, while `Google.EventNormaliser` caches Google's quoted
  # form. A raw `!=` would differ for every pair. Both are cleaned here, with
  # the same function `OAuthBase` uses, rather than in the cache: existing
  # cache rows keep the quoted form until their event changes, and other
  # readers of the cache column expect the provider's value.
  defp etags_differ?(written, observed),
    do: EventProcessor.clean_etag(written) != EventProcessor.clean_etag(observed)

  # The cached placeholder is evidence about a state after our write only if it
  # was *fetched* after our write: `synced_at` against the mapping's
  # `updated_at`. An older observation shows the placeholder before our write,
  # so an etag difference is our own write. Without this, every pass until the
  # target re-syncs would rewrite the placeholder, mint a new etag, and log
  # again. `provider_updated_at` cannot stand in (see the moduledoc).
  defp changed_after_write?(%{updated_at: %DateTime{} = written_at}, %{
         synced_at: %DateTime{} = observed_at
       }),
       do: DateTime.compare(observed_at, written_at) == :gt

  # Neither timestamp is normally absent; where one is, the etag is the only
  # signal, and suppressing it would record nothing ever.
  defp changed_after_write?(_mirror, _placeholder), do: true

  # The source moved since the mapping was last written from it. Timestamps
  # first, because they order the two changes; etags only say they differ.
  defp source_changed?(%{source_updated_at: %DateTime{} = mapped}, %{
         provider_updated_at: %DateTime{} = current
       }),
       do: DateTime.compare(current, mapped) == :gt

  defp source_changed?(%{source_etag: mapped}, source_event)
       when is_binary(mapped) do
    case Map.get(source_event, :etag) do
      current when is_binary(current) -> current != mapped
      _no_etag -> false
    end
  end

  defp source_changed?(_mirror, _source_event), do: false

  defp append(%CalendarSyncMirrorSchema{} = mirror, kind, resolution, detail) do
    append_attrs(
      %{
        sync_link_id: mirror.sync_link_id,
        source_uid: mirror.source_uid,
        kind: kind,
        resolution: resolution,
        detail: detail
      },
      mirror.sync_link_id,
      mirror.source_uid
    )
  end

  defp append_attrs(attrs, sync_link_id, source_uid) do
    case CalendarSyncConflictQueries.append(attrs) do
      {:ok, _conflict} ->
        :ok

      {:error, changeset} ->
        Logger.warning("Failed to record calendar sync conflict",
          sync_link_id: sync_link_id,
          source_uid: source_uid,
          kind: Map.get(attrs, :kind),
          reason: LogFormat.reason(changeset.errors)
        )

        :ok
    end
  end

  defp iso8601(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp iso8601(_absent), do: nil

  # `detail` is JSONB, so the reason must be a string; a provider error is as
  # often a tuple as an atom.
  defp describe(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: inspect(reason)
end
