defmodule Tymeslot.Integrations.Calendar.CalendarSyncConflictSchema do
  @moduledoc """
  One recorded resolution of a mirror divergence: both sides changed, the
  mirror was edited on the host, a delete raced an update, or the write failed
  outright.

  `occurrence_moved`, `series_exceptions` and `series_unsupported` are valid
  but never written: they describe series-level divergences, and each
  occurrence is mirrored on its own. They stay in `@kinds` so rows already
  written keep rendering under their own names rather than a catch-all.

  Append-only, and separate from the mirror row: a mirror row is overwritten on
  every write, and the history has to outlive the state that produced it.

  `occurred_at` is when the sides diverged, which a reconciliation sweep can
  notice much later; history is ordered by it.

  `detail` is a free-form map holding whatever evidence the deciding branch
  had, so a new kind needs no migration.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias Tymeslot.Integrations.Calendar.CalendarSyncLinkSchema

  @kinds ~w(both_changed mirror_edited delete_race write_failed occurrence_moved series_exceptions series_unsupported)
  @resolutions ~w(source_won deletion_won skipped)

  @type t :: %__MODULE__{
          id: integer() | nil,
          sync_link_id: integer() | nil,
          source_uid: String.t() | nil,
          kind: String.t() | nil,
          resolution: String.t() | nil,
          detail: map(),
          occurred_at: DateTime.t() | nil,
          sync_link: CalendarSyncLinkSchema.t() | Ecto.Association.NotLoaded.t() | nil,
          dismissed_at: DateTime.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "calendar_sync_conflicts" do
    field(:source_uid, :string)
    field(:kind, :string)
    field(:resolution, :string)
    field(:detail, :map, default: %{})
    field(:occurred_at, :utc_datetime_usec)

    # When the organiser marked this resolution as seen; the dashboard lists
    # only `nil` rows.
    field(:dismissed_at, :utc_datetime_usec)

    belongs_to(:sync_link, CalendarSyncLinkSchema)

    timestamps(type: :utc_datetime_usec)
  end

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(conflict, attrs) do
    conflict
    |> cast(attrs, [:sync_link_id, :source_uid, :kind, :resolution, :detail, :occurred_at])
    |> put_occurred_at()
    |> validate_required([:sync_link_id, :source_uid, :kind, :resolution, :occurred_at])
    |> validate_inclusion(:kind, @kinds)
    |> validate_inclusion(:resolution, @resolutions)
    |> foreign_key_constraint(:sync_link_id)
  end

  # Defaults to now; a caller that knows an earlier divergence time passes it.
  defp put_occurred_at(changeset) do
    case get_field(changeset, :occurred_at) do
      nil -> put_change(changeset, :occurred_at, DateTime.utc_now())
      _occurred_at -> changeset
    end
  end
end
