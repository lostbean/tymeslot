defmodule Tymeslot.Integrations.Calendar.CalendarSyncMirrorQueries do
  @moduledoc """
  Data access for `calendar_sync_mirrors`. All `Repo` calls for the mirror
  mappings live here (RepoCallBoundary).

  The engine looks up forwards, by `[sync_link_id, source_uid]`; the calendar
  grid looks up backwards, by `[target_integration_id, target_uid]`. The
  backward lookups answer a `MapSet` because their callers test membership per
  event.
  """
  import Ecto.Query

  alias Tymeslot.Integrations.Calendar.CalendarSyncLinkSchema
  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorSchema
  alias Tymeslot.Integrations.Calendar.SyncLink.ProviderEventId
  alias Tymeslot.Repo

  # Bounds one `IN` list; Postgres takes far more, but a year of occurrences
  # from a busy calendar is thousands of uids and the plan stays predictable.
  @lookup_chunk_size 1_000

  @type write_result ::
          {:ok, CalendarSyncMirrorSchema.t()} | {:error, Ecto.Changeset.t()}

  @doc """
  The mapping this link holds for one source event, if it has mirrored it.
  """
  @spec get_by_link_and_source_uid(integer(), String.t()) ::
          {:ok, CalendarSyncMirrorSchema.t()} | {:error, :not_found}
  def get_by_link_and_source_uid(sync_link_id, source_uid)
      when is_integer(sync_link_id) and is_binary(source_uid) do
    case Repo.get_by(CalendarSyncMirrorSchema,
           sync_link_id: sync_link_id,
           source_uid: source_uid
         ) do
      nil -> {:error, :not_found}
      mirror -> {:ok, mirror}
    end
  end

  def get_by_link_and_source_uid(_sync_link_id, _source_uid), do: {:error, :not_found}

  @doc """
  Every mirror living on the given target integrations, as a set of
  `{integration_id, target_uid}` pairs.

  A bitmap index scan on the target index keeps the rows read proportional to
  the integrations asked for.

  `pending_delete` mirrors are included: their placeholder is still on the
  provider and in the cache, so it still needs hiding.
  """
  @spec mirror_uids_for_integrations([integer()]) :: MapSet.t({integer(), String.t()})
  def mirror_uids_for_integrations([]), do: MapSet.new()

  def mirror_uids_for_integrations(integration_ids) when is_list(integration_ids) do
    CalendarSyncMirrorSchema
    |> where([m], m.target_integration_id in ^integration_ids)
    |> select(
      [m],
      {m.target_integration_id, m.target_uid, m.target_provider_event_id, m.target_cache_uid}
    )
    |> Repo.all()
    |> Enum.flat_map(&identifiers_for/1)
    |> MapSet.new()
  end

  @doc """
  The loop-prevention set for one calendar's inbound sync.

  It answers "is the event I just fetched from this calendar one of ours?",
  which differs from `mirror_uids_for_integrations/1` whenever a placeholder is
  not on the calendar it was written for: `BookingIntegrationResolver` can
  redirect a write for a deauthorised target onto the link's *source*, and a
  target-keyed set would let the source's sync mirror it again.

  So rows are selected by every link naming this calendar at either end. That
  scope keeps one organiser's placeholders from masking another's events.

  Keys are `{integration_id, identifier}` with `integration_id` fixed to the
  calendar being synced, the key `Eligibility.already_a_mirror?/2` tests.
  """
  @spec mirror_uids_for_sync(integer()) :: MapSet.t({integer(), String.t()})
  def mirror_uids_for_sync(integration_id) when is_integer(integration_id) do
    CalendarSyncMirrorSchema
    |> join(:inner, [m], l in CalendarSyncLinkSchema, on: l.id == m.sync_link_id)
    |> where(
      [_m, l],
      l.source_integration_id == ^integration_id or l.target_integration_id == ^integration_id
    )
    |> select([m], {m.target_uid, m.target_provider_event_id, m.target_cache_uid})
    |> Repo.all()
    |> Enum.flat_map(fn {target_uid, provider_event_id, cache_uid} ->
      target_uid
      |> identities(provider_event_id, cache_uid)
      |> Enum.map(&{integration_id, &1})
    end)
    |> MapSet.new()
  end

  defp identifiers_for({integration_id, target_uid, provider_event_id, cache_uid}) do
    target_uid
    |> identities(provider_event_id, cache_uid)
    |> Enum.map(&{integration_id, &1})
  end

  # Every uid the placeholder can be cached under (see
  # `ProviderEventId.cache_identities/3`), plus the provider's own id. The id
  # is what an occurrence of a placeholder *series*, written before mirroring
  # went per occurrence, carries as its `recurring_event_id`; its own uid is
  # `<series uid>_<start>`, which no mirror row names.
  defp identities(target_uid, provider_event_id, cache_uid) do
    target_uid
    |> ProviderEventId.cache_identities(provider_event_id, cache_uid)
    |> then(&if is_binary(provider_event_id), do: [provider_event_id | &1], else: &1)
    |> Enum.uniq()
  end

  @doc """
  The source uids among `source_uids` that any of `sync_link_ids` has a mapping
  for, in whatever state.

  For events beyond the mirroring horizon: one with a placeholder needs a
  withdrawal job, one without needs none. Asked once per batch, chunked
  because a CalDAV fetch can return a year of occurrences.
  """
  @spec mapped_source_uids([integer()], [String.t()]) :: MapSet.t(String.t())
  def mapped_source_uids([], _source_uids), do: MapSet.new()
  def mapped_source_uids(_sync_link_ids, []), do: MapSet.new()

  def mapped_source_uids(sync_link_ids, source_uids)
      when is_list(sync_link_ids) and is_list(source_uids) do
    source_uids
    |> Enum.uniq()
    |> Enum.chunk_every(@lookup_chunk_size)
    |> Enum.flat_map(fn chunk ->
      CalendarSyncMirrorSchema
      |> where([m], m.sync_link_id in ^sync_link_ids and m.source_uid in ^chunk)
      |> select([m], m.source_uid)
      |> distinct(true)
      |> Repo.all()
    end)
    |> MapSet.new()
  end

  @doc """
  Every mapping this link holds, in whatever state.

  The reconcile sweep's half of the diff. `pending_delete` and `failed` rows
  are included: their last write did not land, and the sweep is what retries
  them.
  """
  @spec list_for_link(integer()) :: [CalendarSyncMirrorSchema.t()]
  def list_for_link(sync_link_id) when is_integer(sync_link_id) do
    CalendarSyncMirrorSchema
    |> where([m], m.sync_link_id == ^sync_link_id)
    |> order_by([m], asc: m.id)
    |> Repo.all()
  end

  @doc """
  Moves every mapping this link holds into `pending_delete`, in one statement.

  The first step of a teardown (see `SyncLink.Teardown`). Returns the number of
  rows moved.
  """
  @spec mark_pending_delete_for_link(integer()) :: non_neg_integer()
  def mark_pending_delete_for_link(sync_link_id) when is_integer(sync_link_id) do
    {count, _returned} =
      CalendarSyncMirrorSchema
      |> where([m], m.sync_link_id == ^sync_link_id)
      |> Repo.update_all(
        set: [
          state: CalendarSyncMirrorSchema.state_pending_delete(),
          updated_at: DateTime.utc_now()
        ]
      )

    count
  end

  @doc """
  The mappings a teardown left behind on this link.

  The only work left on a disabled link, so the reconcile worker asks for
  these rather than diffing the link.
  """
  @spec list_pending_delete_for_link(integer()) :: [CalendarSyncMirrorSchema.t()]
  def list_pending_delete_for_link(sync_link_id) when is_integer(sync_link_id) do
    CalendarSyncMirrorSchema
    |> where(
      [m],
      m.sync_link_id == ^sync_link_id and
        m.state == ^CalendarSyncMirrorSchema.state_pending_delete()
    )
    |> order_by([m], asc: m.id)
    |> Repo.all()
  end

  @doc """
  Records a placeholder the engine has just written onto a target.

  Returns the changeset error rather than raising, so the engine can delete
  the provider event it just created (see `SyncLink.Engine`).
  """
  @spec create(map()) :: write_result()
  def create(attrs) do
    %CalendarSyncMirrorSchema{}
    |> CalendarSyncMirrorSchema.changeset(attrs)
    |> Repo.insert()
  end

  @spec update(CalendarSyncMirrorSchema.t(), map()) :: write_result()
  def update(%CalendarSyncMirrorSchema{} = mirror, attrs) do
    mirror
    |> CalendarSyncMirrorSchema.changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Drops the mapping once the provider has confirmed the placeholder is gone.

  Never before the provider delete succeeds: the row is the only record of
  which event to remove.
  """
  @spec delete(CalendarSyncMirrorSchema.t()) :: write_result()
  def delete(%CalendarSyncMirrorSchema{} = mirror), do: Repo.delete(mirror)
end
