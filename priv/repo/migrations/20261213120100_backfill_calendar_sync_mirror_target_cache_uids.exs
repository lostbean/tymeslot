defmodule Tymeslot.Repo.Migrations.BackfillCalendarSyncMirrorTargetCacheUids do
  @moduledoc """
  Fills `calendar_sync_mirrors.target_cache_uid` for rows written before the
  column, from the target's cached copy of each placeholder.

  A row takes the uid of the cached event on its target integration that
  matches one of the identities `ProviderEventId.cache_identities/3` derives
  when nothing is recorded, in that order: the provider id with Google's
  `@google.com` domain, the bare provider id, then the same two forms of the
  UID the write was addressed to. A row with no such cached event keeps `nil`
  and goes on deriving them; an Outlook placeholder is one, since Graph's
  `iCalUId` is not among them, and gains its uid on its next create.

  Batched by id, each batch its own transaction, and only rows still `nil`
  are touched, so an interrupted run can be run again. `down/0` changes
  nothing; the column goes with the previous migration's rollback.
  """

  use Ecto.Migration

  # The backfill reads the event cache to fill a column nothing reads yet; it
  # is raw SQL by nature and takes row locks one batch at a time.
  # excellent_migrations:safety-assured-for-this-file raw_sql_executed

  @disable_ddl_transaction true
  @disable_migration_lock true

  @batch 1_000

  def up do
    %{rows: [[max_id]]} = repo().query!("SELECT max(id) FROM calendar_sync_mirrors")
    backfill(0, max_id || 0)
  end

  def down, do: :ok

  defp backfill(after_id, max_id) when after_id >= max_id, do: :ok

  defp backfill(after_id, max_id) do
    repo().query!(
      """
      UPDATE calendar_sync_mirrors AS m
      SET target_cache_uid = found.uid
      FROM (
        SELECT candidate.id, cached.uid
        FROM calendar_sync_mirrors AS candidate
        CROSS JOIN LATERAL (
          SELECT e.uid
          FROM provider_calendar_events AS e
          CROSS JOIN LATERAL (
            VALUES
              (1, candidate.target_provider_event_id || '@google.com'),
              (2, candidate.target_provider_event_id),
              (3, candidate.target_uid || '@google.com'),
              (4, candidate.target_uid)
          ) AS identity(rank, uid)
          WHERE e.calendar_integration_id = candidate.target_integration_id
            AND e.uid = identity.uid
          ORDER BY identity.rank
          LIMIT 1
        ) AS cached
        WHERE candidate.id > $1
          AND candidate.id <= $2
          AND candidate.target_cache_uid IS NULL
      ) AS found
      WHERE m.id = found.id
      """,
      [after_id, after_id + @batch]
    )

    backfill(after_id + @batch, max_id)
  end
end
