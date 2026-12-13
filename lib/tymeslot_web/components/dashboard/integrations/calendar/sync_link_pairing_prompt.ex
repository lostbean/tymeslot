defmodule TymeslotWeb.Components.Dashboard.Integrations.Calendar.SyncLinkPairingPrompt do
  @moduledoc """
  The prompt shown when the organiser has fewer than two calendars a link can
  name.

  The grid needs two *usable* calendars. A calendar is unusable either because
  it was never connected or because its authorisation lapsed and it was
  deactivated. A count cannot tell those apart, so the prompt names the
  calendars that need reconnecting rather than asking for a new one.
  """
  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Calendar.DisplayHelpers

  @doc """
  Renders nothing when a link can already be made.
  """
  attr :integrations, :list, required: true

  @spec sync_link_pairing_prompt(map()) :: Phoenix.LiveView.Rendered.t()
  def sync_link_pairing_prompt(assigns) do
    assigns =
      assign(assigns,
        usable: Enum.count(assigns.integrations, & &1.is_active),
        reconnectable: reconnectable(assigns.integrations)
      )

    ~H"""
    <div :if={@usable < 2}>
      <.info_box :if={@reconnectable != []} variant={:warning}>
        {dngettext(
          "dashboard_integrations",
          "%{names} needs reconnecting before it can mirror. Reconnect it under Calendars.",
          "%{names} need reconnecting before they can mirror. Reconnect them under Calendars.",
          length(@reconnectable),
          names: Enum.join(@reconnectable, ", ")
        )}
      </.info_box>

      <.info_box :if={@reconnectable == []} variant={:info}>
        {dgettext(
          "dashboard_integrations",
          "Connect a second calendar before setting up mirroring."
        )}
      </.info_box>
    </div>
    """
  end

  # Calendars the organiser already has, which the grid cannot use until they
  # are reconnected. Named rather than counted: "Work Google needs reconnecting"
  # is actionable where "a calendar is unavailable" is not, and the organiser is
  # usually looking at more than one.
  defp reconnectable(integrations) do
    for integration <- integrations,
        not integration.is_active,
        do: DisplayHelpers.integration_label(integration)
  end
end
