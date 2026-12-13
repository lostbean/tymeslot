defmodule TymeslotWeb.Components.Dashboard.Integrations.Calendar.SyncLinkAccordion do
  @moduledoc """
  The link grid for a phone: one expandable section per source calendar, each
  target a row with its own three-state control.

  A phone shows one grid column at a time, and the row header scrolls away
  with it, so below `sm:` the grid becomes a list: the section header is the
  source, the rows are the targets.

  The control is three segments rather than a cycling button: on touch there
  is no hover to explain the next state, and a mis-tap should not change one.
  `aria-pressed` tells a screen reader which is selected.

  Everything but the markup is shared with `SyncLinkMatrix`: the same
  calendars, cells, `blocked?/1` targets and `cycle_sync_cell` event into
  `SyncLinkStaging`, so the two layouts cannot disagree. Each segment sends the
  state it names; the handler honours the state the browser asks for.
  """
  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Calendar.DisplayHelpers
  alias TymeslotWeb.Components.Dashboard.Integrations.Calendar.SyncLinkMatrix

  attr :calendars, :list, required: true
  attr :effective_cells, :map, required: true
  attr :changed_pairs, :any, required: true
  attr :expanded_sources, :any, required: true
  attr :target, :any, required: true

  @spec sync_link_accordion(map()) :: Phoenix.LiveView.Rendered.t()
  def sync_link_accordion(assigns) do
    ~H"""
    <div class="space-y-2">
      <section
        :for={source <- @calendars}
        id={"sync-source-#{source.id}"}
        class="overflow-hidden rounded-token-lg border border-tymeslot-200 bg-white"
      >
        <%!-- The whole row is the control. A chevron alone is a small target
              for something with a full-width row available to it. --%>
        <button
          type="button"
          id={"sync-source-toggle-#{source.id}"}
          phx-click="toggle_sync_source"
          phx-value-id={source.id}
          phx-target={@target}
          aria-expanded={to_string(expanded?(@expanded_sources, source))}
          aria-controls={"sync-source-targets-#{source.id}"}
          class="flex w-full items-center gap-2 p-3 text-left hover:bg-tymeslot-50"
        >
          <span class={[
            "w-3 flex-none text-token-xs text-tymeslot-400 transition-transform",
            expanded?(@expanded_sources, source) && "rotate-90"
          ]}>
            &#9654;
          </span>

          <span class="min-w-0 flex-1">
            <span class="block truncate text-token-sm font-semibold text-tymeslot-900">
              {DisplayHelpers.integration_name(source)}
            </span>
            <span
              :if={DisplayHelpers.integration_qualifier(source)}
              class="block truncate font-mono text-token-2xs text-tymeslot-500"
            >
              {DisplayHelpers.integration_qualifier(source)}
            </span>
          </span>

          <.tally
            mirroring={count_state(@calendars, @effective_cells, source, :active)}
            paused={count_state(@calendars, @effective_cells, source, :paused)}
          />
        </button>

        <div
          :if={expanded?(@expanded_sources, source)}
          id={"sync-source-targets-#{source.id}"}
          class="border-t border-tymeslot-100 px-3 pb-3"
        >
          <.target_row
            :for={target <- other_calendars(@calendars, source)}
            source={source}
            target={target}
            state={Map.get(@effective_cells, {source.id, target.id})}
            changed?={MapSet.member?(@changed_pairs, {source.id, target.id})}
            target_component={@target}
          />
        </div>
      </section>
    </div>
    """
  end

  # Counted over the *effective* state, so a staged change shows before it is
  # saved. Mirroring and paused are counted apart so a paused link is not
  # reported as active work.
  attr :mirroring, :integer, required: true
  attr :paused, :integer, required: true

  defp tally(assigns) do
    ~H"""
    <span class={[
      "flex-none rounded-token-full border px-2 py-0.5 text-token-2xs font-semibold",
      (@mirroring > 0 && "border-turquoise-200 bg-turquoise-50 text-turquoise-700") ||
        ((@paused > 0 && "border-amber-300 bg-amber-50 text-amber-700") ||
           "border-tymeslot-200 bg-tymeslot-50 text-tymeslot-500")
    ]}>
      {tally_label(@mirroring, @paused)}
    </span>
    """
  end

  attr :source, :map, required: true
  attr :target, :map, required: true
  attr :state, :atom, default: nil
  attr :changed?, :boolean, default: false
  attr :target_component, :any, required: true

  defp target_row(assigns) do
    assigns = assign(assigns, :blocked?, SyncLinkMatrix.blocked?(assigns.target))

    ~H"""
    <div class="border-b border-tymeslot-100 py-3 last:border-b-0">
      <div class="mb-2 min-w-0">
        <span class="block truncate text-token-sm font-semibold text-tymeslot-800">
          {DisplayHelpers.integration_name(@target)}
        </span>
        <span
          :if={DisplayHelpers.integration_qualifier(@target)}
          class="block truncate font-mono text-token-2xs text-tymeslot-500"
        >
          {DisplayHelpers.integration_qualifier(@target)}
        </span>
      </div>

      <%!-- A subscription can send but never receive, so the row says so
            instead of offering three segments that would all be refused. --%>
      <p
        :if={@blocked?}
        class="rounded-token-md border border-dashed border-tymeslot-200 bg-tymeslot-50 p-2 text-center text-token-xs text-tymeslot-500"
      >
        {dgettext(
          "dashboard_integrations",
          "Read-only — this calendar can send, but cannot receive."
        )}
      </p>

      <div
        :if={not @blocked?}
        role="group"
        aria-label={
          dgettext("dashboard_integrations", "Mirror %{source} onto %{target}",
            source: DisplayHelpers.integration_label(@source),
            target: DisplayHelpers.integration_label(@target)
          )
        }
        class={[
          "grid grid-cols-3 overflow-hidden rounded-token-md border-2 border-tymeslot-200 bg-tymeslot-50",
          @changed? && "ring-2 ring-turquoise-400"
        ]}
      >
        <.segment
          :for={choice <- segments()}
          source={@source}
          target={@target}
          choice={choice}
          selected?={effective_state(@state) == choice.state}
          target_component={@target_component}
        />
      </div>
    </div>
    """
  end

  # One segment. `min-h-11` is 44px, the smallest target a thumb hits reliably;
  # the grid's cells are 36px, which is fine for a pointer and not for a hand.
  attr :source, :map, required: true
  attr :target, :map, required: true
  attr :choice, :map, required: true
  attr :selected?, :boolean, required: true
  attr :target_component, :any, required: true

  defp segment(assigns) do
    ~H"""
    <button
      type="button"
      id={"sync-seg-#{@source.id}-#{@target.id}-#{@choice.state}"}
      phx-click="cycle_sync_cell"
      phx-value-source={@source.id}
      phx-value-target={@target.id}
      phx-value-state={@choice.state}
      phx-target={@target_component}
      aria-pressed={to_string(@selected?)}
      class={[
        "min-h-11 border-r border-tymeslot-200 px-1 py-2 text-token-xs font-semibold last:border-r-0",
        (@selected? && @choice.selected_class) || "text-tymeslot-500 hover:bg-white"
      ]}
    >
      {@choice.label}
    </button>
    """
  end

  # The three states a pair can be in, in the order the grid cycles them, so an
  # organiser who has used both layouts meets them in the same order.
  defp segments do
    [
      %{
        state: "off",
        label: dgettext("dashboard_integrations", "Off"),
        selected_class: "bg-tymeslot-500 text-white"
      },
      %{
        state: "active",
        label: dgettext("dashboard_integrations", "Mirror"),
        selected_class: "bg-turquoise-600 text-white"
      },
      %{
        state: "paused",
        label: dgettext("dashboard_integrations", "Pause"),
        selected_class: "bg-amber-500 text-white"
      }
    ]
  end

  # A pair with no link is `nil` in the cell map and `"off"` on a segment: the
  # absence of a link and the choice to have none are the same state, named
  # differently by the two sides.
  defp effective_state(nil), do: "off"
  defp effective_state(state), do: to_string(state)

  defp other_calendars(calendars, source), do: Enum.reject(calendars, &(&1.id == source.id))

  defp count_state(calendars, cells, source, wanted) do
    calendars
    |> other_calendars(source)
    |> Enum.count(&(Map.get(cells, {source.id, &1.id}) == wanted))
  end

  defp expanded?(expanded, source), do: MapSet.member?(expanded, source.id)

  # Both counts, or whichever is non-zero, or "none". Spelled out rather than
  # rendered as bare numbers because the header is the only thing an organiser
  # reads before deciding whether to open a section.
  defp tally_label(0, 0), do: dgettext("dashboard_integrations", "None")

  defp tally_label(mirroring, 0),
    do:
      dngettext(
        "dashboard_integrations",
        "%{count} mirroring",
        "%{count} mirroring",
        mirroring
      )

  defp tally_label(0, paused),
    do: dngettext("dashboard_integrations", "%{count} paused", "%{count} paused", paused)

  defp tally_label(mirroring, paused) do
    dgettext("dashboard_integrations", "%{mirroring} mirroring · %{paused} paused",
      mirroring: mirroring,
      paused: paused
    )
  end
end
