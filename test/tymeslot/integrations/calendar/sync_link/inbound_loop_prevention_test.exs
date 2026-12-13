defmodule Tymeslot.Integrations.Calendar.SyncLink.InboundLoopPreventionTest do
  @moduledoc """
  A placeholder is never mirrored again, whichever of the link's calendars it is
  cached on.

  A placeholder normally lands on the link's target, but it can reach the source
  too: when the target has lost its authorisation, a booking-style fallback to
  the organiser's primary calendar would hand the mirror write the source's own
  credentials. The source's inbound sync then reads the placeholder back as a
  fresh event and mirrors it again — on a live calendar, three generations inside
  two minutes. Two things close that: the engine refuses to write for an inactive
  target, and the inbound sync recognises a placeholder on either end of the link.
  """
  use Tymeslot.DataCase, async: false

  @moduletag sync: :global_state
  @moduletag :calendar
  @moduletag :integrations

  import Mox
  import Tymeslot.Factory
  import Tymeslot.SyncLinkTestHelpers

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorQueries
  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorSchema
  alias Tymeslot.Integrations.Calendar.Google.EventMapper
  alias Tymeslot.Integrations.Calendar.SyncLink.Eligibility
  alias Tymeslot.Integrations.Calendar.SyncLink.Engine
  alias Tymeslot.Integrations.Calendar.SyncReconciliation

  setup :verify_on_exit!
  setup :set_mox_from_context

  setup do
    linked_pair()
  end

  # A placeholder as the inbound sync of the given calendar caches it. Timed
  # inside the mirroring horizon, so the only reason to refuse it is that it is
  # a placeholder.
  defp cached_row(integration_id, uid) do
    %{
      calendar_integration_id: integration_id,
      uid: uid,
      start_at: upcoming(~T[09:00:00]),
      end_at: upcoming(~T[10:00:00])
    }
  end

  defp source_event(integration, uid) do
    %{
      uid: uid,
      calendar_integration_id: integration.id,
      summary: "Caíque <> Edgar",
      start_at: upcoming(~T[09:00:00]),
      end_at: upcoming(~T[10:00:00]),
      all_day: false,
      status: "confirmed"
    }
  end

  # Mirrors one real event and answers the `@google.com` uid the placeholder is
  # then cached under, on whichever calendar its sync reads it from.
  defp mirror_real_event(%{user: user, source: source, link: link}) do
    target_uid = Engine.target_uid_for(link.id, "real-event-uid")
    google_id = EventMapper.uuid_to_google_event_id(target_uid)

    expect(Tymeslot.CalendarMock, :create_event, fn _data, _context ->
      oauth_write_response(google_id)
    end)

    assert :ok == Engine.mirror(link, source_event(source, "real-event-uid"), user.id)

    "#{google_id}@google.com"
  end

  # A mirror exists to occupy one specific calendar, so a target that cannot
  # receive it has no substitute — writing anywhere else neither blocks the
  # target nor leaves something the next sync can recognise.
  test "a mirror for an inactive target is refused rather than redirected", %{
    user: user,
    source: source,
    target: target,
    link: link
  } do
    {1, _updated} =
      Repo.update_all(
        from(i in CalendarIntegrationSchema, where: i.id == ^target.id),
        set: [is_active: false, needs_reauth: true]
      )

    insert(:profile, user: user, primary_calendar_integration_id: source.id)

    # No provider call may happen: `verify_on_exit!` fails the test if the
    # engine reaches a client at all.
    result = Engine.mirror(link, source_event(source, "real-event-uid"), user.id)

    assert {:discard, :target_unavailable} == result,
           "mirroring onto an inactive target returned #{inspect(result)}; " <>
             "it must refuse rather than write somewhere else"

    assert 0 == Repo.aggregate(CalendarSyncMirrorSchema, :count),
           "a mirror row was recorded for a write that must not have happened"
  end

  # Keyed to the calendar being synced rather than to the mirror's target,
  # because that is the key `Eligibility.already_a_mirror?/2` tests against and
  # the two must agree. Restricted to the *organiser's own* links so one
  # organiser's placeholders can never mask another's real events.
  test "the sync guard recognises a placeholder found on any of the link's calendars",
       %{source: source, target: target} = ctx do
    cached_uid = mirror_real_event(ctx)

    for integration <- [source, target] do
      mirrors = CalendarSyncMirrorQueries.mirror_uids_for_sync(integration.id)
      event = cached_row(integration.id, cached_uid)

      refute Eligibility.worth_enqueueing?(event, mirrors, MapSet.new()),
             "a placeholder cached on integration #{integration.id} was not recognised"
    end
  end

  # The wiring, not just the query. The inbound sync must ask the link-scoped
  # question: asking the target-scoped one is precisely what let a source-side
  # placeholder through. Exercised through `SyncReconciliation.filter_mirrorable/3`,
  # the seam `enqueue_mirror_write_backs/3` uses, so this pins behaviour rather
  # than the shape of a private function.
  test "the inbound sync drops a placeholder found on the link's source",
       %{source: source, link: link} = ctx do
    placeholder = cached_row(source.id, mirror_real_event(ctx))
    real_event = cached_row(source.id, "an-ordinary-event")

    kept = SyncReconciliation.filter_mirrorable(source.id, [placeholder, real_event], [link.id])

    assert Enum.map(kept, & &1.uid) == ["an-ordinary-event"],
           "the placeholder on the link's source survived the inbound filter " <>
             "and would have been mirrored again"
  end
end
