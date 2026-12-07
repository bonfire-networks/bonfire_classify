defmodule Bonfire.Classify do
  @moduledoc "./README.md" |> File.stream!() |> Enum.drop(1) |> Enum.join()

  import Untangle
  import Ecto.Query
  use Arrows
  use Bonfire.Common.Repo
  use Bonfire.Common.E
  alias Bonfire.Common.Utils
  alias Bonfire.Common.Extend
  alias Bonfire.Common
  alias Common.Types
  alias Bonfire.Classify.Category
  alias Bonfire.Classify.Tree

  def my_followed_tree(current_user, opts) do
    followed =
      if follows = Extend.maybe_module(Bonfire.Social.Graph.Follows) do
        follows.list_my_followed(current_user,
          type: Category,
          return: :query
        )
        # `:settings` is preloaded so per-group settings reads (e.g. `read_default_content_visibility/2`)
        # don't issue N+1 queries when iterating the result.
        |> proload(edge: [object: [:tree, :settings, :peered]])
        |> debug("querry")
        |> repo().many_paginated(opts)
      end

    # a follow of an archived group persists (`Categories.soft_delete/2`), and the left join loads it with no object, so a `nil` object drops it here. Otherwise it would become an object-less map that crashes anything expecting a `%Category{}`, such as the GraphQL `character` field's Dataloader
    followed_categories =
      for f <- e(followed, :edges, []),
          c = e(f, :edge, :object, nil) do
        # is_nil(e(c, :deleted_at, nil)) do
        Map.put(c, :path, e(c, :tree, :path, []))
      end
      |> Tree.arrange()

    {followed_categories, e(followed, :page_info, [])}
  end

  @doc """
  The user's pinned groups in sidebar order, with their visible direct topics as `[{group, [{topic, []}]}]`.
  Pin (not follow/bookmark) drives sidebar visibility. Admin-curated instance pins come first, in
  the admin-set order (`Pins.rank_pin(_, :instance, _)`), followed by the user's own pins.
  """
  def my_pinned_tree(current_user) do
    groups =
      if pins = Extend.maybe_module(Bonfire.Social.Pins) do
        current_user
        |> pins.sidebar_pinned_object_ids()
        |> load_categories_ordered()
      else
        []
      end

    topics =
      Bonfire.Classify.Categories.list_topics_for_groups(groups, current_user: current_user)

    Enum.map(groups, fn group ->
      {group, Enum.map(Map.get(topics, group.id, []), &{&1, []})}
    end)
  end

  @doc "One group or topic loaded as the sidebar's tree loads its rows (see `load_categories_ordered/1`), for a row that appears while it is open. nil if there is none (or it is archived)."
  def load_sidebar_category(nil), do: nil
  def load_sidebar_category(id), do: load_categories_ordered([id]) |> List.first()

  @doc "Instance-pinned groups in admin order (`Pins.rank_pin(_, :instance, _)`), for the admin reorder UI."
  def instance_pinned_groups do
    if pins = Extend.maybe_module(Bonfire.Social.Pins),
      do: pins.instance_pinned_object_ids() |> load_categories_ordered(),
      else: []
  end

  # load the given group ids preserving order, dropping archived ones. A pin persists past `soft_delete/2`, which deletes the group's row (it marks the pointer deleted), so archived ones simply aren't found. One query: `:character`, `:profile` and `:settings` (the picked icon and colour) are joined via proload too (no separate maybe_preload round-trips), and so is the uploaded image (`profile: :icon`), which the sidebar shows when no icon is picked. `:peered` for the sidebar's follow toggle, which would otherwise preload it per row
  defp load_categories_ordered([]), do: []

  defp load_categories_ordered(ids) do
    # from(c in Category, where: c.id in ^ids and is_nil(c.deleted_at))
    by_id =
      from(c in Category, where: c.id in ^ids)
      # `:sensitive` so the sidebar leaves out the icon of a group marked sensitive
      |> proload([:tree, :settings, :character, :peered, :sensitive, profile: :icon])
      |> repo().many()
      |> Map.new(&{&1.id, &1})

    ids |> Enum.map(&Map.get(by_id, &1)) |> Enum.reject(&is_nil/1)
  end

  @doc """
  Lists the current user's archived (soft-deleted) groups they're allowed to restore.

  Reuses the same follow-based source as the sidebar (follows persist past `soft_delete/2`),
  keeping only soft-deleted groups the user can update.
  """
  def my_archived_groups(current_user, _opts \\ []) do
    # the ids they follow rather than a join on the groups: archiving deletes a group's row (`Categories.soft_delete/2`) and leaves its pointer, which the follow points at
    followed_ids =
      if follows = Extend.maybe_module(Bonfire.Social.Graph.Follows) do
        follows.query([subjects: current_user],
          skip_boundary_check: true,
          preload: :skip
        )
        |> select([edge: edge], edge.object_id)
      end

    archived =
      for c <-
            if(followed_ids,
              do: Bonfire.Classify.Categories.archived_groups(followed_ids),
              else: []
            ),
          ensure_update_allowed(current_user, c, include_deleted: true) do
        Map.put(c, :path, e(c, :tree, :path, []))
      end

    {archived, nil}
  end

  def arrange_categories_tree(categories) do
    categories
    |> Enum.map(fn c ->
      c
      |> Map.put(:path, e(c, :tree, :path, []))
    end)
    |> Tree.arrange()
  end

  # `opts` reach the boundary checks, eg. `include_deleted: true` for an archived group, whose pointer is deleted
  def ensure_update_allowed(user, c, opts \\ []) do
    # the instance's admins have authority over the groups it hosts, so a group whose own moderators can't reach its settings can still be fixed
    group_manager?(user, c, opts) || (not is_nil(user) and instance_admin?(user))
  end

  @doc "Whether `user` is signed in as an instance admin, who manages the groups the instance hosts whether or not they moderate them (`ensure_update_allowed/3`)."
  def instance_admin?(user),
    do:
      Utils.maybe_apply(Bonfire.Me.Accounts, :is_admin!, [user], fallback_return: false) ==
        true

  @doc "Whether `user` manages `group` only as an instance admin: a group hosted here, which they don't manage as its creator or moderator. What the group's settings tell them."
  def managing_as_instance_admin?(user, group) do
    not is_nil(user) and user != :skip_boundary_check and
      not group_manager?(user, group, []) and
      Bonfire.Classify.Categories.hosted_here?(group) and instance_admin?(user)
  end

  @doc "Whether `user` is one of the group's own managers: its creator, or whoever holds `:edit` or `:mediate` on it (its moderators). Instance admins aren't counted here, see `ensure_update_allowed/3`."
  def group_manager?(user, c, opts \\ []) do
    # debug(user)

    not is_nil(user) and
      ((user == :skip_boundary_check or
          Types.uid(user) ==
            (e(c, :creator, :id, nil) ||
               e(c, :created, :creator_id, nil))) ||
         Bonfire.Boundaries.can?(user, :edit, c, opts) ||
         Bonfire.Boundaries.can?(user, :mediate, c, opts))
  end

  @doc "Whether `user` may create a topic in `group`: the group's managers (creator, `:edit` or `:mediate`). Shared by the topic-creation handler and the UI that offers the button, so the two can't disagree."
  def can_create_topic?(user, group), do: ensure_update_allowed(user, group)

  # def ensure_delete_allowed(user, c) do
  #   if user.local_user.is_instance_admin or user.id == ((c, :creator, :id, nil) || (c, :created, :creator_id, nil)) do
  #     :ok
  #   else
  #     GraphQL.not_permitted("to delete this")
  #   end
  # end

  def publish(creator, verb, item, attrs, for_module \\ __MODULE__) do
    # TODO: add bespoke AP callbacks to Categories?
    # if Extend.module_enabled?(ValueFlows.Util) and
    #      function_exported?(ValueFlows.Util, :publish, 4) do
    #   ValueFlows.Util.publish(creator, verb, item, attrs: attrs)
    #   |> debug()
    # else
    case Utils.maybe_apply(Bonfire.Social.Objects, :publish, [
           creator,
           verb,
           item,
           attrs,
           for_module
         ]) do
      # |> debug("publllished1")
      {:ok, nil} ->
        {:ok, item}

      other ->
        Utils.maybe_apply(Bonfire.Social.Activities, :activity_under_object, [other])
    end

    # |> debug("publllished2")

    #   |> debug()
    # end
  end

  @doc """
  Publishes an object that already exists in the first of `groups` the creator may tag, for objects that arrive without running an epic (so without the Tag act): that group becomes its tree parent and its `Bonfire.Classify.Boundaries.acl_ids_for_published_in/1` ACLs are attached, the same two things the Tag act and `SetBoundaries` do for an object being created.
  """
  def publish_existing_in(object, creator, groups) do
    with tags when not is_nil(tags) <- Extend.maybe_module(Bonfire.Social.Tags),
         %{} = group <-
           tags.maybe_boostable_categories(creator, List.wrap(groups))
           |> List.first(),
         %{} = group <- repo().maybe_preload(group, :tree) do
      Tree.changeset(%Tree{id: Types.uid(object)}, %{
        parent: group,
        custodian: e(group, :tree, :custodian_id, nil) || group
      })
      |> repo().insert(on_conflict: :nothing)

      Bonfire.Boundaries.Controlleds.add_acls(
        object,
        Bonfire.Classify.Boundaries.acl_ids_for_published_in(group),
        skip_boundary_check: true
      )
    end
  end
end
