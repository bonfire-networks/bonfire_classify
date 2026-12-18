defmodule Bonfire.Classify.Boundaries do
  @moduledoc """
  Manages the 4 boundary dimensions for groups:
    1. membership   — who can join
    2. visibility   — who can see/read the group
    3. participation — who can post/interact
    4. default_content_visibility — how posts in the group federate (stored in group settings; used to pre-populate the composer's boundary selector when posting in the group)

  The first 3 dimensions are applied as preset ACL bundles on the group object itself.
  For `preview*` visibility slugs an extra per-group :read grant is added to the group's own members circle, since "see but not read for non-members" requires a targeted circle grant that can't be expressed as a global ACL bundle.

  `default_content_visibility` is only stored in group settings — the post's own boundary is set at publish time by the smart input using `to_boundaries`.
  """

  use Bonfire.Common.Utils
  use Bonfire.Common.Repo

  alias Bonfire.Boundaries.Scaffold.Groups, as: ScaffoldGroups
  alias Bonfire.Boundaries.Controlleds
  alias Bonfire.Boundaries.Acls
  alias Bonfire.Social.Objects

  # the roles `regrant_role/4` is allowed to take away, so changing participation cannot silently revoke anything granted for another reason
  @participation_roles [:interact, :contribute]

  @doc """
  Initialises all boundaries for a newly created category. Called once from `Categories.do_create`.

  For `:group` type: creates the members circle, resolves and applies dimensional ACLs, grants the creator `:administer`, grants the members circle access, and stores `default_content_visibility`.

  For other types: just grants the creator the `:administer` role on the category.
  """
  def init_boundaries(type, group, creator, attrs) when is_binary(type) do
    case Types.maybe_to_atom(type) do
      type when is_binary(type) ->
        error(type, "Type not supported for boundary initialisation")

      type_atom ->
        init_boundaries(type_atom, group, creator, attrs)
    end
  end

  def init_boundaries(:group, group, creator, attrs) do
    dims =
      Map.take(attrs, [:membership, :visibility, :participation, :default_content_visibility])

    with {:ok, {active_slugs, visibility, participation, default_content_visibility}} <-
           resolve_dims(dims),
         _ = info(active_slugs, "init_boundaries :group: boundary slugs"),
         {:ok, _} <- ScaffoldGroups.create_default_boundaries(group, creator),
         :ok <- apply_slugs(group, creator, active_slugs, nil),
         :ok <- grant_creator_administer(creator, group),
         :ok <- sync_activity_pub_visibility(group, visibility, creator),
         :ok <- maybe_apply_participation_custom(group, creator, participation),
         :ok <- grant_member_access(group, visibility, participation, creator),
         {:ok, group} <-
           store_default_content_visibility(group, default_content_visibility, creator) do
      # NOTE: the preset a group was created from is NOT stored. It is computable from the dimensions (`Presets.preset_slug_from_dims/1`), and a stored copy only goes stale the first time someone edits the boundaries, which is what `group_icon/2` used to show. `attrs[:preset_slug]` is still accepted as INPUT, since it selects the dimensions this group starts with.

      {:ok, group}
    end
  end

  def init_boundaries(_type, category, creator, attrs) do
    with :ok <- grant_creator_administer(creator, category),
         :ok <- init_topic_visibility(category, creator, e(attrs, :parent_category, nil)) do
      {:ok, category}
    end
  end

  defp grant_creator_administer(nil, _group), do: :ok

  defp grant_creator_administer(creator, group) do
    Controlleds.grant_role(creator, group, :administer, [scope: group] ++ acting_as(creator))

    :ok
  end

  # A topic nested in a group: mirror the parent group's audience so the same people who can see the group can see (and members can participate in) the topic.
  defp init_topic_visibility(topic, creator, %{id: _} = parent_group),
    do: apply_parent_boundaries(topic, parent_group, creator)

  # A top-level topic (no parent group): default to public.
  defp init_topic_visibility(topic, creator, _no_parent) do
    apply_visibility_slug(topic, creator, "global")
  end

  @doc """
  Gives a topic its parent group's audience: the group's visibility, whether it federates, and the role its members circle holds. The one place that does it, for a topic made now (`init_topic_visibility/3`) and for one that catches up with a group whose boundaries changed (`apply_to_topics/3`), so the two can't diverge.

  Safe to re-run: the topic's current dimension ACLs are replaced, and the members circle's participation role is regranted, not added. `creator` is whoever acts (a person, or the topic itself once the caller has checked who may).
  """
  def apply_parent_boundaries(topic, parent_group, creator) do
    dims = Bonfire.Boundaries.Presets.group_dimension_slugs(parent_group)

    # NOTE: no "global" fallback here — a restrictive group (e.g. members:private) has no detectable visibility slug, and the topic must stay restricted, readable only via the parent's members circle grant below.
    with :ok <- apply_visibility_slug(topic, creator, dims[:visibility]),
         :ok <- sync_activity_pub_visibility(topic, dims[:visibility], creator),
         :ok <- grant_parent_members_access(topic, parent_group, dims, creator) do
      :ok
    end
  end

  @doc """
  Applies a group's boundaries to the given topics (ids) of it, which only copy them when they are made. Checked once, as for changing the group's settings (`Bonfire.Classify.ensure_update_allowed/2`); only direct topics of the group are touched, whatever ids are sent. `{:ok, ids}` of the topics applied to.
  """
  def apply_to_topics(group, user, topic_ids) do
    with {:ok, group} <- loaded_group(group),
         true <- Bonfire.Classify.ensure_update_allowed(user, group) || {:error, :unauthorized} do
      topic_ids = List.wrap(topic_ids)

      Bonfire.Classify.Categories.list_topics_for_groups([group], current_user: user)
      |> Map.get(id(group), [])
      |> Enum.filter(&(id(&1) in topic_ids))
      |> Enum.reduce_while({:ok, []}, fn topic, {:ok, done} ->
        # the topic itself acts, as `replace/4` does for the group once `prechecked`: the check above is the one that counts, and a moderator holds no `:configure` on a topic
        case apply_parent_boundaries(topic, group, topic) do
          :ok -> {:cont, {:ok, [id(topic) | done]}}
          error -> {:halt, error}
        end
      end)
    end
  end

  # Applies a visibility slug to the object.
  #
  # A slug naming no global ACLs is still applied, because `apply_slugs/4` is also what attaches `:object_default_boundaries`. A topic is an actor with a character of its own, so it is blockable like any other, and those ACLs are how a block reaches it: `cannot_discover_if_silenced` denies `:see` to the topic's own `silence_me` circle, which `Blocks.mutate/4` fills with whoever silenced it. Skipping the call for empty-signature slugs left the topics inside the most restrictive groups as the only ones that could not be silenced.
  #
  # An unknown slug is skipped, since `boundaries_normalise_direct/1` reads anything it does not recognise as an ACL id.
  defp apply_visibility_slug(object, creator, slug) do
    if is_binary(slug) and Map.has_key?(Bonfire.Common.Config.get!(:preset_acls), slug) do
      apply_slugs(object, creator, [slug], nil)
    else
      # no slug to apply (a members-only group), but what the object had before must not stay: `apply_slugs/4` is what removes it otherwise. Nothing to remove for an object made just now
      remove_current_dim_acls(object, creator)
    end
  end

  @doc "Lets a topic's parent group members follow it when the group's visibility carries no `:follow` (a members-only group), as a topic made today is set up (`grant_parent_members_access/4`). For topics made before that, by `Bonfire.Classify.TopicMembersFollow.DataMigration`. Safe to re-run: the grant is an upsert."
  def grant_parent_members_follow(topic, parent_group) do
    with {:ok, circle} <- ScaffoldGroups.members_circle(parent_group) do
      maybe_grant_members_follow(
        circle,
        topic,
        Bonfire.Boundaries.Presets.group_dimension_slugs(parent_group)[:visibility],
        :data_migration
      )
    end
  end

  # Grants the parent group's members circle the same role on the topic that the group grants its members (so members keep read + participation in the topic), and, as for the group, `:follow` when the group's visibility carries none
  defp grant_parent_members_access(topic, parent_group, dims, creator) do
    with {:ok, circle} <- ScaffoldGroups.members_circle(parent_group) do
      with :ok <-
             regrant_role(
               circle,
               topic,
               members_role_for_participation_slug(dims[:participation]),
               creator
             )
             |> ok_or_error() do
        maybe_grant_members_follow(circle, topic, dims[:visibility], creator)
      end
    end
  end

  # Takes a PARTICIPATION slug and answers what the MEMBERS circle gets, which is why `"moderators"` maps to the lesser role: only moderators may post there, so members read and react. The moderators circle is granted `:contribute` separately, by `maybe_apply_participation_custom/3`.
  defp members_role_for_participation_slug("moderators"), do: :interact
  defp members_role_for_participation_slug(_), do: :contribute

  @doc """
  Layer-2 toggle definitions from `:bonfire_classify, :layer2_toggles` config. The `label`/ `description`/`help` strings use `l/1` in config (evaluated once at boot under the default locale), so they're re-localised per-request for display via the shared `localise_tree/3`.
  """
  def layer2_toggles do
    Bonfire.Common.Config.get(:layer2_toggles, [], :bonfire_classify)
    |> Enum.map(&localise_tree(&1, Bonfire.Classify))
  end

  @doc "Ordered list of group preset slugs, from `:bonfire_classify, :group_preset_order` config."
  def group_preset_order do
    Bonfire.Common.Config.get(:group_preset_order, [], :bonfire_classify)
  end

  @doc "Default group preset slug, from `:bonfire_classify, :group_default_preset` config."
  def group_default_preset do
    Bonfire.Common.Config.get(:group_default_preset, nil, :bonfire_classify)
  end

  @doc "Whether a Layer 2 toggle is locked for the given preset (from `layer2_locked` in the preset's config)."
  def layer2_locked?(preset_slug, key) do
    key in Bonfire.Common.Config.get(
      [:group_presets, preset_slug, :layer2_locked],
      [],
      :bonfire_classify
    )
  end

  @doc """
  Derives the layer2 toggle state from a group's current dimension slugs.
  Mirrors the logic in `Bonfire.UI.Groups.GroupBoundaryEditorLive.derive_layer2_state/2`.

  TODO: `:discoverable`, `:nonmembers_may_post`, `:federate` mappings are currently hardcoded here and in `dims_from_layer2_overrides/2`; they should instead be driven by config (e.g. each `layer2_toggles` entry declaring which dim key/value it maps to).
  """
  def layer2_from_dims(%{} = dims) do
    visibility = dims[:visibility]

    vis_opts = Bonfire.Boundaries.Presets.dimension_options(:visibility)

    %{
      discoverable: get_in(vis_opts, [visibility, :role]) == :preview_discover,
      joins_need_approval: dims[:membership] == "on_request",
      nonmembers_may_post: nonmembers_may_post?(dims[:participation]),
      federate: federated_scope?(visibility)
    }
  end

  @doc """
  Translates a layer2 toggle override map (e.g. `%{discoverable: true}`) into updated
  dimension slug attrs. Mirrors `apply_layer2_to_primitives` in the group boundary editor UI.

  TODO: currently hardcoded — should be config-driven (see `layer2_from_dims/1`).
  """
  def dims_from_layer2_overrides(current_dims, overrides) do
    # parsed once for every toggle: form params arrive as strings, where plain truthiness reads "false" as on, and a value that is neither changes nothing, since the toggles have opposite polarity and either reading would be permissive for one of them
    Enum.reduce(overrides, current_dims, fn {key, val}, dims ->
      case Types.maybe_to_boolean(val) do
        nil -> dims
        on? -> apply_layer2_override(dims, key, on?)
      end
    end)
  end

  defp apply_layer2_override(dims, key, on?) when key in [:discoverable, "discoverable"],
    do: swap_visibility_for_role(dims, if(on?, do: :preview_discover, else: :unlisted_read))

  defp apply_layer2_override(dims, key, on?)
       when key in [:joins_need_approval, "joins_need_approval"],
       do: Map.put(dims, :membership, membership_for_approval(dims, on?))

  defp apply_layer2_override(dims, key, on?)
       when key in [:nonmembers_may_post, "nonmembers_may_post"],
       do: Map.put(dims, :participation, participation_for_nonmembers(dims, on?))

  # also carries who may join and post into the new scope, when that is "anyone in the scope" rather than a member list or a review process: otherwise a federated group is one remote people can see but not join or post in
  defp apply_layer2_override(dims, key, on?) when key in [:federate, "federate"] do
    target_scope = if on?, do: "global", else: "nonfederated"

    dims
    |> swap_dim_for_scope(:visibility, target_scope)
    |> swap_dim_for_scope(:default_content_visibility, target_scope)
    |> rescope_dim(:membership, &free_to_join?/1)
    |> rescope_dim(:participation, &nonmembers_may_post?/1)
  end

  defp apply_layer2_override(dims, _key, _on?), do: dims

  defp rescope_dim(dims, dim, kind?) do
    if kind?.(dims[dim]),
      do: Map.put(dims, dim, scoped_dim_slug(dims, dim, kind?)),
      else: dims
  end

  # `federate` enacts both layer-3 dimensions that carry the federated/nonfederated distinction: the group's own `visibility`, and the `default_content_visibility` its posts get. Moving only the first federates an empty shell, since the group would relay posts whose boundary keeps them off the wire.
  #
  # Both dimensions are laid out as the same scope × role grid, so moving one between scopes means finding its slug in the target scope with the SAME access role: federating a discoverable group leaves it discoverable rather than promoting it to fully readable. The global-scope DCV slugs are spelled `public*` rather than `global*`, which `Presets.slug_scope/1` already resolves.
  #
  # A `members`-scope slug is left alone, as is a dimension that was never set: "members only" has no federated-vs-local counterpart, and taking the same-role slug in another scope would publish a private group.
  defp swap_dim_for_scope(dims, dim, target_scope) do
    current = dims[dim]
    opts = Bonfire.Boundaries.Presets.dimension_options(dim)
    current_role = get_in(opts, [current, :role])

    if is_nil(current_role) or Bonfire.Boundaries.Presets.slug_scope(current) == "members" do
      dims
    else
      new_slug =
        Bonfire.Boundaries.Presets.dimension_slug_order(dim)
        |> Enum.find(current, fn slug ->
          Bonfire.Boundaries.Presets.slug_scope(slug) == target_scope and
            get_in(opts, [slug, :role]) == current_role
        end)

      Map.put(dims, dim, new_slug)
    end
  end

  defp swap_visibility_for_role(dims, target_role) do
    current_vis = dims[:visibility]

    vis_opts = Bonfire.Boundaries.Presets.dimension_options(:visibility)
    vis_order = Bonfire.Boundaries.Presets.dimension_slug_order(:visibility)

    current_scope = Bonfire.Boundaries.Presets.slug_scope(current_vis)

    new_vis =
      Enum.find(vis_order, current_vis, fn slug ->
        Bonfire.Boundaries.Presets.slug_scope(slug) == current_scope and
          get_in(vis_opts, [slug, :role]) == target_role
      end)

    Map.put(dims, :visibility, new_vis)
  end

  @doc """
  Whether a visibility preset federates, so people on other servers can find the group by its address: any scope but those kept to this instance.

      iex> Bonfire.Classify.Boundaries.federated_scope?("global")
      true
      iex> Bonfire.Classify.Boundaries.federated_scope?("nonfederated")
      false
      iex> Bonfire.Classify.Boundaries.federated_scope?("local:preview")
      false
  """
  def federated_scope?(slug) when is_binary(slug),
    do: Bonfire.Boundaries.Presets.slug_scope(slug) not in ["nonfederated", "local"]

  def federated_scope?(_), do: false

  # The participation slugs split into two kinds: scoped ones naming a population outside the group (`anyone`, `local:contributors`, `archipelago:contributors`) and member-list ones (`group_members`, `moderators`). That split, not the word "anyone", is what the toggle decides — `local:contributors` lets non-members post while being nothing like "anyone".
  defp nonmembers_may_post?(slug) when is_binary(slug),
    do: slug == "anyone" or String.ends_with?(slug, ":contributors")

  defp nonmembers_may_post?(_), do: false

  # Which population "non-members" means depends on the group's own reach, so the toggle picks the contributors slug in the group's participant scope rather than a fixed one: `anyone` for a federated group, `local:contributors` for a local one.
  #
  # Unlike visibility and DCV, the participation slugs carry no `role`, so there is nothing to match on but the scope — and there is no `nonfederated` participation slug, because a group that does not federate has only local users to draw on (see `participant_scope_for/1`).
  defp participation_for_nonmembers(dims, on?) do
    if on? do
      scoped_dim_slug(dims, :participation, &nonmembers_may_post?/1)
    else
      "group_members"
    end
  end

  # Whether a membership slug lets people join without review, as opposed to the process-based `on_request` / `invite_only`. Like participation, these are the scoped ones.
  defp free_to_join?(slug) when is_binary(slug),
    do: slug == "open" or String.ends_with?(slug, ":members")

  defp free_to_join?(_), do: false

  defp membership_for_approval(dims, on?) do
    if on? do
      "on_request"
    else
      scoped_dim_slug(dims, :membership, &free_to_join?/1)
    end
  end

  # Picks the slug of a given kind in the group's participant scope, keeping the current one when the scope has none (a `members:private` group has no outward-facing counterpart, and widening it to another scope's slug would publish it).
  defp scoped_dim_slug(dims, dim, kind?) do
    scope = participant_scope_for(dims[:visibility])

    Bonfire.Boundaries.Presets.dimension_slug_order(dim)
    |> Enum.find(dims[dim], fn slug ->
      kind?.(slug) and Bonfire.Boundaries.Presets.slug_scope(slug) == scope
    end)
  end

  # The scope of people who can ACT in a group, derived from the scope of those who can SEE it. The two coincide except for `nonfederated`, which has no participation or membership slug of its own: a group visible to guests on this instance but sent nowhere can only be joined and posted in by local users, so its participant scope is `local`.
  defp participant_scope_for(visibility) do
    case Bonfire.Boundaries.Presets.slug_scope(visibility) do
      "nonfederated" -> "local"
      scope -> scope
    end
  end

  @doc """
  Resolves a boundary change request into dimension slugs.

  A caller expresses a change in up to three ways, and they layer in this order: a `:preset` names a whole set of dimensions, `:dims` overrides individual ones, and `:overrides` are the layer-2 toggles, which are read back OUT of the dimensions they enact. Anything a caller does not mention keeps `current_dims`.

  Pure, so the create path can put the result into its create attrs while the edit path hands it to `replace/4`. Both then apply ONCE: resolving the toggles here rather than re-applying afterwards means a request that names both a preset and a toggle does not write the group's boundaries twice, with the second write reading the first back through lossy detection.

  Returns `{:ok, dims}`, or `{:error, reason}` when a dimension is named but left empty. A slug the dimension doesn't offer is refused when the dims are applied (`resolve_dims/1`), which creation and `replace/4` both go through.
  """
  def resolve_changes(%{} = changes, current_dims \\ %{}) do
    base =
      case Bonfire.Boundaries.Presets.group_preset_meta(changes[:preset]) do
        %{} = meta ->
          Map.take(meta, [:membership, :visibility, :participation, :default_content_visibility])

        _ ->
          current_dims
      end

    with {:ok, dims} <- merge_valid_dims(base, changes[:dims] || %{}) do
      {:ok, dims_from_layer2_overrides(dims, changes[:overrides] || %{})}
    end
  end

  # A slug the dimension does not offer is refused by `resolve_dims/1`, once, rather than here as well: `boundaries_normalise_direct/1` reads anything it does not recognise as an ACL id, so an unoffered slug would silently become no boundary at all
  defp merge_valid_dims(base, dims) do
    dims
    |> Enum.reduce_while({:ok, base}, fn {dim, slug}, {:ok, acc} ->
      cond do
        # named but left empty, eg. cleared by a visibility pick: refused rather than filled in with a default for the person (see `unchosen_dims/1`)
        slug == "" ->
          {:halt, error(dim, "No option chosen for dimension")}

        # whether the slug is offered is checked once, by `resolve_dims/1`, which every write of these dims goes through
        # is_nil(slug) or dim == :participation ->
        #   {:cont, {:ok, Map.put(acc, dim, slug)}}
        #
        # slug in Bonfire.Boundaries.Presets.dimension_slug_order(dim) ->
        #   {:cont, {:ok, Map.put(acc, dim, slug)}}
        #
        # true ->
        #   {:halt, error(slug, "Not an available option for #{dim}")}

        true ->
          {:cont, {:ok, Map.put(acc, dim, slug)}}
      end
    end)
  end

  @doc "The group boundary fields a request names but leaves empty (`\"\"`), eg. one a visibility pick cleared in the form: saving refuses them rather than filling in a default for the person. A field the request doesn't name isn't one of them (a preset or the defaults supply it)."
  def unchosen_dims(%{} = dims) do
    for dim <- [:membership, :visibility, :participation, :default_content_visibility],
        Map.get(dims, dim) == "",
        do: dim
  end

  @doc """
  Resolves a boundary change request and applies it, in one pass.

  The entry point for both the group settings UI and the GraphQL API, so that the same request produces the same boundaries whichever asked. See `resolve_changes/2` for how the three kinds of change layer.
  """
  def apply_changes(group, creator, %{} = changes, opts \\ []) do
    # the settings UI and the API both call this with whoever is signed in, and the UI's event names the group by id, so managing the group is checked here: its creator, or someone who may edit or moderate it, as for the rest of its settings
    with {:ok, group} <- loaded_group(group),
         true <-
           Bonfire.Classify.ensure_update_allowed(creator, group) ||
             {:error, :unauthorized},
         current_dims = Bonfire.Boundaries.Presets.group_dimension_slugs(group),
         {:ok, dims} <- resolve_changes(changes, current_dims) do
      # the preset the group is coming FROM, which is what `replace/4` needs in order to take its old ACLs away. Derived here from the dims already loaded, so `replace/4` does not query for them a second time
      opts =
        Keyword.put_new_lazy(opts, :previous_preset, fn ->
          Bonfire.Boundaries.Presets.preset_slug_from_dims(current_dims)
        end)

      # `prechecked` because `ensure_update_allowed` above is the one check, and it lets group moderators in, who hold no `:configure` for the writes to check again
      replace(group, creator, dims, Keyword.put(opts, :prechecked, true))
    end
  end

  # the UI's event names the group by id
  defp loaded_group(id) when is_binary(id) do
    case Bonfire.Classify.Categories.get(id, skip_boundary_check: true) do
      {:ok, group} -> {:ok, group}
      _ -> {:error, :unauthorized}
    end
  end

  defp loaded_group(group), do: {:ok, group}

  @doc """
  Sets a group's four boundary dimensions to exactly these, applying the ACL presets and storing `default_content_visibility` in the group's settings.

  REPLACES rather than merges: a dimension this map does not name is not left alone, it goes to `resolve_dims/1`'s default. So `replace(group, creator, %{membership: "open"})` also resets the group's visibility to `local:unlisted`. Callers who mean "change these, keep the rest" want `apply_changes/4`.

  The caller that wants exactly this is a mirrored remote group (`Categories.reapply_remote_declarations/2`): the remote community is the authority on its own rules, so when it stops declaring something the mirror should fall back to the default rather than keep what it last said.

  ## Examples

      iex> Bonfire.Classify.Boundaries.replace(group, creator, %{
      ...>   membership: "on_request",
      ...>   visibility: "preview",
      ...>   participation: "group_members",
      ...>   default_content_visibility: "public"
      ...> })
  """
  def replace(group, creator, %{} = dims, opts \\ []) do
    # what the search index reads of it, as `Categories.update/4` loads before indexing
    group = repo().maybe_preload(group, [:profile, character: [:actor]])

    # Derive it when the caller has not said, rather than defaulting to nil: without a previous preset the old dimension ACLs are left behind, and the caller gets a group that quietly keeps its former boundaries. A caller mid-edit (the settings UI) knows better than the stored state and passes its own.
    previous_preset =
      Keyword.get(opts, :previous_preset) ||
        Bonfire.Boundaries.Presets.preset_slug_from_dims(
          Bonfire.Boundaries.Presets.group_dimension_slugs(group)
        )

    # `prechecked: true` is for a caller that has already checked that `creator` may reset this group's boundaries (eg. `Categories.convert/3`, whose moderators may, though they hold no `:configure`), so the writes are the group's own
    writer = if Keyword.get(opts, :prechecked) == true, do: group, else: creator

    with {:ok, {active_slugs, visibility, participation, default_content_visibility}} <-
           resolve_dims(dims),
         _ = debug(active_slugs, "active ACL slugs to apply"),
         :ok <- apply_slugs(group, writer, active_slugs, previous_preset),
         :ok <- sync_activity_pub_visibility(group, visibility, writer),
         :ok <- maybe_apply_participation_custom(group, writer, participation),
         :ok <- grant_member_access(group, visibility, participation, writer),
         {:ok, group} <-
           store_default_content_visibility(group, default_content_visibility, writer) do
      # its visibility decides which search index it belongs in, so it is reindexed once its new ACLs are on, and search moves it out of the index it no longer belongs in
      maybe_apply(Bonfire.Search, :maybe_index, [group, nil, creator], creator)

      maybe_federate_actor_update(group)
      :ok
    end
  end

  @doc """
  Federates an actor `Update` for a group whose actor has changed.

  A group's rules are part of what its actor DECLARES (`postingRestrictedToMods`, `openness`, `manuallyApprovesFollowers`, the moderators collection), so a change to any of them is an actor `Update` — without one, a remote mirror keeps enforcing whatever the group declared when it was first fetched. Called for a dimension change here, and from `Categories.update/4` for a profile edit (name, summary, images), which a mirror otherwise keeps showing as it was.

  Only for groups we host: `apply/3` is also what applies a MIRRORED group's declarations on the way in (`Categories.update_remote_actor/2` → `reapply_remote_declarations/2`), where announcing them would be speaking for someone else's community. The push gates on the group's own boundaries too, so a nonfederated one stays silent.
  """
  def maybe_federate_actor_update(group) do
    # preloaded here, for the push below too: its own locality check raises rather than guessing when `peered` is missing, and the rescue would then silently send nothing
    group = Bonfire.Classify.Categories.preload_group(group)

    if local_ap_actor(group) do
      best_effort_federate("actor update", fn ->
        maybe_apply(Bonfire.Federate.ActivityPub.Outgoing, :push_actor_update, [group],
          fallback_return: nil
        )
      end)
    end
  end

  @doc """
  Federates the `Delete` that announces archiving a group, from `user`, who archived it.

  Archiving is what Lemmy calls deleting a community: reversible, by an `Undo` of this `Delete`. Sending it also stores the tombstone the group is served as until it is unarchived, which is what lets a peer verify the `Delete` (it acts on one only once the origin stops serving the object). `ap_actor` is read by the caller BEFORE archiving (`local_ap_actor/1`), since an archived group is no longer found by the lookups that format its actor.
  """
  def maybe_federate_archive(_group, _user, nil, _recipients), do: nil

  def maybe_federate_archive(group, user, ap_actor, recipients) do
    best_effort_federate("archive", fn ->
      if social = maybe_module(Bonfire.Social),
        do:
          social.maybe_federate(user, :delete, group, nil,
            ap_object: ap_actor,
            ap_bcc: recipients
          )
    end)
  end

  @doc """
  Who an archive's `Delete` goes to: the group's followers elsewhere, read BEFORE archiving, as the delete epic reads them before deleting (`Bonfire.Social.Acts.Objects.Delete`). The `Delete` is addressed to the group's followers collection, which can't be resolved once the group is archived, so delivery would find nobody to send it to.
  """
  def archive_recipients(nil), do: []

  def archive_recipients(ap_actor) do
    ActivityPub.Actor
    |> maybe_apply(:get_external_followers, [ap_actor, :deletion], fallback_return: [])
    |> then(
      &maybe_apply(Bonfire.Federate.ActivityPub.AdapterUtils, :ids_or_object_ids, [&1],
        fallback_return: []
      )
    )
  end

  @doc """
  Federates the restoring of an archived group (`Categories.unarchive/2`), from `user`, who restored it: an `Undo` of the archive's `Delete`, then an actor `Update` (`Outgoing.push_undelete/2`). Only for groups we host, once restored, so the group's lookups find it again.
  """
  def maybe_federate_unarchive(group, user) do
    # preloaded here, for the pushes too (as in `maybe_federate_actor_update/1`): their locality checks raise rather than guess when `peered` is missing, and the rescue would then silently send nothing
    group = Bonfire.Classify.Categories.preload_group(group)

    if local_ap_actor(group) do
      best_effort_federate("unarchive", fn ->
        maybe_apply(Bonfire.Federate.ActivityPub.Outgoing, :push_undelete, [user, group],
          fallback_return: nil
        )
      end)
    end
  end

  @doc """
  The AP actor of a group we host that has already federated, or nil: what an outgoing `Update` or `Delete` of the group is about.

  Only for groups we host: `apply/3` is also what applies a MIRRORED group's declarations on the way in, where announcing them would be speaking for someone else's community. And only once it has an actor: an `Update` for a group that never federated has nobody to reach and nothing to update, and serialising its actor to send one would GENERATE signing keys for a group that never needed them.
  """
  def local_ap_actor(group) do
    # `character: [:peered]` rather than a bare `:peered`, and loaded HERE rather than left to the locality check, which deliberately raises rather than guessing when it is missing
    group = Bonfire.Classify.Categories.preload_group(group)

    if maybe_apply(Bonfire.Federate.ActivityPub.AdapterUtils, :is_local?, [group],
         fallback_return: false
       ) == true do
      case maybe_apply(ActivityPub.Actor, :get_cached, [[pointer: id(group)]],
             fallback_return: nil
           ) do
        {:ok, actor} -> actor
        _ -> nil
      end
    end
  end

  # a failure to TELL other instances must not undo the local change that prompted it: archiving, restoring and dimension edits all succeed whether or not the activity gets out, and `maybe_apply/4`'s fallback only covers a missing module, not a raise or exit from inside delivery
  defp best_effort_federate(what, fun) do
    fun.()
  rescue
    e -> error(e, "Could not federate the #{what}")
  catch
    :exit, e -> error(e, "Could not federate the #{what}")
  end

  @doc false
  def resolve_dims(%{} = dims) do
    membership = dims[:membership] || "on_request"
    visibility = dims[:visibility] || "local:unlisted"

    participation =
      dims[:participation] || default_participation_for(visibility) || "group_members"

    default_content_visibility =
      dims[:default_content_visibility] || default_content_visibility_for(visibility)

    # every write of a group's dimensions comes through here (creation via `init_boundaries/4`, edits via `replace/4`), so this is the one check: a slug the dimension doesn't offer grants nothing, and a group given one would exist without that boundary at all. `:participation` is exempt, since `maybe_apply_participation_custom/3` takes a CIRCLE ID there
    with :ok <-
           Bonfire.Boundaries.Dimensions.validate_slugs(
             membership: membership,
             visibility: visibility,
             default_content_visibility: default_content_visibility
           ) do
      preset_acls_map = Bonfire.Common.Config.get!(:preset_acls)

      # A group names its dimensions the way a post names `"public"` or `"mentions"`, so the filter asks whether `:preset_acls` KNOWS the slug, never whether it grants anything: `invite_only`, `members:private` and `group_members` grant nothing globally (their access is circle-granted) and still have to be named, since a boundary naming nothing at all reads as "the caller expressed no preference" further down and gets the configured default. An unknown slug is dropped because `boundaries_normalise_direct/1` reads anything it does not recognise as an ACL id.
      active_slugs =
        [membership, visibility, participation]
        |> Enum.filter(fn slug -> is_binary(slug) and Map.has_key?(preset_acls_map, slug) end)

      {:ok, {active_slugs, visibility, participation, default_content_visibility}}
    end
  end

  @doc """
  Returns the default visibility and participation slugs when a membership slug is selected.
  Used by UI components to cascade dimension defaults.
  """
  def cascade_from_membership("open"), do: %{visibility: "global", participation: "anyone"}

  def cascade_from_membership("local:members"),
    do: %{visibility: "local", participation: "local:contributors"}

  def cascade_from_membership("on_request"),
    do: %{visibility: "global", participation: "group_members"}

  def cascade_from_membership("invite_only"),
    do: %{visibility: "members:private", participation: "group_members"}

  def cascade_from_membership(_), do: %{}

  @doc """
  Returns the participation slug for a group that states a visibility but no participation of its own, since who may post follows from who may read.

  A visibility that withholds `:read` from non-members gives `group_members`: a contributor role carries `:read`, so contributing-by-default would hand the content to the very people the visibility keeps it from. Other local visibilities give `local:contributors`. `nil` leaves the choice to `resolve_dims/1`, which falls back to `group_members`.
  """
  def default_participation_for(visibility) do
    case visibility do
      v
      when v in [
             "members:private",
             "unlisted",
             "local:unlisted",
             "preview",
             "local:preview",
             "nonfederated:preview"
           ] ->
        "group_members"

      "local" <> _ ->
        "local:contributors"

      _ ->
        nil
    end
  end

  @doc """
  Returns the default `default_content_visibility` slug for a given group visibility slug.

  A `global` group is federated by definition, so its posts default to `public`. This is also the default every MIRRORED remote community currently lands on, since `Categories.create_remote/2` cascades an open membership to `global` visibility: a post written into a mirror exists in order to be sent back to that community, so a non-federating default there means the post never leaves.
  """
  def default_content_visibility_for("members:private"), do: "members:private"
  def default_content_visibility_for("local" <> _), do: "local"
  def default_content_visibility_for("global" <> _), do: "public"
  def default_content_visibility_for(_), do: "nonfederated"

  @doc """
  Returns scope strings (e.g. `["global", "nonfederated", "archipelago"]`) that should be disabled in the DCV scope selector based on the current group visibility slug.
  """
  def disabled_dcv_scopes(visibility) do
    # a scope is disabled when all its slugs are, so this follows the same caps
    disabled = disabled_default_content_visibility_options(visibility)

    for {scope, slugs} <-
          Bonfire.Boundaries.Presets.dimension_slug_order(:default_content_visibility)
          |> Enum.group_by(&Bonfire.Boundaries.Presets.slug_scope/1),
        Enum.all?(slugs, &(&1 in disabled)),
        do: scope
  end

  @doc """
  Returns the `default_content_visibility` slugs to disable for a group visibility slug: those that `cap_post_audience/2` would change anyway, so the settings offer only defaults that publishing keeps.
  """
  def disabled_default_content_visibility_options(nil), do: []

  def disabled_default_content_visibility_options(visibility) do
    Bonfire.Boundaries.Presets.dimension_slug_order(:default_content_visibility)
    |> Enum.reject(&(cap_post_audience(&1, visibility) == &1))
  end

  @doc """
  Returns the `:membership` or `:participation` slugs to disable for a group visibility slug: those letting people wider than who can reach the group join freely or post (eg. `open` or `anyone` in a group only users of this instance can see, or a public one that doesn't federate), per the `:participant_scopes_by_reach` config. The others (`on_request`, `invite_only`, `group_members`, `moderators`) are never disabled.
  """
  def disabled_options_by_reach(_dim, nil), do: []

  # who may post can't be wider than who may read: a visibility that shows the group but keeps its content for members (`:preview_discover`) offers no non-member posting, since a visitor without `read` gets the preview page, which has no composer
  def disabled_options_by_reach(:participation, visibility) when is_binary(visibility) do
    if get_in(Bonfire.Boundaries.Presets.dimension_options(:visibility), [visibility, :role]) ==
         :preview_discover do
      Bonfire.Boundaries.Presets.dimension_slug_order(:participation)
      |> Enum.filter(&nonmembers_may_post?/1)
    else
      disabled_by_reach(:participation, visibility)
    end
  end

  def disabled_options_by_reach(:membership, visibility),
    do: disabled_by_reach(:membership, visibility)

  defp disabled_by_reach(dim, visibility) do
    by_reach = Bonfire.Common.Config.get(:participant_scopes_by_reach, [], :bonfire_boundaries)
    reach = Enum.find_index(by_reach, &(&1 == participant_scope_for(visibility)))

    admits_non_members? =
      if dim == :membership, do: &free_to_join?/1, else: &nonmembers_may_post?/1

    Bonfire.Boundaries.Presets.dimension_slug_order(dim)
    |> Enum.filter(fn slug ->
      admits_non_members?.(slug) and
        (is_nil(reach) or
           (Enum.find_index(by_reach, &(&1 == Bonfire.Boundaries.Presets.slug_scope(slug))) ||
              reach + 1) > reach)
    end)
  end

  # Derived from the dimension's own `slug_order` rather than written out, because the hand-written lists went stale the moment the `*:quiet` slugs were renamed: they kept naming three slugs that no longer exist, so each branch disabled three fewer options than it appeared to and the whole `:unlisted_read` role was disabled nowhere. Deriving means the next rename cannot reopen that.
  # unused since `disabled_default_content_visibility_options/1` derives from `cap_post_audience/2`, which also reads the dimension's `slug_order`
  # defp dcv_slugs_in_scope(scope),
  #   do:
  #     Bonfire.Boundaries.Presets.dimension_slug_order(:default_content_visibility)
  #     |> Enum.filter(&(Bonfire.Boundaries.Presets.slug_scope(&1) == scope))
  #
  # defp dcv_slugs_outside_scope(scope),
  #   do:
  #     Bonfire.Boundaries.Presets.dimension_slug_order(:default_content_visibility)
  #     |> Enum.reject(&(Bonfire.Boundaries.Presets.slug_scope(&1) == scope))

  @doc """
  Reads the stored `default_content_visibility` from the object's settings.
  If the object has no stored value (e.g. a topic/subcategory), falls back to
  the parent category's setting, so topics inherit their parent group's DCV.

  The object's OWN `:settings` are preloaded first, because `Settings.get(scope: …)` reads what is on the struct and never loads it: handed a group whose settings assoc is unloaded, it returns the default, so a group with a perfectly good stored value reads back as having none. Callers pass whatever the page assigned (`group_live.sface` hands over `@category`), so this cannot assume a loaded assoc. `preload: false` is for the recursive parent call, which was already loaded with its settings.
  """
  def read_default_content_visibility(object, preload \\ true) do
    object = if preload, do: repo().maybe_preload(object, :settings), else: object

    case Bonfire.Common.Settings.get([:default_content_visibility], nil, scope: object) do
      nil ->
        parent =
          object
          |> repo().maybe_preload(parent_category: [:settings])
          |> e(:parent_category, nil)

        if parent, do: read_default_content_visibility(parent, false)

      dcv ->
        to_string(dcv)
    end
  end

  @doc "Lists the post audiences to offer in a group, its default first: the group's default and the broadest audience it allows, both through `cap_post_audience/2`, then members and moderators, only in a group hosted here that doesn't federate (per the `also_offered` config). Topics use their parent group's."
  def list_post_audiences(%{type: :topic} = topic),
    do: topic |> resolve_post_group(nil) |> list_post_audiences()

  def list_post_audiences(%{type: :group} = group) do
    # for the locality check in `also_offered/1`
    group = Bonfire.Classify.Categories.preload_group(group)
    visibility = group_visibility(group)

    broadest =
      Bonfire.Boundaries.Presets.dimension_slug_order(:default_content_visibility)
      |> List.first()
      |> cap_post_audience(visibility)

    ([
       group |> group_default(visibility) |> post_audience() |> cap_post_audience(visibility),
       broadest
     ] ++ also_offered(group))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  def list_post_audiences(_), do: []

  # the narrower audiences offered in a group, by where it is hosted and whether it federates (see the `also_offered` config); `character: [:peered]` must be loaded, as the locality check raises rather than guess without it
  defp also_offered(group) do
    social = maybe_module(Bonfire.Social)

    hosting =
      cond do
        # without Bonfire.Social there is no federation, so everything is local
        social && not social.is_local?(group) -> :mirror
        federated_scope?(group_visibility(group)) -> :federated
        true -> :local
      end

    Map.get(group_post_audiences(:also_offered, %{}), hosting, [])
  end

  defp group_visibility(group),
    do: Bonfire.Boundaries.Presets.group_dimension_slugs(group).visibility

  # the group's stored default, or for a group that states none (eg. an older or mirrored one) the one derived from its visibility, as `resolve_dims/1` does at creation
  defp group_default(group, visibility),
    do: read_default_content_visibility(group) || default_content_visibility_for(visibility)

  # # the group's configured default, unless it would reach beyond the group's own visibility
  # # (replaced: a group's `visibility` is who can see the group, not a ceiling on its posts, see `cap_post_audience/2`)
  # defp allowed_default(group, visibility, scope) do
  #   default = read_default_content_visibility(group)
  #   allowed_scopes = ...
  #   if Bonfire.Boundaries.Presets.slug_scope(default || "members:private") in allowed_scopes and
  #        default not in disabled_default_content_visibility_options(visibility),
  #      do: default
  # end

  # a post audience: one of the configured `default_content_visibility` slugs, or one a cap keeps as it is (eg. `private`, `moderators`)
  defp post_audience(slug) when is_binary(slug) do
    if slug in Bonfire.Boundaries.Presets.dimension_slug_order(:default_content_visibility) or
         slug in kept_post_audiences(),
       do: slug
  end

  defp post_audience(_), do: nil

  defp kept_post_audiences do
    for {_scope, caps} <- group_post_audiences(:caps, %{}),
        {{:not_in, kept}, _capped} <- caps,
        audience <- kept,
        uniq: true,
        do: audience
  end

  defp group_post_audiences(key, default),
    do: Bonfire.Common.Config.get([:group_post_audiences, key], default, :bonfire_classify)

  # what `slug` becomes in a group with this visibility, per the configured caps (a group's visibility is who can see the group, not its posts, so nothing else narrows the chosen audience)
  defp cap_post_audience(nil, _visibility), do: nil

  defp cap_post_audience(slug, visibility) do
    # keyed by the scope of the group's visibility, or nil for a hidden group, whose visibility reads back as nil
    scope = if visibility, do: Bonfire.Boundaries.Presets.slug_scope(visibility)
    caps = Map.get(group_post_audiences(:caps, %{}), scope, %{})

    Map.get(caps, slug) ||
      Enum.find_value(caps, slug, fn
        {{:not_in, kept}, capped} -> if slug not in kept, do: capped
        _ -> nil
      end)
  end

  @doc "Lists conservative reply audiences: inherited access, and group audiences already present on the parent. Public parents may also narrow to members. Members and moderators are offered only where the group's new posts are offered `members:private` and `moderators` (`also_offered/1`). Denials are retained when publishing."
  def list_reply_audiences(category, reply_to, current_user \\ nil) do
    case resolve_post_group(category, current_user) do
      %{type: :group} = group ->
        # for the locality check in `also_offered/1`
        group = Bonfire.Classify.Categories.preload_group(group)
        # read-only: this runs whenever a reply composer opens
        acl_ids = reply_to |> Controlleds.list_all_acls_on_object() |> Enum.map(& &1.id)
        on_parent? = &(id(ScaffoldGroups.find_stereotype_acl(group, &1)) in acl_ids)
        public? = Bonfire.Boundaries.can?(:guest, [:see, :read], reply_to)
        offered = also_offered(group)

        ["clone_context"] ++
          if(
            "members:private" in offered and
              (on_parent?.(:group_members_may_participate) or public?),
            do: ["reply_members"],
            else: []
          ) ++
          if("moderators" in offered and on_parent?.(:group_mods_may_moderate),
            do: ["reply_moderators"],
            else: []
          )

      nil when is_nil(category) ->
        ["clone_context", "reply_participants"]

      _ ->
        ["clone_context"]
    end
  end

  @doc "Enforces a published-in group's audience ceiling and shared ACLs. Replies inherit their parent's audience and denials, or select a validated narrower group audience."
  def post_boundary_options(category, options, reply_to) do
    case resolve_post_group(category, current_user(options)) do
      %{type: :group} = group ->
        # settings: the group's custom roles are read from its own settings when its ACLs are set up
        group = repo().maybe_preload(group, :settings)
        {:ok, moderators_acl} = ScaffoldGroups.moderators_acl(group)

        if id(reply_to),
          do: group_reply_options(group, moderators_acl, options, reply_to),
          else: group_post_options(group, moderators_acl, options)

      :unresolved ->
        # fail closed: without the group its ceiling is unknown, so only the author can see the post
        warn(
          category,
          "Could not resolve the group this is published in, making the post private"
        )

        [
          boundary: group_post_audiences(:unresolved, "private"),
          to_circles: [],
          verb_grants: [],
          acl_ids: []
        ]

      _ ->
        []
    end
  end

  # A reply keeps the audience its author chose, even when broader than its parent's (the UI defaults to the parent's, but doesn't stop anyone opening up), through the group's caps; with none chosen it gets its parent's. The parent's blocks always apply.
  defp group_reply_options(group, moderators_acl, options, reply_to) do
    case Acls.requested_boundary(options) do
      # # a narrower reply audience was only honoured when the parent proved it valid (replaced: a chosen audience is kept)
      # "reply_moderators" = requested -> if requested in list_reply_audiences(group, reply_to), do: [id(moderators_acl)]
      "reply_moderators" ->
        Acls.narrow_reply_options(reply_to, shared_acl_ids(group, moderators_acl))

      "reply_members" ->
        case ScaffoldGroups.members_acl(group) do
          {:ok, members_acl} ->
            Acls.narrow_reply_options(
              reply_to,
              shared_acl_ids(group, moderators_acl) ++ [id(members_acl)]
            )

          _ ->
            Acls.inherit_reply_options(reply_to, shared_acl_ids(group, moderators_acl))
        end

      requested ->
        cond do
          post_audience(requested) ->
            post_options = group_post_options(group, moderators_acl, options)
            Keyword.merge(post_options, Acls.retain_reply_denials(reply_to, post_options))

          # a reply from another server addressed to named people only (eg. followers-only or mentions-only, see `AdapterUtils.recipients_boundary_circles/4`), which no group audience matches: its own addressing, capped by the parent's
          requested == "custom" and options[:local] == false ->
            addressed_reply_options(group, moderators_acl, options, reply_to)

          # none chosen, "same as the original post" (`clone_context`, which despite its name means the post replied to here, not the thread), or not an audience: the parent's
          true ->
            Acls.inherit_reply_options(reply_to, shared_acl_ids(group, moderators_acl))
        end
    end
  end

  # Keeps the reply's own boundary and those it names who may read the parent, so it is never wider than either its addressing or its parent, with what everything published in the group carries and the parent's denials. Entries of `to_circles` that aren't ids (per-verb `{circle, verbs: …}` grants and denials from an `interactionPolicy`) are kept as they are.
  defp addressed_reply_options(group, moderators_acl, options, reply_to) do
    {recipient_ids, verb_circles} =
      options[:to_circles]
      |> List.wrap()
      |> Enum.reject(&is_nil/1)
      |> Enum.split_with(&is_binary/1)

    # loaded with `character: [:peered]`, as `permitted_users/3` needs each one's locality to count the local or federated circles' grants for them
    readers =
      case Enum.uniq(recipient_ids) do
        [] ->
          []

        ids ->
          ids
          |> Bonfire.Common.Needles.list!(skip_boundary_check: true)
          |> repo().maybe_preload(character: [:peered])
          |> Bonfire.Boundaries.permitted_users([:see, :read], reply_to)
          |> Enum.map(&id/1)
      end

    own = [
      boundary: "custom",
      to_circles: readers ++ verb_circles,
      verb_grants: List.wrap(options[:verb_grants]),
      acl_ids: shared_acl_ids(group, moderators_acl)
    ]

    Keyword.merge(own, Acls.retain_reply_denials(reply_to, own))
  end

  defp group_post_options(group, moderators_acl, options) do
    requested = Acls.requested_boundary(options)
    visibility = group_visibility(group)

    # the chosen audience, else the group's default, through the caps
    selected =
      (post_audience(requested) || post_audience(group_default(group, visibility)))
      |> cap_post_audience(visibility)
      # fail closed: neither is a post audience
      |> Kernel.||(group_post_audiences(:fail_closed, "moderators"))

    members_acl_ids =
      if selected in group_post_audiences(:with_members_acl, ["members:private"]) do
        {:ok, acl} = ScaffoldGroups.members_acl(group)
        [id(acl)]
      else
        []
      end

    [
      boundary: selected,
      to_circles: verb_denials(options),
      verb_grants: [],
      acl_ids: shared_acl_ids(group, moderators_acl) ++ members_acl_ids
    ]
  end

  # The denials among the post's per-verb `to_circles` entries (`{circle, verbs: [verb: false]}`, eg. from an incoming `interactionPolicy` saying only its author may reply): its author may narrow what the group allows, but not widen it, so its grants are dropped. Entries that aren't per-verb (recipients) are dropped too, since the group decides the audience.
  defp verb_denials(options) do
    for {circle, entry_opts} <- List.wrap(options[:to_circles]),
        Keyword.keyword?(entry_opts),
        denied = for({verb, false} <- List.wrap(entry_opts[:verbs]), do: {verb, false}),
        denied != [],
        do: {circle, verbs: denied}
  end

  # what everything published in a group carries, whatever its audience: the moderators' ACL, and the group's own block ACLs, so whoever the group banned (`Categories.ban/4`) is held off it as well as the group
  defp shared_acl_ids(group, moderators_acl),
    do: [id(moderators_acl) | Enum.map(ScaffoldGroups.block_acls(group), &id/1)]

  defp resolve_post_group(%{type: :group} = group, _user), do: group

  defp resolve_post_group(%{type: :topic} = topic, user) do
    topic
    |> repo().maybe_preload(:parent_category)
    |> e(:parent_category, nil)
    |> resolve_post_group(user)
  end

  defp resolve_post_group(nil, _user), do: nil

  defp resolve_post_group(%Needle.Pointer{id: category_id}, user) do
    case Bonfire.Classify.Categories.get(category_id, current_user: user) do
      {:ok, category} -> resolve_post_group(category, user)
      _ -> :unresolved
    end
  end

  defp resolve_post_group(_, _user), do: nil

  @doc """
  Returns the circles to include when publishing a post in a group: the group itself, for feed targeting. Its members and moderators aren't addressed on each post, as they get in through the ACLs that come with publishing in it (`acl_ids_for_published_in/1`): the moderators ACL always, and the members ACL when the group's default content visibility is members-only.
  """
  def post_circles_for_group(group), do: [id(group)]

  # replaced by `acl_ids_for_published_in/1`, which attaches the group's moderators ACL (and its members ACL when members-only) to what is published in it, so addressing them per post was redundant and made a custom ACL on each one
  # defp moderators_circle_ids(group) do
  #   Bonfire.Boundaries.Circles.get_stereotype_circles(group, [:group_moderators])
  #   |> Enum.map(&id/1)
  # end

  @doc """
  The ACLs that come with publishing in a group, to attach to the post alongside its own boundary: always the group's moderators ACL, so its moderators can moderate what is published in it, and the group's shared members ACL when its default content visibility is members-only, the same case in which `post_circles_for_group/1` used to address its members and moderators on each post.

  Only for what is published INTO the group (its tree parent), never for something shared into it, whose author did not hand it to the group's moderators.
  """
  def acl_ids_for_published_in(%{type: :group} = group) do
    members_acl =
      if restrictive_dcv?(read_default_content_visibility(group)),
        do: ScaffoldGroups.members_acl(group)

    # the group's own block ACLs, so whoever it banned (`Categories.ban/4`) is held off what is published in it as well as the group itself
    ([ScaffoldGroups.moderators_acl(group), members_acl]
     |> Enum.flat_map(fn
       {:ok, acl} -> [id(acl)]
       _ -> []
     end)) ++
      Enum.map(ScaffoldGroups.block_acls(group), &id/1)
  end

  # the Tag act may hold the category as a pointer, when it came in as an id
  def acl_ids_for_published_in(%Needle.Pointer{} = pointer) do
    case Bonfire.Common.Needles.get(pointer, skip_boundary_check: true) do
      {:ok, %Bonfire.Classify.Category{} = category} -> acl_ids_for_published_in(category)
      _ -> []
    end
  end

  def acl_ids_for_published_in(_other), do: []

  # def acl_ids_for_published_in(_), do: []

  # the same list the audience a post is given is checked against (`group_post_options/…`), so a group's default and an author's choice of it agree
  defp restrictive_dcv?(slug) when is_binary(slug),
    do: slug in group_post_audiences(:with_members_acl, ["members:private"])

  defp restrictive_dcv?(_), do: false

  # -- private --

  defp apply_slugs(group, creator, slugs, previous_preset) do
    # `reset_preset_boundary` only removes one preset, but groups carry three dimension ACL bundles (membership/visibility/participation). Without this, switching presets leaves stale dim ACLs and detection picks the older preset.
    with :ok <- remove_current_dim_acls(group, creator),
         objects when not is_nil(objects) <- maybe_module(Objects),
         {:ok, _} <-
           objects.reset_preset_boundary(
             creator,
             group,
             previous_preset,
             [attrs: %{to_boundaries: slugs}, boundaries_caretaker: group] ++ acting_as(creator)
           ) do
      :ok
    end
  end

  defp remove_current_dim_acls(group, creator) do
    current = Bonfire.Boundaries.Presets.group_dimension_slugs(group)

    Bonfire.Boundaries.Dimensions.remove_slugs(
      group,
      [current.membership, current.visibility, current.participation],
      acting_as(creator)
    )
  end

  # Reconciles the :activity_pub circle's deny on the group with its visibility, in both directions. A nonfederated visibility slug (those starting with "nonfederated", derived from config keys) gets an explicit `:cannot_read` deny, which keeps the group unfederated even if AP has a read path elsewhere; any other slug has that deny lifted.
  #
  # It has to be lifted explicitly because the deny lives on the group's own custom ACL rather than on a dimension ACL, so switching to a federated visibility does NOT drop it the way `remove_previous_preset` drops the others. Without this, a group that starts local can never become federated.
  defp sync_activity_pub_visibility(group, visibility, creator) when is_binary(visibility) do
    nonfederated_slugs =
      Bonfire.Common.Config.get!(:preset_acls)
      |> Map.keys()
      |> Enum.filter(&String.starts_with?(&1, "nonfederated"))

    ap_circle = Bonfire.Boundaries.Scaffold.Instance.activity_pub_circle()

    if visibility in nonfederated_slugs do
      Controlleds.grant_role(ap_circle, group, :cannot_read, acting_as(creator))
      |> info("sync_activity_pub_visibility: denied :activity_pub :read on group #{id(group)}")
    else
      Controlleds.remove_role(ap_circle, group, :cannot_read, acting_as(creator))
      |> info("sync_activity_pub_visibility: lifted any :activity_pub deny on group #{id(group)}")
    end
    |> ok_or_error()
  end

  defp sync_activity_pub_visibility(_group, _visibility, _creator), do: :ok

  # a write that was refused or failed is an error, whatever else a write answers with (a grant, a list of them) is fine
  defp ok_or_error({:error, _} = error), do: error

  defp ok_or_error(results) when is_list(results),
    do: Enum.find(results, :ok, &match?({:error, _}, &1))

  defp ok_or_error(_written), do: :ok

  # Grants the members circle its role on the group object itself. Global ACL bundles control non-member access; this per-object grant is what ensures members can always at minimum read the group, and in most cases post in it too. Which role, and why, is `members_role_for_participation_slug/1`.
  @doc "Public so the backfills of groups scaffolded before members were granted access can call it. Safe to re-run, as `regrant_role/4` clears only the participation roles. `creator` is whoever acts, and may be the group itself."
  def grant_member_access(group, visibility, participation, creator) do
    role = members_role_for_participation_slug(participation)

    with {:ok, circle} <-
           ScaffoldGroups.members_circle(group) |> info("grant_member_access: members_circle") do
      with :ok <- regrant_role(circle, group, role, creator) |> ok_or_error() do
        maybe_grant_members_follow(circle, group, visibility, creator)
      end
    end
  end

  # Following a group is granted by its VISIBILITY, and `:follow` no longer rides inside the role the members circle is given. `members:private` grants nothing at all, so its members would have no way to follow, this is the one case that needs the verb granted per group. Every other visibility already carries `:follow`, so granting it here too would write a redundant row on every group.
  # The same for a topic in such a group, whose visibility is its group's: read back from the group's ACLs, `members:private` has no signature to match, so it comes as `nil`
  defp maybe_grant_members_follow(circle, group, visibility, creator)
       when visibility in ["members:private", nil] do
    with {:ok, acl} <- Acls.get_or_create_object_custom_acl(group, acting_as(creator)) do
      Bonfire.Boundaries.Grants.grant(circle, acl, [:follow], true, acting_as(creator))
      |> ok_or_error()
    end
  end

  defp maybe_grant_members_follow(_circle, _group, _visibility, _creator), do: :ok

  # Clears only `@participation_roles`, because applying `participation: "moderators"` to a group whose members could already post used to leave that `create` grant intact, silently permitting everyone, while anything an admin granted the circle for another reason must survive.
  defp regrant_role(subject, group, role, creator) do
    Controlleds.regrant_role(subject, group, role, @participation_roles, acting_as(creator))
  end

  # Applies participation for slugs whose ACL signature is *per-group* (a circle owned by the group itself), so they can't live in `:preset_acls`, as that map holds global ACL atoms, not per-group circle IDs. Two cases here:
  # - "moderators": grants the group's moderators circle :contribute on the group.
  # - custom circle ID : grants the named circle :contribute on the group.
  # Slugs already in `:preset_acls` (e.g. "anyone", "local:contributors") are handled by `apply_slugs/4` and no-op here.
  defp maybe_apply_participation_custom(group, creator, "moderators") do
    with {:ok, circle} <- ScaffoldGroups.moderators_circle(group) do
      regrant_role(circle, group, :contribute, creator) |> ok_or_error()
    end
  end

  # the members circle's own role is granted by `grant_member_access/4`, not here
  defp maybe_apply_participation_custom(_group, _creator, "group_members"), do: :ok

  defp maybe_apply_participation_custom(group, creator, participation) do
    if Map.has_key?(Bonfire.Common.Config.get!(:preset_acls), participation) do
      :ok
    else
      Controlleds.grant_role(participation, group, :contribute, acting_as(creator))
      |> ok_or_error()
    end
  end

  # the person creating or editing the group holds :configure on it by now. The only writes with no person acting are a mirror of a remote group (its subject is the group itself or its parent group, as a struct) and the backfills (`:data_migration`); both are named here. Anything else, a missing subject (`nil`) or a bare id, is never read as "system": it is refused.
  defp acting_as(%Bonfire.Data.Identity.User{} = user), do: [current_user: user]
  defp acting_as(:data_migration), do: [skip_boundary_check: true]

  defp acting_as(%{__struct__: _} = group_subject) when is_map(group_subject),
    do: [skip_boundary_check: true]

  defp acting_as(_nobody_known), do: [current_user: nil]

  # returns the group with its settings as saved, so a caller that passes the group on doesn't hand out settings loaded before they were written
  defp store_default_content_visibility(group, nil, _user), do: {:ok, group}

  defp store_default_content_visibility(group, slug, user) do
    info(slug, "store_default_content_visibility for group #{id(group)}")

    # acl_names =
    #   case Bonfire.Common.Config.get!(:preset_acls)[slug] do
    #     [_ | _] = names -> names
    #     # fallback: store slug itself if no named ACLs (e.g. "members:private" = no grants)
    #     _ -> slug
    #   end

    case Bonfire.Common.Settings.put(
           [:default_content_visibility],
           slug,
           [scope: group] ++ acting_as(user)
         )
         |> info("sdcv: stored #{inspect(slug)} for group #{id(group)}") do
      {:ok, %Bonfire.Data.Identity.Settings{} = settings} ->
        {:ok, Map.put(group, :settings, settings)}

      other ->
        err(other, "failed to store default_content_visibility for group")
        {:ok, group}
    end
  end
end
