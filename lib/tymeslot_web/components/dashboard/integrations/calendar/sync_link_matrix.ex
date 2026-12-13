defmodule TymeslotWeb.Components.Dashboard.Integrations.Calendar.SyncLinkMatrix do
  @moduledoc """
  The link grid: every ordered pair of the organiser's calendars as one table
  of cells, staged as they are clicked and written in a single submit. It only
  draws; the form's `phx-submit` targets the parent, which owns the rate limit
  and the write.

  ## The three states a cell carries

  A cell is a button that cycles, because it records three values. `:active`
  mirrors. `:paused` keeps the link (tier, label, target calendar) and writes
  nothing until resumed. Absent means no link; clearing a cell to absent
  deletes it.

  Pause sits before absent in the cycle because a withdrawn placeholder cannot
  be recovered: the busy blocks look like ordinary events, so the organiser
  could not see what a misclick removed.

  ## Staging

  A click edits `staged_cells` on the parent; nothing reaches a calendar until
  save. One save is one rate-limit charge and one `apply_matrix/2`, so changes
  decided together are applied together. Each cell draws from what is staged if
  the organiser touched it, and from what is stored otherwise.

  ## The two ways a cell can be unavailable

  A cell on the **diagonal** has no control: the
  `calendar_sync_links_no_self_link` constraint makes it not an option, and a
  disabled control would imply something the organiser might unlock.

  A cell in a **read-only column** is a disabled button with a title saying
  why: the organiser sees the calendar is known and simply cannot receive.

  ## Header labels

  Labels are stacked, name over account, not rotated: rotated text is hard to
  read and breaks screen-reader order. The account line matters because two
  Google calendars can share a name.
  """
  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Calendar.DisplayHelpers
  alias Tymeslot.Integrations.Calendar.SyncLink.Capability
  alias TymeslotWeb.Components.Dashboard.Integrations.Calendar.SyncLinkAccordion
  alias TymeslotWeb.Components.Dashboard.Integrations.Calendar.SyncLinkStaging

  attr :integrations, :list, required: true
  attr :links, :list, required: true
  attr :staged_cells, :map, default: %{}
  attr :expanded_sources, :any, required: true
  attr :error, :string, default: nil
  attr :target, :any, required: true

  @spec sync_link_matrix(map()) :: Phoenix.LiveView.Rendered.t()
  def sync_link_matrix(assigns) do
    stored = SyncLinkStaging.stored_cells(assigns.links)
    staged = assigns.staged_cells

    assigns =
      assigns
      |> assign(:calendars, grid_calendars(assigns.integrations))
      |> assign(:stored_cells, stored)
      |> assign(:effective_cells, Map.merge(stored, staged))
      |> assign(:changed_pairs, SyncLinkStaging.changed_pairs(stored, staged))

    ~H"""
    <%!-- Two calendars is the smallest grid with a single off-diagonal cell.
          Below that it would render one row, one column and nothing to click,
          which reads as broken rather than as empty. --%>
    <section :if={length(@calendars) >= 2} class="space-y-4">
      <%!-- Two headings, one per layout. The grid's names its axes, which is
            the only way to read a matrix; the accordion has no axes, so
            repeating "each row … each column" there would describe something
            not on screen. Each is hidden with the layout it belongs to. --%>
      <div>
        <h2 class="text-token-lg font-bold text-tymeslot-900">
          {dgettext("dashboard_integrations", "Links")}
        </h2>
        <p class="hidden text-token-sm text-tymeslot-600 sm:block">
          {dgettext(
            "dashboard_integrations",
            "The calendar in each row sends its events to the calendar in each column. Click a cell to mirror, click again to pause, and once more to remove the link."
          )}
        </p>
        <p class="text-token-sm text-tymeslot-600 sm:hidden">
          {dgettext(
            "dashboard_integrations",
            "Open a calendar to choose where its events are mirrored."
          )}
        </p>
      </div>

      <p :if={@error} class="text-token-sm font-semibold text-red-700" role="alert">
        {@error}
      </p>

      <.form
        for={%{}}
        id="sync-link-matrix-form"
        novalidate
        phx-submit="save_sync_link_matrix"
        phx-target={@target}
        class="space-y-4"
      >
        <%!-- `w-auto`, not `w-full`. A table told to fill the page spreads two
              columns across the whole viewport and the grid stops reading as a
              grid: the cells end up marooned, far from the labels that give
              them meaning. Sizing to content keeps rows and columns adjacent
              however few calendars there are. --%>
        <%!-- Below `sm:` the matrix becomes a list. A grid needs both axes on
              screen and a phone has room for one: at 375px the row header plus
              a single 132px column already fills the viewport, so the
              organiser scrolls sideways past one cell at a time while the
              header naming the row scrolls away with it. --%>
        <div class="sm:hidden">
          <SyncLinkAccordion.sync_link_accordion
            calendars={@calendars}
            effective_cells={@effective_cells}
            changed_pairs={@changed_pairs}
            expanded_sources={@expanded_sources}
            target={@target}
          />
        </div>

        <div class="hidden overflow-x-auto pb-2 sm:block">
          <table class="w-auto border-collapse text-token-sm">
            <thead>
              <tr>
                <%!-- The corner cell. `sr-only` text rather than an empty
                      header, so the table still announces what its axes mean. --%>
                <th class="p-1 text-left align-bottom">
                  <span class="sr-only">
                    {dgettext("dashboard_integrations", "Mirror from")}
                  </span>
                </th>
                <th
                  :for={target <- @calendars}
                  scope="col"
                  class="w-32 max-w-32 p-1 align-bottom"
                >
                  <div class="flex flex-col items-center gap-0.5 text-center">
                    <span class="max-w-full truncate text-token-xs font-semibold text-tymeslot-800">
                      {DisplayHelpers.integration_name(target)}
                    </span>
                    <.tooltip
                      :if={DisplayHelpers.integration_qualifier(target)}
                      text={DisplayHelpers.integration_qualifier(target)}
                    >
                      <span class="block max-w-full truncate font-mono text-token-2xs text-tymeslot-500">
                        {DisplayHelpers.integration_qualifier(target)}
                      </span>
                    </.tooltip>
                  </div>
                </th>
              </tr>
            </thead>
            <tbody>
              <tr :for={source <- @calendars} class="border-t border-tymeslot-100">
                <%!-- Row labels stay horizontal and are not truncated: they sit
                      in the one column that can afford the width. --%>
                <th
                  scope="row"
                  class="whitespace-nowrap py-1 pr-4 text-left font-normal"
                >
                  <span class="block text-token-xs font-semibold text-tymeslot-800">
                    {DisplayHelpers.integration_name(source)}
                  </span>
                  <span
                    :if={DisplayHelpers.integration_qualifier(source)}
                    class="block font-mono text-token-2xs text-tymeslot-500"
                  >
                    {DisplayHelpers.integration_qualifier(source)}
                  </span>
                </th>
                <td
                  :for={target <- @calendars}
                  class={[
                    "w-32 p-1 text-center",
                    source.id == target.id && "bg-tymeslot-50"
                  ]}
                >
                  <%!-- The diagonal carries no control at all: a calendar
                        mirroring onto itself is refused by a check constraint,
                        so there is nothing to offer. The shaded cell and dash
                        keep the grid readable as a grid — without an anchor on
                        the diagonal the eye loses which row it is on. --%>
                  <.tooltip
                    :if={source.id == target.id}
                    text={dgettext("dashboard_integrations", "A calendar cannot mirror onto itself.")}
                  >
                    <span
                      class="select-none text-tymeslot-300"
                      aria-label={
                        dgettext("dashboard_integrations", "A calendar cannot mirror onto itself.")
                      }
                    >
                      &mdash;
                    </span>
                  </.tooltip>
                  <.cell_button
                    :if={source.id != target.id}
                    source={source}
                    target={target}
                    state={Map.get(@effective_cells, {source.id, target.id})}
                    changed?={MapSet.member?(@changed_pairs, {source.id, target.id})}
                    target_component={@target}
                  />
                </td>
              </tr>
            </tbody>
          </table>
        </div>

        <%!-- Ordinary flow, not `position: sticky`.
              Sticky was tried and is wrong here: the dashboard scrolls an inner
              container rather than the document, so `bottom-0` resolves against
              this form — 449px tall around a 371px accordion — and the bar
              pinned *above* the sections it belongs under, painting over them.
              A bar that hides the controls it saves is worse than one the
              organiser has to scroll to.

              What made it seem necessary was the accordion's length, and that
              is bounded: one section per calendar, collapsed by default, so the
              footer is a short scroll away rather than a long one. --%>
        <div class="flex flex-wrap items-center justify-between gap-3 border-t border-tymeslot-100 pt-4">
          <%!-- Hidden with the grid it explains: the accordion labels its own
                segments in words, so the legend would be a key to a colour
                scheme that is not on screen. --%>
          <div class="hidden flex-wrap items-center gap-4 text-token-xs text-tymeslot-500 sm:flex">
            <span class="inline-flex items-center gap-1.5">
              <span class="h-3.5 w-5 rounded-token-sm border-2 border-turquoise-600 bg-turquoise-50" />
              {dgettext("dashboard_integrations", "Mirroring")}
            </span>
            <span class="inline-flex items-center gap-1.5">
              <span class="h-3.5 w-5 rounded-token-sm border-2 border-amber-300 bg-amber-50" />
              {dgettext("dashboard_integrations", "Paused")}
            </span>
            <span class="inline-flex items-center gap-1.5">
              <span class="h-3.5 w-5 rounded-token-sm border-2 border-tymeslot-200 bg-white" />
              {dgettext("dashboard_integrations", "Not linked")}
            </span>
            <span class="inline-flex items-center gap-1.5">
              <span class="h-3.5 w-5 rounded-token-sm border-2 border-dashed border-tymeslot-200 opacity-60" />
              {dgettext("dashboard_integrations", "Read-only, cannot receive")}
            </span>
          </div>

          <div class="flex items-center gap-3">
            <%!-- The count is the honest report of what a save will do. Without
                  it a staged grid is indistinguishable from a stored one, and
                  the organiser cannot tell whether they have already saved. --%>
            <span
              :if={MapSet.size(@changed_pairs) > 0}
              class="text-token-xs font-semibold text-turquoise-700"
            >
              {dngettext(
                "dashboard_integrations",
                "%{count} change staged",
                "%{count} changes staged",
                MapSet.size(@changed_pairs)
              )}
            </span>
            <button
              :if={MapSet.size(@changed_pairs) > 0}
              type="button"
              phx-click="discard_sync_link_matrix"
              phx-target={@target}
              class="rounded-token-md border border-tymeslot-200 bg-white px-3 py-1.5 text-token-xs font-semibold text-tymeslot-700 hover:bg-tymeslot-50"
            >
              {dgettext("dashboard_integrations", "Discard")}
            </button>
            <button
              type="submit"
              disabled={MapSet.size(@changed_pairs) == 0}
              class="rounded-token-md bg-tymeslot-900 px-4 py-2 text-token-sm font-semibold text-white hover:bg-tymeslot-800 disabled:cursor-default disabled:opacity-40"
            >
              {dgettext("dashboard_integrations", "Save grid")}
            </button>
          </div>
        </div>
      </.form>
    </section>
    """
  end

  attr :source, :map, required: true
  attr :target, :map, required: true
  attr :state, :atom, default: nil
  attr :changed?, :boolean, default: false
  attr :target_component, :any, required: true

  defp cell_button(assigns) do
    assigns =
      assigns
      |> assign(:blocked?, blocked?(assigns.target))
      |> assign(:next, next_state(assigns.state))

    ~H"""
    <.tooltip text={cell_title(@blocked?, @state, @source, @target)}>
      <button
        type="button"
        id={cell_dom_id(@source, @target)}
        phx-click={not @blocked? && "cycle_sync_cell"}
        phx-value-source={@source.id}
        phx-value-target={@target.id}
        phx-value-state={@next}
        phx-target={@target_component}
        disabled={@blocked?}
        aria-pressed={to_string(@state == :active)}
        class={[
          "mx-auto flex h-9 w-16 items-center justify-center rounded-token-lg border-2 transition",
          cell_classes(@blocked?, @state),
          @changed? && "ring-2 ring-turquoise-400 ring-offset-1"
        ]}
      >
        <span class="text-token-sm leading-none" aria-hidden="true">&rarr;</span>
        <span class="sr-only">{cell_title(@blocked?, @state, @source, @target)}</span>
      </button>
    </.tooltip>
    """
  end

  defp cell_dom_id(source, target), do: "sync-cell-#{source.id}-#{target.id}"

  # The cycle ends at absent rather than looping back to `:active`, so removing
  # a link is reachable from the grid but sits two clicks past pausing: an
  # organiser who wants to stop mirroring finds pause first.
  defp next_state(nil), do: :active
  defp next_state(:active), do: :paused
  defp next_state(:paused), do: :off
  defp next_state(:off), do: :active

  defp cell_classes(true, _state),
    do: "cursor-not-allowed border-dashed border-tymeslot-200 text-tymeslot-300 opacity-60"

  defp cell_classes(false, :active),
    do: "border-turquoise-600 bg-turquoise-50 text-turquoise-700 hover:border-turquoise-700"

  defp cell_classes(false, :paused),
    do: "border-amber-300 bg-amber-50 text-amber-700 hover:border-amber-500"

  defp cell_classes(false, _absent),
    do:
      "border-tymeslot-200 bg-white text-tymeslot-300 hover:border-turquoise-500 hover:bg-turquoise-50"

  # Named in full: the title is what a screen reader announces for a cell, and
  # "Mirroring" alone does not say which pair.
  defp cell_title(true, _state, _source, target) do
    dgettext(
      "dashboard_integrations",
      "%{target} is read-only and cannot receive mirrored events.",
      target: DisplayHelpers.integration_label(target)
    )
  end

  defp cell_title(false, :active, source, target) do
    dgettext(
      "dashboard_integrations",
      "Mirroring %{source} onto %{target}. Click to pause.",
      source: DisplayHelpers.integration_label(source),
      target: DisplayHelpers.integration_label(target)
    )
  end

  defp cell_title(false, :paused, source, target) do
    dgettext(
      "dashboard_integrations",
      "Paused. Click to remove the link from %{source} to %{target}.",
      source: DisplayHelpers.integration_label(source),
      target: DisplayHelpers.integration_label(target)
    )
  end

  defp cell_title(false, _absent, source, target) do
    dgettext(
      "dashboard_integrations",
      "Mirror %{source} onto %{target}.",
      source: DisplayHelpers.integration_label(source),
      target: DisplayHelpers.integration_label(target)
    )
  end

  @doc """
  The calendars the grid offers, in the order it prints them: every active
  calendar, sorted by its rendered label. Every provider can be a source, so
  only the columns are restricted.

  Public so the mobile accordion lists the same calendars in the same order.
  """
  @spec grid_calendars([map()]) :: [map()]
  def grid_calendars(integrations) do
    integrations
    |> Enum.filter(& &1.is_active)
    |> Enum.sort_by(&{String.downcase(DisplayHelpers.integration_label(&1)), &1.id})
  end

  @doc """
  Whether a calendar can receive a mirror at all. An ICS subscription can be a
  source but never a target. Public so both layouts refuse the same pairs.
  """
  @spec blocked?(map()) :: boolean()
  def blocked?(target), do: not Capability.supports?(target.provider, :mirror_target)
end
