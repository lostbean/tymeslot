defmodule Tymeslot.Integrations.Calendar.CalendarSyncLinkSchema do
  @moduledoc """
  One configured mirroring relationship: events on the source integration get a
  placeholder written onto the target, so external tools booking against the
  target see the time as taken.

  A bidirectional relationship is two rows, so every row is one source→target
  statement and one direction can be paused through `enabled`.

  ## Why the target's provider arrives as a virtual field

  Two rules depend on the target's provider: a read-only subscription cannot
  receive a mirror, and the CalDAV family cannot choose a calendar. A changeset
  cannot read the integration row, so the caller passes the provider as the
  virtual `:target_provider`. It is never stored: a stored copy could drift
  from the integration row, for instance after a reconnect as a subscription.

  Omitting `:target_provider` skips both rules rather than failing. The
  context (`SyncLink`) always supplies it and checks ownership of both ends.
  """
  use Ecto.Schema
  use Gettext, backend: TymeslotWeb.Gettext

  import Ecto.Changeset

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.EventColour
  alias Tymeslot.Integrations.Calendar.SyncLink.Capability

  @privacy_tiers ~w(busy_only generic_label full_passthrough)

  @type t :: %__MODULE__{
          id: integer() | nil,
          user_id: integer() | nil,
          source_integration_id: integer() | nil,
          target_integration_id: integer() | nil,
          target_calendar_id: String.t() | nil,
          target_provider: String.t() | nil,
          privacy_tier: String.t(),
          generic_label: String.t() | nil,
          mirror_colour: String.t() | nil,
          enabled: boolean(),
          last_reconciled_at: DateTime.t() | nil,
          user: UserSchema.t() | Ecto.Association.NotLoaded.t(),
          source_integration:
            CalendarIntegrationSchema.t() | Ecto.Association.NotLoaded.t() | nil,
          target_integration:
            CalendarIntegrationSchema.t() | Ecto.Association.NotLoaded.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "calendar_sync_links" do
    field(:target_calendar_id, :string)
    field(:privacy_tier, :string, default: "busy_only")
    field(:generic_label, :string)
    field(:mirror_colour, :string)
    field(:enabled, :boolean, default: true)
    field(:last_reconciled_at, :utc_datetime_usec)

    # See the moduledoc.
    field(:target_provider, :string, virtual: true)

    belongs_to(:user, UserSchema)
    belongs_to(:source_integration, CalendarIntegrationSchema)
    belongs_to(:target_integration, CalendarIntegrationSchema)

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  Pausing, and nothing else.

  Not the full `changeset/2`: pausing is how an organiser stops a misbehaving
  link, so it must work on a row whose stored attributes no longer pass a
  later validation.
  """
  @spec enabled_changeset(t(), boolean()) :: Ecto.Changeset.t()
  def enabled_changeset(link, enabled) when is_boolean(enabled),
    do: cast(link, %{enabled: enabled}, [:enabled])

  @doc """
  Stamps a completed reconcile. Kept apart from `changeset/2` so form params
  can never set it.
  """
  @spec reconciled_changeset(t(), DateTime.t()) :: Ecto.Changeset.t()
  def reconciled_changeset(link, %DateTime{} = at), do: change(link, last_reconciled_at: at)

  @doc """
  Resuming, with the one rule a resume cannot skip: a target reconnected as a
  read-only subscription would fail every write, so it refuses the resume.
  No other rule applies, for the reason `enabled_changeset/2` gives. A
  read-only target therefore refuses the resume but still permits the pause.
  """
  @spec resume_changeset(t(), String.t() | nil) :: Ecto.Changeset.t()
  def resume_changeset(link, target_provider) do
    link
    |> cast(%{enabled: true, target_provider: target_provider}, [:enabled, :target_provider])
    |> validate_target_writable()
  end

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(link, attrs) do
    link
    |> cast(attrs, [
      :user_id,
      :source_integration_id,
      :target_integration_id,
      :target_calendar_id,
      :target_provider,
      :privacy_tier,
      :generic_label,
      :mirror_colour,
      :enabled
    ])
    |> validate_required([:user_id, :source_integration_id, :target_integration_id])
    |> validate_not_self_link()
    |> validate_target_writable()
    |> clear_calendar_id_when_target_cannot_choose()
    |> validate_inclusion(:privacy_tier, @privacy_tiers)
    |> validate_generic_label()
    |> validate_column_lengths()
    |> validate_colour()
    |> foreign_key_constraint(:user_id)
    |> foreign_key_constraint(:source_integration_id)
    |> foreign_key_constraint(:target_integration_id)
    # Messages are `dgettext_noop` msgids: `Forms.translate_error/1` translates
    # them at render time, and a translated string would miss that lookup.
    |> check_constraint(:target_integration_id,
      name: :calendar_sync_links_no_self_link,
      message: dgettext_noop("errors", "cannot mirror a calendar onto itself")
    )
    |> unique_constraint([:source_integration_id, :target_integration_id, :target_calendar_id],
      name: :calendar_sync_links_source_target_calendar_index,
      message: dgettext_noop("errors", "has already been linked")
    )
  end

  # The database constraint catches a self-link too; this reports it on a field
  # the form can render.
  defp validate_not_self_link(changeset) do
    source = get_field(changeset, :source_integration_id)
    target = get_field(changeset, :target_integration_id)

    if not is_nil(source) and source == target do
      add_error(
        changeset,
        :target_integration_id,
        dgettext_noop("errors", "cannot mirror a calendar onto itself")
      )
    else
      changeset
    end
  end

  # A subscription refuses every write; configuration time is the only point
  # where the organiser can act on that.
  defp validate_target_writable(changeset) do
    case get_field(changeset, :target_provider) do
      nil ->
        changeset

      provider ->
        if Capability.supports?(provider, :mirror_target) do
          changeset
        else
          add_error(
            changeset,
            :target_integration_id,
            dgettext_noop(
              "errors",
              "is a read-only subscription and cannot receive mirrored events"
            )
          )
        end
    end
  end

  # The CalDAV family always writes to the primary calendar, so a stored
  # calendar id would be a choice the engine ignores. Gated on `:mirror_target`
  # first so a subscription target, already rejected, is not also rewritten.
  defp clear_calendar_id_when_target_cannot_choose(changeset) do
    provider = get_field(changeset, :target_provider)

    if Capability.supports?(provider, :mirror_target) and
         not Capability.supports?(provider, :target_calendar_choice) do
      put_change(changeset, :target_calendar_id, nil)
    else
      changeset
    end
  end

  # The string columns are `varchar(255)`; an overflow would raise a
  # `Postgrex.Error` and kill the socket instead of naming the field.
  defp validate_column_lengths(changeset) do
    Enum.reduce([:generic_label, :target_calendar_id, :mirror_colour], changeset, fn field, acc ->
      validate_length(acc, field, max: 255)
    end)
  end

  # The `generic_label` tier promises the organiser's own wording, and
  # `MirrorPayload` renders a blank label as "Busy", so a label is required.
  # Blankness is measured after trimming, as `MirrorPayload` does, and the
  # trimmed value is stored so row and placeholder match.
  defp validate_generic_label(changeset) do
    if get_field(changeset, :privacy_tier) == "generic_label" do
      changeset
      |> update_change(:generic_label, &trim_label/1)
      |> validate_required([:generic_label],
        message: dgettext_noop("errors", "is needed to title the placeholder")
      )
    else
      changeset
    end
  end

  # "" rather than a trimmed blank, so `validate_required/2` — which treats an
  # empty string as missing — catches a whitespace-only label.
  defp trim_label(value) when is_binary(value), do: String.trim(value)
  defp trim_label(value), do: value

  # nil is a valid colour and means "inherit the target integration's".
  # Anything else must be a palette key, so a value from outside the picker
  # cannot reach the grid and resolve to a Tailwind class that was never
  # generated.
  defp validate_colour(changeset) do
    validate_change(changeset, :mirror_colour, fn :mirror_colour, value ->
      if is_nil(value) or EventColour.valid_key?(value) do
        []
      else
        [mirror_colour: dgettext_noop("errors", "is not a palette colour")]
      end
    end)
  end
end
