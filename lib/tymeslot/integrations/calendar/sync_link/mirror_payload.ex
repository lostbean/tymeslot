defmodule Tymeslot.Integrations.Calendar.SyncLink.MirrorPayload do
  @moduledoc """
  Builds the event payload for a placeholder: when the source event is, under
  whatever the link's privacy tier permits to be said about what it is.

  Every field omitted here is a privacy decision, kept in one place so the
  omissions read as a list: description, location, attendees, conferencing,
  reminders, and the source's colour (the link's own colour is added by the
  engine). `busy_only` is the default tier, so a leak here leaks for
  everyone.

  No tier copies attendees or conferencing, not even `full_passthrough`: on
  Google and Outlook an attendee list makes the provider email those people
  from a calendar they have never heard of.

  ## The three tiers

  The tier decides how much *content* travels; timing, opacity and UID are the
  same at all three.

  | Tier | Content |
  | --- | --- |
  | `busy_only` (default) | the title "Busy", and nothing else |
  | `generic_label` | the link's `generic_label` as the title, and nothing else |
  | `full_passthrough` | title, description and location |

  A blank title renders as "Busy": providers substitute their own wording
  ("(No title)") for an empty one.

  ## Source overrides

  A source marked `private` or `confidential` renders as `busy_only` whatever
  the link says: the marking is about the event, and no per-link setting may
  overrule it. The tier is rewritten before the payload is built, so a real
  title is never put into the map. A transparent source gets no mirror at all,
  but that is `SyncLink.Eligibility`'s decision, not a payload builder's.

  ## Recurrence and all-day events

  Each occurrence is mirrored as its own one-off placeholder, so no recurrence
  rule is copied: it would expand into a whole series on the target.

  All-day rows carry `start_date`/`end_date` and leave `start_at`/`end_at`
  `nil`. Every outbound mapper treats a `%Date{}` start as all-day, so the
  dates are passed as `Date`s; a `nil` start would raise in the mapper.
  `end_time` is passed as the source holds it: the iCal builder already applies
  the exclusive-DTEND rule.

  The source `timezone` travels with the payload so the target shows the block
  in the same wall-clock hours.
  """

  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CalendarSyncLinkSchema
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema

  # Not translated: it is stored on an external calendar, not rendered in a
  # request with a known locale, and a gettext call would vary with whichever
  # process triggered the sync.
  @busy_title "Busy"

  # Atoms from `CalendarEvent`, strings from the cache row.
  @private_visibilities [:private, :confidential, "private", "confidential"]

  @typedoc "Either shape a cached source event reaches this module in."
  @type source :: CalendarEvent.t() | ProviderCalendarEventSchema.t()

  @typedoc "The privacy tiers `CalendarSyncLinkSchema` validates against."
  @type tier :: String.t()

  @doc """
  The payload for one source event on one link, at that link's privacy tier.

  A private or confidential source overrides the tier; see the moduledoc.
  """
  @spec build(source(), String.t(), CalendarSyncLinkSchema.t()) :: map()
  def build(source, target_uid, %CalendarSyncLinkSchema{} = link) when is_binary(target_uid) do
    %{
      uid: target_uid,
      transparency: :opaque,
      status: :confirmed
    }
    |> Map.merge(content(source, effective_tier(source, link), link.generic_label))
    |> Map.merge(timing(source))
    |> Map.put(:timezone, Map.get(source, :timezone))
  end

  defp effective_tier(source, %CalendarSyncLinkSchema{} = link) do
    if private?(source), do: "busy_only", else: link.privacy_tier
  end

  defp private?(%{visibility: visibility}), do: visibility in @private_visibilities
  defp private?(_source), do: false

  # Each clause returns the tier's whole content. Nothing here reads attendees,
  # conferencing, reminders or colour: the guarantee is that the code never
  # touches them, not that it removes them afterwards.

  defp content(_source, "busy_only", _label), do: %{summary: @busy_title}

  defp content(source, "full_passthrough", _label) do
    %{summary: title(Map.get(source, :summary))}
    |> put_present(:description, Map.get(source, :description))
    |> put_present(:location, Map.get(source, :location))
  end

  defp content(_source, "generic_label", label), do: %{summary: title(label)}

  # An unknown tier renders as `busy_only`, the one rendering that cannot leak.
  defp content(_source, _unknown_tier, _label), do: %{summary: @busy_title}

  # See the moduledoc on blank titles.
  defp title(value) when is_binary(value) do
    case String.trim(value) do
      "" -> @busy_title
      trimmed -> trimmed
    end
  end

  defp title(_value), do: @busy_title

  # Absent rather than `nil`: a `nil` sent on update would clear the field on
  # the target.
  defp put_present(payload, _key, nil), do: payload
  defp put_present(payload, _key, ""), do: payload
  defp put_present(payload, key, value), do: Map.put(payload, key, value)

  # See the moduledoc. Matching on the dates, not only the flag, makes a row
  # flagged all-day without dates fail here rather than deep in a mapper.
  defp timing(%{all_day: true, start_date: %Date{} = start_date, end_date: %Date{} = end_date}),
    do: %{all_day: true, start_time: start_date, end_time: end_date}

  defp timing(%{all_day: true, start_date: %Date{} = start_date}),
    do: %{all_day: true, start_time: start_date, end_time: start_date}

  defp timing(source),
    do: %{all_day: false, start_time: source.start_at, end_time: source.end_at}
end
