defmodule Tymeslot.Integrations.Calendar.SyncLink.ProviderEventId do
  @moduledoc """
  The identifier a provider filed a placeholder under, and the identities its
  cached copy can carry.

  The mapping row's `target_provider_event_id` is the only handle teardown and
  the reconcile sweep have on a placeholder, and loop prevention matches cached
  events against it. A wrong id makes a mapping that addresses an event no
  provider holds.

  ## Cache identity

  The id a write answered with is not what the target's next inbound sync
  caches the placeholder under. Google's normaliser caches
  `raw["iCalUID"] || raw["id"]`, and Google's iCalUID is the event id with
  `@google.com` appended, so the UID we asked for is nowhere in the cache. The
  CalDAV family keeps the caller's UID unchanged. Every lookup of a
  placeholder in the cache goes through `cache_identities/3`, which answers
  the uid the create recorded where there is one and guesses otherwise.
  """

  alias Tymeslot.Integrations.Calendar.Google.EventMapper

  @google_domain "@google.com"

  @doc """
  The id an update filed the placeholder under, given the UID it was addressed
  to. An update answers a bare `:ok`, so the id is derived: Google files the
  event under `EventMapper.uuid_to_google_event_id/1` of that UID, and every
  other provider keeps the UID itself.
  """
  @spec for_update(String.t(), String.t() | nil) :: String.t()
  def for_update(target_uid, "google"), do: EventMapper.uuid_to_google_event_id(target_uid)
  def for_update(target_uid, _provider), do: target_uid

  @doc """
  Every uid a placeholder could be cached under: the recorded `cache_uid`
  alone when there is one, otherwise guesses from the UID the write was
  addressed to and the id the provider answered with.

  Ordered by likelihood, so a caller trying them one at a time stops early:
  the provider id with Google's domain, then the bare id, then the UID we asked
  for (the CalDAV answer). `nil` is dropped, since it would match every cached
  row whose uid is absent, and duplicates are removed.
  """
  @spec cache_identities(String.t() | nil, String.t() | nil, String.t() | nil) :: [String.t()]
  def cache_identities(target_uid, provider_event_id, cache_uid \\ nil)

  def cache_identities(_target_uid, _provider_event_id, cache_uid) when is_binary(cache_uid),
    do: [cache_uid]

  def cache_identities(target_uid, provider_event_id, nil) do
    [provider_event_id, target_uid]
    |> Enum.filter(&is_binary/1)
    |> Enum.flat_map(&google_variants/1)
    |> Enum.uniq()
  end

  # Applied whatever the provider: a CalDAV uid with `@google.com` appended
  # matches nothing, which costs one lookup and no correctness.
  defp google_variants(identifier) do
    if String.ends_with?(identifier, @google_domain) do
      [identifier]
    else
      [identifier <> @google_domain, identifier]
    end
  end
end
