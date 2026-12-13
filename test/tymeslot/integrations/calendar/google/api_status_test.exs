defmodule Tymeslot.Integrations.Calendar.Google.ApiStatusTest do
  @moduledoc """
  Google states throttling and quota exhaustion in a 403 as well as a 429.
  Those clear once the window passes, so they must be retried as
  `:rate_limited`, never discarded as a `:refused` write.
  """

  use ExUnit.Case, async: true

  @moduletag :calendar

  alias Tymeslot.Integrations.Calendar.Google.ApiStatus

  defp forbidden(reason, message) do
    body =
      Jason.encode!(%{
        "error" => %{
          "code" => 403,
          "message" => message,
          "errors" => [%{"domain" => "usageLimits", "reason" => reason, "message" => message}]
        }
      })

    {:ok, %Req.Response{status: 403, body: body}}
  end

  for {reason, message} <- [
        {"quotaExceeded", "Calendar usage limits exceeded."},
        {"dailyLimitExceeded", "Daily Limit Exceeded"},
        {"userRateLimitExceeded", "User Rate Limit Exceeded"},
        {"rateLimitExceeded", "Rate Limit Exceeded"}
      ] do
    test "a 403 with reason #{reason} is :rate_limited" do
      assert {:error, :rate_limited, unquote(message)} =
               ApiStatus.classify(forbidden(unquote(reason), unquote(message)))
    end
  end

  test "a quota reason alone, whatever the message, is :rate_limited" do
    assert {:error, :rate_limited, _msg} = ApiStatus.classify(forbidden("quotaExceeded", "Nope."))
  end

  test "a 403 with an unrecognised reason stays :refused" do
    assert {:error, :refused, _msg} =
             ApiStatus.classify(
               forbidden("forbiddenForNonOrganizer", "Cannot change this event.")
             )
  end

  test "a 403 for insufficient scopes stays :unauthorized" do
    assert {:error, :unauthorized, _msg} =
             ApiStatus.classify(
               forbidden(
                 "insufficientPermissions",
                 "Request had insufficient authentication scopes."
               )
             )
  end

  defp bad_request(message, details \\ []) do
    errors =
      for detail <- details,
          do: %{"domain" => "global", "reason" => "invalid", "message" => detail}

    body = Jason.encode!(%{"error" => %{"code" => 400, "message" => message, "errors" => errors}})
    {:ok, %Req.Response{status: 400, body: body}}
  end

  # The event can still be written without its conference, so the refusal
  # must not read as the event's own.
  test "a 400 refusing the event's conference is :conference_refused" do
    assert {:error, :conference_refused, "Invalid conference type value."} =
             ApiStatus.classify(bad_request("Invalid conference type value."))
  end

  test "a 400 naming the conference only in its error details is :conference_refused" do
    assert {:error, :conference_refused, "Invalid conference type value."} =
             ApiStatus.classify(bad_request("Bad Request", ["Invalid conference type value."]))
  end

  test "any other 400 is left to the shared envelope" do
    assert ApiStatus.classify(bad_request("Bad Request", ["Invalid attendee email."])) == :default
    assert ApiStatus.classify({:ok, %Req.Response{status: 400, body: "not json"}}) == :default
  end

  # Google reserves a deleted event's id, so recreating a placeholder under its
  # deterministic id draws a 409 permanently. The sync-link engine answers it
  # by updating the event instead, which it can only do if the 409 is named.
  test "a 409 is :already_exists" do
    body =
      Jason.encode!(%{
        "error" => %{"code" => 409, "message" => "The requested identifier already exists."}
      })

    assert {:error, :already_exists, _message} =
             ApiStatus.classify({:ok, %Req.Response{status: 409, body: body}})
  end
end
