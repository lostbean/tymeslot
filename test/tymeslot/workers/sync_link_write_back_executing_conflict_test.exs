defmodule Tymeslot.Workers.SyncLinkWriteBackExecutingConflictTest do
  @moduledoc """
  An intent raised while the write-back job for the same placeholder is running.

  ## What Oban actually does, measured rather than assumed

  The worker's uniqueness window includes `:executing`, and the enqueue site's
  `replace` deliberately names only the pending states. Both halves are right on
  their own, and the pairing had a hole nobody had put under test.

  An enqueue arriving mid-run matches the *executing* job as its conflict.
  Oban 2.23's `Basic.resolve_conflict/4` looks the conflicting job's state up in
  the `replace` keyword — `Keyword.get(replace, :executing, [])` — takes no
  fields, and returns the existing row with `conflict?: true`. Observed against
  the real insert path: **one job in the table, args unchanged, nothing
  inserted**. The newer intent is dropped rather than deferred.

  The consequence is a write that lands late: a `delete` dropped this way
  leaves a placeholder for an event the organiser has already deleted until the
  reconcile sweep re-derives it from state.

  The fix re-inserts the intent as its own job, scheduled past the running one,
  under a uniqueness window narrowed to the pending states. These tests pin the
  observable end of that: a second job exists, it is `scheduled` rather than
  `available`, and it carries the intent that was being dropped.

  The narrowing is load-bearing and has its own test: `unique: false` preserves
  the intent and loses the collapsing, so every enqueue arriving mid-run would
  insert its own follow-up.
  """
  use Tymeslot.DataCase, async: false

  @moduletag sync: :global_state
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :sync_links
  @moduletag :workers

  import Ecto.Query
  import Tymeslot.SyncLinkTestHelpers

  alias Tymeslot.Workers.SyncLinkWriteBackWorker

  @worker "Tymeslot.Workers.SyncLinkWriteBackWorker"

  defp write_back_jobs do
    Oban.Job
    |> where([j], j.worker == @worker)
    |> order_by([j], asc: j.id)
    |> Repo.all()
  end

  # The queue picking a job up. Oban's testing mode is `:manual`, so no queue is
  # draining and the transition has to be made rather than waited for — but the
  # row it produces is the row a running job has.
  defp mark_executing(%Oban.Job{id: id}) do
    {1, _updated} =
      Oban.Job
      |> where([j], j.id == ^id)
      |> Repo.update_all(set: [state: "executing", attempted_at: DateTime.utc_now()])

    :ok
  end

  describe "an intent raised while the write-back for the same placeholder runs" do
    setup do: linked_pair()

    test "a delete is inserted as its own job, scheduled past the running one",
         %{link: link} do
      assert :ok = SyncLinkWriteBackWorker.enqueue(link.id, "series-uid", :upsert)
      assert [running] = write_back_jobs()
      assert :ok = mark_executing(running)

      assert :ok = SyncLinkWriteBackWorker.enqueue(link.id, "series-uid", :delete)

      jobs = write_back_jobs()

      assert length(jobs) == 2,
             "the delete was dropped; #{length(jobs)} job(s) exist, states #{inspect(Enum.map(jobs, & &1.state))}"

      assert [still_running, follow_up] = jobs
      assert still_running.id == running.id
      assert still_running.args["operation"] == "upsert"
      assert follow_up.args["operation"] == "delete"

      # The whole reason uniqueness may be bypassed here. An `available`
      # follow-up could be picked up beside the job that is still writing the
      # same placeholder, which is the two-writer race `Engine`'s moduledoc
      # documents and uniqueness exists to prevent.
      assert follow_up.state == "scheduled"
      assert DateTime.compare(follow_up.scheduled_at, DateTime.utc_now()) == :gt
    end

    test "repeated enqueues during one run collapse onto a single deferred job",
         %{link: link} do
      # The reason the follow-up narrows its uniqueness window instead of
      # disabling it: with uniqueness off every enqueue arriving mid-run inserts
      # its own follow-up.
      assert :ok = SyncLinkWriteBackWorker.enqueue(link.id, "series-uid", :upsert)
      assert [running] = write_back_jobs()
      assert :ok = mark_executing(running)

      assert :ok = SyncLinkWriteBackWorker.enqueue(link.id, "series-uid", :upsert)
      assert :ok = SyncLinkWriteBackWorker.enqueue(link.id, "series-uid", :upsert)
      assert :ok = SyncLinkWriteBackWorker.enqueue(link.id, "series-uid", :delete)

      jobs = write_back_jobs()

      assert length(jobs) == 2,
             "expected the running job and exactly one deferred follow-up, got #{length(jobs)}"

      assert [_running, follow_up] = jobs

      # `replace` rewrote the deferred job's args each time, so it carries the
      # last intent rather than the first — the same rule the ordinary path has.
      assert follow_up.args["operation"] == "delete"
    end

    test "a conflict against a pending job still collapses onto it", %{link: link} do
      # The control. `replace` names the pending states, so the intent is
      # carried by rewriting the args and a second job would be wrong — the
      # collapsing behaviour the queue is built on must not have been traded
      # away to fix the executing case.
      assert :ok = SyncLinkWriteBackWorker.enqueue(link.id, "series-uid", :upsert)
      assert :ok = SyncLinkWriteBackWorker.enqueue(link.id, "series-uid", :delete)

      assert [only] = write_back_jobs()
      assert only.state == "available"
      assert only.args["operation"] == "delete"
    end
  end

  describe "one source event on three links" do
    setup do
      ctx = linked_pair()
      {_target_b, link_b} = extra_target_link(ctx)
      {_target_c, link_c} = extra_target_link(ctx)

      Map.merge(ctx, %{link_b: link_b, link_c: link_c})
    end

    test "each link gets its own job", %{link: link_a, link_b: link_b, link_c: link_c} do
      # Uniqueness is keyed on `[:sync_link_id, :source_uid]`, so three links
      # mirroring one source event are three separate keys and three jobs.
      assert :ok = SyncLinkWriteBackWorker.enqueue(link_a.id, "shared-uid", :upsert)
      assert :ok = SyncLinkWriteBackWorker.enqueue(link_b.id, "shared-uid", :upsert)
      assert :ok = SyncLinkWriteBackWorker.enqueue(link_c.id, "shared-uid", :upsert)

      jobs = write_back_jobs()
      assert length(jobs) == 3, "expected one job per link, got #{length(jobs)}"
    end

    test "a delete on one link leaves the other two upserting",
         %{link: link_a, link_b: link_b, link_c: link_c} do
      assert :ok = SyncLinkWriteBackWorker.enqueue(link_a.id, "shared-uid", :upsert)
      assert :ok = SyncLinkWriteBackWorker.enqueue(link_b.id, "shared-uid", :upsert)
      assert :ok = SyncLinkWriteBackWorker.enqueue(link_c.id, "shared-uid", :upsert)

      assert :ok = SyncLinkWriteBackWorker.enqueue(link_b.id, "shared-uid", :delete)

      by_link = Map.new(write_back_jobs(), &{&1.args["sync_link_id"], &1.args["operation"]})

      assert by_link == %{
               link_a.id => "upsert",
               link_b.id => "delete",
               link_c.id => "upsert"
             }
    end
  end
end
