defmodule Tymeslot.Integrations.Calendar.SyncLink.OrphanScan do
  @moduledoc """
  Finds placeholders on a target that no mirror row claims.

  ## Why no existing path can answer it

  Teardown, the reconcile sweep and loop prevention are all keyed on the
  mapping row, so a row lost while its placeholder survives is invisible to
  all three. That takes a failed row write plus a failed compensating delete
  (the engine's `delete_orphan/4`), or a row removed outside the application.
  It is also one `Repo.delete` away: a mirror's foreign keys are
  `on_delete: :delete_all`, so deleting a link or integration without
  `SyncLink.Teardown` first drops the rows and leaves the placeholders.

  ## Why it reports and does not repair

  Rebuilding a row means deciding which source a placeholder belonged to, and
  that evidence is what was lost. Acting on a wrong answer writes to someone's
  calendar. Reporting answers whether repair is worth writing at all.

  ## Why candidates are derived forward rather than matched by prefix

  A prefix scan for `tymeslot-mirror-` finds only the CalDAV family. Google
  hashes our UID into its event id and caches `{hash}@google.com`, and the hash
  cannot be reversed. So for each link and each source still cached, the scan
  computes the identities the write would have produced and looks for those.
  A placeholder whose source *and* row are both gone leaves nothing to derive
  from; the prefix scan still catches it for CalDAV.

  Recognition never keys on `created_by_tymeslot`, which is also true of every
  booking: scanning by it would report the organiser's own meetings.
  """

  require Logger

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarSyncLinkQueries
  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorQueries
  alias Tymeslot.Integrations.Calendar.Google.EventMapper
  alias Tymeslot.Integrations.Calendar.SyncLink.CacheQueries
  alias Tymeslot.Integrations.Calendar.SyncLink.Engine

  @typedoc """
  One placeholder nothing claims, with what an operator needs to find it.
  """
  @type orphan :: %{
          target_integration_id: integer(),
          uid: String.t(),
          provider_event_id: String.t() | nil,
          summary: String.t() | nil,
          starts_at: DateTime.t() | Date.t() | nil
        }

  @doc """
  Every unclaimed placeholder across the user's calendar integrations.

  Read-only: it writes no row and calls no provider.
  """
  @spec orphans_for_user(integer()) :: [orphan()]
  def orphans_for_user(user_id) when is_integer(user_id) do
    # Every integration, not only active ones: a placeholder stranded on a
    # disconnected calendar is the case worth reporting. Only ids are read.
    case CalendarIntegrationQueries.list_all_for_user_encrypted(user_id) do
      [] ->
        []

      integrations ->
        integration_ids = Enum.map(integrations, & &1.id)
        claimed = CalendarSyncMirrorQueries.mirror_uids_for_integrations(integration_ids)
        links = CalendarSyncLinkQueries.list_for_user(user_id)

        (derived_candidates(links) ++
           CacheQueries.list_by_uid_prefix(
             integration_ids,
             Engine.uid_prefix()
           ))
        |> Enum.uniq_by(&{&1.calendar_integration_id, &1.uid})
        |> Enum.reject(&claimed?(&1, claimed))
        |> Enum.map(&describe/1)
    end
  end

  # A link's identities are all derived first, so the target is queried once
  # per link rather than once per candidate.
  defp derived_candidates(links) do
    Enum.flat_map(links, fn link ->
      link.source_integration_id
      |> CacheQueries.list_uids_for_integration()
      |> Enum.flat_map(&identities_for(link, &1))
      |> then(&CacheQueries.list_by_uids(link.target_integration_id, &1))
    end)
  end

  # The UID the CalDAV family keeps, the id Google hashes it to, and the
  # iCalUID Google caches.
  defp identities_for(link, source_uid) do
    target_uid = Engine.target_uid_for(link.id, source_uid)
    google_id = EventMapper.uuid_to_google_event_id(target_uid)

    Enum.uniq([target_uid, google_id, google_id <> "@google.com"])
  end

  @doc """
  Logs what `orphans_for_user/1` found, at a level that matches what it means.

  An empty result is logged too, so a scan that found nothing can be told from
  one that did not run.
  """
  @spec report_for_user(integer()) :: [orphan()]
  def report_for_user(user_id) when is_integer(user_id) do
    case orphans_for_user(user_id) do
      [] ->
        Logger.info("Mirror orphan scan found nothing", user_id: user_id)
        []

      orphans ->
        Logger.warning("Mirror orphan scan found unclaimed placeholders",
          user_id: user_id,
          count: length(orphans),
          orphans: Enum.map(orphans, &Map.take(&1, [:target_integration_id, :uid]))
        )

        orphans
    end
  end

  # The cached uid alone: `mirror_uids_for_integrations/1` already expands
  # every identity a row holds.
  defp claimed?(event, claimed) when is_binary(event.uid),
    do: MapSet.member?(claimed, {event.calendar_integration_id, event.uid})

  defp claimed?(_event, _claimed), do: false

  defp describe(event) do
    %{
      target_integration_id: event.calendar_integration_id,
      uid: event.uid,
      provider_event_id: event.provider_event_id,
      summary: event.summary,
      starts_at: event.start_at || event.start_date
    }
  end
end
