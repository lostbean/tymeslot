defmodule Tymeslot.Integrations.Calendar.SyncLink.Eligibility do
  @moduledoc """
  The one question every mirror write is gated on: may this cached event act as
  the *source* of a placeholder on another calendar?

  Every caller asks it here, so the rule cannot drift between call sites.

  ## Why the mirrors table is the authority, not a provider tag

  Two calendars linked both ways would mirror each other's events until a
  quota stopped them, unless a mirror is recognised as a leaf. The rule: a
  cached event whose `{integration_id, uid}` is in the mirror set *is* a
  mirror, and a mirror is never a source.

  The mirrors table is Tymeslot's own bookkeeping, which no inbound sync
  overwrites. The existing provider tag, `created_by_tymeslot`, cannot serve:
  it is also true of every booking, and keying on it would stop bookings from
  being mirrored. A dedicated provider-side tag would also survive a lost
  mirror row, but no provider family carries one.

  ## The scoping rules

  The other refusals keep a wrong placeholder off the target:

  - **Beyond the horizon, or already over.** Each occurrence of a recurring
    series is its own cache row, so an open-ended series is unbounded. Only
    events that end after now and start within `horizon_days/0` are mirrored;
    the reconcile sweep picks up later ones as the horizon reaches them.
  - **Transparent.** The event does not take the owner's time.
  - **Cancelled or declined.** Matches `CalendarEvent.blocking?/1`: what does
    not block availability locally should not block it elsewhere.

  Both `CalendarEvent` structs (the sync path) and cache rows (the worker) are
  accepted, so the hot path converts nothing.

  `worth_enqueueing?/4` is the sync path's narrower gate; see its doc.
  """

  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema

  @typedoc """
  The `{integration_id, uid}` pairs identifying the placeholders Tymeslot has
  written, as returned by `CalendarSyncMirrorQueries.mirror_uids_for_sync/1`.
  """
  @type mirror_set :: MapSet.t({integer(), String.t()})

  @typedoc "Either shape a cached event reaches this module in."
  @type source :: CalendarEvent.t() | ProviderCalendarEventSchema.t()

  # Long enough for the booking windows organisers open, short enough that an
  # open-ended weekly series stays a bounded number of placeholders.
  @horizon_days 90

  @doc """
  Whether this event may act as the source of a mirror.

  `mirrors` is the set of `{integration_id, uid}` pairs known to be
  placeholders. An empty set asserts that no event judged is a mirror, which
  is never a safe default on the sync path.
  """
  @spec mirror_source?(source(), mirror_set(), DateTime.t()) :: boolean()
  def mirror_source?(event, mirrors, now \\ Clock.utc_now()) do
    not already_a_mirror?(event, mirrors) and
      within_horizon?(event, now) and
      not transparent?(event) and
      not off_the_calendar?(event)
  end

  @doc "How many days ahead a source may start and still be mirrored."
  @spec horizon_days() :: pos_integer()
  def horizon_days, do: @horizon_days

  @doc """
  Whether this event ends after `now` and starts no later than
  `horizon_days/0` days from it.
  """
  @spec within_horizon?(source(), DateTime.t()) :: boolean()
  def within_horizon?(event, now \\ Clock.utc_now()) do
    horizon = DateTime.add(now, @horizon_days, :day)

    case bounds(event) do
      {%DateTime{} = starts, %DateTime{} = ends} ->
        DateTime.compare(ends, now) == :gt and DateTime.compare(starts, horizon) != :gt

      _unknown ->
        false
    end
  end

  @doc """
  Whether this event is already over at `now`.

  An ended source is neither mirrored nor withdrawn: its placeholder records
  time that was genuinely busy, and removing it would cost a provider write per
  past event. Callers ask this before `mirror_source?/3`, so an ended event
  keeps its mapping rather than reading as ineligible.

  An event that cannot be placed in time is not ended; `mirror_source?/3`
  refuses it instead.
  """
  @spec ended?(source(), DateTime.t()) :: boolean()
  def ended?(event, now \\ Clock.utc_now()) do
    case bounds(event) do
      {_starts, %DateTime{} = ends} -> DateTime.compare(ends, now) != :gt
      _unknown -> false
    end
  end

  # All-day rows carry dates and leave the timestamps nil, so the dates are
  # read as whole UTC days. A row with neither cannot be placed in time, and a
  # placeholder for it would be written with no timing at all.
  defp bounds(%{start_at: %DateTime{} = starts, end_at: %DateTime{} = ends}), do: {starts, ends}

  defp bounds(%{start_time: %DateTime{} = starts, end_time: %DateTime{} = ends}),
    do: {starts, ends}

  defp bounds(%{start_date: %Date{} = starts} = event) do
    ends = Map.get(event, :end_date) || Date.add(starts, 1)
    {DateTime.new!(starts, ~T[00:00:00]), DateTime.new!(ends, ~T[00:00:00])}
  end

  defp bounds(_event), do: nil

  @doc """
  Whether this event is worth a write-back job at all.

  The sync path's gate, wider than `mirror_source?/3`: an event that stopped
  being eligible (cancelled, transparent, moved past the horizon) may still
  hold a placeholder that must come down, and only the worker knows whether it
  does. Refused here, because no job could act on them:

  - a mirror, since enqueueing one is how the loop starts;
  - an ended event (`ended?/2`);
  - an event beyond the horizon with no mapping. `mapped` is the set of source
    uids any link out of this calendar has a mapping for.
  """
  @spec worth_enqueueing?(source(), mirror_set(), MapSet.t(String.t()), DateTime.t()) ::
          boolean()
  def worth_enqueueing?(event, mirrors, mapped, now \\ Clock.utc_now()) do
    not already_a_mirror?(event, mirrors) and
      not ended?(event, now) and
      (within_horizon?(event, now) or MapSet.member?(mapped, Map.get(event, :uid)))
  end

  @doc """
  Whether this link's target can receive a write at all.

  `BookingIntegrationResolver.resolve/1` falls back to the organiser's
  *primary* calendar when the named integration is inactive. Right for a
  booking, wrong for a mirror: the placeholder would land on the wrong
  calendar, possibly the link's own source, where loop prevention cannot
  recognise it and the next sync mirrors it again. So an inactive target
  refuses the write.

  A link whose target is already loaded is answered from it.
  """
  @spec target_writable?(map(), integer()) :: boolean()
  def target_writable?(%{target_integration: %CalendarIntegrationSchema{} = target}, user_id)
      when is_integer(user_id),
      do: target.user_id == user_id and target.is_active

  def target_writable?(%{target_integration_id: target_id}, user_id)
      when is_integer(target_id) and is_integer(user_id) do
    case Calendar.get_integration(target_id, user_id) do
      {:ok, integration} -> integration.is_active
      _not_found -> false
    end
  end

  # An occurrence of a placeholder series (written before mirroring went per
  # occurrence) is cached as `<series uid>_<start>`, which no mirror row names;
  # it is recognised by the series id it carries as `recurring_event_id`.
  defp already_a_mirror?(%{calendar_integration_id: integration_id, uid: uid} = event, mirrors)
       when is_integer(integration_id) and is_binary(uid) do
    MapSet.member?(mirrors, {integration_id, uid}) or
      occurrence_of_a_mirror?(integration_id, Map.get(event, :recurring_event_id), mirrors)
  end

  # Missing either half of the key, it cannot be shown to be a leaf; treating it
  # as ordinary lets the write proceed and fail loudly rather than silently.
  defp already_a_mirror?(_event, _mirrors), do: false

  defp occurrence_of_a_mirror?(integration_id, series_id, mirrors) when is_binary(series_id),
    do: MapSet.member?(mirrors, {integration_id, series_id})

  defp occurrence_of_a_mirror?(_integration_id, _series_id, _mirrors), do: false

  defp transparent?(%{transparency: transparency}),
    do: transparency in [:transparent, "transparent"]

  defp off_the_calendar?(%{status: status}),
    do: status in [:cancelled, :declined, "cancelled", "declined"]

  defp off_the_calendar?(_event), do: false
end
