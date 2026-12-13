defmodule Tymeslot.Integrations.Calendar.CalendarSyncLinkQueries do
  @moduledoc """
  Data access for `calendar_sync_links`. All `Repo` calls for the sync-link
  configuration live here (RepoCallBoundary).

  Nothing here is scoped for authorisation, so a LiveView must go through
  `SyncLink`, which checks the acting user owns *both* integrations a link
  names.
  """
  import Ecto.Query

  alias Tymeslot.Integrations.Calendar.CalendarSyncLinkSchema
  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorSchema
  alias Tymeslot.Repo

  @preloads [:source_integration, :target_integration]

  @doc """
  Every link the organiser has configured, oldest first, with both
  integrations preloaded.

  Ordered by id so a toggled link does not jump in the list.
  """
  @spec list_for_user(integer()) :: [CalendarSyncLinkSchema.t()]
  def list_for_user(user_id) when is_integer(user_id) do
    CalendarSyncLinkSchema
    |> where([l], l.user_id == ^user_id)
    |> order_by([l], asc: l.id)
    |> preload(^@preloads)
    |> Repo.all()
  end

  @doc """
  Every enabled link that mirrors *out of* this integration.

  `enabled` is filtered here so "paused means no writes" is enforced where the
  sync path looks for work, not at each place that acts on it.
  """
  @spec list_enabled_for_source(integer()) :: [CalendarSyncLinkSchema.t()]
  def list_enabled_for_source(source_integration_id) when is_integer(source_integration_id) do
    CalendarSyncLinkSchema
    |> where([l], l.source_integration_id == ^source_integration_id and l.enabled == true)
    |> order_by([l], asc: l.id)
    |> Repo.all()
  end

  def list_enabled_for_source(_source_integration_id), do: []

  @doc """
  Every link naming this integration at either end, enabled or not.

  The teardown question. Disconnecting a calendar withdraws the placeholders
  on it *and* those it caused elsewhere, and a paused link's placeholders are
  still on the provider, so this filters on neither direction nor `enabled`.
  """
  @spec list_for_integration(integer()) :: [CalendarSyncLinkSchema.t()]
  def list_for_integration(integration_id) when is_integer(integration_id) do
    CalendarSyncLinkSchema
    |> where(
      [l],
      l.source_integration_id == ^integration_id or l.target_integration_id == ^integration_id
    )
    |> order_by([l], asc: l.id)
    |> Repo.all()
  end

  def list_for_integration(_integration_id), do: []

  @doc """
  Every enabled link whose last reconciliation is older than `max_age_seconds`,
  or which has never been reconciled.

  Filtering on `last_reconciled_at` makes the interval a property of the link,
  not of the cron schedule, so a link reconciled a minute ago is not re-diffed.

  A **disabled** link is included while it holds `pending_delete` mappings.
  `Teardown` disables a link before withdrawing its placeholders, so a refused
  delete leaves a disabled link whose busy blocks are still on a calendar; this
  sweep is the only thing that retries them. An ordinarily paused link has no
  such rows and is skipped.
  """
  @spec list_due_for_reconcile(non_neg_integer()) :: [CalendarSyncLinkSchema.t()]
  def list_due_for_reconcile(max_age_seconds) when is_integer(max_age_seconds) do
    cutoff = DateTime.add(DateTime.utc_now(), -max_age_seconds, :second)

    pending_delete =
      from(m in CalendarSyncMirrorSchema,
        where:
          m.sync_link_id == parent_as(:link).id and
            m.state == ^CalendarSyncMirrorSchema.state_pending_delete()
      )

    from(l in CalendarSyncLinkSchema, as: :link)
    |> where([l], l.enabled == true or exists(subquery(pending_delete)))
    |> where([l], is_nil(l.last_reconciled_at) or l.last_reconciled_at < ^cutoff)
    |> order_by([l], asc: l.id)
    |> Repo.all()
  end

  @doc """
  Every user id that has at least one link configured, ascending.

  The orphan scan works per organiser. Disabled links count: a teardown that
  could not finish is the likeliest to have left an orphan.
  """
  @spec list_user_ids_with_links() :: [integer()]
  def list_user_ids_with_links do
    CalendarSyncLinkSchema
    |> select([l], l.user_id)
    |> distinct(true)
    |> order_by([l], asc: l.user_id)
    |> Repo.all()
  end

  @doc """
  One link by id, with its target integration preloaded. Answers
  `{:error, :not_found}` for a missing row and for a non-integer id.
  """
  @spec get(integer() | any()) :: {:ok, CalendarSyncLinkSchema.t()} | {:error, :not_found}
  def get(id) when is_integer(id) do
    case Repo.get(CalendarSyncLinkSchema, id) do
      nil -> {:error, :not_found}
      link -> {:ok, Repo.preload(link, :target_integration)}
    end
  end

  def get(_id), do: {:error, :not_found}

  @doc """
  Creates a link.

  `attrs` must carry `:target_provider` for the target rules to apply; see
  `CalendarSyncLinkSchema`.
  """
  @spec create(map()) :: {:ok, CalendarSyncLinkSchema.t()} | {:error, Ecto.Changeset.t()}
  def create(attrs) do
    %CalendarSyncLinkSchema{}
    |> CalendarSyncLinkSchema.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Persists a changeset the caller has already built.

  For a focused write that must not re-validate the whole row, such as pausing.
  """
  @spec update_changeset(Ecto.Changeset.t()) ::
          {:ok, CalendarSyncLinkSchema.t()} | {:error, Ecto.Changeset.t()}
  def update_changeset(%Ecto.Changeset{} = changeset), do: Repo.update(changeset)

  @spec update(CalendarSyncLinkSchema.t(), map()) ::
          {:ok, CalendarSyncLinkSchema.t()} | {:error, Ecto.Changeset.t()}
  def update(%CalendarSyncLinkSchema{} = link, attrs) do
    link
    |> CalendarSyncLinkSchema.changeset(attrs)
    |> Repo.update()
  end

  @doc "Records that a reconcile of `link` completed at `at`."
  @spec mark_reconciled(CalendarSyncLinkSchema.t(), DateTime.t()) ::
          {:ok, CalendarSyncLinkSchema.t()} | {:error, Ecto.Changeset.t()}
  def mark_reconciled(%CalendarSyncLinkSchema{} = link, at \\ DateTime.utc_now(:microsecond)) do
    link
    |> CalendarSyncLinkSchema.reconciled_changeset(at)
    |> Repo.update()
  end

  @doc """
  Deletes a link, and with it every mirror mapping and conflict record the
  database cascades away.

  The placeholders on the target are *not* removed; withdraw them first (see
  `SyncLink.Teardown`).
  """
  @spec delete(CalendarSyncLinkSchema.t()) ::
          {:ok, CalendarSyncLinkSchema.t()} | {:error, Ecto.Changeset.t()}
  def delete(%CalendarSyncLinkSchema{} = link), do: Repo.delete(link)

  @doc "An unsaved changeset; `SyncLink.update_link/3` validates it before writing."
  @spec change(CalendarSyncLinkSchema.t(), map()) :: Ecto.Changeset.t()
  def change(%CalendarSyncLinkSchema{} = link, attrs \\ %{}) do
    CalendarSyncLinkSchema.changeset(link, attrs)
  end

  @doc "Every link id belonging to one organiser."
  @spec link_ids_for_user(integer()) :: [integer()]
  def link_ids_for_user(user_id) when is_integer(user_id) do
    CalendarSyncLinkSchema
    |> where([l], l.user_id == ^user_id)
    |> select([l], l.id)
    |> Repo.all()
  end
end
