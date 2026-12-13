defmodule TymeslotWeb.Components.Dashboard.Integrations.Calendar.SyncLinkStaging do
  @moduledoc """
  The grid's unsaved edits: what the organiser has clicked, against what is
  stored, and the desired grid the two produce together.

  Pure functions over two maps, with no socket and no `Repo`. Three rules:

  - **A click that returns a cell to its stored state is not a change**, so a
    cell clicked full circle leaves nothing to save.
  - **`:off` is staged, but never sent.** The grid draws a cleared cell, but
    `apply_matrix/2` reads deletion as absence from the map.
  - **The save sends the whole desired grid, not the edits.** `apply_matrix/2`
    deletes whatever is missing, so sending only the edits would remove every
    link the organiser did not touch.
  """

  @type pair :: {integer(), integer()}
  @type state :: :active | :paused | :off
  @type staged :: %{pair() => state()}

  @doc """
  Records one click, or forgets it where it undoes itself.
  """
  @spec stage(staged(), [map()], pair(), state()) :: staged()
  def stage(staged, links, pair, state) do
    stored = stored_cells(links)

    if Map.get(stored, pair) == normalise(state) do
      Map.delete(staged, pair)
    else
      Map.put(staged, pair, state)
    end
  end

  @doc """
  The grid a save will ask for: the stored links with the staged clicks laid
  over them, and the cleared cells dropped.
  """
  @spec desired(staged(), [map()]) :: %{pair() => :active | :paused}
  def desired(staged, links) do
    links
    |> stored_cells()
    |> Map.merge(staged)
    |> Map.reject(fn {_pair, state} -> state == :off end)
  end

  @doc """
  Reads the ids off a cell click, refusing anything that cannot be a pair.

  A self-link is refused here as well as by the check constraint: the grid
  never draws that cell, so an id naming one is forged.
  """
  @spec cell_pair(map(), (term() -> integer() | nil)) :: {:ok, pair()} | :error
  def cell_pair(%{"source" => source, "target" => target}, cast_id) do
    case {cast_id.(source), cast_id.(target)} do
      {nil, _target} -> :error
      {_source, nil} -> :error
      {same, same} -> :error
      {source_id, target_id} -> {:ok, {source_id, target_id}}
    end
  end

  def cell_pair(_params, _cast_id), do: :error

  @doc """
  Casts a state that arrived off the wire, refusing anything unrecognised.

  `:error` rather than a default: a forged value must neither delete nor
  activate a link.
  """
  @spec cast_state(term()) :: {:ok, state()} | :error
  def cast_state("active"), do: {:ok, :active}
  def cast_state("paused"), do: {:ok, :paused}
  def cast_state("off"), do: {:ok, :off}
  def cast_state(_unrecognised), do: :error

  @doc """
  The stored links as a `{source_id, target_id} => state` map: what a cell
  shows when nothing is staged, and what a staged click is compared against.
  """
  @spec stored_cells([map()]) :: %{pair() => :active | :paused}
  def stored_cells(links) do
    Map.new(links, fn link ->
      {{link.source_integration_id, link.target_integration_id},
       (link.enabled && :active) || :paused}
    end)
  end

  @doc """
  The pairs a save would actually move. A staged value equal to what is
  stored is not a change, so a cell clicked full circle is not pending.
  """
  @spec changed_pairs(map(), staged()) :: MapSet.t()
  def changed_pairs(stored, staged) do
    for {pair, state} <- staged,
        Map.get(stored, pair) != normalise(state),
        into: MapSet.new(),
        do: pair
  end

  # An absent cell and a cell staged `:off` mean the same thing to the stored
  # map, which records only links that exist.
  defp normalise(:off), do: nil
  defp normalise(state), do: state
end
