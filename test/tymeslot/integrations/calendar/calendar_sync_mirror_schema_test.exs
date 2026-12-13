defmodule Tymeslot.Integrations.Calendar.CalendarSyncMirrorSchemaTest do
  @moduledoc """
  The mirror mapping row: what it insists on before it will store a mapping,
  and what happens to it when the link or the target integration goes away.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :sync_links

  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.CalendarSyncMirrorSchema

  setup do
    link = insert(:calendar_sync_link)
    {:ok, link: link}
  end

  defp attrs(link, overrides \\ %{}) do
    Map.merge(
      %{
        sync_link_id: link.id,
        source_uid: "source-uid-1",
        target_integration_id: link.target_integration_id,
        target_uid: "tymeslot-mirror-1"
      },
      overrides
    )
  end

  describe "changeset/2" do
    test "accepts a minimal mapping and defaults to active", %{link: link} do
      assert {:ok, mirror} =
               %CalendarSyncMirrorSchema{}
               |> CalendarSyncMirrorSchema.changeset(attrs(link))
               |> Repo.insert()

      assert mirror.state == "active"
    end

    test "rejects a state the reconciliation sweep cannot interpret", %{link: link} do
      changeset =
        CalendarSyncMirrorSchema.changeset(
          %CalendarSyncMirrorSchema{},
          attrs(link, %{state: "confused"})
        )

      refute changeset.valid?
      assert "is invalid" in errors_on(changeset).state
    end
  end

  describe "the named states" do
    test "each state the code branches on is reachable by name and accepted", %{link: link} do
      for {state, name} <- [
            {CalendarSyncMirrorSchema.state_active(), "active"},
            {CalendarSyncMirrorSchema.state_pending_delete(), "pending_delete"},
            {CalendarSyncMirrorSchema.state_failed(), "failed"}
          ] do
        assert state == name

        assert CalendarSyncMirrorSchema.changeset(
                 %CalendarSyncMirrorSchema{},
                 attrs(link, %{state: state})
               ).valid?
      end
    end
  end

  describe "database constraints" do
    test "one source event maps to at most one mirror per link", %{link: link} do
      assert {:ok, _mirror} =
               %CalendarSyncMirrorSchema{}
               |> CalendarSyncMirrorSchema.changeset(attrs(link))
               |> Repo.insert()

      assert {:error, changeset} =
               %CalendarSyncMirrorSchema{}
               |> CalendarSyncMirrorSchema.changeset(attrs(link, %{target_uid: "other"}))
               |> Repo.insert()

      assert "is already mirrored by this link" in errors_on(changeset).sync_link_id
    end

    test "the same source UID may be mirrored by a second link", %{link: link} do
      other_link = insert(:calendar_sync_link)

      assert {:ok, _mirror} =
               %CalendarSyncMirrorSchema{}
               |> CalendarSyncMirrorSchema.changeset(attrs(link))
               |> Repo.insert()

      assert {:ok, _second} =
               %CalendarSyncMirrorSchema{}
               |> CalendarSyncMirrorSchema.changeset(attrs(other_link))
               |> Repo.insert()
    end

    test "deleting the link cascades its mirrors away", %{link: link} do
      {:ok, mirror} =
        %CalendarSyncMirrorSchema{}
        |> CalendarSyncMirrorSchema.changeset(attrs(link))
        |> Repo.insert()

      Repo.delete!(link)

      refute Repo.get(CalendarSyncMirrorSchema, mirror.id)
    end

    test "deleting the target integration cascades its mirrors away", %{link: link} do
      {:ok, mirror} =
        %CalendarSyncMirrorSchema{}
        |> CalendarSyncMirrorSchema.changeset(attrs(link))
        |> Repo.insert()

      link |> Ecto.assoc(:target_integration) |> Repo.one!() |> Repo.delete!()

      refute Repo.get(CalendarSyncMirrorSchema, mirror.id)
    end

    test "the database refuses a state no branch interprets", %{link: link} do
      {:ok, mirror} =
        %CalendarSyncMirrorSchema{}
        |> CalendarSyncMirrorSchema.changeset(attrs(link))
        |> Repo.insert()

      # Around the changeset on purpose. `mark_pending_delete_for_link/1` moves
      # a whole link's rows with one `update_all`, which runs no changeset at
      # all, so `validate_inclusion` is not what stands between a misspelt
      # state and the column. A row holding one is invisible to every branch
      # that reads the state — the sweep does not find it, the engine's
      # withdrawal guard does not match it, and the placeholder it names is
      # stranded with nothing looking for it.
      # `Postgrex.Error`, not `Ecto.ConstraintError`: the latter is what Ecto
      # raises when a changeset names the constraint, and `update_all` runs no
      # changeset. The raw check violation is the real shape this path produces.
      assert_raise Postgrex.Error, ~r/calendar_sync_mirrors_state_check/, fn ->
        Repo.update_all(
          from(m in CalendarSyncMirrorSchema, where: m.id == ^mirror.id),
          set: [state: "activ"]
        )
      end

      assert Repo.get(CalendarSyncMirrorSchema, mirror.id).state ==
               CalendarSyncMirrorSchema.state_active()
    end
  end
end
