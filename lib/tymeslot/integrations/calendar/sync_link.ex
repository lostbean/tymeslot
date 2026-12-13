defmodule Tymeslot.Integrations.Calendar.SyncLink do
  @moduledoc """
  The organiser's cross-calendar mirroring configuration: which calendar's
  events get a placeholder written onto which other calendar, and under what
  privacy tier.

  A sibling of `Tymeslot.Integrations.Calendar` in the shape of
  `Calendar.Appearance`: the context connects and syncs calendars, and this
  owns the relationships between the ones already connected.

  ## Authorisation

  `CalendarSyncLinkQueries` is not user-scoped, so every function here takes
  the acting user's id and verifies ownership first. A link names *two*
  integrations and both are checked before the changeset, so naming a
  stranger's calendar writes nothing and reveals nothing. A failure answers
  `{:error, :not_found}`, not `:forbidden`, so a forged id cannot probe which
  ids exist. `owned_by?/2` is used rather than `get_for_user/2`, which
  decrypts credentials the check does not need.

  ## The target provider

  Two changeset rules depend on the target's provider, which a changeset
  cannot look up, and `CalendarSyncLinkSchema` *skips* them when
  `:target_provider` is absent. This module always supplies it; the ownership
  check already loads it.
  """

  import Ecto.Changeset, only: [apply_changes: 1, force_change: 3]

  alias Ecto.Type
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarSyncConflictQueries
  alias Tymeslot.Integrations.Calendar.CalendarSyncConflictSchema
  alias Tymeslot.Integrations.Calendar.CalendarSyncLinkQueries
  alias Tymeslot.Integrations.Calendar.CalendarSyncLinkSchema
  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorQueries
  alias Tymeslot.Integrations.Calendar.SyncLink.Teardown
  alias Tymeslot.Workers.SyncLinkWriteBackWorker

  @type result ::
          {:ok, CalendarSyncLinkSchema.t()} | {:error, :not_found | Ecto.Changeset.t()}

  # An edit to these moves the placeholders; to these, it changes what they say.
  @repoint_fields [:source_integration_id, :target_integration_id, :target_calendar_id]
  @presentation_fields [:privacy_tier, :generic_label, :mirror_colour]

  @doc """
  Every link the organiser has configured, with both ends preloaded for the
  dashboard to name them.
  """
  @spec list_links(integer()) :: [CalendarSyncLinkSchema.t()]
  def list_links(user_id) when is_integer(user_id),
    do: CalendarSyncLinkQueries.list_for_user(user_id)

  @doc """
  Configures a new mirroring relationship.

  `attrs` carries the two integration ids and the optional presentation
  choices; `user_id` and `target_provider` are supplied here and any value the
  caller passed for them is overwritten, so a form parameter cannot claim
  another organiser's id or a provider its target does not have.
  """
  @spec create_link(integer(), map()) :: result()
  def create_link(user_id, attrs) when is_integer(user_id) do
    source_id = fetch_id(attrs, :source_integration_id)
    target_id = fetch_id(attrs, :target_integration_id)

    with_owned_pair(user_id, source_id, target_id, fn target_provider ->
      attrs
      |> normalise(user_id, source_id, target_id, target_provider)
      |> CalendarSyncLinkQueries.create()
    end)
  end

  @doc """
  Saves a whole grid of source→target cells at once.

  `cells` maps `{source_integration_id, target_integration_id}` to `:active` or
  `:paused` (see `SyncLinkMatrix` for the states). The save is a diff against
  what is stored: new pairs are created, pairs absent from the map are
  deleted, pairs differing only in `enabled` go through `toggle_enabled/3`,
  and unmoved pairs are not touched. Recreating a link would reset its
  settings and withdraw and rewrite every placeholder it has.

  ## Why this is not a transaction

  Every cell is validated (ownership of both ends, no self-link) before any is
  written, so an invalid pair rejects the whole save. Deletion calls providers,
  and a transaction held across provider calls would tie up a pool connection
  for their latency. A provider refusing a withdrawal mid-save leaves a
  partial result, reported as is: removed placeholders cannot be rolled back.
  """
  @spec apply_matrix(integer(), %{{integer(), integer()} => :active | :paused}) ::
          {:ok, %{created: non_neg_integer(), deleted: non_neg_integer()}}
          | {:error, :not_found | :self_link | term()}
  def apply_matrix(user_id, cells) when is_integer(user_id) and is_map(cells) do
    desired = MapSet.new(Map.keys(cells))

    with :ok <- validate_cells(user_id, desired) do
      existing = existing_cells(user_id)

      to_create = for {pair, state} <- cells, not is_map_key(existing, pair), do: {pair, state}
      to_delete = for {pair, link} <- existing, not MapSet.member?(desired, pair), do: link

      to_toggle =
        for {pair, link} <- existing,
            state = Map.get(cells, pair),
            not is_nil(state),
            link.enabled != (state == :active),
            do: {link, state == :active}

      with {:ok, created} <- create_cells(user_id, to_create),
           :ok <- toggle_cells(user_id, to_toggle) do
        delete_cells(user_id, to_delete, created)
      end
    end
  end

  @doc """
  Edits an existing link.

  The target may move, so ownership is re-verified against the target the
  attributes ask for rather than the one already stored, and the provider
  handed to the changeset is that new target's.

  ## Re-pointing withdraws placeholders

  A change to the source, target integration or target calendar would leave
  the placeholders on the old calendar with nothing to remove them, so they
  are withdrawn first through `SyncLink.Teardown`. Teardown reads the link as
  stored, so it runs before the row is written, and must succeed first: a
  refused delete answers `{:error, term()}`, the link keeps its old target,
  and the reconcile sweep finishes the withdrawal so the edit can be saved
  again. An invalid changeset withdraws nothing.

  The new target is refilled by the next reconcile sweep, not here.

  ## Presentation edits rewrite placeholders

  A tier, label or colour change alters what the placeholders say, and neither
  the push path nor the sweep notices that, so each mapping gets an `:upsert`
  rebuilt from the saved link. A paused link is asked to write nothing. A save
  that both re-points and re-labels only re-points; see `apply_edit/3`.
  """
  @spec update_link(integer(), integer() | any(), map()) :: result() | {:error, term()}
  def update_link(user_id, link_id, attrs) when is_integer(user_id) do
    with {:ok, link} <- owned_link(user_id, link_id) do
      source_id = fetch_id(attrs, :source_integration_id) || link.source_integration_id
      target_id = fetch_id(attrs, :target_integration_id) || link.target_integration_id

      with_owned_pair(user_id, source_id, target_id, fn target_provider ->
        link
        |> CalendarSyncLinkQueries.change(
          normalise(attrs, user_id, source_id, target_id, target_provider)
        )
        |> apply_edit(link, user_id)
      end)
    end
  end

  @doc """
  Pauses or resumes one link.

  Pausing leaves the placeholders already written on the target in place. The
  two directions use different changesets; see
  `CalendarSyncLinkSchema.enabled_changeset/2` and
  `CalendarSyncLinkSchema.resume_changeset/2`.
  """
  @spec toggle_enabled(integer(), integer() | any(), boolean()) :: result()
  def toggle_enabled(user_id, link_id, enabled) when is_boolean(enabled) do
    with {:ok, link} <- owned_link(user_id, link_id) do
      link
      |> toggle_changeset(user_id, enabled)
      |> CalendarSyncLinkQueries.update_changeset()
    end
  end

  @doc """
  Removes a link, withdrawing every placeholder it wrote before the row that
  names them goes.

  A placeholder that cannot be withdrawn *keeps the link*, disabled, and the
  error surfaces. See `SyncLink.Teardown` for the order.
  """
  @spec delete_link(integer(), integer() | any()) :: result() | {:error, term()}
  def delete_link(user_id, link_id) when is_integer(user_id) do
    with {:ok, link} <- owned_link(user_id, link_id),
         :ok <- Teardown.tear_down_link(link, user_id) do
      CalendarSyncLinkQueries.delete(link)
    end
  end

  # A pause asks nothing of the target, so it loads nothing.
  defp toggle_changeset(link, _user_id, false),
    do: CalendarSyncLinkSchema.enabled_changeset(link, false)

  # A resume needs the provider the target has *now*. A target that answers
  # nothing hands `nil` to the changeset, which skips the rule; the engine's own
  # provider guard still refuses the write.
  defp toggle_changeset(link, user_id, true) do
    target_provider =
      case CalendarIntegrationQueries.provider_for_owner(link.target_integration_id, user_id) do
        {:ok, provider} -> provider
        {:error, :not_found} -> nil
      end

    CalendarSyncLinkSchema.resume_changeset(link, target_provider)
  end

  # Returned before anything is withdrawn: `Repo.update/1` would give the same
  # error, but only after teardown had emptied the target.
  defp apply_edit(%Ecto.Changeset{valid?: false} = changeset, _link, _user_id),
    do: {:error, changeset}

  # The re-point wins when one save is both: teardown drops every mapping row,
  # and the sweep refills the new target under the presentation just saved.
  defp apply_edit(changeset, link, user_id) do
    if changed?(link, changeset, @repoint_fields) do
      with :ok <- Teardown.tear_down_link(link, user_id) do
        changeset
        |> restore_enabled(link)
        |> CalendarSyncLinkQueries.update_changeset()
      end
    else
      changeset
      |> CalendarSyncLinkQueries.update_changeset()
      |> remirror_when_presentation_changed(link, changeset)
    end
  end

  # After the write: an edit the database refused changes nothing, and the
  # saved struct decides whether a paused link is asked to write.
  defp remirror_when_presentation_changed({:ok, saved}, link, changeset) do
    if saved.enabled and changed?(link, changeset, @presentation_fields) do
      link.id
      |> CalendarSyncMirrorQueries.list_for_link()
      |> Enum.each(&SyncLinkWriteBackWorker.enqueue(link.id, &1.source_uid, :upsert))
    end

    {:ok, saved}
  end

  defp remirror_when_presentation_changed(outcome, _link, _changeset), do: outcome

  defp changed?(link, changeset, fields) do
    applied = apply_changes(changeset)
    Enum.any?(fields, &(Map.fetch!(applied, &1) != Map.fetch!(link, &1)))
  end

  # Teardown disabled the link in the database, but the changeset predates that
  # and carries no `enabled` change, so the row would stay disabled and the
  # sweep would never refill the new target. `force_change/3`, because the
  # changeset's data still holds the old value and `put_change/3` would record
  # no change. Restoring the stored value keeps a deliberately paused link
  # paused.
  defp restore_enabled(changeset, %CalendarSyncLinkSchema{enabled: enabled}),
    do: force_change(changeset, :enabled, enabled)

  # Every id in the grid, collapsed to a set so each calendar is checked once.
  defp validate_cells(user_id, desired) do
    cond do
      Enum.any?(desired, fn {source_id, target_id} -> source_id == target_id end) ->
        {:error, :self_link}

      not all_owned?(user_id, desired) ->
        {:error, :not_found}

      true ->
        :ok
    end
  end

  defp all_owned?(user_id, desired) do
    desired
    |> Enum.flat_map(fn {source_id, target_id} -> [source_id, target_id] end)
    |> MapSet.new()
    |> Enum.all?(&CalendarIntegrationQueries.owned_by?(&1, user_id))
  end

  # Keyed by the pair, carrying the link so a deletion needs no second lookup.
  defp existing_cells(user_id) do
    user_id
    |> CalendarSyncLinkQueries.list_for_user()
    |> Map.new(&{{&1.source_integration_id, &1.target_integration_id}, &1})
  end

  # A new cell can arrive already paused; `enabled` is set on the insert so it
  # is never briefly live.
  defp create_cells(user_id, to_create) do
    Enum.reduce_while(to_create, {:ok, 0}, fn {{source_id, target_id}, state}, {:ok, count} ->
      attrs = %{
        "source_integration_id" => source_id,
        "target_integration_id" => target_id,
        "enabled" => state == :active
      }

      case create_link(user_id, attrs) do
        {:ok, _link} -> {:cont, {:ok, count + 1}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # A toggle is neither created nor deleted, so it is absent from the summary.
  defp toggle_cells(user_id, to_toggle) do
    Enum.reduce_while(to_toggle, :ok, fn {link, enabled?}, :ok ->
      case toggle_enabled(user_id, link.id, enabled?) do
        {:ok, _link} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp delete_cells(user_id, to_delete, created) do
    Enum.reduce_while(to_delete, {:ok, %{created: created, deleted: 0}}, fn link,
                                                                            {:ok, summary} ->
      case delete_link(user_id, link.id) do
        {:ok, _link} -> {:cont, {:ok, %{summary | deleted: summary.deleted + 1}}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # Both ends must belong to the acting user; the target's check also yields
  # the provider the changeset needs.
  defp with_owned_pair(user_id, source_id, target_id, fun) do
    with true <- CalendarIntegrationQueries.owned_by?(source_id, user_id),
         {:ok, target_provider} <-
           CalendarIntegrationQueries.provider_for_owner(target_id, user_id) do
      fun.(target_provider)
    else
      _not_owned -> {:error, :not_found}
    end
  end

  @doc "One link's recent conflicts, newest first, once `user_id` is shown to own it."
  @spec conflicts_for_link(integer(), integer() | any(), keyword()) ::
          {:ok, [CalendarSyncConflictSchema.t()]} | {:error, :not_found}
  def conflicts_for_link(user_id, link_id, opts \\ []) when is_integer(user_id) do
    with {:ok, %{id: id}} <- owned_link(user_id, link_id) do
      {:ok, Map.get(CalendarSyncConflictQueries.list_for_links([id], opts), id, [])}
    end
  end

  @doc """
  Every conflict recorded against this organiser's links, keyed by link id and
  newest first within each. A link that never conflicted is absent.
  """
  @spec recent_conflicts(integer(), keyword()) :: %{
          optional(integer()) => [CalendarSyncConflictSchema.t()]
        }
  def recent_conflicts(user_id, opts \\ []) when is_integer(user_id) do
    user_id
    |> CalendarSyncLinkQueries.link_ids_for_user()
    |> CalendarSyncConflictQueries.list_for_links(opts)
  end

  @doc """
  Marks resolutions as seen: one link's, or every link the organiser owns.

  A single id is intersected with the organiser's own links, so a forged id
  dismisses nothing and answers `{:ok, 0}`, like an already-clear link.
  """
  @spec dismiss_conflicts(integer(), integer() | any() | :all) :: {:ok, non_neg_integer()}
  def dismiss_conflicts(user_id, scope) when is_integer(user_id) do
    user_id
    |> CalendarSyncLinkQueries.link_ids_for_user()
    |> Enum.filter(&(scope == :all or &1 == scope))
    |> CalendarSyncConflictQueries.dismiss_for_links(DateTime.utc_now())
  end

  defp owned_link(user_id, link_id) do
    case CalendarSyncLinkQueries.get(link_id) do
      {:ok, %{user_id: ^user_id} = link} -> {:ok, link}
      {:ok, _someone_elses} -> {:error, :not_found}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  # The fields the caller may not choose. String keys, because Ecto's cast
  # rejects a map mixing string and atom keys.
  defp normalise(attrs, user_id, source_id, target_id, target_provider) do
    attrs
    |> stringify_keys()
    |> Map.merge(%{
      "user_id" => user_id,
      "source_integration_id" => source_id,
      "target_integration_id" => target_id,
      "target_provider" => target_provider
    })
  end

  defp stringify_keys(attrs) do
    Map.new(attrs, fn
      {key, value} when is_atom(key) -> {Atom.to_string(key), value}
      {key, value} -> {key, value}
    end)
  end

  # Anything that does not cast to an integer reaches the ownership check as
  # `nil` and fails there rather than raising.
  defp fetch_id(attrs, key) do
    attrs
    |> Map.get(key, Map.get(attrs, Atom.to_string(key)))
    |> cast_id()
  end

  defp cast_id(id) do
    case Type.cast(:integer, id) do
      {:ok, cast} -> cast
      :error -> nil
    end
  end
end
