defmodule Tymeslot.Workers.SyncLinkWriteBackWorker do
  @moduledoc """
  Performs one mirror write: the placeholder for a single source event, on a
  single link's target.

  One job per `{link, source event}` rather than per sync batch, so one failed
  write retries alone and `unique` has something to key on. The engine owns the
  write; this worker owns dispatch, and passes the engine's result through.

  ## Discards

  A discard is the answer only when no number of attempts could succeed:

  - `:link_not_found` — the link was deleted after the job was enqueued.
  - `:link_disabled` — the link is paused and the job is not a withdrawal. A
    `delete` still runs on a disabled link; see `dispatch/4`.
  - `:target_is_read_only` — a subscription feed, which refuses every write.
  - `:source_not_cached` — the source is gone and there is no mapping to
    withdraw.
  - `:not_an_eligible_source` — the event fails `Eligibility.mirror_source?/3`
    and has no placeholder. One that has a placeholder is withdrawn instead.
  - `:source_ended` — see `Eligibility.ended?/2`.
  - `:refused` — the provider rejected the request as written and will again.

  Everything else is an `{:error, reason}` that Oban retries with backoff.

  ## Why the last failed attempt marks the target unhealthy

  A mirror write never fails the sync that triggered it, so a target that
  refuses every write is silent: the busy blocks stop appearing and the first
  sign is a double booking. The health probe is a read and cannot see it. So
  the final failed attempt marks the target through `HealthCheck`, which
  drives the hub badge. Earlier attempts do not: Oban's retries absorb blips.

  ## Eligibility is re-checked here

  A job can sit in the queue while its event becomes a mirror written by the
  link pointing the other way; checking only at enqueue would let it write one,
  which is the loop this feature must be free of. For uniqueness and replace,
  see `enqueue/3`.
  """
  @unique_keys [:sync_link_id, :source_uid]
  @pending_states [:available, :scheduled, :retryable]
  @replace_pending Enum.map(@pending_states, &{&1, [:args]})
  @defer_seconds 30

  use Oban.Worker,
    queue: :calendar_events,
    max_attempts: 5,
    priority: 3,
    unique: [keys: @unique_keys, states: [:executing, :suspended | @pending_states]]

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarSyncLinkQueries
  alias Tymeslot.Integrations.Calendar.CalendarSyncLinkSchema
  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.SyncLink.Capability
  alias Tymeslot.Integrations.Calendar.SyncLink.Eligibility
  alias Tymeslot.Integrations.Calendar.SyncLink.Engine
  alias Tymeslot.Integrations.HealthCheck
  alias Tymeslot.Security.RateLimiter.Helpers, as: RateLimitHelpers
  alias Tymeslot.Workers.Backoff

  @doc """
  How long to wait before retrying a failed write.

  Oban's default spends all five attempts in about eighty seconds. Google
  meters quota per user over a rolling minute, so those retries re-hit the same
  exhausted window. Each retry here clears a full window, and the run spans
  about twenty minutes.
  """
  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: Backoff.ladder(attempt, [60, 150, 360, 720])

  # A snooze clears Google's rolling-minute window, then spreads a backlog over
  # four minutes, well under the per-second write quota.
  @snooze_floor_seconds 60
  @snooze_spread_seconds 240

  # Five writes a second against a documented ceiling of about ten. See
  # `budget_spent?/1` for why it sits below the published limit.
  @writes_per_window 5
  @write_window_ms 1_000

  @typedoc """
  `:upsert` creates or updates, decided by whether a mapping exists when the job
  runs. `:delete` withdraws a placeholder whose source is gone.
  """
  @type operation :: :upsert | :delete

  @doc """
  Enqueues one mirror write, and always answers `:ok`.

  An enqueue failure is logged rather than returned: the callers run after an
  inbound sync has committed, the mirror is merely late, and the reconcile sweep
  writes it on its next pass.

  Jobs are unique on `[:sync_link_id, :source_uid]`, not the operation, over a
  window that includes `:executing`, so two jobs for one placeholder never run
  at once.

  A pending job for the same pair has its args replaced, so it carries the
  latest intent: an edit followed by a delete leaves one job carrying the
  delete. Only pending states are replaced: a bare `replace: [:args]` covers
  every state and would rewrite a running job's args after `perform/1` read
  them, losing the write.

  An enqueue that collides with a running job matches it as the conflict, and
  Oban inserts nothing. So that intent is re-inserted `#{@defer_seconds}`
  seconds out, unique over the pending states only: later deferrals collapse
  onto it, and one writer per placeholder still holds.
  """
  @spec enqueue(integer(), String.t(), operation()) :: :ok
  def enqueue(sync_link_id, source_uid, operation)
      when is_integer(sync_link_id) and is_binary(source_uid) and operation in [:upsert, :delete] do
    args = %{
      "sync_link_id" => sync_link_id,
      "source_uid" => source_uid,
      "operation" => Atom.to_string(operation)
    }

    args
    |> new(replace: @replace_pending)
    |> Oban.insert()
    |> defer_past_executing(args)
    |> log_enqueue_error(sync_link_id, source_uid)
  end

  defp defer_past_executing({:ok, %Oban.Job{conflict?: true, state: "executing"}}, args) do
    args
    |> new(
      unique: [keys: @unique_keys, states: @pending_states],
      replace: @replace_pending,
      schedule_in: @defer_seconds
    )
    |> Oban.insert()
  end

  defp defer_past_executing(result, _args), do: result

  defp log_enqueue_error({:ok, _job}, _sync_link_id, _source_uid), do: :ok

  defp log_enqueue_error({:error, reason}, sync_link_id, source_uid) do
    Logger.warning("Failed to enqueue calendar sync-link write-back",
      sync_link_id: sync_link_id,
      source_uid: source_uid,
      reason: LogFormat.reason(reason)
    )

    :ok
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: args, attempt: attempt, max_attempts: max_attempts}) do
    %{
      "sync_link_id" => sync_link_id,
      "source_uid" => source_uid,
      "operation" => operation
    } = args

    case CalendarSyncLinkQueries.get(sync_link_id) do
      {:ok, link} ->
        final? = attempt >= max_attempts

        link
        |> dispatch(source_uid, operation, final?)
        |> snooze_when_throttled()
        |> surface_exhausted_failure(link, final?)

      {:error, :not_found} ->
        {:discard, :link_not_found}
    end
  end

  # A rate limit means the *account* is over quota, a condition that clears
  # within the minute; spending attempts on it would discard a whole backlog.
  # A snooze costs no attempt. It is jittered because a backlog is refused
  # within a second or two, and a fixed snooze would rebuild the same burst.
  defp snooze_when_throttled({:error, :rate_limited}) do
    {:snooze, @snooze_floor_seconds + :rand.uniform(@snooze_spread_seconds)}
  end

  defp snooze_when_throttled(outcome), do: outcome

  # A refused request fails identically on every retry, and says nothing about
  # the target's health, so it is matched before the exhaustion clause. Only
  # the final attempt of an `{:error, _}` marks the target (see the moduledoc);
  # a discard was never attempted and says nothing either.
  defp surface_exhausted_failure({:error, :refused}, _link, _final?),
    do: {:discard, :refused}

  defp surface_exhausted_failure({:error, _reason} = outcome, link, true) do
    HealthCheck.mark_write_failure(:calendar, link.target_integration_id, link.user_id)
    outcome
  end

  defp surface_exhausted_failure(outcome, _link, _final?), do: outcome

  # A withdrawal runs on a disabled link: a teardown disables the link before
  # deleting, so its `pending_delete` rows must still be finished. See
  # `CalendarSyncLinkQueries.list_due_for_reconcile/1`.
  defp dispatch(
         %CalendarSyncLinkSchema{enabled: false} = link,
         source_uid,
         "delete",
         final?
       ),
       do: run(link, source_uid, "delete", final?)

  # Anything else a paused link is asked to write, it does not.
  defp dispatch(
         %CalendarSyncLinkSchema{enabled: false},
         _source_uid,
         _operation,
         _final?
       ),
       do: {:discard, :link_disabled}

  defp dispatch(%CalendarSyncLinkSchema{} = link, source_uid, operation, final?) do
    cond do
      read_only_target?(link) ->
        {:discard, :target_is_read_only}

      # Asked before the write, so a burst never leaves the machine.
      budget_spent?(link) ->
        {:error, :rate_limited}

      true ->
        run(link, source_uid, operation, final?)
    end
  end

  # A per-account budget for provider writes. Pacing by queue concurrency would
  # throttle the other workers on this queue too; this meters only mirrors.
  #
  # Keyed on the *target integration*, the granularity of Google's per-user
  # quota: two links onto one calendar share a budget, two organisers do not.
  #
  # The ETS window is per-machine, which is exact only because `fly.toml` fixes
  # this app at one machine. A second machine would need a shared backend.
  #
  # Set below Google's ceiling of about ten writes a second: the window only
  # approximates Google's counter and does not count requests in flight.
  defp budget_spent?(%CalendarSyncLinkSchema{target_integration_id: target_id}) do
    match?(
      {:deny, _retry_after},
      RateLimitHelpers.check_rate(
        "calendar_mirror_write:#{target_id}",
        @write_window_ms,
        @writes_per_window
      )
    )
  end

  # `target_integration` is preloaded by `CalendarSyncLinkQueries.get/1`. A
  # target that could not be loaded is treated as read-only: a missing busy
  # block is a smaller failure than an event on a calendar nobody asked for.
  defp read_only_target?(%{target_integration: %{provider: provider}}),
    do: not Capability.supports?(provider, :mirror_target)

  defp read_only_target?(_link), do: true

  # `final?` tells the engine whether a provider failure is terminal and so
  # worth recording; only the worker knows.
  defp run(link, source_uid, "delete", final?),
    do: Engine.unmirror(link, source_uid, link.user_id, final?: final?)

  defp run(link, source_uid, "upsert", final?) do
    case ProviderCalendarEventQueries.get_by_uid(link.source_integration_id, source_uid) do
      {:ok, event} ->
        upsert(link, event, source_uid, final?)

      # The source is gone: withdraw its placeholder if it has one.
      {:error, :not_found} ->
        unmirror_or_discard(link, source_uid, :source_not_cached, final?)
    end
  end

  # An ended source keeps whatever placeholder it has; see `Eligibility.ended?/2`.
  defp upsert(link, event, source_uid, final?) do
    cond do
      Eligibility.ended?(event) ->
        {:discard, :source_ended}

      Eligibility.mirror_source?(event, mirror_set(link)) ->
        Engine.mirror(link, event, link.user_id, final?: final?)

      true ->
        # Ineligible now but possibly mirrored earlier, so the placeholder must
        # stop blocking time.
        unmirror_or_discard(link, source_uid, :not_an_eligible_source, final?)
    end
  end

  defp unmirror_or_discard(link, source_uid, reason, final?) do
    case CalendarSyncMirrorQueries.get_by_link_and_source_uid(link.id, source_uid) do
      {:ok, mirror} -> Engine.unmirror(link, mirror, link.user_id, final?: final?)
      {:error, :not_found} -> {:discard, reason}
    end
  end

  # The same loop-prevention set the source's own sync uses; see
  # `CalendarSyncMirrorQueries.mirror_uids_for_sync/1`.
  defp mirror_set(link),
    do: CalendarSyncMirrorQueries.mirror_uids_for_sync(link.source_integration_id)
end
