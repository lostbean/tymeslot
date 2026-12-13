defmodule Tymeslot.SyncLinkTestHelpers do
  @moduledoc """
  Setup shared by the cross-calendar mirroring tests.

  Every one of them needs the same three rows before it can say anything: an
  organiser, two calendars they own, and a link pointing one at the other. A
  link across two users is a shape the context refuses, so building the trio by
  hand in each file is both repetitive and easy to get subtly wrong — and
  getting it wrong produces a link that cannot exist in production, which is a
  worse failure than a duplicated block.

  ## Why the recurrence and write-response shapes live here too

  The same argument extends past setup to the values a test hands the engine and
  the values it makes a provider answer with. Three production defects reached a
  live installation behind a green suite, and each was a fixture written by hand
  that described something no provider produces:

  - a cache row carrying a `recurrence_rule` *and* a `recurring_event_id`, which
    Google cannot emit — the rule goes on the master, the master id goes on the
    instance, and `singleEvents=true` means only instances are ever cached;
  - a `create_event` answering `%{provider_event_id: ...}`, a key no OAuth
    provider's `convert_event/1` produces, so the id landed under nothing and
    420 live mirror rows recorded `nil`;
  - a write answering the raw string-keyed provider body, which the engine never
    sees because `OAuthBase.handle_write_api_call/2` converts it first.

  Fixing those file by file has already been tried on this branch and the family
  regrew in the files nobody was reading. The cure is that the correct shape is
  the *convenient* one and the illegal shape has no constructor: a caller asking
  for a Google series instance is handed the master id and no rule, and cannot
  add a rule without writing the field out by hand — which is then visible in
  review as the deliberate act it would have to be.

  Every fixture below names the production function whose output it mirrors, so
  the next reader can check the claim against the source rather than trusting
  this moduledoc.
  """

  import Ecto.Query
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.CalendarSyncConflictSchema
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Repo

  @doc "Every conflict row a link holds, dismissed or not, newest first."
  @spec conflicts(%{id: integer()}) :: [CalendarSyncConflictSchema.t()]
  def conflicts(%{id: link_id}) do
    CalendarSyncConflictSchema
    |> where([c], c.sync_link_id == ^link_id)
    |> order_by([c], desc: c.occurred_at, desc: c.id)
    |> Repo.all()
  end

  @doc """
  A wall-clock time on the day three days from now, in UTC.

  The write-back worker discards a job whose source event has already ended,
  and the sync path enqueues nothing beyond the mirroring horizon, so a
  fixture a worker is meant to act on cannot carry a fixed date: it would pass
  until that date went by and then fail as `:source_ended`. Three days ahead
  sits well inside the horizon and well clear of ending while a test runs.

      start_at: upcoming(~T[09:00:00]), end_at: upcoming(~T[10:00:00])
  """
  @spec upcoming(Time.t()) :: DateTime.t()
  def upcoming(%Time{} = time) do
    Date.utc_today()
    |> Date.add(3)
    |> DateTime.new!(time, "Etc/UTC")
  end

  @doc """
  An organiser with a source calendar, a target calendar, and an enabled link
  from the first to the second.

  Both integrations are Google, the provider that honours `:calendar_id` on
  write and assigns event ids server-side — the combination the engine's
  interesting paths (targeted writes, orphan compensation) are shaped by.
  """
  @spec linked_pair() :: %{
          user: Tymeslot.Auth.UserSchema.t(),
          source: Tymeslot.Integrations.Calendar.CalendarIntegrationSchema.t(),
          target: Tymeslot.Integrations.Calendar.CalendarIntegrationSchema.t(),
          link: Tymeslot.Integrations.Calendar.CalendarSyncLinkSchema.t()
        }
  def linked_pair do
    user = insert(:user)
    source = insert(:calendar_integration, user: user, provider: "google")
    target = insert(:calendar_integration, user: user, provider: "google")

    link =
      insert(:calendar_sync_link,
        user_id: user.id,
        source_integration_id: source.id,
        target_integration_id: target.id
      )

    %{user: user, source: source, target: target, link: link}
  end

  @doc """
  A second link out of the same source, onto a freshly created third calendar.

  The fan-out case: one source event on two links is two placeholders.
  """
  @spec extra_target_link(map()) ::
          {Tymeslot.Integrations.Calendar.CalendarIntegrationSchema.t(),
           Tymeslot.Integrations.Calendar.CalendarSyncLinkSchema.t()}
  def extra_target_link(%{user: user, source: source}) do
    target = insert(:calendar_integration, user: user, provider: "google")

    link =
      insert(:calendar_sync_link,
        user_id: user.id,
        source_integration_id: source.id,
        target_integration_id: target.id
      )

    {target, link}
  end

  @doc """
  The link pointing the other way, making the pair bidirectional.

  This is the configuration loop prevention exists for: without it, a
  placeholder written onto the target comes back on the target's own inbound
  sync as an ordinary event and is mirrored straight back.
  """
  @spec reverse_link(map()) :: Tymeslot.Integrations.Calendar.CalendarSyncLinkSchema.t()
  def reverse_link(%{user: user, source: source, target: target}) do
    insert(:calendar_sync_link,
      user_id: user.id,
      source_integration_id: target.id,
      target_integration_id: source.id
    )
  end

  @doc """
  What a Google or Outlook `create_event` answers through `Calendar.Events`:
  `{:ok, %CreatedEvent{}}`, built by `OAuthBase.handle_create/2` from the
  provider's converted event.

  The id the provider minted is under `:provider_event_id`, the iCalendar UID it
  reported under `:ical_uid` (Google files a created event as `{id}@google.com`),
  and `:uid` is `nil`, because neither provider addresses an event by an
  iCalendar UID. Pass `etag:` for a provider that reported one, unquoted, as
  `OAuthBase` stores it.

  There is no update counterpart: every provider's `update_event` answers a
  bare `:ok` through `Calendar.Events`, so an update mock returns `:ok`.
  """
  @spec oauth_write_response(String.t(), keyword()) :: {:ok, CreatedEvent.t()}
  def oauth_write_response(provider_event_id \\ "target-pid-1", opts \\ []) do
    raw = %{
      "id" => provider_event_id,
      "iCalUID" => provider_event_id <> "@google.com",
      "summary" => Keyword.get(opts, :summary, "Busy"),
      "status" => "confirmed",
      "transparency" => "opaque"
    }

    {:ok,
     CreatedEvent.provider_minted(provider_event_id,
       ical_uid: provider_event_id <> "@google.com",
       etag: Keyword.get(opts, :etag),
       raw: raw
     )}
  end

  @doc """
  What `OutlookCalendarAPI.create_event/2` and `update_event/3` hand back — the
  layer *below* the provider wrapper, which is where Outlook differs from
  Google.

  Mirrors `convert_to_common_format/1` (`outlook_calendar_api.ex:496-511`), the
  fixed atom-keyed map every Outlook write is narrowed to before it reaches
  `OAuthBase.handle_write_api_call/2`. Google's API module answers the raw body
  instead (`google_calendar_api.ex:113`), so a Google mock returning
  string-keyed JSON is faithful while an Outlook one is not.

  The `:etag` key is the one this fixture exists to pin, and it is the key the
  narrowing had to be taught to carry. Graph annotates every event entity with
  `@odata.etag` — an OData annotation returned regardless of `$select` — but
  `convert_to_common_format/1` named ten keys, none of them an etag, so the
  value was dropped a layer *below* the wrapper meant to keep it and every
  Outlook mirror row stored `nil`.

  It is given here as Graph's **weak** tag, `W/"..."`, because that is the form
  Graph actually sends. `clean_etag/1` trims the trailing quote and leaves the
  inner one, so the cleaned value is the untidy `W/"CQAAABYAAADXbZ3` — which is
  the right answer here, since the cache side is cleaned by the very same
  function and the two only have to agree with each other.
  """
  @spec outlook_write_response(String.t(), keyword()) :: map()
  def outlook_write_response(provider_event_id \\ "AAMkAGI2TG93AAA=", opts \\ []) do
    %{
      id: provider_event_id,
      summary: Keyword.get(opts, :summary, "Busy"),
      description: nil,
      location: nil,
      start: %{"dateTime" => "2026-07-03T09:00:00.0000000", "timeZone" => "UTC"},
      end: %{"dateTime" => "2026-07-03T10:00:00.0000000", "timeZone" => "UTC"},
      is_all_day: false,
      status: "confirmed",
      show_as: "busy",
      response_status: "organizer",
      etag: Keyword.get(opts, :etag, "W/\"CQAAABYAAADXbZ3\"")
    }
  end

  @doc """
  The raw Microsoft Graph body an event write answers with, before
  `convert_to_common_format/1` narrows it.

  This is what the HTTP layer hands `OutlookCalendarAPI.create_event/2`, and the
  only place `@odata.etag` exists — string-keyed, weak-tagged, alongside the
  camelCase property names Graph uses. A test that wants to exercise the
  narrowing itself feeds this to `convert_to_common_format/1`; one that mocks
  the API module wants `outlook_write_response/2` instead, which is what the
  narrowing produces.
  """
  @spec outlook_graph_write_body(String.t(), keyword()) :: map()
  def outlook_graph_write_body(provider_event_id \\ "AAMkAGI2TG93AAA=", opts \\ []) do
    %{
      "@odata.etag" => Keyword.get(opts, :etag, "W/\"CQAAABYAAADXbZ3\""),
      "id" => provider_event_id,
      "iCalUId" => "040000008200E00074C5B7101A82E00800000000",
      "subject" => Keyword.get(opts, :summary, "Busy"),
      "body" => %{"contentType" => "html", "content" => ""},
      "location" => %{"displayName" => ""},
      "start" => %{"dateTime" => "2026-07-03T09:00:00.0000000", "timeZone" => "UTC"},
      "end" => %{"dateTime" => "2026-07-03T10:00:00.0000000", "timeZone" => "UTC"},
      "isAllDay" => false,
      "isCancelled" => false,
      "showAs" => "busy",
      "responseStatus" => %{"response" => "organizer"}
    }
  end

  @doc """
  The placeholder as a Google target's own inbound sync caches it, inserted on
  the given target integration.

  Mirrors `Google.EventNormaliser.build_calendar_event/2`, and specifically the
  two fields the conflict log reads it by:

  - `uid` is `raw["iCalUID"] || raw["id"]` (`event_normaliser.ex:65`). Google
    does not keep the id a create was addressed under: it mints its own iCalUID
    as `{id}@google.com`, so the cached uid is the **suffixed** form of the
    mirror row's `target_provider_event_id`, and there is no row under the
    `target_uid` the write asked for. Measured on a live installation: 105 of
    105 mirrors found this way, 0 of 105 found by `target_uid`.
  - `etag` is `raw["etag"]` stored untouched (`event_normaliser.ex:82`), which
    for Google is an HTTP entity tag with its quotes still on. The mirror row's
    `target_etag` has been through `OAuthBase.handle_create/2` and has none, so a
    caller wanting the live shape passes the quoted form — that asymmetry is
    real and a test hiding it proves nothing.

  Takes the provider's bare event id and appends the domain itself, so a caller
  cannot accidentally file the row under an identity Google never uses.
  """
  @spec google_cached_placeholder(
          Tymeslot.Integrations.Calendar.CalendarIntegrationSchema.t(),
          String.t(),
          keyword()
        ) :: ProviderCalendarEventSchema.t()
  def google_cached_placeholder(target, provider_event_id, attrs \\ []) do
    insert(
      :provider_calendar_event,
      Keyword.merge(
        [
          calendar_integration: target,
          uid: provider_event_id <> "@google.com",
          summary: "Busy",
          provider: "google",
          provider_calendar_id: "primary",
          provider_event_id: provider_event_id
        ],
        attrs
      )
    )
  end
end
