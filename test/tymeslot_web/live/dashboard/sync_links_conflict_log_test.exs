defmodule TymeslotWeb.Dashboard.SyncLinksConflictLogTest do
  @moduledoc """
  What the panel tells an organiser about the divergences mirroring resolved on
  its own, and how they clear that list once they have read it.

  Split from `SyncLinksSettingsTest` when that module passed the line budget
  the analyser enforces. The seam is a real one: everything here is about the
  conflict audit — the count above the grid, the collapsed log inside a card,
  and the dismissal that resets both — and none of it touches the tier, the
  label or the target calendar those tests cover.

  The rule the whole file exists to protect: a resolution the organiser never
  sees is indistinguishable from a bug. Mirroring overwrites an edited
  placeholder and withdraws one whose source was deleted, both silently and
  both correctly, so the record of having done so is the only thing standing
  between a working feature and a support ticket.
  """
  use TymeslotWeb.LiveCase, async: false

  @moduletag sync: :global_state

  @moduletag :calendar
  @moduletag :sync_links
  @moduletag :utils

  import Phoenix.LiveViewTest
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.CalendarSyncConflictSchema
  alias Tymeslot.Integrations.Calendar.SyncLink
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter

  setup :setup_dashboard_user

  setup do
    # The bucket is process-independent and leaks between tests; the write
    # paths below all pass through it.
    RateLimiter.clear_all()
    :ok
  end

  defp google(user, name, calendars \\ []) do
    insert(:calendar_integration,
      user: user,
      provider: "google",
      name: name,
      is_active: true,
      calendar_list: calendars
    )
  end

  # A link's settings live in its own card, expanded from its row. There is no
  # standalone form and no selection dot any more, so every per-link assertion
  # starts by opening the card.
  defp select_cell(view, link) do
    view
    |> element("#sync-link-toggle-#{link.id}")
    |> render_click()
  end

  describe "the conflict log" do
    setup %{user: user} do
      source = google(user, "Work Google")
      target = google(user, "Personal Google")

      {:ok, link} =
        SyncLink.create_link(user.id, %{
          "source_integration_id" => source.id,
          "target_integration_id" => target.id
        })

      {:ok, link: link}
    end

    test "says so when a link has resolved nothing", %{conn: conn, link: link} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=sync_links")
      select_cell(view, link)

      # A link with a clean history must not render an empty panel that reads
      # as a missing feature.
      refute has_element?(view, "#sync-link-conflicts-#{link.id}")
    end

    test "names every resolution it has made for a link", %{conn: conn, link: link} do
      insert(:calendar_sync_conflict,
        sync_link_id: link.id,
        source_uid: "board-meeting-uid",
        kind: "mirror_edited",
        resolution: "source_won"
      )

      insert(:calendar_sync_conflict,
        sync_link_id: link.id,
        source_uid: "standup-uid",
        kind: "delete_race",
        resolution: "deletion_won"
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=sync_links")

      # The log lives inside the link's card, so it is opened first.
      html = select_cell(view, link)

      assert has_element?(view, "#sync-link-conflicts-#{link.id}")

      # Storing the resolution is not the feature; telling the organiser what
      # happened to their event is. Both the plain-language reason and the event
      # it happened to have to reach the page.
      assert html =~ "edited on the target calendar"
      assert html =~ "board-meeting-uid"
      assert html =~ "deleted while the placeholder was edited"
      assert html =~ "standup-uid"
    end

    test "explains a write that never landed", %{conn: conn, link: link} do
      insert(:calendar_sync_conflict,
        sync_link_id: link.id,
        source_uid: "quarterly-review-uid",
        kind: "write_failed",
        resolution: "skipped",
        detail: %{"error" => "forbidden", "operation" => "update"}
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=sync_links")
      html = select_cell(view, link)

      assert html =~ "could not be written to the target calendar"
      assert html =~ "quarterly-review-uid"
    end

    # Series-level mirroring is gone, so these kinds are no longer produced, but
    # production still holds rows of them and the log has to keep naming each
    # one rather than falling through to the catch-all, which says only that
    # the two calendars differed — true of every kind and actionable for none.
    for {kind, phrases} <- [
          {"occurrence_moved", ["One occurrence of this repeating event was moved"]},
          {"series_exceptions", ["did not reflect cancelled occurrences"]},
          {"series_unsupported", ["This repeating event is not being mirrored", "booked over"]}
        ] do
      @kind kind
      @phrases phrases

      test "still names a retired #{kind} row from before series mirroring was removed",
           %{conn: conn, link: link} do
        insert(:calendar_sync_conflict,
          sync_link_id: link.id,
          source_uid: "#{@kind}-uid",
          kind: @kind,
          resolution: "skipped"
        )

        {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=sync_links")

        # The log lives inside the link's card, so it is opened first.
        html = select_cell(view, link)

        assert has_element?(view, "#sync-link-conflicts-#{link.id}")
        for phrase <- @phrases, do: assert(html =~ phrase)
        assert html =~ "#{@kind}-uid"
        refute html =~ "The two calendars differed."
      end
    end

    test "never shows another organiser's history, however the id arrives", ctx do
      %{conn: conn, link: link} = ctx

      stranger = insert(:user)
      stranger_source = insert(:calendar_integration, user: stranger, provider: "google")
      stranger_target = insert(:calendar_integration, user: stranger, provider: "google")

      {:ok, theirs} =
        SyncLink.create_link(stranger.id, %{
          "source_integration_id" => stranger_source.id,
          "target_integration_id" => stranger_target.id
        })

      insert(:calendar_sync_conflict,
        sync_link_id: theirs.id,
        source_uid: "their-private-event-uid",
        kind: "mirror_edited"
      )

      insert(:calendar_sync_conflict,
        sync_link_id: link.id,
        source_uid: "my-own-event-uid",
        kind: "mirror_edited"
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=sync_links")
      select_cell(view, link)

      # The history names event UIDs and the times two calendars diverged. The
      # stranger's link id is never rendered here, so it can only arrive forged
      # — pushed at the component's own event on their own link's control.
      html =
        view
        |> element("button[phx-click='show_sync_link_conflicts']")
        |> render_click(%{"id" => to_string(theirs.id)})

      refute html =~ "their-private-event-uid"
      assert render(view) =~ "my-own-event-uid"
    end
  end

  describe "clearing the conflict log" do
    setup %{user: user} do
      source = insert(:calendar_integration, user: user, provider: "google", is_active: true)
      target = insert(:calendar_integration, user: user, provider: "google", is_active: true)

      {:ok, link} =
        SyncLink.create_link(user.id, %{
          "source_integration_id" => source.id,
          "target_integration_id" => target.id
        })

      for uid <- ~w(first-uid second-uid) do
        insert(:calendar_sync_conflict,
          sync_link_id: link.id,
          source_uid: uid,
          kind: "mirror_edited",
          resolution: "source_won"
        )
      end

      {:ok, link: link}
    end

    test "counts the unseen resolutions above the grid", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dashboard/integrations?tab=sync_links")

      # The count is the only way an organiser learns that mirroring
      # overwrote something, so it has to be visible without opening a card.
      assert html =~ "2 differences resolved automatically"
    end

    test "marking a link's log as seen clears its count", %{conn: conn, user: user, link: link} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=sync_links")
      select_cell(view, link)

      html =
        view
        |> element("button[phx-click='dismiss_sync_link_conflicts'][phx-value-id='#{link.id}']")
        |> render_click()

      # Cleared for the reader, kept for the record: the rows are still there
      # with a dismissal stamped on them, which is what answers "the warning
      # came back" later.
      refute html =~ "differences resolved automatically"
      assert Repo.aggregate(CalendarSyncConflictSchema, :count) == 2

      assert {:ok, []} = SyncLink.conflicts_for_link(user.id, link.id)
    end

    test "marking everything as seen clears every link at once", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=sync_links")

      html =
        view
        |> element("button[phx-click='dismiss_all_sync_link_conflicts']")
        |> render_click()

      refute html =~ "differences resolved automatically"
      assert SyncLink.recent_conflicts(user.id) == %{}
    end

    test "leaves another organiser's log alone, however the id arrives", ctx do
      %{conn: conn, link: link} = ctx
      stranger = insert(:user)
      their_source = insert(:calendar_integration, user: stranger, provider: "google")
      their_target = insert(:calendar_integration, user: stranger, provider: "google")

      {:ok, theirs} =
        SyncLink.create_link(stranger.id, %{
          "source_integration_id" => their_source.id,
          "target_integration_id" => their_target.id
        })

      insert(:calendar_sync_conflict, sync_link_id: theirs.id, source_uid: "their-uid")

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=sync_links")
      select_cell(view, link)

      # Their id is never rendered here, so it can only arrive forged — pushed
      # at the component's own event through the organiser's own control.
      view
      |> element("button[phx-click='dismiss_sync_link_conflicts'][phx-value-id='#{link.id}']")
      |> render_click(%{"id" => to_string(theirs.id)})

      assert {:ok, [_still_unseen]} = SyncLink.conflicts_for_link(stranger.id, theirs.id)
    end
  end
end
