defmodule Tymeslot.Workers.SyncLinkReconcileSweepWorker do
  @moduledoc """
  Fans out one `SyncLinkReconcileWorker` per link that is due for a re-diff.

  Separate from `FallbackSyncSweepWorker`, which pulls provider state into the
  cache: merging them would make mirroring wait on every calendar fetch, and
  put mirror failures inside the job that keeps the cache current. Its cron
  slots sit off the other sweeps' so their fan-outs do not share a provider
  quota window.

  ## No provider I/O

  The sweep only decides what is due from `last_reconciled_at`; the per-link
  jobs do the work, so a down target cannot slow it. `max_attempts: 1`, since
  the next cron run follows and retrying a fan-out could double-enqueue.

  ## Batching

  Jobs go out in batches staggered through `scheduled_at` rather than a sleep,
  so the sweep does not hold its queue slot. An organiser's links all come due
  together and write to the same provider accounts.

  The uniqueness period and the due interval sit just under the 30-minute cron
  interval: at a full 1800, a cron insert a moment early would be swallowed by
  uniqueness, and a sweep a few seconds late would find every link one tick
  short. Either skips a round.
  """
  @reconcile_interval_seconds 1_740

  use Oban.Worker,
    queue: :calendar_integrations,
    max_attempts: 1,
    unique: [period: @reconcile_interval_seconds]

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarSyncLinkQueries
  alias Tymeslot.Workers.SyncLinkReconcileWorker

  @batch_size 50
  @batch_stagger_seconds 1

  @impl Oban.Worker
  @spec perform(Oban.Job.t()) :: :ok
  def perform(%Oban.Job{}) do
    due = CalendarSyncLinkQueries.list_due_for_reconcile(@reconcile_interval_seconds)
    {scheduled, conflicts} = enqueue_batched(due)

    Logger.info("SyncLinkReconcileSweep complete",
      links_due: length(due),
      links_scheduled: scheduled,
      links_conflicted: conflicts
    )

    :ok
  end

  defp enqueue_batched(links) do
    now = DateTime.utc_now()

    links
    |> Enum.chunk_every(@batch_size)
    |> Enum.with_index()
    |> Enum.reduce({0, 0}, fn {batch, batch_index}, {scheduled, conflicts} ->
      {batch_scheduled, batch_conflicts} = enqueue_batch(batch, batch_index, now)
      {scheduled + batch_scheduled, conflicts + batch_conflicts}
    end)
  end

  defp enqueue_batch(batch, batch_index, now) do
    Enum.reduce(batch, {0, 0}, fn link, {scheduled, conflicts} ->
      case insert(link, batch_index, now) do
        :ok -> {scheduled + 1, conflicts}
        :conflict -> {scheduled, conflicts + 1}
        :error -> {scheduled, conflicts}
      end
    end)
  end

  defp insert(link, batch_index, now) do
    args = %{"sync_link_id" => link.id}

    case Oban.insert(SyncLinkReconcileWorker.new(args, stagger(batch_index, now))) do
      # A reconcile still queued or running from the previous sweep swallows
      # this one; it produces the same diff.
      {:ok, %Oban.Job{conflict?: true}} ->
        :conflict

      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to enqueue sync-link reconcile job",
          sync_link_id: link.id,
          error: LogFormat.reason(reason)
        )

        :error
    end
  end

  defp stagger(0, _now), do: []

  defp stagger(batch_index, now),
    do: [scheduled_at: DateTime.add(now, batch_index * @batch_stagger_seconds, :second)]
end
