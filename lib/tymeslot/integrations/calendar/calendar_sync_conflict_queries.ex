defmodule Tymeslot.Integrations.Calendar.CalendarSyncConflictQueries do
  @moduledoc """
  Data access for `calendar_sync_conflicts`. All `Repo` calls for the conflict
  audit live here (RepoCallBoundary).

  The table is an audit: nothing rewrites a row's record or removes one by id.
  The exceptions are stamping `dismissed_at` and `DataRetentionWorker`'s
  `prune_older_than/1`, which names no row.
  """
  import Ecto.Query

  alias Tymeslot.Infrastructure.BatchDeleteQueries
  alias Tymeslot.Integrations.Calendar.CalendarSyncConflictSchema
  alias Tymeslot.Repo

  @default_limit 50

  @doc """
  Records one resolved divergence.

  `:occurred_at` may be omitted; the schema stamps now.
  """
  @spec append(map()) ::
          {:ok, CalendarSyncConflictSchema.t()} | {:error, Ecto.Changeset.t()}
  def append(attrs) do
    %CalendarSyncConflictSchema{}
    |> CalendarSyncConflictSchema.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  The recent history of several links at once, keyed by link id and newest
  first within each.

  The cap is per link, applied in SQL by a window partitioned on
  `sync_link_id`: a plain `LIMIT` would let one busy link fill the allowance,
  and capping in Elixir would load every retained row on each render.

  Links with no history are absent from the map.
  """
  @spec list_for_links([integer()], keyword()) :: %{
          optional(integer()) => [CalendarSyncConflictSchema.t()]
        }
  def list_for_links(sync_link_ids, opts \\ [])

  def list_for_links([], _opts), do: %{}

  def list_for_links(sync_link_ids, opts) when is_list(sync_link_ids) do
    limit = Keyword.get(opts, :limit, @default_limit)

    # Dismissed rows are excluded: the listing backs the count, which must reach
    # zero once cleared.
    ranked =
      CalendarSyncConflictSchema
      |> where([c], c.sync_link_id in ^sync_link_ids and is_nil(c.dismissed_at))
      |> select([c], %{
        id: c.id,
        rank:
          over(row_number(),
            partition_by: c.sync_link_id,
            order_by: [desc: c.occurred_at, desc: c.id]
          )
      })

    # The subquery carries only surviving ids; the join loads whole structs.
    CalendarSyncConflictSchema
    |> join(:inner, [c], r in subquery(ranked), on: r.id == c.id and r.rank <= ^limit)
    |> order_by([c], desc: c.occurred_at, desc: c.id)
    |> Repo.all()
    |> Enum.group_by(& &1.sync_link_id)
  end

  @doc """
  Drops conflicts older than `days`, in bounded batches.

  Cut on `occurred_at`, the column the index and the dashboard order by, so
  the cut matches what an organiser sees.

  A zero, negative, or non-integer window deletes nothing, so a misconfigured
  retention cannot empty the audit.
  """
  @spec prune_older_than(integer()) :: {non_neg_integer(), nil}
  def prune_older_than(days) when is_integer(days) and days > 0 do
    cutoff = DateTime.add(DateTime.utc_now(), -days, :day)

    BatchDeleteQueries.delete_older_than(CalendarSyncConflictSchema, :occurred_at, cutoff)
  end

  def prune_older_than(_days), do: {0, nil}

  @doc """
  Marks every undismissed conflict on these links as seen.

  Takes link ids already checked for ownership by
  `SyncLink.dismiss_conflicts/2`. Already-dismissed rows keep their stamp, so
  it records when a resolution was *first* seen.
  """
  @spec dismiss_for_links([integer()], DateTime.t()) :: {:ok, non_neg_integer()}
  def dismiss_for_links([], _now), do: {:ok, 0}

  def dismiss_for_links(sync_link_ids, now) when is_list(sync_link_ids) do
    {count, _returned} =
      CalendarSyncConflictSchema
      |> where([c], c.sync_link_id in ^sync_link_ids and is_nil(c.dismissed_at))
      |> Repo.update_all(set: [dismissed_at: now, updated_at: now])

    {:ok, count}
  end
end
