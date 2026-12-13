defmodule Tymeslot.Repo.Migrations.AddTargetCacheUidToCalendarSyncMirrors do
  use Ecto.Migration

  # The uid the target's own sync caches a placeholder under, recorded from
  # the create's answer. Outlook caches under the Graph `iCalUId`, which cannot
  # be derived from the event id or the UID we wrote, so loop prevention and
  # the conflict log could not find an Outlook placeholder in the cache.
  # Nullable: a row with none falls back to the derived identities.
  def change do
    alter table(:calendar_sync_mirrors) do
      add(:target_cache_uid, :string)
    end
  end
end
