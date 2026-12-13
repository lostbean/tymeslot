defmodule Tymeslot.Integrations.Calendar.SyncLink.Teardown do
  @moduledoc """
  Withdraws the placeholders a link has written, in the one order that cannot
  strand them.

  ## Why this cannot be `on_delete: :delete_all`

  A placeholder is an event on a provider, and only the mapping row's
  `target_uid` names it. Cascade the rows away and the busy block stays on the
  calendar forever, indistinguishable from an ordinary one. So the order is:

  1. the link is disabled, so nothing enqueues a fresh write into the
     teardown;
  2. every mapping moves to `pending_delete` in one statement, *before* the
     first provider call, so a crash leaves rows the reconcile sweep resumes;
  3. each placeholder is deleted from the provider;
  4. only then is its row dropped.

  ## Failures

  A failed provider delete leaves its row in `pending_delete` for the sweep,
  and the failure is returned: the callers (link removal, calendar disconnect,
  account deletion) are destructive, and proceeding would destroy the row that
  names the surviving placeholder. One failure does not stop the rest; every
  mirror is attempted and the first failure surfaces. A provider 404 counts as
  gone (see `CalendarSyncMirrorSchema.target_calendar_opts/2`).

  This works from the mapping rows rather than through `Engine.unmirror/3`,
  which looks up by source uid: the source may be gone, or be the calendar
  being disconnected.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarSyncLinkQueries
  alias Tymeslot.Integrations.Calendar.CalendarSyncLinkSchema
  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorQueries
  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorSchema
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents

  @typedoc """
  `:ok` when every placeholder is confirmed gone from its provider. The error
  is the first provider failure encountered; the rows behind it are in
  `pending_delete` and the reconcile sweep will retry them.
  """
  @type result :: :ok | {:error, term()}

  @doc """
  Withdraws every placeholder one link has written, leaving the link row itself
  for the caller to delete.

  The caller decides whether the link goes away or is merely emptied.
  """
  @spec tear_down_link(CalendarSyncLinkSchema.t(), integer()) :: result()
  def tear_down_link(%CalendarSyncLinkSchema{} = link, user_id) when is_integer(user_id) do
    disable(link)
    CalendarSyncMirrorQueries.mark_pending_delete_for_link(link.id)

    link.id
    |> CalendarSyncMirrorQueries.list_for_link()
    |> Enum.reduce(:ok, fn mirror, outcome ->
      first_error(outcome, withdraw(mirror, link, user_id))
    end)
  end

  @doc """
  Withdraws every placeholder an integration is involved in, in both
  directions.

  As a *target* the calendar holds placeholders; as a *source* it caused
  placeholders on calendars that stay connected. Both must go.

  Links are filtered by `user_id`, because the integration id arrives from a
  request and a forged one must not withdraw a stranger's mirrors.
  """
  @spec tear_down_for_integration(integer(), integer()) :: result()
  def tear_down_for_integration(integration_id, user_id)
      when is_integer(integration_id) and is_integer(user_id) do
    integration_id
    |> CalendarSyncLinkQueries.list_for_integration()
    |> Enum.filter(&(&1.user_id == user_id))
    |> tear_down_each(user_id)
  end

  @doc """
  Withdraws every placeholder the organiser's links have written anywhere.

  For account deletion: afterwards there is no access left to remove them, so
  a failure aborts the deletion.
  """
  @spec tear_down_for_user(integer()) :: result()
  def tear_down_for_user(user_id) when is_integer(user_id) do
    user_id
    |> CalendarSyncLinkQueries.list_for_user()
    |> tear_down_each(user_id)
  end

  # Both directions of an integration disconnect can name the same link.
  defp tear_down_each(links, user_id) do
    links
    |> Enum.uniq_by(& &1.id)
    |> Enum.reduce(:ok, fn link, outcome ->
      first_error(outcome, tear_down_link(link, user_id))
    end)
  end

  # Best-effort: refusing to withdraw the placeholders would be worse.
  defp disable(%CalendarSyncLinkSchema{enabled: false}), do: :ok

  defp disable(%CalendarSyncLinkSchema{} = link) do
    case CalendarSyncLinkQueries.update(link, %{"enabled" => false}) do
      {:ok, _updated} ->
        :ok

      {:error, changeset} ->
        Logger.warning("Failed to disable sync link before teardown",
          sync_link_id: link.id,
          reason: LogFormat.reason(changeset.errors)
        )

        :ok
    end
  end

  defp withdraw(%CalendarSyncMirrorSchema{} = mirror, link, user_id) do
    opts = CalendarSyncMirrorSchema.target_calendar_opts(mirror, link)

    case CalendarEvents.delete_event(
           mirror.target_uid,
           {mirror.target_integration_id, user_id},
           opts
         ) do
      :ok ->
        drop(mirror)

      # Already gone.
      {:error, :not_found} ->
        drop(mirror)

      {:error, reason} ->
        Logger.warning("Failed to withdraw mirror placeholder during teardown",
          sync_link_id: link.id,
          target_integration_id: mirror.target_integration_id,
          target_uid: mirror.target_uid,
          reason: LogFormat.reason(reason)
        )

        {:error, reason}
    end
  end

  # A row that fails to drop is still a placeholder removed, so it is left in
  # `pending_delete` for the sweep rather than reported as a failure.
  defp drop(mirror) do
    case CalendarSyncMirrorQueries.delete(mirror) do
      {:ok, _deleted} ->
        :ok

      {:error, changeset} ->
        Logger.warning("Withdrew mirror placeholder but could not drop its mapping row",
          sync_link_id: mirror.sync_link_id,
          target_uid: mirror.target_uid,
          reason: LogFormat.reason(changeset.errors)
        )

        :ok
    end
  end

  defp first_error({:error, _reason} = already, _next), do: already
  defp first_error(:ok, next), do: next
end
