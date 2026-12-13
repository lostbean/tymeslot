defmodule Tymeslot.Integrations.Calendar.DisplayHelpersLabelTest do
  @moduledoc """
  `integration_label/1`, the disambiguator for two integrations of one
  provider, and the two halves it is composed from.

  The case that motivates it: connecting two Google accounts stores the same
  literal name for both, because `google_oauth_helper.ex` hardcodes
  `"Google Calendar"` and nothing downstream ever revisits it. The account
  those rows differ in is already stored; only the label ignored it.

  These tests pin the fallback order rather than any one provider, because the
  disambiguating column differs per family: OAuth has an email, the CalDAV
  family has `base_url||username`, and an ICS subscription has only a feed
  origin — its `provider_account_id` is a SHA-256 digest and would be noise.

  The grid stacks `integration_name/1` and `integration_qualifier/1` on two
  lines, so every row also pins that they are the same two values the label
  joins: a second implementation of "which column disambiguates this provider"
  would drift from the first, and the grid would disagree with every dropdown.
  """
  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :utils

  alias Tymeslot.Integrations.Calendar.DisplayHelpers

  @base %{
    name: "Google Calendar",
    provider: "google",
    provider_account_email: nil,
    provider_account_id: nil,
    base_url: nil
  }

  # {case, attrs over @base, name, qualifier, label}
  @cases [
    {"qualifies the name with the account email",
     %{provider_account_email: "organiser@example.com"}, "Google Calendar",
     "organiser@example.com", "Google Calendar — organiser@example.com"},
    # Two accounts sharing one hardcoded provider name get different labels.
    {"qualifies a second account sharing that name",
     %{provider_account_email: "second@example.com"}, "Google Calendar", "second@example.com",
     "Google Calendar — second@example.com"},
    # Renaming is what an organiser does *because* the labels collide, so the
    # qualifier has to survive it.
    {"keeps a name the organiser chose and still qualifies it",
     %{name: "Work", provider_account_email: "organiser@example.com"}, "Work",
     "organiser@example.com", "Work — organiser@example.com"},
    # `provider_account_id` is `base_url||username` for this family. The
    # username identifies the account; the URL is implied by the provider name.
    {"falls back to the CalDAV username, dropping the URL half",
     %{
       name: "My Nextcloud",
       provider: "nextcloud",
       provider_account_id: "https://cloud.example.com/remote.php/dav||alice",
       base_url: "https://cloud.example.com/remote.php/dav"
     }, "My Nextcloud", "alice", "My Nextcloud — alice"},
    {"reads the CalDAV username without a base_url",
     %{
       name: "My Nextcloud",
       provider: "nextcloud",
       provider_account_id: "https://cloud.example.com||alice"
     }, "My Nextcloud", "alice", "My Nextcloud — alice"},
    # An ICS `provider_account_id` is a SHA-256 hex digest of the feed URL —
    # unique, and useless to read. The origin is what the dashboard shows.
    {"falls back to the feed origin for a subscription",
     %{
       name: "Team holidays",
       provider: "ics_url",
       provider_account_id: String.duplicate("a", 64),
       base_url: "https://calendar.google.com"
     }, "Team holidays", "calendar.google.com", "Team holidays — calendar.google.com"},
    {"reads the feed origin without an account id",
     %{name: "Team holidays", provider: "ics_url", base_url: "https://feeds.example.com"},
     "Team holidays", "feeds.example.com", "Team holidays — feeds.example.com"},
    {"returns the bare name when nothing disambiguates it", %{name: "My CalDAV"}, "My CalDAV",
     nil, "My CalDAV"},
    # An OAuth row with no email recorded. The name still has to render.
    {"answers no qualifier when no column can supply one", %{name: "Work"}, "Work", nil, "Work"},
    # A CalDAV name is typed by the organiser, who may have typed the account
    # into it. Appending it again reads as a bug, so the split reports the
    # same suppression the label makes.
    {"does not repeat a qualifier the name already carries",
     %{
       name: "alice",
       provider: "nextcloud",
       provider_account_id: "https://cloud.example.com||alice"
     }, "alice", nil, "alice"},
    # A short username inside an unrelated word is a coincidence, not a
    # repetition; suppressing it would drop the qualifier where calendars collide.
    {"still qualifies a name that merely contains the account as a substring",
     %{
       name: "Personal",
       provider: "nextcloud",
       provider_account_id: "https://cloud.example.com||al"
     }, "Personal", "al", "Personal — al"},
    # `name` is `NOT NULL` in the schema, so these are defensive — but a label
    # is a rendering primitive and returning "" would silently blank a row.
    {"names a row whose name is missing", %{name: nil}, "Calendar", nil, "Calendar"},
    {"names a row whose name is blank", %{name: "   "}, "Calendar", nil, "Calendar"}
  ]

  for {description, attrs, name, qualifier, label} <- @cases do
    @attrs attrs
    @name name
    @qualifier qualifier
    @label label

    test description do
      integration = Map.merge(@base, @attrs)

      assert DisplayHelpers.integration_name(integration) == @name
      assert DisplayHelpers.integration_qualifier(integration) == @qualifier
      assert DisplayHelpers.integration_label(integration) == @label
    end
  end
end
