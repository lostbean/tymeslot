defmodule Tymeslot.Workers.MirrorOrphanScanWorker do
  @moduledoc """
  Daily scan for mirror placeholders that no mapping row claims.

  Runs `SyncLink.OrphanScan`, which explains how an orphan arises and why it
  is reported rather than repaired.

  ## Why daily, and why per organiser

  An orphan does not decay, so scanning more often buys only load. It runs
  after `CalendarCachePruneWorker` so it does not report identities the prune
  is about to drop. One job per organiser with at least one link, since the
  scan's unit is the user and one slow scan should not delay the rest.

  ## No provider I/O

  The scan only reads the database, so a daily pass is affordable and
  `max_attempts: 1` is enough: there is no partial provider state to finish.
  """
  use Oban.Worker,
    queue: :calendar_integrations,
    max_attempts: 1,
    unique: [period: 3600]

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarSyncLinkQueries
  alias Tymeslot.Integrations.Calendar.SyncLink.OrphanScan

  @impl Oban.Worker
  @spec perform(Oban.Job.t()) :: :ok
  def perform(%Oban.Job{args: %{"user_id" => user_id}}) when is_integer(user_id) do
    OrphanScan.report_for_user(user_id)
    :ok
  end

  # No args means the cron fan-out.
  def perform(%Oban.Job{}) do
    user_ids = CalendarSyncLinkQueries.list_user_ids_with_links()
    scheduled = Enum.count(user_ids, &(insert(&1) == :ok))

    Logger.info("Mirror orphan scan sweep complete",
      users_with_links: length(user_ids),
      users_scheduled: scheduled
    )

    :ok
  end

  defp insert(user_id) do
    case Oban.insert(__MODULE__.new(%{"user_id" => user_id})) do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to enqueue mirror orphan scan",
          user_id: user_id,
          error: LogFormat.reason(reason)
        )

        :error
    end
  end
end
