if Bonfire.Common.Extend.extension_enabled?(:bonfire_classify) do
  defmodule Bonfire.Classify.DataMigrations.LocalMembersLocalsOnlyTest do
    @moduledoc """
    Groups made when `local:members` still granted `:everyone_may_request` lose it, so people on other instances may not ask to join them. Groups with another membership keep theirs.
    """
    use Bonfire.Classify.DataCase, async: false
    use Bonfire.Common.Utils

    alias Bonfire.Boundaries.Acls
    alias Bonfire.Boundaries.Controlleds
    alias Bonfire.Boundaries.Presets
    alias Bonfire.Classify.Boundaries.LocalMembersLocalsOnlyDataMigration
    alias Bonfire.Classify.Simulate
    alias Bonfire.Common.Repo
    alias Bonfire.Me.Fake

    setup do
      Process.put(:federating, false)
      :ok
    end

    defp run_backfill do
      LocalMembersLocalsOnlyDataMigration.base_query()
      |> Repo.all()
      |> LocalMembersLocalsOnlyDataMigration.migrate()
    end

    defp group_with(creator, membership) do
      Simulate.fake_group!(creator, %{
        membership: membership,
        visibility: "nonfederated",
        participation: "local:contributors"
      })
    end

    defp acl_ids_on(group) do
      Controlleds.list_acls_on_object(group)
      |> Enum.map(&(e(&1, :acl_id, nil) || e(&1, :acl, :id, nil)))
      |> Enum.reject(&is_nil/1)
    end

    defp has_acl?(group, acl), do: Acls.get_id!(acl) in acl_ids_on(group)

    test "an older local:members group loses the grant to ask, and an open and an on_request group keep theirs" do
      creator = Fake.fake_user!()

      older = group_with(creator, "local:members")
      open = group_with(creator, "open")
      on_request = group_with(creator, "on_request")

      # rewound to the old signature
      Controlleds.add_acls(older, :everyone_may_request, skip_boundary_check: true)

      assert has_acl?(older, :locals_may_join)
      assert has_acl?(older, :everyone_may_request), "control: the older group holds the grant"
      assert has_acl?(open, :everyone_may_request)
      assert has_acl?(on_request, :everyone_may_request)

      run_backfill()

      refute has_acl?(older, :everyone_may_request)
      assert has_acl?(older, :locals_may_join), "locals still join"
      assert Presets.membership_slug(older) == "local:members"

      assert has_acl?(open, :everyone_may_request)
      assert has_acl?(open, :everyone_may_join)
      assert has_acl?(on_request, :everyone_may_request)
      assert Presets.membership_slug(open) == "open"
      assert Presets.membership_slug(on_request) == "on_request"
    end

    test "running it twice changes nothing more" do
      creator = Fake.fake_user!()
      older = group_with(creator, "local:members")
      Controlleds.add_acls(older, :everyone_may_request, skip_boundary_check: true)

      run_backfill()
      before = acl_ids_on(older) |> Enum.sort()
      run_backfill()

      assert acl_ids_on(older) |> Enum.sort() == before
    end
  end
end
