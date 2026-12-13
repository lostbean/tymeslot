defmodule Tymeslot.Integrations.Calendar.SyncLink.CacheQueries do
  @moduledoc """
  The event-cache reads only sync links ask: which cached events could be
  placeholders, which sources still exist, and which uids a deletion by
  provider id removes.

  Every read over a caller-supplied list is chunked, because those lists grow
  with a calendar rather than with anything bounded, and Postgres refuses a
  query past 65,535 parameters.
  """

  import Ecto.Query, warn: false

  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Repo

  @chunk_size 5_000

  @doc """
  Cached events on the given integrations whose UID carries `prefix`.

  The prefix is escaped before `like/2`, so a caller cannot widen the match.
  """
  @spec list_by_uid_prefix([integer()], String.t()) :: [ProviderCalendarEventSchema.t()]
  def list_by_uid_prefix([], _prefix), do: []

  def list_by_uid_prefix(integration_ids, prefix)
      when is_list(integration_ids) and is_binary(prefix) do
    pattern = escape_like(prefix) <> "%"

    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id in ^integration_ids)
    |> where([e], like(e.uid, ^pattern))
    |> Repo.all()
  end

  @doc """
  Every cached event UID for one integration.
  """
  @spec list_uids_for_integration(integer()) :: [String.t()]
  def list_uids_for_integration(calendar_integration_id)
      when is_integer(calendar_integration_id) do
    calendar_integration_id
    |> on_integration()
    |> select([e], e.uid)
    |> Repo.all()
  end

  @doc """
  The cached events on one integration matching any of the given UIDs, in no
  particular order.
  """
  @spec list_by_uids(integer(), [String.t()]) :: [ProviderCalendarEventSchema.t()]
  def list_by_uids(calendar_integration_id, uids)
      when is_integer(calendar_integration_id) and is_list(uids) do
    chunked(uids, fn chunk ->
      calendar_integration_id
      |> on_integration()
      |> where([e], e.uid in ^chunk)
    end)
  end

  @doc """
  Which of the given UIDs the cache holds for this integration, with no date
  range applied.

  The reconcile sweep asks this apart from its windowed read: a mirror whose
  source sits outside the window is alive, and reading its absence from the
  window as a deletion would tear it down.
  """
  @spec existing_uids(integer(), [String.t()]) :: MapSet.t(String.t())
  def existing_uids(calendar_integration_id, uids)
      when is_integer(calendar_integration_id) and is_list(uids) do
    uids
    |> chunked(fn chunk ->
      calendar_integration_id
      |> on_integration()
      |> where([e], e.uid in ^chunk)
      |> select([e], e.uid)
    end)
    |> MapSet.new()
  end

  @doc """
  The uids of the rows a deletion by provider event id would remove: the rows
  carrying one of `provider_event_ids`, and the occurrences of any series
  master among them.

  A cancelled occurrence and an Outlook removal arrive with no uid, so the
  mirror withdrawal they cause has to read the uid from the cached row before
  `SyncReconciliation.reconcile_deletions/3` deletes it.
  """
  @spec uids_for_provider_event_ids(integer(), [String.t()]) :: [String.t()]
  def uids_for_provider_event_ids(calendar_integration_id, provider_event_ids)
      when is_integer(calendar_integration_id) and is_list(provider_event_ids) do
    chunked(provider_event_ids, fn chunk ->
      calendar_integration_id
      |> on_integration()
      |> where([e], e.provider_event_id in ^chunk or e.recurring_event_id in ^chunk)
      |> select([e], e.uid)
    end)
  end

  defp on_integration(calendar_integration_id),
    do:
      where(
        ProviderCalendarEventSchema,
        [e],
        e.calendar_integration_id == ^calendar_integration_id
      )

  defp chunked(values, query_for) do
    values
    |> Enum.uniq()
    |> Enum.chunk_every(@chunk_size)
    |> Enum.flat_map(&Repo.all(query_for.(&1)))
  end

  defp escape_like(term) do
    String.replace(term, ~r/[\\%_]/, "\\\\\\0")
  end
end
