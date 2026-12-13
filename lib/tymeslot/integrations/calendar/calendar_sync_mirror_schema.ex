defmodule Tymeslot.Integrations.Calendar.CalendarSyncMirrorSchema do
  @moduledoc """
  The mapping from one source event to the placeholder written for it on the
  target calendar, plus the provider bookkeeping needed to decide whether a
  re-write is required.

  Its own table rather than a tag on the event cache: the cache's only map
  column, `provider_metadata`, is in `replace_fields/0`
  (`ProviderCalendarEventQueries`), so every inbound sync overwrites it
  wholesale. A mapping stored there would vanish on the next sync and leave an
  orphaned placeholder. The cache projects provider state; this is Tymeslot's
  own bookkeeping.

  `target_integration_id` is denormalised from the link so the calendar grid
  can ask, by index, which UIDs cached on one integration are mirrors to hide.
  Through a join it would be a sequential scan on every grid render.

  `target_cache_uid` is the uid the target's own sync caches the placeholder
  under, as the create answered it (`CreatedEvent.cache_uid/1`). `nil` where
  no create reported one; `ProviderEventId.cache_identities/3` then guesses.

  `target_calendar_id` records the calendar *within* that integration the
  placeholder landed on; see `target_calendar_opts/2`. `nil` means "wherever
  the link points", which is also the right value for a CalDAV target.

  `pending_delete` marks a mirror whose placeholder is still on the provider
  after its source went: the row outlives the source until the provider
  confirms the delete, because it holds what is needed to remove it.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarSyncLinkSchema

  # Named once and referenced everywhere, so a misspelling is a compile error;
  # see the attributes in `SyncLink.Engine`.
  @state_active "active"
  @state_pending_delete "pending_delete"
  @state_failed "failed"

  @states [@state_active, @state_pending_delete, @state_failed]

  @type t :: %__MODULE__{
          id: integer() | nil,
          sync_link_id: integer() | nil,
          source_uid: String.t() | nil,
          target_integration_id: integer() | nil,
          target_calendar_id: String.t() | nil,
          target_provider_event_id: String.t() | nil,
          target_cache_uid: String.t() | nil,
          target_uid: String.t() | nil,
          source_updated_at: DateTime.t() | nil,
          source_etag: String.t() | nil,
          target_etag: String.t() | nil,
          last_synced_at: DateTime.t() | nil,
          state: String.t(),
          sync_link: CalendarSyncLinkSchema.t() | Ecto.Association.NotLoaded.t() | nil,
          target_integration:
            CalendarIntegrationSchema.t() | Ecto.Association.NotLoaded.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "calendar_sync_mirrors" do
    field(:source_uid, :string)
    field(:target_calendar_id, :string)
    field(:target_provider_event_id, :string)
    field(:target_cache_uid, :string)
    field(:target_uid, :string)
    field(:source_updated_at, :utc_datetime_usec)
    field(:source_etag, :string)
    field(:target_etag, :string)
    field(:last_synced_at, :utc_datetime_usec)
    field(:state, :string, default: @state_active)

    belongs_to(:sync_link, CalendarSyncLinkSchema)
    belongs_to(:target_integration, CalendarIntegrationSchema)

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  A placeholder in step with its source.
  """
  @spec state_active() :: String.t()
  def state_active, do: @state_active

  @doc """
  A placeholder whose source is gone but which is still on the provider. Set
  when a provider delete did not land; the reconcile sweep retries it.
  """
  @spec state_pending_delete() :: String.t()
  def state_pending_delete, do: @state_pending_delete

  @doc """
  A placeholder whose last write did not land.
  """
  @spec state_failed() :: String.t()
  def state_failed, do: @state_failed

  @doc """
  Where this placeholder lives, in the shape the write and delete opts
  take, falling back to `link` when the row records nothing.

  Every update and delete must name the calendar the placeholder is on.
  A link re-pointed since the write leaves its placeholders where they were,
  and asking the link's current calendar draws a 404 that callers read as
  "already gone": the row is dropped and the busy block stranded. A 404 from
  the right calendar does mean gone.

  The sync path and teardown both ask this, so a delete and its retry address
  the same calendar.
  """
  @spec target_calendar_opts(t(), CalendarSyncLinkSchema.t()) :: keyword()
  def target_calendar_opts(%__MODULE__{target_calendar_id: nil}, link),
    do: link_calendar_opts(link)

  def target_calendar_opts(%__MODULE__{target_calendar_id: calendar_id}, _link),
    do: [calendar_id: calendar_id]

  @doc """
  The calendar opts a write to this link's target carries. An empty list sends
  the write to the target integration's default booking calendar.
  """
  @spec link_calendar_opts(CalendarSyncLinkSchema.t()) :: keyword()
  def link_calendar_opts(%CalendarSyncLinkSchema{target_calendar_id: nil}), do: []

  def link_calendar_opts(%CalendarSyncLinkSchema{target_calendar_id: calendar_id}),
    do: [calendar_id: calendar_id]

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(mirror, attrs) do
    mirror
    |> cast(attrs, [
      :sync_link_id,
      :source_uid,
      :target_integration_id,
      :target_calendar_id,
      :target_provider_event_id,
      :target_cache_uid,
      :target_uid,
      :source_updated_at,
      :source_etag,
      :target_etag,
      :last_synced_at,
      :state
    ])
    |> validate_required([:sync_link_id, :source_uid, :target_integration_id, :target_uid])
    |> validate_inclusion(:state, @states)
    # The database enforces the same set for `update_all` writes, which bypass
    # this changeset; naming it here turns the raise into a field error.
    |> check_constraint(:state,
      name: :calendar_sync_mirrors_state_check,
      message: "is invalid"
    )
    |> foreign_key_constraint(:sync_link_id)
    |> foreign_key_constraint(:target_integration_id)
    |> unique_constraint([:sync_link_id, :source_uid],
      name: :calendar_sync_mirrors_link_source_uid_index,
      message: "is already mirrored by this link"
    )
  end
end
