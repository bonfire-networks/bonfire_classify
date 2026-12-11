defmodule Bonfire.Classify.Boundaries.LocalMembersLocalsOnlyDataMigration do
  @moduledoc """
  Makes the groups that only local people may join refuse requests from people on other instances.

  `local:members` used to be `[:locals_may_join, :everyone_may_request]`, so a person elsewhere, who cannot join, could still ask to. It is now `[:locals_may_join]`, and the groups made before keep the old grant until it is taken off here, since `Controlled` rows are upserted and never pruned.

  A group is recognised by holding `locals_may_join` and `everyone_may_request` and not `everyone_may_join`, which is the old `local:members` signature exactly: `open` holds `everyone_may_join`, `on_request` holds no `locals_may_join`, and no group visibility or participation slug grants `everyone_may_request`, so on a group the ACL can only come from the membership. Only groups are visited: on a post or an event the same ACL is also granted by the public visibility (to ask to quote), where it cannot be told apart from the membership's.

  The recognition is done in the query, so only the groups to change are loaded. Safe to re-run: once the grant is off, a group no longer matches.
  """

  import Ecto.Query
  use Bonfire.Common.Utils
  alias EctoSparkles.DataMigration
  alias Bonfire.Boundaries.Acls
  alias Bonfire.Boundaries.Controlleds
  alias Bonfire.Data.AccessControl.Controlled
  use DataMigration

  @impl DataMigration
  def base_query do
    locals_may_join = Acls.get_id!(:locals_may_join)
    everyone_may_request = Acls.get_id!(:everyone_may_request)
    everyone_may_join = Acls.get_id!(:everyone_may_join)

    from(c in Bonfire.Classify.Category,
      as: :group,
      where: c.type == :group,
      where:
        exists(
          from(x in Controlled,
            where: x.id == parent_as(:group).id and x.acl_id == ^locals_may_join,
            select: 1
          )
        ),
      where:
        exists(
          from(x in Controlled,
            where: x.id == parent_as(:group).id and x.acl_id == ^everyone_may_request,
            select: 1
          )
        ),
      where:
        not exists(
          from(x in Controlled,
            where: x.id == parent_as(:group).id and x.acl_id == ^everyone_may_join,
            select: 1
          )
        ),
      select: %{id: c.id}
    )
  end

  @impl DataMigration
  def config do
    %DataMigration.Config{
      async: true,
      batch_size: 500,
      throttle_ms: 1_000,
      repo: Bonfire.Common.Repo,
      first_id: "00000000000000000000000000"
    }
  end

  @impl DataMigration
  def migrate(results) do
    Enum.each(results, fn group ->
      Controlleds.remove_acls(group, [:everyone_may_request], skip_boundary_check: true)
    end)
  end
end
