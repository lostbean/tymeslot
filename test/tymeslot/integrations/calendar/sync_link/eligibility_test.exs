defmodule Tymeslot.Integrations.Calendar.SyncLink.EligibilityTest do
  @moduledoc """
  The single loop-prevention rule, pinned.

  The rule that matters most here is the first one: a cached event whose
  `{integration_id, uid}` is already in the mirror set is a leaf and must never
  spawn a mirror of its own. Everything else in this module — recurrence,
  the horizon, transparency, cancellation — is a scoping rule that can be
  relaxed later; that one is what stops two linked calendars writing
  placeholders at each other forever.

  Every case passes `@now` explicitly, so the horizon is judged against a fixed
  instant rather than the wall clock.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :sync_links

  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.SyncLink.Eligibility

  @integration_id 42
  @now ~U[2026-07-01 09:00:00Z]

  defp event(attrs) do
    defaults = %{
      uid: "source-uid",
      calendar_integration_id: @integration_id,
      provider: :google,
      provider_calendar_id: "primary",
      provider_event_id: "pid-1",
      all_day: false,
      start_at: ~U[2026-07-03 10:00:00Z],
      end_at: ~U[2026-07-03 11:00:00Z],
      synced_at: ~U[2026-07-01 00:00:00Z]
    }

    CalendarEvent.new!(Map.merge(defaults, Map.new(attrs)))
  end

  describe "mirror_source?/3 — loop prevention" do
    test "an ordinary event on a source calendar is an eligible source" do
      assert Eligibility.mirror_source?(event([]), MapSet.new(), @now)
    end

    test "an event already recorded as a mirror is never a source again" do
      mirrors = MapSet.new([{@integration_id, "source-uid"}])

      refute Eligibility.mirror_source?(event([]), mirrors, @now)
    end

    test "the mirror set is keyed on integration as well as UID" do
      mirrors = MapSet.new([{@integration_id + 1, "source-uid"}])

      assert Eligibility.mirror_source?(event([]), mirrors, @now),
             "a mirror living on a different integration must not disqualify this event"
    end

    # The keying above is deliberate, and it is also the whole reason the caller
    # has to hand this function the right set. A placeholder does not always sit
    # on the calendar it was written for: when a link's target loses its
    # authorisation, `BookingIntegrationResolver` substitutes the organiser's
    # primary calendar and the placeholder lands on the link's *source*.
    #
    # Keyed on the mirror's target it matched nothing here, so the source's own
    # sync read it as an ordinary event and mirrored it again — one real event
    # grew copies three generations deep inside two minutes on a live calendar.
    #
    # This function is not the place that fixes it; `SyncReconciliation.filter_mirrorable/3`
    # is, by asking `mirror_uids_for_sync/1` for a link-scoped set. What is
    # pinned here is the contract that makes that possible: given a set that
    # *does* name the calendar the event was found on, the event is refused.
    # Stated as its own test because every other case in this file builds both
    # sides from `@integration_id`, so a mismatch could not be expressed at all.
    test "a placeholder found on a calendar other than its target is still refused" do
      placeholder_on_the_source = event(uid: "tymeslot-mirror-abc")

      link_scoped_set = MapSet.new([{@integration_id, "tymeslot-mirror-abc"}])

      refute Eligibility.mirror_source?(placeholder_on_the_source, link_scoped_set, @now),
             "a set naming the calendar the placeholder was found on must refuse it, " <>
               "whichever calendar it was originally written for"
    end

    test "a placeholder stays a leaf however many calendars mirror into its own" do
      # The link matrix lets one calendar receive from every other, so a
      # calendar can hold placeholders originating from four sources at once.
      # The rule is a membership test on `{integration_id, uid}` and carries no
      # notion of how many links exist, but the fan-out case is what the grid
      # makes easy to build and a regression here is unbounded rather than
      # cosmetic: a placeholder that mirrored onward would generate events
      # until a provider quota stopped it.
      mirrors =
        MapSet.new(for source <- 1..4, do: {@integration_id, "from-calendar-#{source}"})

      for source <- 1..4 do
        refute Eligibility.mirror_source?(event(uid: "from-calendar-#{source}"), mirrors, @now),
               "a placeholder from calendar #{source} must not mirror onward"
      end

      # An organiser's own event on that same crowded calendar still mirrors
      # out — the fan-in must not disable the calendar as a source.
      assert Eligibility.mirror_source?(event(uid: "my-own-meeting"), mirrors, @now)
    end
  end

  describe "mirror_source?/3 — scoping rules" do
    test "a transparent event is skipped: it does not consume the owner's time" do
      refute Eligibility.mirror_source?(event(transparency: :transparent), MapSet.new(), @now)
    end

    test "a cancelled event is skipped" do
      refute Eligibility.mirror_source?(event(status: :cancelled), MapSet.new(), @now)
    end

    test "a declined event is skipped" do
      refute Eligibility.mirror_source?(event(status: :declined), MapSet.new(), @now)
    end

    test "a tentative event still blocks time and is an eligible source" do
      assert Eligibility.mirror_source?(event(status: :tentative), MapSet.new(), @now)
    end
  end

  describe "within_horizon?/2" do
    test "an event starting within the horizon is inside it" do
      assert Eligibility.within_horizon?(event([]), @now)
    end

    test "an event starting exactly at the horizon is inside it" do
      starts = DateTime.add(@now, Eligibility.horizon_days(), :day)

      assert Eligibility.within_horizon?(
               event(start_at: starts, end_at: DateTime.add(starts, 1, :hour)),
               @now
             )
    end

    test "an event starting after the horizon is outside it" do
      starts = DateTime.add(@now, Eligibility.horizon_days() + 1, :day)
      beyond = event(start_at: starts, end_at: DateTime.add(starts, 1, :hour))

      refute Eligibility.within_horizon?(beyond, @now)
      refute Eligibility.mirror_source?(beyond, MapSet.new(), @now)
    end

    test "an event in progress is inside it" do
      in_progress =
        event(start_at: DateTime.add(@now, -1, :hour), end_at: DateTime.add(@now, 1, :hour))

      assert Eligibility.within_horizon?(in_progress, @now)
    end

    test "an ended event is outside it" do
      ended =
        event(start_at: DateTime.add(@now, -2, :hour), end_at: DateTime.add(@now, -1, :hour))

      refute Eligibility.within_horizon?(ended, @now)
      refute Eligibility.mirror_source?(ended, MapSet.new(), @now)
    end

    test "an all-day event is placed by its dates" do
      today = DateTime.to_date(@now)

      all_day =
        event(
          all_day: true,
          start_at: nil,
          end_at: nil,
          start_date: today,
          end_date: Date.add(today, 1)
        )

      assert Eligibility.within_horizon?(all_day, @now)

      yesterday =
        event(
          all_day: true,
          start_at: nil,
          end_at: nil,
          start_date: Date.add(today, -1),
          end_date: today
        )

      refute Eligibility.within_horizon?(yesterday, @now)
    end
  end

  describe "ended?/2" do
    test "an event whose end has passed is ended" do
      ended =
        event(start_at: DateTime.add(@now, -2, :hour), end_at: DateTime.add(@now, -1, :hour))

      assert Eligibility.ended?(ended, @now)
    end

    test "an upcoming or running event is not ended" do
      refute Eligibility.ended?(event([]), @now)

      running =
        event(start_at: DateTime.add(@now, -1, :hour), end_at: DateTime.add(@now, 1, :hour))

      refute Eligibility.ended?(running, @now)
    end

    test "an event that cannot be placed in time is not ended" do
      refute Eligibility.ended?(%{uid: "x", calendar_integration_id: @integration_id}, @now)
    end
  end

  describe "worth_enqueueing?/4" do
    test "an ordinary event is worth a job" do
      assert Eligibility.worth_enqueueing?(event([]), MapSet.new(), MapSet.new(), @now)
    end

    test "a mirror is refused here as firmly as at the write" do
      mirrors = MapSet.new([{@integration_id, "source-uid"}])

      refute Eligibility.worth_enqueueing?(event([]), mirrors, MapSet.new(), @now)
    end

    test "an event that has stopped blocking time is still worth a job" do
      # It may already have a placeholder holding a slot the organiser has just
      # freed, and only the worker knows whether one exists.
      for attrs <- [[transparency: :transparent], [status: :cancelled], [status: :declined]] do
        assert Eligibility.worth_enqueueing?(event(attrs), MapSet.new(), MapSet.new(), @now)
      end
    end

    test "an ended event is not worth a job: its placeholder is left standing" do
      ended =
        event(start_at: DateTime.add(@now, -2, :hour), end_at: DateTime.add(@now, -1, :hour))

      refute Eligibility.worth_enqueueing?(ended, MapSet.new(), MapSet.new(["source-uid"]), @now)
    end

    test "an event beyond the horizon is worth a job only when it is already mirrored" do
      starts = DateTime.add(@now, Eligibility.horizon_days() + 30, :day)
      beyond = event(start_at: starts, end_at: DateTime.add(starts, 1, :hour))

      refute Eligibility.worth_enqueueing?(beyond, MapSet.new(), MapSet.new(), @now),
             "an occurrence a year out with no placeholder needs no job"

      assert Eligibility.worth_enqueueing?(
               beyond,
               MapSet.new(),
               MapSet.new(["source-uid"]),
               @now
             ),
             "an event that moved out past the horizon must have its placeholder withdrawn"
    end
  end

  describe "mirror_source?/3 — cache rows" do
    test "accepts a ProviderCalendarEventSchema row, whose fields are strings" do
      row = %Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema{
        uid: "source-uid",
        calendar_integration_id: @integration_id,
        transparency: "opaque",
        status: "confirmed",
        start_at: ~U[2026-07-03 10:00:00Z],
        end_at: ~U[2026-07-03 11:00:00Z]
      }

      assert Eligibility.mirror_source?(row, MapSet.new(), @now)
      refute Eligibility.mirror_source?(row, MapSet.new([{@integration_id, "source-uid"}]), @now)
      refute Eligibility.mirror_source?(%{row | status: "cancelled"}, MapSet.new(), @now)
      refute Eligibility.mirror_source?(%{row | transparency: "transparent"}, MapSet.new(), @now)
    end
  end
end
