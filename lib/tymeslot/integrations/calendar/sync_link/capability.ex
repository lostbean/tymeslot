defmodule Tymeslot.Integrations.Calendar.SyncLink.Capability do
  @moduledoc """
  What a calendar provider can do when it stands at either end of a sync link.

  Each provider asymmetry mirroring depends on is stated here once, and the
  changeset, worker, engine and dashboard ask.

  `supports?/2` takes the provider as a string or an atom, because
  `calendar_integrations.provider` is a string column and callers hold that
  string. An unrecognised provider answers `false` for every feature: a
  refused link, a hidden picker or an unpainted placeholder is recoverable,
  while a write to an unknown target lands on a calendar nobody asked for.

  ## The table

  | Feature | google | outlook | caldav family | exchange | ics_url |
  | --- | --- | --- | --- | --- | --- |
  | `:mirror_target` | yes | yes | yes | no | no |
  | `:target_calendar_choice` | yes | yes | no | no | no |
  | `:per_event_colour` | yes | no | no | no | no |

  ICS is a read-only feed. Exchange can write, but only addresses an event by
  the item id EWS minted, never by the UID the engine chose: an update would
  miss and recreate a placeholder on every change, and a withdrawal would read
  as "already gone" and strand the busy block. Exchange can still be a source.

  The CalDAV family ignores `:calendar_id` and always writes to the primary
  calendar. Only Google maps a payload's `:colour` to a per-event colour; the
  CalDAV family would write it into the event as `COLOR`.
  """

  alias Tymeslot.Integrations.Calendar.ProviderConfig

  @typedoc """
  One thing a provider may or may not be able to do as the target of a sync
  link.

  - `:mirror_target` — can receive a placeholder write at all.
  - `:target_calendar_choice` — honours a `:calendar_id` in the event payload,
    so the organiser's choice of which calendar to write to means something.
  - `:per_event_colour` — takes the link's colour on the placeholder's write
    payload.
  """
  @type feature ::
          :mirror_target
          | :target_calendar_choice
          | :per_event_colour

  @caldav_providers ProviderConfig.caldav_based_providers()
  @caldav_provider_strings ProviderConfig.caldav_based_provider_strings()

  @doc """
  Whether `provider` supports `feature`.

  Accepts the provider as an atom or a string. Anything unrecognised answers
  `false`.

      iex> alias Tymeslot.Integrations.Calendar.SyncLink.Capability
      iex> Capability.supports?("nextcloud", :mirror_target)
      true
      iex> Capability.supports?("nextcloud", :target_calendar_choice)
      false
      iex> Capability.supports?(:ics_url, :mirror_target)
      false
      iex> Capability.supports?("google", :per_event_colour)
      true
  """
  @spec supports?(String.t() | atom() | any(), feature()) :: boolean()
  def supports?(provider, :mirror_target),
    do:
      known?(provider) and not ProviderConfig.subscription?(provider) and
        not addressed_by_minted_id_only?(provider)

  def supports?(provider, :target_calendar_choice),
    do: supports?(provider, :mirror_target) and not caldav?(provider)

  def supports?(provider, :per_event_colour), do: provider in [:google, "google"]

  # `parse_known/1` rather than `parse/1`: a provider switched off in config
  # must not silently make every existing link to it unwritable.
  #
  # `:demo` backs the shared public demonstration calendar, so it is excluded.
  # `:debug` is not: it implements the full `Provider` behaviour in memory and
  # is the cheapest end-to-end test path, and the registry already keeps it
  # out of production.
  defp known?(provider) do
    case ProviderConfig.parse_known(provider) do
      {:ok, parsed} -> parsed != :demo
      {:error, :unknown} -> false
    end
  end

  # See "The table".
  defp addressed_by_minted_id_only?(provider), do: provider in [:exchange, "exchange"]

  defp caldav?(provider) when is_atom(provider), do: provider in @caldav_providers
  defp caldav?(provider) when is_binary(provider), do: provider in @caldav_provider_strings
  defp caldav?(_provider), do: false
end
