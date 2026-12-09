if Bonfire.Common.Extend.extension_enabled?(:bonfire_classify) do
  defmodule Bonfire.Classify.CategoryParentCreateCheckTest do
    @moduledoc """
    A category is filed under a parent only by someone who may see it and may `:create` under it. Without that, the create is refused: the category is not filed with no parent.
    """
    use Bonfire.Classify.DataCase, async: true
    import Bonfire.Me.Fake
    use Bonfire.Common.Utils
    use Bonfire.Common.Repo
    import Ecto.Query

    @moduletag :backend

    alias Bonfire.Classify.Categories

    setup do
      owner = fake_user!()
      other = fake_user!()
      parent = fake_category!(owner)
      {:ok, owner: owner, other: other, parent: parent}
    end

    defp grant_create!(parent, owner, user) do
      {:ok, acl} =
        Bonfire.Boundaries.Acls.get_or_create_object_custom_acl(parent, current_user: owner)

      Bonfire.Boundaries.Grants.grant(user.id, acl, :create, true, current_user: owner)
    end

    test "someone with :create on the parent files a child under it", ctx do
      grant_create!(ctx.parent, ctx.owner, ctx.other)

      assert {:ok, child} =
               Categories.create(ctx.other, %{
                 name: "granted child",
                 parent_category: ctx.parent.id
               })

      assert {:ok, found} = Categories.one([id: child.id], current_user: ctx.other)
      assert e(repo().maybe_preload(found, :tree), :tree, :parent_id, nil) == ctx.parent.id
    end

    test "the owner of the parent files a child under it by id", ctx do
      assert {:ok, child} =
               Categories.create(ctx.owner, %{
                 name: "owner child",
                 parent_category_id: ctx.parent.id
               })

      assert {:ok, found} = Categories.one([id: child.id], current_user: ctx.owner)
      assert e(repo().maybe_preload(found, :tree), :tree, :parent_id, nil) == ctx.parent.id
    end

    test "someone who can see the parent but not :create under it gets an error and nothing is made",
         ctx do
      assert Bonfire.Boundaries.can?(ctx.other, :see, ctx.parent) == true
      assert Bonfire.Boundaries.can?(ctx.other, :create, ctx.parent) != true

      assert {:error, :not_permitted} =
               Categories.create(ctx.other, %{
                 name: "refused child",
                 parent_category: ctx.parent.id
               })

      assert {:error, :not_permitted} =
               Categories.create(ctx.other, %{
                 name: "refused child by id",
                 parent_category_id: ctx.parent.id
               })

      refute repo().exists?(
               from(p in Bonfire.Data.Social.Profile,
                 where: p.name in ["refused child", "refused child by id"]
               )
             )
    end

    test "a loaded parent struct is refused for someone who can see but not :create under it",
         ctx do
      assert Bonfire.Boundaries.can?(ctx.other, :see, ctx.parent) == true
      assert Bonfire.Boundaries.can?(ctx.other, :create, ctx.parent) != true

      assert {:error, :not_permitted} =
               Categories.create(ctx.other, %{
                 name: "refused struct child",
                 parent_category: ctx.parent
               })

      refute repo().exists?(
               from(p in Bonfire.Data.Social.Profile, where: p.name == "refused struct child")
             )
    end

    test "a skip flag in the attrs, which can carry user input, does not skip the check", ctx do
      assert Bonfire.Boundaries.can?(ctx.other, :create, ctx.parent) != true

      for parent <- [ctx.parent, ctx.parent.id] do
        assert {:error, :not_permitted} =
                 Categories.create(ctx.other, %{
                   name: "refused flagged child",
                   parent_category: parent,
                   skip_parent_create_check: true
                 })
      end

      refute repo().exists?(
               from(p in Bonfire.Data.Social.Profile, where: p.name == "refused flagged child")
             )
    end

    test "the skip option, from the calling code, files a child under a parent with no check",
         ctx do
      assert Bonfire.Boundaries.can?(ctx.other, :create, ctx.parent) != true

      assert {:ok, child} =
               Categories.create(
                 ctx.other,
                 %{name: "opted child", parent_category: ctx.parent},
                 skip_parent_create_check: true
               )

      assert {:ok, found} = Categories.one([id: child.id], skip_boundary_check: true)
      assert e(repo().maybe_preload(found, :tree), :tree, :parent_id, nil) == ctx.parent.id
    end

    test "a loaded parent struct is accepted for someone with :create under it", ctx do
      grant_create!(ctx.parent, ctx.owner, ctx.other)

      assert {:ok, child} =
               Categories.create(ctx.other, %{
                 name: "granted struct child",
                 parent_category: ctx.parent
               })

      assert {:ok, found} = Categories.one([id: child.id], current_user: ctx.other)
      assert e(repo().maybe_preload(found, :tree), :tree, :parent_id, nil) == ctx.parent.id
    end

    test "with no creator (a mirror) a loaded parent struct is used with no check", ctx do
      assert {:ok, child} =
               Categories.create_remote(
                 %{
                   name: "mirror struct child",
                   username: "mirror_struct_child_#{System.unique_integer([:positive])}"
                 },
                 remote_parent: ctx.parent
               )

      assert {:ok, found} = Categories.one([id: child.id], skip_boundary_check: true)
      assert e(repo().maybe_preload(found, :tree), :tree, :parent_id, nil) == ctx.parent.id
    end

    test "a parent that does not exist is an error, not a silent drop", ctx do
      assert {:error, _} =
               Categories.create(ctx.other, %{
                 name: "orphan child",
                 parent_category: Needle.UID.generate()
               })
    end

    # a form with its parent field left empty sends "", which means top-level, not a parent to look up
    test "an empty parent, as a form sends it, makes a top-level category", ctx do
      for empty <- ["", " "] do
        assert {:ok, category} =
                 Categories.create(ctx.other, %{
                   name: "top-level #{inspect(empty)}",
                   parent_category: empty
                 })

        assert is_nil(e(repo().maybe_preload(category, :tree), :tree, :parent_id, nil))
      end
    end
  end
end
