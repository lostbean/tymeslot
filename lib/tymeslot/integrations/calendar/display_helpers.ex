defmodule Tymeslot.Integrations.Calendar.DisplayHelpers do
  @moduledoc """
  User-facing string helpers for calendar integrations — error message
  normalisation, provider display names, and calendar name extraction.

  Application code should call the public `Tymeslot.Integrations.Calendar`
  facade rather than this module directly.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Shared.ErrorMessages
  alias Tymeslot.Integrations.Shared.Providers.Directory

  @doc """
  Map connection/validation error atoms to user-friendly messages.
  """
  @spec connection_error_message(term()) :: String.t()
  def connection_error_message(:timeout),
    do:
      dgettext(
        "integrations_calendar",
        "Calendar service is not responding. Please try again later."
      )

  def connection_error_message(:authentication_failed),
    do:
      dgettext(
        "integrations_calendar",
        "Authentication failed. Please reconnect your calendar."
      )

  def connection_error_message(:token_expired),
    do:
      dgettext(
        "integrations_calendar",
        "Your calendar access has expired. Please reconnect."
      )

  def connection_error_message(:network_error),
    do:
      dgettext(
        "integrations_calendar",
        "Unable to reach calendar service. Check your internet connection."
      )

  def connection_error_message(:invalid_credentials),
    do:
      dgettext(
        "integrations_calendar",
        "Invalid calendar credentials. Please update your connection."
      )

  def connection_error_message(_other),
    do:
      dgettext(
        "integrations_calendar",
        "Failed to connect to calendar. Please try again or reconnect."
      )

  @doc """
  `connection_error_message/1` for a failure on `provider`'s connection,
  except where `ErrorMessages.specific_message/2` has advice for that
  provider (a timeout from a server its owner runs, say). Takes the provider
  as an atom or as the string an integration row stores.
  """
  @spec connection_error_message(term(), atom() | String.t()) :: String.t()
  def connection_error_message(reason, provider) do
    specific =
      case ProviderConfig.parse_known(provider) do
        {:ok, provider_atom} -> ErrorMessages.specific_message(reason, provider_atom)
        {:error, :unknown} -> nil
      end

    case specific do
      message when is_binary(message) -> message
      nil -> connection_error_message(reason)
    end
  end

  @doc """
  Format provider display name for UI consumption.
  """
  @spec format_provider_display_name(String.t()) :: String.t()
  def format_provider_display_name(provider) do
    Directory.format_provider_name(:calendar, provider)
  end

  @doc """
  Names an integration in a way that survives a second account of the same
  provider.

  The `name` column cannot do this alone: the OAuth helpers and the CalDAV
  wizard store a constant name, so two Google accounts read identically.
  Composing at display time, rather than writing a better `name` at connect
  time, avoids guessing whether a stored name was typed by a person, and keeps
  `name` meaning "what the organiser calls this".

  The qualifier differs by provider family:

  - OAuth (Google, Outlook) has `provider_account_email`, which is the account.
  - The CalDAV family has `provider_account_id` as `base_url||username`. Only
    the username is shown: the host is already implied by the provider's own
    name, and the pair is long enough to crowd out the name in a dropdown.
  - An ICS subscription's `provider_account_id` is a SHA-256 digest of the feed
    URL — unique but unreadable — so its origin serves instead. Two feeds from
    one host stay indistinguishable, which is why that form asks for a name.

  A qualifier already present in the name is not repeated, so an organiser who
  renamed a calendar to its own account address does not read it twice.
  """
  @spec integration_label(map()) :: String.t()
  def integration_label(integration) do
    name = integration_name(integration)

    case integration_qualifier(integration) do
      nil -> name
      qualifier -> "#{name} — #{qualifier}"
    end
  end

  @doc """
  The calendar's own name, without the account qualifier.

  Public because the link grid stacks name and qualifier on separate lines.
  """
  @spec integration_name(map()) :: String.t()
  def integration_name(%{name: name}) when is_binary(name) do
    case String.trim(name) do
      "" -> fallback_name()
      trimmed -> trimmed
    end
  end

  def integration_name(_integration), do: fallback_name()

  @doc """
  The account the calendar belongs to, or `nil` where none can be shown.

  `nil` when no column carries an account, and when the name already contains
  it, matching what `integration_label/1` omits.
  """
  @spec integration_qualifier(map()) :: String.t() | nil
  def integration_qualifier(integration) do
    case qualifier(integration) do
      nil ->
        nil

      qualifier ->
        if repeats?(integration_name(integration), qualifier), do: nil, else: qualifier
    end
  end

  defp fallback_name, do: dgettext("dashboard_common", "Calendar")

  # Whole words, not a substring: "al" inside "Personal" is not a repetition.
  defp repeats?(name, qualifier) do
    qualifier = String.downcase(qualifier)

    name
    |> String.downcase()
    |> String.split(~r/[^\w.@+-]+/u, trim: true)
    |> Enum.member?(qualifier)
  end

  defp qualifier(%{provider_account_email: email}) when is_binary(email) and email != "",
    do: email

  defp qualifier(integration) do
    if ProviderConfig.subscription?(Map.get(integration, :provider)) do
      host_only(Map.get(integration, :base_url))
    else
      caldav_username(Map.get(integration, :provider_account_id))
    end
  end

  # `base_url` already holds only the feed's origin for a subscription; the
  # scheme is noise in a picker, so only the host survives.
  defp host_only(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" -> host
      _no_host -> nil
    end
  end

  defp host_only(_url), do: nil

  # `nil` for anything without the `||` separator: an OAuth `provider_account_id`
  # is an opaque subject identifier and an ICS one is a digest, and showing
  # either would be worse than showing nothing.
  defp caldav_username(account_id) when is_binary(account_id) do
    case String.split(account_id, "||", parts: 2) do
      [_base_url, username] when username != "" -> username
      _no_separator -> nil
    end
  end

  defp caldav_username(_account_id), do: nil

  @doc """
  Helper to extract a friendly display name from a calendar.
  Handles the case where Radicale calendars may have UUIDs as names. A
  calendar that belongs to someone else carries its owner, since shared
  calendars are often all named "Calendar".
  """
  @spec extract_calendar_display_name(CalendarEntry.t() | map()) :: String.t()
  def extract_calendar_display_name(calendar) do
    entry = CalendarEntry.normalize(calendar)
    %CalendarEntry{name: raw_name, path: path, id: id} = entry

    # In order of preference: a name that doesn't look like a UUID, a friendly
    # name derived from the path, an id that doesn't look like a UUID, and as a
    # last resort the raw name even if it is a UUID.
    name =
      with :error <- readable(raw_name),
           :error <- name_from_path(path),
           :error <- readable(id),
           :error <- present(raw_name) do
        dgettext("dashboard_common", "Calendar")
      else
        {:ok, name} -> name
      end

    with_owner(name, CalendarEntry.owner_label(entry))
  end

  defp with_owner(name, nil), do: name

  defp with_owner(name, owner),
    do: dgettext("dashboard_common", "%{calendar} (%{owner})", calendar: name, owner: owner)

  @doc """
  Normalizes discovery errors into user-friendly strings.
  """
  @spec normalize_discovery_error(any()) :: String.t()
  # Discovery's classified error shape: the category is for callers that have
  # a decision to make, and displaying an error is not one of them.
  def normalize_discovery_error({category, message})
      when is_atom(category) and is_binary(message),
      do: message

  def normalize_discovery_error(reason) do
    errors =
      reason
      |> List.wrap()
      |> Enum.reject(&(&1 in [nil, ""]))

    case errors do
      [] ->
        dgettext(
          "integrations_calendar",
          "Calendar discovery failed. Please check your credentials and try again."
        )

      errors ->
        Enum.map_join(errors, ", ", &to_string/1)
    end
  end

  defp readable(value) when is_binary(value) do
    if uuid_like?(value), do: :error, else: {:ok, value}
  end

  defp readable(_value), do: :error

  defp name_from_path(path) when is_binary(path), do: {:ok, extract_name_from_path(path)}
  defp name_from_path(_path), do: :error

  defp present(value) when is_binary(value), do: {:ok, value}
  defp present(_value), do: :error

  defp uuid_like?(str) when is_binary(str) do
    String.match?(str, ~r/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i)
  end

  # Extract a friendly name from a path like "/user/calendar-name/" -> "Calendar Name"
  defp extract_name_from_path(path) when is_binary(path) do
    segments =
      path
      |> String.split("/")
      |> Enum.reject(&(&1 == ""))

    case List.last(segments) do
      nil ->
        dgettext("dashboard_common", "Calendar")

      name ->
        name
        |> String.replace(~r/\.(ics|cal)$/, "")
        |> String.replace(["_", "-"], " ")
        |> String.split()
        |> Enum.map_join(" ", &String.capitalize/1)
    end
  end
end
