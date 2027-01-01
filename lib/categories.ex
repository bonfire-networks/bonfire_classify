defmodule Bonfire.Classify.Categories do
  import Untangle
  import Bonfire.Common.Config, only: [repo: 0]
  use Bonfire.Common.Utils
  use Bonfire.Common.Repo
  use Bonfire.Boundaries.Queries

  # this feature's page in the settings: each feature has its own, declared by the extension that owns it; here rather than in `bonfire_ui_groups`, as this extension has a setting on it and can run without that one
  Settings.declare_settings_category(:groups,
    name: l("Groups"),
    parent: :features,
    order: 1
  )

  # read with `Config.get/2` (see `can_create_group?/1`), which declares nothing, so declared here
  Settings.declare_key([Bonfire.UI.Groups, :create_groups],
    category: :groups,
    order: 3,
    name: l("Who can create groups"),
    description: l("Control who is allowed to create new groups on this instance"),
    scopes: [:instance],
    type: {:enum, [:everyone, :admins]},
    labels: %{everyone: l("Everyone"), admins: l("Admins only")},
    default: :everyone
  )

  alias Bonfire.Classify
  alias Bonfire.Classify.Category
  alias Bonfire.Classify.Tree
  alias Bonfire.Classify.Category.Queries

  alias Bonfire.Me.Characters

  @behaviour Bonfire.Common.ContextModule
  def schema_module, do: Bonfire.Classify.Category
  def query_module, do: Bonfire.Classify.Category.Queries

  @facet_name "Category"
  @federation_type "Group"

  @behaviour Bonfire.Federate.ActivityPub.FederationModules
  def federation_module,
    do: [
      @federation_type,
      :group,
      # a change to who moderates a community, routed to us by the collection its `attributedTo`
      # names (see `ap_receive_activity/3` below)
      {"Add", "attributedTo"},
      {"Remove", "attributedTo"},
      # a topic made in a community, routed to us by the community's `narrower` collection
      {"Add", "narrower"},
      # owns the `moderators` collection our own `attributedTo` points at, served via collection_items/collection_total
      {:collection, "moderators"},
      # and the `members` one our actor declares, which is what tells a remote server that joining here is not following
      {:collection, "members"},
      # and the `narrower` one, of the topics and subgroups in it
      {:collection, "narrower"},
      # Membership of a group, which is not the same question as following one. Claimed as `{activity, "Group"}` because ingest tries that pair BEFORE the activity type alone, so these win for a Group object while `Bonfire.Social.Graph.Follows`' plain `"Follow"` keeps handling follows of everyone else.
      {"Follow", @federation_type},
      {"Join", @federation_type},
      {"Leave", @federation_type},
      # undoing a `Join` of a group is leaving it, claimed by what was joined because events' answers undo a `Join` too
      {"Undo", {"Join", @federation_type}},
      # an invitation to a group, and the answer to one we sent, claimed by what it invites to because events have both too
      {"Invite", @federation_type},
      {"Accept", {"Invite", @federation_type}},
      {"Reject", {"Invite", @federation_type}},
      # a remote group answering a local person's `Join`, claimed by the answered activity's type the way `Follows` claims `{"Accept", "Follow"}`
      {"Accept", "Join"},
      {"Reject", "Join"},
      # what a group that lists its members (Mobilizon) tells its members about the others: the `Accept` of a join, a moderator's `Remove` (of a Member URL) and `Update` of a role, each naming a `Member`
      {"Accept", "Member"},
      {"Remove", "Member"},
      {"Update", "Member"}
    ]

  @doc """
  Items of a group's `moderators` collection, which is what `attributedTo` points at. 1b12 receivers accept moderation when the actor is mod-listed, so this is what lets our moderators act for the group from their own instances.

  And of its `members` collection, paged by the `limit` and `offset` opts. Every group declares that one, so its members are only listed when the group's visibility shows them, and otherwise it's served empty.

  And of its `narrower` collection: the topics and subgroups in it (SKOS's inverse of the `broader` each of them names), paged the same way, and only those the fediverse may see.
  """
  def collection_items(collection, opts \\ []) do
    # POINTER IDS, not URLs: `Adapter.shape_members/2` turns them into whatever the caller asked for (`:ap_ids`, `:pointers`, `:ap_objects`), preloading each member's locality assocs at source so `canonical_url/1` does not trip the preload guard per member
    case ActivityPub.Utils.parse_collection_ap_id(e(collection, :data, "id", nil)) do
      {:ok, "members", group_id} ->
        case members_shown_circle(group_id) do
          %{} = circle ->
            from(e in Bonfire.Data.AccessControl.Encircle,
              where: e.circle_id == ^uid(circle),
              order_by: e.subject_id,
              select: e.subject_id,
              limit: ^(opts[:limit] || 100),
              offset: ^(opts[:offset] || 0)
            )
            |> repo().all()

          _ ->
            []
        end

      {:ok, "narrower", group_id} ->
        Category
        |> Queries.query([:default, parent_category: group_id])
        |> order_by([category: c], c.id)
        |> limit(^(opts[:limit] || 100))
        |> offset(^(opts[:offset] || 0))
        |> repo().all()
        # each by its own boundary, as `discoverable` is declared (`AdapterUtils.actor_declarations/2`), so a hidden subgroup in a public group isn't listed
        |> Enum.filter(&(Bonfire.Boundaries.can?(:activity_pub, :see, &1) == true))
        |> Enum.map(&id/1)

      {:ok, _moderators, group_id} ->
        # served by the rule that decides whether the group declares the collection at all: the URL is predictable, so a group that hides its moderators must not serve them either
        if (adapter_utils = maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils)) &&
             adapter_utils.moderators_collection_ap_id(group_id),
           do: moderators(group_id),
           else: []

      _ ->
        []
    end
  end

  @doc """
  Whether a group (given as the group, or its id) lists its roster to whoever asks, or only counts it.

  The roster is the group's members and its followers alike, so both follow `roster_audience/1`. Anything that is not a group, a topic say, is listed.
  """
  def roster_listed?(%Category{} = group), do: roster_audience(group) == :readers

  def roster_listed?(id) when is_binary(id) do
    case Bonfire.Common.Needles.get(id, skip_boundary_check: true) do
      {:ok, %{} = group} -> roster_audience(group) == :readers
      _ -> false
    end
  end

  def roster_listed?(_other), do: false

  @doc "`totalItems` for a group's `moderators` or `members` collection."
  def collection_total(collection, opts \\ []) do
    case ActivityPub.Utils.parse_collection_ap_id(e(collection, :data, "id", nil)) do
      {:ok, "members", group_id} ->
        case members_shown_circle(group_id) do
          %{} = circle -> Bonfire.Boundaries.Circles.count_members(circle)
          _ -> 0
        end

      _ ->
        collection_items(collection, opts) |> length()
    end
  end

  # the members circle, only when the group's visibility shows its members: the rule `AdapterUtils.moderators_collection_ap_id/2` applies to moderators. Looked up rather than created, since serving a collection is a read
  defp members_shown_circle(group_id) do
    visibility = Bonfire.Boundaries.Presets.group_dimension_slugs(group_id)[:visibility]

    if Bonfire.Boundaries.Presets.slug_scope(visibility) not in ["members", nil] do
      group_id
      |> Bonfire.Boundaries.Circles.get_stereotype_circles([:group_members])
      |> List.first()
    end
  end

  @doc """
  Preloads what is needed to treat a group (or category or topic) as an actor: `character: [:peered]`, which says whether it is local (read by `is_local?` and when building canonical URLs, which raise rather than guess when it is missing). `extra` adds more, eg. `:settings` for callers that read the group's own settings.

  Takes what `maybe_preload` takes (a struct, a list of them, `{:ok, struct}`, an id or nil).
  """
  def preload_group(group, extra \\ []),
    do: repo().maybe_preload(group, List.wrap(extra) ++ [character: [:peered]])

  # queries

  def one(filters, opts \\ []) do
    Queries.query(Category, filters)
    |> boundarise(category.id, opts ++ [verbs: [:read]])
    |> proload([:settings])
    |> repo().single()
  end

  def get(id, filters_and_or_opts \\ [:default]) do
    # FIXME: do not mix filters and opts
    if is_uid?(id) do
      one(filters_and_or_opts ++ [id: id], filters_and_or_opts)
    else
      one(filters_and_or_opts ++ [username: id], filters_and_or_opts)
    end
  end

  def by_username(u, opts \\ []), do: one([username: u], opts)

  @doc """
  Whether a group or topic is marked sensitive (a content warning on the whole group), from its `:sensitive` mixin. The caller preloads `:sensitive` (the `:default` filters do); a not-loaded mixin reads as not marked.
  """
  def sensitive?(category), do: e(category, :sensitive, :is_sensitive, false) == true

  def list(filters \\ [:default], opts \\ [])

  def list(q, opts) when is_struct(q) do
    q
    |> boundarise(category.id, opts ++ [verbs: [:see]])
    |> repo().many_paginated(opts)
  end

  def list(filters, opts) do
    Category
    |> Queries.query(filters)
    |> list(opts)
  end

  def list_tree(filters \\ [:default, tree_max_depth: 2], opts \\ [limit: 100]) do
    # Queries.query_tree(Tree, filters)
    Category
    |> Queries.query(filters)
    |> debug()
    |> list(opts)
  end

  @doc """
  This instance's groups as `{value, name}` options for a settings select, after an empty option (named by the `:no_value_label` opt) that picks none.

  A `current_value` that isn't one of these groups (eg. a topic's id, a group's @username, or a remote group, stored before a select was offered) is added as an option, named after what it points to, or shown as is if nothing is found, so a form saved without touching the select keeps it.

  Other opts (eg. `current_user`, `limit`, default 500) go to `list/2`. Costs one query for the groups, plus one to name a current value that isn't among them.
  """
  def local_group_options(current_value, opts \\ []) do
    {no_value_label, opts} = Keyword.pop(opts, :no_value_label, "")

    groups =
      case list([:default, :local, type: :group], Keyword.put_new(opts, :limit, 500)) do
        %{edges: edges} when is_list(edges) -> edges
        _ -> []
      end

    options = Enum.map(groups, &{id(&1), category_option_name(&1)})

    [{"", no_value_label}] ++ options ++ current_value_option(current_value, options)
  end

  defp current_value_option(value, options) when is_binary(value) and value != "" do
    if Enum.any?(options, fn {id, _name} -> id == value end) do
      []
    else
      case get(String.trim_leading(String.trim(value), "@"), [:default, skip_boundary_check: true]) do
        {:ok, category} -> [{value, category_option_name(category)}]
        _ -> [{value, value}]
      end
    end
  end

  defp current_value_option(_, _), do: []

  defp category_option_name(category),
    do:
      e(category, :profile, :name, nil) || e(category, :character, :username, nil) || id(category)

  @doc """
  Lists the direct topics of several groups in one boundary-aware query.

  Returns `%{group_id => [topic]}` and omits groups without visible topics.
  """
  def list_topics_for_groups(groups, opts \\ []) when is_list(groups) do
    case Enums.ids(groups) do
      [] ->
        %{}

      group_ids ->
        Category
        |> Queries.query([
          :default,
          type: :topic,
          parent_category: group_ids
        ])
        |> boundarise(category.id, opts ++ [verbs: [:see]])
        |> repo().many()
        |> Enum.group_by(&e(&1, :tree, :parent_id, nil))
    end
  end

  @topic_choice_modes [:follow, :bell, :unfollow, :unbell, :boundaries]

  @doc """
  What the topics modal (shown after following, belling, unfollowing or un-belling a group) offers: `%{topics: [topic], on_ids: [id], needs_follow_ids: [id]}`.

  The topics are the group's direct visible ones, narrowed by `mode`:

  - `:follow`: all of them, with those already followed in `on_ids` (shown with the Follow button in its following state).
  - `:bell`: all of them, with those already ringing in `on_ids`, and in `needs_follow_ids` the mirrored ones neither followed nor requested, since their posts only reach us through a follow (shown with the Follow button, and a locked bell until it is pressed).
  - `:unfollow` and `:unbell`: only those followed, or belled, with an empty `on_ids`.
  - `:boundaries` (offered to a moderator after saving the group's boundary settings): all of them, with an empty `on_ids`, to be given the group's new boundaries.

  Three queries at most (the topics, then one batch lookup of what is already on, and in bell mode, for mirrored topics only, one batch follow lookup and one request lookup each). `Bonfire.Notify` is asked rather than called, since this extension does not depend on it.
  """
  # TODO: topics under topics are not offered, only direct ones (as for the sidebar)
  def topic_choices(user, group, mode) when mode in @topic_choice_modes do
    topics =
      list_topics_for_groups([group], current_user: user)
      |> Map.get(id(group), [])

    topic_choices_for(user, topics, mode)
  end

  defp topic_choices_for(_user, [], _mode), do: %{topics: [], on_ids: [], needs_follow_ids: []}

  defp topic_choices_for(_user, topics, :boundaries),
    do: %{topics: topics, on_ids: [], needs_follow_ids: []}

  defp topic_choices_for(user, topics, :follow) do
    follows = maybe_module(Bonfire.Social.Graph.Follows)

    %{
      topics: topics,
      on_ids: if(follows, do: follows.followed_ids(user, topics), else: []),
      needs_follow_ids: []
    }
  end

  defp topic_choices_for(user, topics, :bell) do
    on_ids = belled_ids(user, topics)

    %{
      topics: topics,
      on_ids: on_ids,
      needs_follow_ids: needing_follow_to_bell(user, topics, on_ids)
    }
  end

  defp topic_choices_for(user, topics, :unfollow) do
    # a Follow still waiting for a topic hosted elsewhere to answer is stopped too: `Follows.unfollow/3` withdraws it, as the topic's own Follow button does
    followed =
      if(follows = maybe_module(Bonfire.Social.Graph.Follows),
        do: follows.followed_ids(user, topics),
        else: []
      ) ++
        requested_follow_ids(user, topics)

    %{topics: Enum.filter(topics, &(id(&1) in followed)), on_ids: [], needs_follow_ids: []}
  end

  defp topic_choices_for(user, topics, :unbell) do
    belled = belled_ids(user, topics)
    %{topics: Enum.filter(topics, &(id(&1) in belled)), on_ids: [], needs_follow_ids: []}
  end

  defp requested_follow_ids(user, topics) do
    if requests = maybe_module(Bonfire.Social.Requests) do
      requests.get_pending!(user, Bonfire.Data.Social.Follow, topics, skip_boundary_check: true)
      |> Enum.map(& &1.edge.object_id)
    else
      []
    end
  end

  defp belled_ids(user, topics),
    do: maybe_apply(Bonfire.Notify.Bells, :enabled_ids, [user, topics], fallback_return: [])

  # a mirrored topic's posts only arrive through a follow, so there is nothing to ring until one is followed, or asked for (the remote's Accept may still be pending). Those not yet ringing, that is: one already ringing is shown as such
  defp needing_follow_to_bell(user, topics, on_ids) do
    topics = preload_group(topics)

    social = maybe_module(Bonfire.Social)
    follows = maybe_module(Bonfire.Social.Graph.Follows)
    requests = maybe_module(Bonfire.Social.Requests)

    # without Bonfire.Social there is no federation, so nothing is mirrored
    case Enum.reject(topics, &(is_nil(social) or social.is_local?(&1) or id(&1) in on_ids)) do
      [] ->
        []

      remote ->
        followed = if follows, do: follows.followed_ids(user, remote), else: []

        remote
        |> Enum.reject(&(id(&1) in followed))
        # one query each, for the few mirrored topics not followed
        |> Enum.reject(&(requests && requests.requested?(user, Bonfire.Data.Social.Follow, &1)))
        |> Enum.map(&id/1)
    end
  end

  @doc """
  Applies a topics modal's choice: the given topic ids, but only those that are among what `topic_choices/3` offers this person for the group, so a forged id can't follow or bell an unrelated object. Repeating it changes nothing. `{:ok, ids}` of the topics acted on.
  """
  def apply_topic_choices(user, group, :boundaries, topic_ids),
    do: Bonfire.Classify.Boundaries.apply_to_topics(group, user, topic_ids)

  def apply_topic_choices(user, group, mode, topic_ids) when mode in @topic_choice_modes do
    topic_ids = List.wrap(topic_ids)

    %{topics: offered, on_ids: on_ids, needs_follow_ids: needs_follow_ids} =
      topic_choices(user, group, mode)

    topics =
      Enum.filter(
        offered,
        &(id(&1) in topic_ids and id(&1) not in on_ids and id(&1) not in needs_follow_ids)
      )

    follows = maybe_module(Bonfire.Social.Graph.Follows)

    case {mode, topics} do
      {_, []} ->
        :ok

      {:follow, _} ->
        if follows, do: follows.batch_follow(user, topics)

      {:unfollow, _} ->
        if follows, do: Enum.each(topics, &follows.unfollow(user, &1))

      {:bell, _} ->
        Enum.each(
          topics,
          &maybe_apply(Bonfire.Notify.Bells, :enable, [user, &1], fallback_return: nil)
        )

      {:unbell, _} ->
        Enum.each(
          topics,
          &maybe_apply(Bonfire.Notify.Bells, :disable, [user, &1], fallback_return: nil)
        )
    end

    {:ok, Enum.map(topics, &id/1)}
  end

  @doc """
  Lists a group's moderators: the member subjects of its `group_moderators` circle.
  """
  def moderators(category),
    do: Bonfire.Boundaries.Scaffold.Groups.list_moderators(category)

  @doc "Who is notified of what a group's moderators decide on (a request to join it, a report on something in it): the group itself, whose inbox is its moderation page, and each of its moderators."
  def moderation_recipients(group), do: [group | moderators(group)]

  ## mutations

  @doc """
  Create a brand-new category object, with info stored in profile and character mixins
  """
  def create(creator, attrs, is_local_or_opts \\ true)

  def create(creator, %{category: %{} = attrs} = params, is_local_or_opts) do
    create(
      creator,
      params
      |> Map.merge(attrs)
      |> Map.delete(:category),
      is_local_or_opts
    )
  end

  def create(creator, %{facet: facet} = params, is_local_or_opts)
      when not is_nil(facet) do
    # the third argument is `is_local?`, or options (`:is_local?`, default true; `:skip_parent_create_check`, for a parent the calling code supplies itself, so the creator needs no `:create` on it). Options come only from the caller, never from the attrs, which can carry user input
    opts = create_opts(is_local_or_opts)
    is_local? = Keyword.get(opts, :is_local?, true)

    with %{} = attrs <- attrs_prepare(creator, params, is_local?, opts) |> info("attrs prepared") do
      do_create(creator, attrs, is_local?)
    end
  end

  def create(creator, params, is_local_or_opts) do
    create(creator, Enum.into(params, %{facet: @facet_name}), is_local_or_opts)
  end

  defp create_opts(opts) when is_list(opts), do: opts
  defp create_opts(is_local?), do: [is_local?: is_local?]

  def create_remote(attrs, opts \\ []) do
    # everything routed here federated as a Group (see `federation_module/0`), including actors an admin configured to be rewritten to one, so record it as such: the type drives which boundaries get set up
    # use canonical username for character
    declarations = opts[:remote_declarations] || %{}

    # set up as a group whatever it turns out to be (its circles hold who moderates it and, for a group, who belongs), then given the type its declarations say (`remote_type/1`), which decides how it is shown and offered: joined, or followed. Filed under the group it names as its parent, as it is at its origin
    with {:ok, group} <-
           create(
             nil,
             Enum.into(
               attrs,
               Map.merge(
                 %{
                   type: :group,
                   # resolved by the caller before its transaction (`AdapterUtils.create_remote_actor/1`), else here
                   parent_category:
                     Keyword.get_lazy(opts, :remote_parent, fn ->
                       remote_parent(declarations, e(attrs, :peered, :canonical_uri, nil))
                     end)
                 },
                 remote_dims(declarations)
               )
             ),
             false
           ) do
      # A moderators list given inline is applied here. A collection given by URL is read by a job queued once the mirror is complete (`update_remote_actor/2`, which runs after this transaction): queued from here, a job that runs at once (Oban `:inline`) would not find the mirror yet. Was `sync_remote_moderators(group, declarations[:attributed_to], opts)`, which read the collection inline
      if not is_binary(declarations[:attributed_to]),
        do: sync_remote_moderators(group, declarations[:attributed_to], opts)

      # the mark its origin declares (only the origin sets it on a mirror). The image update that `AdapterUtils.create_remote_actor/1` makes right after carries no declarations, so this is the only place a new mirror gets it
      if objects = maybe_module(Bonfire.Social.Objects),
        do: objects.set_sensitivity(group, declarations[:sensitive] == true)

      maybe_set_type(group, remote_type(declarations))
    end
  end

  @doc """
  Whether a remote `Group` actor is mirrored as a `:group` or a `:topic`, from what it declares about itself (`Bonfire.Federate.ActivityPub.Adapter.remote_declarations/1`): a GROUP when people elsewhere can join it and post into it, a TOPIC when they follow it and only its owner or moderators publish there. In order:

  - it names a `broader` group (FEP-9b2b), as a Bonfire topic or subgroup does: that parent is fetched, and with no `members`, or the parent's, it is a topic; with members of its own, a subgroup, so a group
  - it has a membership collection of its own (Bonfire, Mobilizon, Smithereen): a group, which keeps an archived Bonfire group a group though nobody may post there
  - only its moderators post (`postingRestrictedToMods`: PeerTube channels, WordPress blogs, Lemmy's moderator-only communities): a topic
  - it declares neither who moderates it nor who may join (a Flipboard magazine; forums that name no moderators still say who may follow, as Hubzilla's and Friendica's do): a topic
  - otherwise a group
  """
  def remote_type(declarations) do
    cond do
      is_binary(declarations[:broader]) ->
        if is_nil(declarations[:members]) or
             declarations[:members] == parent_members(declarations[:broader]),
           do: :topic,
           else: :group

      is_binary(declarations[:members]) ->
        :group

      declarations[:posting_restricted_to_mods] == true ->
        :topic

      is_nil(declarations[:attributed_to]) and is_nil(declarations[:openness]) ->
        :topic

      true ->
        :group
    end
  end

  @doc """
  The mirror of the group a remote category names as its parent (FEP-9b2b's `broader`, in its `declarations`), made if we don't hold it yet, which may name a parent in turn. `AdapterUtils.create_remote_actor/1` calls it before opening the transaction it creates the child in, so a parent that fails to be made can't abort the child.

  The FEP asks consumers to limit how far they follow `broader`, and a chain may be a cycle, so this keeps the chain of mirrors being made while waiting on their parent (`own_uri` being the one asking): one that is already in it is a cycle and not followed, and the chain goes no deeper than incoming threads may (`Fetcher.allowed_recursion?/1`, `federation_incoming_max_recursion`). A parent not followed is filed on its own next `Update`. And a parent is followed when it is on the same host as the child (`own_uri`, `on_mirror_host?/2`), or when it lists the child in its own `narrower` (`listed_by_parent?/2`).
  """
  def remote_parent(%{broader: broader}, own_uri) when is_binary(broader) do
    chain = Process.get(:remote_parents_chain, [])

    cond do
      broader in [own_uri | chain] ->
        warn(broader, "a cycle of `broader` groups, not followed")
        nil

      not ActivityPub.Federator.Fetcher.allowed_recursion?(length(chain) + 1) ->
        warn(broader, "a chain of `broader` groups deeper than allowed, not followed")
        nil

      not on_mirror_host?(broader, own_uri) and not listed_by_parent?(broader, own_uri) ->
        warn(
          broader,
          "a `broader` group not on the host of #{inspect(own_uri)}, and not listing it, not followed"
        )

        nil

      true ->
        Process.put(:remote_parents_chain, [own_uri | chain])

        try do
          case maybe_apply(
                 Bonfire.Federate.ActivityPub.AdapterUtils,
                 :get_or_fetch_character_by_ap_id,
                 [broader],
                 fallback_return: nil
               ) do
            {:ok, %Category{} = parent} -> repo().maybe_preload(parent, :tree)
            _ -> nil
          end
        rescue
          # a parent that can't be made (its actor refused by the database, say) leaves the child unfiled rather than unmirrored: it is filed on its next `Update`
          e ->
            error(e, "Could not make the parent group #{broader}, mirroring its child unfiled")
            nil
        after
          Process.put(:remote_parents_chain, chain)
        end
    end
  end

  def remote_parent(_, _), do: nil

  # A mirror is filed under a group its own host hosts, as it is at home: `broader` is what the actor's server says about its own groups. `own_uri` is always a mirror's id, so this also means the parent is a remote group.
  defp on_mirror_host?(broader, own_uri) when is_binary(own_uri),
    do: ActivityPub.Safety.Containment.contain_origin(broader, %{"actor" => own_uri})

  defp on_mirror_host?(_broader, _own_uri), do: false

  # A group on another host has to agree to have the mirror filed under it, or any server could put its groups in the topic list, the sidebar and the `narrower` collection of someone else's, and every `Update` would put them back: it agrees by listing the child in its own `narrower`. Read without storing the parent (a parent that doesn't list it isn't mirrored for it), and the collection as a listing only, up to the AP library's limit on any collection (`federation_incoming_max_items`). One of OUR groups is not asked: our `narrower` lists only what is already filed in it, so a remote child naming one of ours is not filed (TODO: a way for our moderators to accept one)
  defp listed_by_parent?(broader, own_uri) when is_binary(own_uri) do
    with false <-
           maybe_apply(Bonfire.Federate.ActivityPub.AdapterUtils, :local_subject?, [broader],
             fallback_return: true
           ),
         {:ok, %{"narrower" => narrower}} when is_binary(narrower) <-
           ActivityPub.Federator.Fetcher.fetch_remote_object_from_id(broader),
         {:ok, entries} when is_list(entries) <-
           ActivityPub.Federator.Fetcher.fetch_collection(narrower, mode: :listing) do
      own_uri in Enum.map(entries, &ActivityPub.Utils.ap_id/1)
    else
      _ -> false
    end
  end

  defp listed_by_parent?(_broader, _own_uri), do: false

  # Files a mirror under the group it names as its parent, when it isn't there already (eg. it was made before we read `broader`), and a reserved topic under its parent when it is brought back (`maybe_put_under/2`). Its tree row is replaced rather than updated, since the children counts are kept by insert and delete triggers (`Bonfire.Classify.Tree.Migration`)
  defp maybe_file_under(cat, %Category{id: parent_id} = parent) do
    cat = repo().maybe_preload(cat, :tree)

    if parent_id != id(cat) and e(cat, :tree, :parent_id, nil) != parent_id do
      repo().transact_with(fn ->
        case e(cat, :tree, nil) do
          %Tree{} = tree -> repo().delete(tree)
          _ -> nil
        end

        Tree.changeset(%Tree{id: id(cat)}, %{parent: parent, custodian_id: parent_id})
        |> repo().insert()
      end)
      |> case do
        {:ok, tree} ->
          %{cat | tree: tree}

        other ->
          error(other, "Could not file the mirror under its parent group")
          cat
      end
    else
      cat
    end
  end

  defp maybe_file_under(cat, _), do: cat

  # A mirror filed under a parent it may not be filed under (one of ours, or a group on another host that doesn't list it: filed before that was checked) is taken out on its next `Update`, to the top level. One under a parent it may be under stays there, even when this `Update` names no parent that can be followed now (a cycle, a chain too deep, a parent that can't be made)
  defp maybe_unfile_refused(cat, own_uri) do
    cat = repo().maybe_preload(cat, :tree)

    with parent_id when is_binary(parent_id) <- e(cat, :tree, :parent_id, nil),
         {:ok, %{ap_id: parent_uri}} when is_binary(parent_uri) <-
           ActivityPub.Actor.get_cached(pointer: parent_id),
         false <- on_mirror_host?(parent_uri, own_uri) or listed_by_parent?(parent_uri, own_uri) do
      warn(parent_uri, "a mirror filed under a group it may not be under, taken out of it")

      repo().transact_with(fn ->
        repo().delete(cat.tree)
        # as a top-level mirror is made: no parent, no custodian
        repo().insert(%Tree{id: id(cat)})
      end)
      |> case do
        {:ok, tree} ->
          %{cat | tree: tree}

        other ->
          error(other, "Could not take the mirror out of a parent it may not be under")
          cat
      end
    else
      _ -> cat
    end
  end

  # the membership collection the parent declares, fetched if we don't hold it yet
  # read without storing what is not held yet: the parent may be one this mirror is not filed under (`remote_parent/2` refused it), and reading its members must not mirror it
  defp parent_members(parent_ap_id) do
    case ActivityPub.Actor.get_cached(ap_id: parent_ap_id) do
      {:ok, %{data: data}} ->
        ActivityPub.Object.get_ap_id(data["members"])

      _ ->
        case ActivityPub.Federator.Fetcher.fetch_remote_object_from_id(parent_ap_id) do
          {:ok, %{} = data} -> ActivityPub.Object.get_ap_id(data["members"])
          _ -> nil
        end
    end
  end

  @doc """
  Converts one of our categories from a topic into a group, or back, by whoever may edit its settings (`Bonfire.Classify.ensure_update_allowed/2`). A mirror of a remote one is converted by its own declarations instead (`remote_type/1`, on every fetch).

  A topic becoming a group gets a group's scaffold (its members and moderators circles) and dimensions: its parent group's when it is in one, so a SUBGROUP, else the defaults. A group becoming a topic keeps its circles and boundaries, so converting back finds them. Either way its actor `Update` tells the instances that mirror it, which convert their copy too.
  """
  def convert(%Category{} = category, type, opts) when type in [:group, :topic] do
    current_user = current_user(opts)

    with true <-
           Bonfire.Classify.ensure_update_allowed(current_user, category) ||
             error(:not_permitted, "Only someone who may edit its settings can convert it") do
      # one transaction, so a write that fails leaves it the type it was
      repo().transact_with(fn ->
        with {:ok, converted} <- maybe_set_type(category, type) do
          if type == :group and category.type != :group do
            Bonfire.Boundaries.Scaffold.Groups.create_default_boundaries(converted, current_user)
            Bonfire.Boundaries.Scaffold.Groups.block_acls(converted)

            # `replace/4` sends the actor `Update` itself; `prechecked` because `ensure_update_allowed` above already covers these writes (a moderator passes it without holding `:configure`)
            with :ok <-
                   Bonfire.Classify.Boundaries.replace(
                     converted,
                     current_user,
                     parent_dims(converted),
                     prechecked: true
                   ) do
              {:ok, converted}
            end
          else
            Bonfire.Classify.Boundaries.maybe_federate_actor_update(converted)
            {:ok, converted}
          end
        end
      end)
    end
  end

  # the dimensions of the group it is in, or none (the defaults) at the top level
  defp parent_dims(category) do
    case category |> repo().maybe_preload(:tree) |> e(:tree, :parent_id, nil) do
      parent_id when is_binary(parent_id) ->
        Bonfire.Boundaries.Presets.group_dimension_slugs(parent_id)
        |> Map.take([:membership, :visibility, :participation])
        |> Enums.filter_empty(%{})

      _ ->
        %{}
    end
  end

  defp maybe_set_type(%Category{type: type} = category, type), do: {:ok, category}

  defp maybe_set_type(%Category{} = category, type) do
    category
    |> Ecto.Changeset.change(type: type)
    |> repo().update()
  end

  # A remote group's policy isn't ours to pick, so scaffold from what the actor declares about itself: `manuallyApprovesFollowers` is how the fediverse signals request-to-join, and `postingRestrictedToMods` marks an announcement-style group only its mods post to. Visibility follows from membership via the usual cascade.
  defp remote_dims(declarations) do
    # One field, three values: `ActivityPub.Federator.Transformer.fix_openness/1` fills `openness` in from AS2's `manuallyApprovesFollowers` for actors that state only the boolean, so nothing here has to know that AS2 describes FOLLOWING while `mz:openness` describes JOINING, a distinction only groups with real membership can draw. Follow IS join across the threadiverse but not for Mobilizon, whose `Member` objects carry roles and whose `openness` describes JOINING separately. So read the more specific field first: a group that moderates entry must not be mirrored as open to join, however freely it lets people follow.
    membership =
      case declarations[:openness] do
        "moderated" -> "on_request"
        "invite_only" -> "invite_only"
        "open" -> "open"
        # nothing stated: an actor that says neither is open
        _ -> "open"
      end

    Bonfire.Classify.Boundaries.cascade_from_membership(membership)
    |> Map.put(:membership, membership)
    |> then(fn dims ->
      # an invite-only group that says anyone may follow it (`manuallyApprovesFollowers: false`, as an announcement channel does) is public: there is nothing to join, and `members:private`, which `invite_only` cascades to, would hide it from the people here who want to follow it. One that says nothing, or approves followers, stays hidden
      if membership == "invite_only" and declarations[:manually_approves_followers] == false,
        do: %{dims | visibility: "global"},
        else: dims
    end)
    |> then(fn dims ->
      if declarations[:posting_restricted_to_mods],
        do: %{dims | participation: "moderators"},
        else: dims
    end)
    |> then(fn dims ->
      # unlisted where it lives, so unlisted here: readable by anyone, but no `see`, so the directory's boundary check leaves it out. A narrower visibility stays as it is
      if declarations[:discoverable] == false and dims[:visibility] == "global",
        do: %{dims | visibility: "unlisted"},
        else: dims
    end)
  end

  defp do_create(creator, attrs, is_local?) do
    # TODO: check that the category doesn't already exist (same name and parent)
    # debug(is_local?)

    cs =
      Category.create_changeset(creator, attrs, is_local?)
      |> debug()

    # boundaries are set up in the same transaction as the insert, so a group whose boundaries are refused (eg. a dimension slug that isn't offered) is never written, rather than left behind without them
    with {:ok, category} <-
           repo().transact_with(fn ->
             with {:ok, category} <- repo().insert(cs) do
               # settings: custom roles are read from the group's own settings while its boundaries are set up
               category = repo().maybe_preload(category, :settings)

               Bonfire.Classify.Boundaries.init_boundaries(
                 e(attrs, :type, nil),
                 category,
                 # A remote category has no local creator (it is governed at its origin), but local people still join, post into and moderate the local mirror, so those grants need a subject to hang off. For a topic that's the parent group, which is what actually governs it; for a top-level group it's the group itself.
                 creator || e(attrs, :parent_category, nil) || category,
                 # a mirror may record who it came from (eg. the author of the remote event whose category it is), who does not administer it for that
                 # if(is_local?, do: creator) || e(attrs, :parent_category, nil) ||
                 #   e(attrs, :parent_category_id, nil) || category,
                 attrs
               )
             end
           end) do
      category = maybe_set_initial_sensitive(category, attrs, is_local?)

      if is_local? && creator do
        if attrs[:without_character] not in [true, "true"],
          do:
            Utils.maybe_apply(
              Bonfire.Social.Graph.Follows,
              :follow,
              [
                creator,
                category,
                skip_boundary_check: true
              ],
              current_user: creator
            )

        # pin the new group to the creator's sidebar by default (pins drive the sidebar)
        maybe_pin_to_sidebar(creator, category)
      end

      # add to search index
      maybe_apply(Bonfire.Search, :maybe_index, [category, nil, creator], creator)

      # mark the new category's locality (we already know it via `is_local?`) so it classifies
      # as a feed/boundary subject (e.g. a group's own outbox) without an on-demand raising preload
      category =
        if e(category, :character, nil),
          do: Characters.mark_as(category, if(is_local?, do: :local, else: :remote)),
          else: category

      if is_local? && creator do
        parent_group =
          e(attrs, :parent_category, nil)
          |> preload_group()

        maybe_federate_topic_added(creator, category, parent_group)
      end

      {:ok, category}
    end
  end

  # A local group or topic made with `sensitive:` takes it; a local topic made without it starts with its parent group's mark. Nothing is inherited after that: each has its own mark. A mirror takes its own origin's instead (`create_remote/2`)
  defp maybe_set_initial_sensitive(category, attrs, true = _is_local?) do
    sensitive? =
      case Map.fetch(attrs, :sensitive) do
        {:ok, sensitive} ->
          sensitive in [true, "true", "on"]

        :error ->
          e(category, :type, nil) == :topic and
            ((objects = maybe_module(Bonfire.Social.Objects)) != nil and
               objects.any_sensitive?(e(attrs, :parent_category, nil)))
      end

    with true <- sensitive?,
         objects when not is_nil(objects) <- maybe_module(Bonfire.Social.Objects),
         {:ok, category} <- objects.set_sensitivity(category, true) do
      category
    else
      _ -> category
    end
  end

  defp maybe_set_initial_sensitive(category, _attrs, _is_local?), do: category

  # defp attrs_prepare(creator, attrs, is_local?)

  defp attrs_prepare(creator, %{without_character: without_character} = attrs, _is_local?, opts)
       when without_character in [true, "true"] do
    with %{} = attrs_with_tree <- attrs_prepare_tree(creator, attrs, opts) do
      attrs_with_tree
      |> Map.put_new_lazy(:id, &Needle.UID.generate/0)
      |> Map.put(:profile, Map.merge(attrs, Map.get(attrs, :profile, %{})))
    end
  end

  defp attrs_prepare(creator, attrs, is_local?, opts) do
    debug(attrs)

    with %{} = attrs <-
           attrs
           |> Map.put_new_lazy(:id, &Needle.UID.generate/0)
           |> Map.put(:profile, Map.merge(attrs, Map.get(attrs, :profile, %{})))
           # the character has an `extra_info` mixin of its own with the category's id, so the category's `extra_info` is not copied to it: both would insert a row with the same key
           |> Map.put(
             :character,
             Map.merge(Map.drop(attrs, [:extra_info]), Map.get(attrs, :character, %{}))
           )
           |> then(&attrs_prepare_tree(creator, &1, opts)) do
      if(is_local?) do
        attrs_with_username(attrs)
      else
        attrs
      end
    end
  end

  # a parent the calling code supplies itself (eg. a system-made label), not one the creator chose, so the creator needs no `:create` on it: handled as with no creator, which is a system path with no check. Only an option can say so, never the attrs, which can carry user input
  def attrs_prepare_tree(creator, attrs, opts \\ []) do
    creator = if opts[:skip_parent_create_check], do: nil, else: creator
    do_attrs_prepare_tree(creator, attrs)
  end

  defp do_attrs_prepare_tree(
         creator,
         %{parent_category: %Needle.Pointer{id: id} = parent_category} = attrs
       ) do
    with {:ok, loaded_parent} <- get_parent_to_create_under(creator, id) do
      put_attrs_with_parent_category(
        attrs,
        Map.merge(parent_category, loaded_parent)
      )
    end

    # was: a parent that could not be read with `:create` was dropped (logged) and the category filed with no parent, which lost the parent silently
    # with {:ok, loaded_parent} <- get(id, preload: :tree, current_user: creator, verbs: [:create]) do
    #   ...
    # else
    #   e ->
    #     error(e)
    #     put_attrs_with_parent_category(attrs, nil)
    # end
  end

  defp do_attrs_prepare_tree(creator, %{parent_category: %{id: _id} = parent_category} = attrs) do
    # a loaded parent is held to the same rule as one given by id: the creator may `:create` under it (no creator, as with a mirror, is a system path with no check)
    with :ok <- check_can_create_under(creator, parent_category) do
      put_attrs_with_parent_category(
        attrs,
        # `Tree.put_tree/3` needs the parent's tree, which a category from `get/2` doesn't carry
        repo().maybe_preload(parent_category, :tree)
      )
    end
  end

  defp do_attrs_prepare_tree(creator, %{parent_category: id} = attrs)
       when not is_nil(id) do
    if is_binary(id) and String.trim(id) == "" do
      # a form with its parent field left empty sends "", which means top-level, not a parent to look up
      do_attrs_prepare_tree(creator, Map.drop(attrs, [:parent_category, :parent_category_id]))
    else
      with {:ok, parent_category} <- get_parent_to_create_under(creator, id) do
        put_attrs_with_parent_category(attrs, parent_category)
      end
    end

    # was: a parent that could not be read with `:create` was dropped silently and the category filed with no parent
    # with {:ok, parent_category} <-
    #        get(id, preload: :tree, current_user: creator, verbs: [:create]) do
    #   put_attrs_with_parent_category(attrs, parent_category)
    # else
    #   _ ->
    #     put_attrs_with_parent_category(attrs, nil)
    # end
  end

  defp do_attrs_prepare_tree(creator, %{parent_category_id: id} = attrs)
       when not is_nil(id) do
    do_attrs_prepare_tree(creator, Map.put(attrs, :parent_category, id))
  end

  defp do_attrs_prepare_tree(_creator, attrs) do
    put_attrs_with_parent_category(attrs, nil)
  end

  # The parent is read with `:see` (a parent that can't be seen is `{:error, :not_found}`), then `:create` is checked on it apart (`{:error, :not_permitted}`), so the two refusals are told apart. No creator (a mirror, a seed) is a system path with no boundary check.
  defp get_parent_to_create_under(nil, id),
    do: get(id, preload: :tree, skip_boundary_check: true)

  defp get_parent_to_create_under(creator, id) do
    with {:ok, parent} <- get(id, preload: :tree, current_user: creator, verbs: [:see]),
         :ok <- check_can_create_under(creator, parent) do
      {:ok, parent}
    end
  end

  defp check_can_create_under(nil, _parent), do: :ok

  defp check_can_create_under(creator, parent) do
    if Bonfire.Boundaries.can?(creator, :create, parent) == true,
      do: :ok,
      else: {:error, :not_permitted}
  end

  def put_attrs_with_parent_category(attrs, %{id: _id} = parent_category) do
    attrs
    |> Map.put(:parent_category, parent_category)

    # |> Map.put(:parent_category_id, id)
  end

  def put_attrs_with_parent_category(attrs, _) do
    attrs
    |> Map.put(:parent_category, nil)

    # |> Map.put(:parent_category_id, nil)
  end

  # todo: improve

  def attrs_with_username(%{character: %{username: preferred_username}} = attrs)
      when not is_nil(preferred_username) and preferred_username != "" do
    put_generated_username(attrs, preferred_username)
  end

  def attrs_with_username(%{profile: %{name: name}} = attrs) do
    put_generated_username(attrs, name)
  end

  def attrs_with_username(attrs) do
    attrs
  end

  def username_with_parent(
        %{parent_category: %{username: parent_name}},
        name
      )
      when not is_nil(name) and not is_nil(parent_name) do
    name <> "-" <> parent_name
  end

  def username_with_parent(
        %{parent_category: %{character: %{username: parent_name}}},
        name
      )
      when not is_nil(name) and not is_nil(parent_name) do
    name <> "-" <> parent_name
  end

  def username_with_parent(
        %{parent_category: %{profile: %{name: parent_name}}},
        name
      )
      when not is_nil(name) and not is_nil(parent_name) do
    name <> "-" <> parent_name
  end

  def username_with_parent(
        %{parent_category: %{name: parent_name}},
        name
      )
      when not is_nil(name) and not is_nil(parent_name) do
    name <> "-" <> parent_name
  end

  def username_with_parent(
        %{parent_tag: %{name: parent_name}},
        name
      )
      when not is_nil(name) and not is_nil(parent_name) do
    name <> "-" <> parent_name
  end

  def username_with_parent(_, name) do
    name
  end

  def put_generated_username(attrs, username) do
    Map.put(
      attrs,
      :character,
      Map.merge(Map.get(attrs, :character, %{}), %{
        username: try_several_usernames(attrs, username, username)
      })
    )
  end

  def try_several_usernames(
        attrs,
        original_username,
        try_username,
        attempt \\ 1
      ) do
    try_username = clean_username(try_username)

    if Bonfire.Me.Characters.username_available?(try_username) do
      try_username
    else
      bigger_username = username_with_parent(attrs, original_username) |> clean_username()

      try_username =
        if attempt > 1,
          do: bigger_username <> "#{attempt + 1}",
          else: bigger_username

      if attempt < 20 do
        try_several_usernames(attrs, bigger_username, try_username, attempt + 1)
      else
        error("username taken")
        nil
      end
    end
  end

  def clean_username(input) do
    Bonfire.Common.Text.underscore_truncate(input, 61)
    |> Bonfire.Me.Characters.clean_username()
  end

  def name_already_taken?(%Ecto.Changeset{} = changeset) do
    # debug(changeset)
    cs = Map.get(changeset.changes, :character, changeset)

    case cs.errors[:username] do
      {"has already been taken", _} -> true
      _ -> false
    end
  end

  # TODO: unused, nothing puts the category's ID back into its attrs
  # defp attrs_mixins_with_id(attrs, category) do
  #   Map.put(attrs, :id, category.id)
  # end

  ## Group membership functions

  @doc "Returns (or creates) the members circle for a group."
  def members_circle(group) do
    Bonfire.Boundaries.Scaffold.Groups.members_circle(group)
  end

  # Commented out, unused (12 October): an incoming moderation activity that takes effect (`Lock`, a removal, a ban) is checked by boundaries instead, ie. whether its actor may do that verb on the object HERE, which a remote moderator may through the mirror's moderators circle (synced from the group's declared moderators, and re-synced on a refusal by `with_moderators_resynced/2`). Same-origin with the group is deliberately not enough for those: boundaries decide, and same-origin only re-syncs; it still lets an `Add`/`Remove` trigger a re-sync, through `may_trigger_resync?/2` below, since what that adopts comes from the origin. Kept for its reasoning about naming several groups and objects not in the named group
  # @doc """
  # Whether a remote actor may moderate an object on a group's behalf.
  #
  # FEP-1b12's convention, which every implementor follows, is that a receiver accepts a moderation activity when its actor is listed as a moderator of the group, or is same-origin with the group.
  # Note it is NOT same-origin with the OBJECT: a moderator legitimately closes a thread whose post was authored on a third instance.
  #
  # Two things are checked, and both matter. Authority over the group the activity names, and that the object is actually in that group, otherwise moderating one group would let you close threads anywhere. A post in a group carries the group as a tag, which is also what causes the group's boost of it, so the tag is the marker and the boost is the fallback for anything ingested boost-first.
  #
  # Without this, anyone who can reach our inbox could close any thread on this instance.
  #
  # An activity may name more than one group, since addressing fields are lists. Authority over ANY of them is enough, because both conditions have to hold for the SAME group: naming a group you do moderate alongside the one the object is actually in buys nothing.
  # """
  # def remote_moderation_authority?(actor, object, group_ap_ids) when is_list(group_ap_ids) do
  #   Enum.any?(group_ap_ids, &remote_moderation_authority?(actor, object, &1))
  # end
  #
  # def remote_moderation_authority?(actor, object, group_ap_id) when is_binary(group_ap_id) do
  #   case adapter_utils().get_character_by_ap_id(group_ap_id) do
  #     {:ok, group} ->
  #       may_trigger_resync?(actor, group) and object_in_group?(object, group)
  #
  #     e ->
  #       # NOTE: This MUST return a boolean and never an error tuple: `error/2` returns `{:error, …}`, which is truthy, so a caller testing it for truth would treat "no such group" as authority granted.
  #       error(e, "no such group, so no authority to check the moderation against")
  #       false
  #   end
  # end
  #
  # def remote_moderation_authority?(_actor, object, _no_group) do
  #   error(
  #     object,
  #     "refusing remote moderation that names no group: there is nothing to check authority against"
  #   )
  #
  #   false
  # end

  @doc """
  Whether a remote actor may make us re-read what a group publishes about itself (its moderators): the group itself, an actor on its host, or one listed as one of its moderators. Enough only for what is then read from the group's origin, never for applying what an activity says (see `listed_moderator?/2`).

  This is the group half of `remote_moderation_authority?/3`, without the "and the object is in that group" half, for activities that act on the GROUP itself (who moderates it) rather than on an object in it.
  """
  def may_trigger_resync?(actor, group) do
    uid(actor) == uid(group) or same_origin?(actor, group) or listed_moderator?(actor, group)
  end

  @doc "Whether an actor is listed as one of a group's moderators."
  def listed_moderator?(actor, group),
    do: Enum.any?(moderators(group), &(uid(&1) == uid(actor)))

  @doc """
  The group an object was published in, or `nil`.

  Two sources, in order of how much they are worth trusting:

    * `tree.parent`, recorded at publish time and the canonical answer. This is what the UI reads to show "posted in X".
    * a `Category` among its tags, which is how a mention of a group marks an object.

  ⚠️ A post ingested into a MIRRORED community may have neither: what links it to the community is the community's BOOST of it. That is not resolvable here without a reverse query over boosts by `Category` subjects, so it is deliberately absent rather than half-done, `object_in_group?/2` answers the "is it in THIS group" question, where the group is already known and `Boosts.boosted?/2` suffices. Add the reverse lookup when a test needs a reply to inherit a mirrored community.
  Returns `{:ok, object, group_or_nil}` — the object comes back carrying whatever was preloaded to answer the question, so a caller that needs it next does not pay for the same assocs twice. Tags are only loaded when `tree.parent` did not answer, so the common case stays a single preload. Accepts an id as well as a struct, since callers often hold only a `reply_to_id`.
  """
  def group_of_object(object_or_id)

  def group_of_object(nil), do: {:error, :not_found}

  def group_of_object(id) when is_binary(id) do
    # no boundary check: this only answers WHICH group a thread is in. Whether the author may act in
    # that group is decided later, by the `:tag` check in `Bonfire.Social.Tags`.
    case Bonfire.Common.Needles.get(id, skip_boundary_check: true) do
      {:ok, object} -> group_of_object(object)
      _ -> {:error, :not_found}
    end
  end

  def group_of_object(%{} = object) do
    # `prune:` because this answers the question for ANY object, including schemas with neither assoc: a `Message` has no `tree` at all, and preloading one an object cannot have raises rather than answering nothing, which during ingest means a 500 from the inbox and a lost delivery
    object = repo().maybe_preload(object, [tree: [:parent]], prune: true)

    case e(object, :tree, :parent, nil) do
      %Bonfire.Classify.Category{} = group ->
        {:ok, object, group}

      _ ->
        object = repo().maybe_preload(object, :tags, prune: true)

        {:ok, object,
         e(object, :tags, []) |> Enum.find(&match?(%Bonfire.Classify.Category{}, &1))}
    end
  end

  # Commented out with its only caller, `remote_moderation_authority?/3` above
  # defp object_in_group?(object, group) do
  #   tagged =
  #     object
  #     |> repo().maybe_preload(:tags)
  #     |> e(:tags, [])
  #     |> Enum.any?(&(uid(&1) == uid(group)))
  #
  #   tagged or
  #     Utils.maybe_apply(Bonfire.Social.Boosts, :boosted?, [group, object], fallback_return: false)
  # end

  defp same_origin?(actor, group) do
    with actor_url when is_binary(actor_url) <- URIs.canonical_url(actor),
         group_url when is_binary(group_url) <- URIs.canonical_url(group) do
      URI.parse(actor_url).host == URI.parse(group_url).host
    else
      _ -> false
    end
  end

  @doc "Returns (or creates) the moderators circle for a group."
  def moderators_circle(group) do
    Bonfire.Boundaries.Scaffold.Groups.moderators_circle(group)
  end

  @doc """
  Populates a mirrored remote group's moderators circle from what its actor declares in `attributedTo`.

  Three shapes occur in the wild, all of them captured as fixtures: a collection URL (Lemmy, PieFed, NodeBB, Mbin), an array of inline `Person` objects (Smithereen), and nothing at all (Hubzilla, Friendica), where the only validation available to a receiver is same-origin with the group.

  Membership of this circle carries the `:moderate` grant, which is deliberate: the origin instance is the authority for its own community, and every effect this enables it could already produce by federating moderation activities. Where the list names a LOCAL user, the grant is the useful part, since they can then moderate the mirror through our own UI.

  Re-run on every fetch rather than only at creation: Lemmy re-syncs its list each time, and a stale moderator list is worse than none. A moderator we cannot resolve (an actor on a dead instance) is skipped rather than failing the group.
  """
  def sync_remote_moderators(group, attributed_to, opts \\ [])

  def sync_remote_moderators(_group, nil, _opts), do: {:ok, []}

  def sync_remote_moderators(group, attributed_to, opts) do
    with {:ok, circle} <- moderators_circle(group) do
      adapter_utils = maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils)

      moderators =
        attributed_to
        |> moderator_ap_ids(opts)
        |> Enum.flat_map(fn ap_id ->
          case adapter_utils && adapter_utils.get_or_fetch_character_by_ap_id(ap_id) do
            {:ok, character} ->
              [character]

            other ->
              warn(other, "skipping a moderator we could not resolve: #{ap_id}")
              []
          end
        end)

      # TODO: tell a LOCAL user the origin lists as a moderator (and one it drops) that they were made (or unmade) one, as nobody asked them: a notification, or a moderation record that also shows in the group's log
      Enum.each(
        moderators,
        &Bonfire.Boundaries.Circles.add_to_circles(&1, circle, skip_boundary_check: true)
      )

      # the circle moderates the mirror itself as well as what is published in it, as for a local group's moderators
      if moderators != [], do: Bonfire.Boundaries.Scaffold.Groups.empower_moderators_circle(group)

      # Reconcile rather than only add: a moderator the origin has dropped must lose `:moderate` here too, or a demotion never takes effect on the mirror and the list only ever grows.
      # The origin's declaration is the whole truth for a group we mirror, so anyone in the circle who is not in it has no other reason to be there.
      # ⚠️ Only when we resolved SOMEBODY: an unreachable collection and a genuinely empty one are the same `[]` here, and wiping every moderator because of a network blip is far worse than keeping a stale one until the next sync.
      demoted =
        if moderators != [],
          do:
            moderators(group)
            |> Enum.reject(fn existing -> Enum.any?(moderators, &(uid(&1) == uid(existing))) end),
          else: []

      Enum.each(
        demoted,
        &Bonfire.Boundaries.Circles.remove_from_circles(&1, circle, skip_boundary_check: true)
      )

      if demoted != [],
        do: info(fn -> length(demoted) end, "dropped moderators the origin no longer lists")

      {:ok, moderators}
    end
  end

  # A collection URL, or a collection/page we were handed inline. Either way the AP lib's `fetch_collection/2` does the work: it reads `orderedItems` or `items`, follows `first` and pages through `next`, and treats a page it cannot resolve as empty rather than crashing. Worth deferring to, since a hand-rolled version silently stops at the first page.
  @doc """
  Runs `action`, a moderation action a remote actor sent about a group we mirror or something in it, and if it is refused, re-syncs that group's moderators from its origin and runs it once more.

  Our mirror knows a group's moderators from its last sync (when fetched, and on its relayed `Add`/`Remove`), so a moderator added since, whose `Add` we missed, would otherwise be refused until the group is next fetched. The origin decides who moderates, so a stranger gains nothing but a fetch, which is why it happens at most once per group per `[Bonfire.Classify.Categories, :moderators_resync_interval]`.
  """
  def with_moderators_resynced(group_or_object, action) when is_function(action, 0) do
    case action.() do
      {:ok, _} = done ->
        done

      refused ->
        with %{} = group <- mirrored_group_of(group_or_object),
             true <- moderators_resync_due?(group),
             {:ok, %{data: %{"attributedTo" => attributed_to}}} when not is_nil(attributed_to) <-
               ActivityPub.Actor.get_cached(pointer: group),
             {:ok, [_ | _]} <- sync_remote_moderators(group, attributed_to) do
          info(group, "re-synced a mirrored group's moderators after a refused moderation action")
          action.()
        else
          _ -> refused
        end
    end
  end

  # only a group we mirror has an origin to re-sync from
  defp mirrored_group_of(%Category{} = group) do
    group = preload_group(group, :settings)
    if local?(group), do: nil, else: group
  end

  defp mirrored_group_of(object) do
    case group_of_object(object) do
      {:ok, _, %Category{} = group} -> mirrored_group_of(group)
      _ -> nil
    end
  end

  defp moderators_resync_due?(group) do
    key = "moderators_resync:#{id(group)}"

    case Bonfire.Common.Cache.get(key) do
      {:ok, nil} ->
        Bonfire.Common.Cache.put(key, true,
          expire: Config.get([__MODULE__, :moderators_resync_interval], to_timeout(minute: 15))
        )

        true

      _ ->
        false
    end
  end

  defp moderator_ap_ids(collection, opts) when is_binary(collection) or is_map(collection) do
    # `fetch_collection/2` RAISES on an unreachable collection rather than returning an error, and a group whose moderators list happens to be down must still federate: not knowing who moderates it is a smaller problem than not having the group at all.
    case ActivityPub.Federator.Fetcher.fetch_collection(collection, opts) do
      {:ok, items} -> moderator_ap_ids(items, opts)
      other -> warn(other, "could not read the moderators collection") && []
    end
  rescue
    e ->
      warn(e, "could not read the moderators collection, continuing without it")
      []
  end

  # Smithereen and NodeBB send the moderators inline as actor objects, where Lemmy, PieFed and Mbin point at a collection of ids. `ActivityPub.Utils.ap_id/1` already normalises both (and warns on anything it cannot read), so there is nothing for us to add.
  defp moderator_ap_ids(list, _opts) when is_list(list),
    do: list |> Enum.map(&ActivityPub.Utils.ap_id/1) |> Enum.reject(&is_nil/1)

  defp moderator_ap_ids(_, _), do: []

  @doc """
  Fetches the topics and subgroups a remote group lists in its `narrower` collection, so the ones nobody here has met yet are mirrored, as the AP library fetches replies: the collection and then each entry by a background job (`ActivityPub.Federator.Fetcher.fetch_collection/2`), as many as it fetches of any collection (`[:instance, :federation_incoming_max_items]`), which is the limit FEP-9b2b asks consumers to set. Each one fetched is mirrored as any actor is, and filed under the group it names as its own `broader` (`remote_parent/2`), so one listed that names another group (or none) is mirrored but not filed here. A child the origin stops listing is left where it is.
  """
  # TODO: when a (re)sync files topics that weren't known before, broadcast them, so an open "follow its topics" picker and the sidebar's tree add them without a reload
  def sync_remote_children(%Category{} = group, opts \\ []) do
    with {:ok, %{data: %{"narrower" => narrower}}} when is_binary(narrower) <-
           ActivityPub.Actor.get_cached(pointer: group) do
      ActivityPub.Federator.Fetcher.fetch_collection(
        narrower,
        Keyword.put_new(opts, :mode, :async)
      )
    else
      _ -> {:ok, []}
    end
  end

  @doc """
  `sync_remote_children/2` for a group we mirror: when it's made or updated from its origin (`update_remote_actor/2`, which `AdapterUtils.create_remote_actor/1` calls after its transaction, so the jobs see the new mirror), and when someone here follows or joins it. At most once per group per `[Bonfire.Classify.Categories, :children_sync_interval]` (default an hour), counted from a sync that read the collection: the collection is read here and its entries fetched by background jobs, so one that can't be read is tried again on the next trigger, as is the sync when a child it queued has no mirror here yet (its fetch failed). Does nothing for a local group, whose children are all here already, or one that lists none. When someone here follows or joins a mirror of a Bonfire group whose stored actor has no `narrower` (made before groups declared it), the group's actor is fetched again first; not for other software, whose groups don't declare it, nor when the mirror is made or updated, as its actor was just fetched. A topic made in the group after that arrives on its own, as the group's `Add` of it (`ap_receive_activity/3`), which this limit doesn't hold back.
  """
  # TODO: when a resync finds new topics, signal (PubSub) so an open topics modal (`GroupTopicsPickerLive`) and the sidebar's tree add them; the modal uses the topics known when it opens
  # `character: [:peered]` preloaded by the caller, where it holds the group
  # `refetch: false` from `update_remote_actor/2`, whose actor was just fetched or received, so fetching it again can't bring a `narrower` it lacks
  def maybe_sync_remote_children(group, opts \\ [])

  def maybe_sync_remote_children(%Category{} = group, opts) do
    # not while this group is being made as the parent of a child still being made (`remote_parent/2`): its children include that one, which syncing would make first, so its own creation then makes it again. Synced on its next trigger
    with [] <- Process.get(:remote_parents_chain, []),
         false <- local?(group),
         {:ok, %{data: %{"narrower" => narrower}}} when is_binary(narrower) <-
           ActivityPub.Actor.get_cached(pointer: group),
         true <- remote_children_sync_due?(group) do
      # the collection read here and its entries queued, and the interval taken only once it was read: a fetch that fails (a fetch job gets a single attempt) leaves the next trigger to try again
      # the interval records the ids of the children it queued, so while one of them has no mirror here (its own fetch failed) the next trigger syncs again
      # with {:ok, _} = synced <- read_remote_children(narrower) do
      #   mark_remote_children_synced(group)
      #   synced
      # end
      # now a fetch job of the generic kind, whose result `handle_remote_collection/2` applies, and which takes the interval then (a job that fails leaves the next trigger free to try, as before). Was:
      # with {:ok, entries} = synced <- read_remote_children(narrower) do
      #   mark_remote_children_synced(group, queued_children(entries))
      #   synced
      # end
      queue_remote_collection(
        narrower,
        "narrower",
        e(group, :character, :peered, :canonical_uri, nil)
      )
    else
      {:ok, %{data: %{} = data} = actor} when not is_map_key(data, "narrower") ->
        if opts[:refetch] != false and from_bonfire?(actor),
          do: maybe_sync_children_of_refetched(group),
          else: :skip

      _ ->
        :skip
    end
  end

  def maybe_sync_remote_children(_, _), do: :skip

  # reading a remote group's collection is a background job of the generic kind (`RemoteFetcherWorker`, op `fetch_collection`), unique per collection URL, whose items `handle_remote_collection/2` applies
  defp queue_remote_collection(collection_url, type, owner_ap_id)
       when is_binary(collection_url) and is_binary(owner_ap_id) do
    # one at a time per collection: a job that finished does not stop the next trigger from queueing another (the default holds off a repeat for a minute)
    ActivityPub.Federator.Workers.RemoteFetcherWorker.enqueue(
      "fetch_collection",
      %{
        "id" => collection_url,
        "collection_type" => type,
        "owner" => owner_ap_id
      },
      unique: [
        fields: [:args],
        keys: [:op, :id],
        states: [:available, :scheduled, :executing, :retryable]
      ]
    )
  end

  defp queue_remote_collection(_collection_url, _type, _owner_ap_id), do: :skip

  # a moderators collection given by URL is read by a job; a list given inline (Smithereen) is applied at once, as there is nothing to fetch
  defp sync_or_queue_remote_moderators(group, attributed_to, owner_ap_id, opts \\ [])

  defp sync_or_queue_remote_moderators(_group, attributed_to, owner_ap_id, _opts)
       when is_binary(attributed_to) and is_binary(owner_ap_id) do
    queue_remote_collection(attributed_to, "moderators", owner_ap_id)
    {:ok, []}
  end

  defp sync_or_queue_remote_moderators(group, attributed_to, _owner_ap_id, opts),
    do: sync_remote_moderators(group, attributed_to, opts)

  # only a Bonfire group may be a mirror made before it declared `narrower`: Lemmy, PieFed and Mbin groups never declare it, so fetching one again would only cost a fetch. Read from the host's nodeinfo, which is cached
  defp from_bonfire?(%{ap_id: ap_id}) when is_binary(ap_id),
    do: match?(%{name: "bonfire"}, ActivityPub.Instances.software(ap_id))

  defp from_bonfire?(_), do: false

  # `sync_remote_children/2` with the collection read here and its entries queued, as the fetch job would, except that a collection that can't be read is answered as an error rather than raised (that function raises it in dev and tests), since the origin being unreachable for a while is expected
  # TODO: unused, its only callers are the commented-out `with` lines in `sync_remote_children`
  # defp read_remote_children(narrower) do
  #   with {:ok, page} <-
  #          ActivityPub.Federator.Fetcher.get_cached_or_fetch_object_json(narrower,
  #            skip_contain_origin_check: true
  #          ) do
  #     # with the options the fetch job read it with (`RemoteFetcherWorker`): its pages read here (`mode: true`; an `:entries_async` mode skips a page it links as `first`, as Bonfire serves this collection) and its entries queued, at the depth the collection was fetched at when it was a job (`Fetcher.maybe_fetch/2`), so the collection itself counts towards `federation_incoming_max_items` as it does for any collection fetched
  #     ActivityPub.Federator.Fetcher.fetch_collection(page,
  #       mode: true,
  #       fetch_collection_entries: :async,
  #       depth: 1
  #     )
  #   end
  # end

  # A mirror made before groups declared `narrower` holds an actor without it, which only the group's next `Update` would bring, so it is fetched again first, once per sync interval. The interval is taken before the fetch, because the fetch updates the mirror, and that update would sync too (`update_remote_actor/2`) and fetch again: the limit makes it skip instead
  defp maybe_sync_children_of_refetched(group) do
    with true <- remote_children_sync_due?(group),
         true <- mark_remote_children_synced(group),
         {:ok, %{ap_id: ap_id}} <- ActivityPub.Actor.get_cached(pointer: group),
         {:ok, %{data: %{"narrower" => narrower}}} when is_binary(narrower) <-
           ActivityPub.Actor.update_actor(ap_id, nil, true) do
      sync_remote_children(group)
    else
      _ -> :skip
    end
  end

  # the interval is checked here and taken by `mark_remote_children_synced/2` once a sync has read the collection, so a sync that fails leaves the next trigger free to try
  # defp remote_children_sync_due?(group) do
  #   key = "remote_children_sync:#{id(group)}"
  #
  #   case Bonfire.Common.Cache.get(key) do
  #     {:ok, nil} ->
  #       Bonfire.Common.Cache.put(key, true,
  #         expire: Config.get([__MODULE__, :children_sync_interval], to_timeout(hour: 1))
  #       )
  #
  #       true
  #
  #     _ ->
  #       false
  #   end
  # end
  # due when not synced within the interval, or when a child that sync queued has no mirror yet: its fetch job gets a single attempt, so one that failed is tried again on the next trigger rather than after the interval
  defp remote_children_sync_due?(group) do
    case Bonfire.Common.Cache.get(remote_children_sync_key(group)) do
      {:ok, nil} -> true
      {:ok, [_ | _] = queued} -> not all_mirrored?(queued)
      _ -> false
    end
  end

  defp all_mirrored?(ap_ids) do
    repo().aggregate(
      from(p in Bonfire.Data.ActivityPub.Peered, where: p.canonical_uri in ^ap_ids),
      :count
    ) >= length(ap_ids)
  end

  # once per `children_sync_interval` from now, holding the AP ids of the children that sync queued, if any
  defp mark_remote_children_synced(group, queued \\ true),
    do:
      Bonfire.Common.Cache.put(remote_children_sync_key(group), queued,
        expire: Config.get([__MODULE__, :children_sync_interval], to_timeout(hour: 1))
      )

  # The AP ids of the entries the AP library queues from a collection read at `depth: 1` (`read_remote_children/1`): those given by URL, and only as many as `[:instance, :federation_incoming_max_items]` allows, the collection itself counting as one (`Fetcher.maybe_fetch/2`, whose rule this repeats). A child beyond that limit is never fetched, so counting it would sync again on every trigger
  defp queued_children(entries) do
    max_items = ActivityPub.Config.get([:instance, :federation_incoming_max_items]) || 5

    entries
    |> Enum.filter(&is_binary/1)
    |> Enum.with_index()
    |> Enum.filter(fn {_, index} ->
      ActivityPub.Federator.Fetcher.allowed_recursion?(2 + index, max_items)
    end)
    |> Enum.map(&elem(&1, 0))
  end

  defp remote_children_sync_key(group), do: "remote_children_sync:#{id(group)}"

  @doc """
  Batch-checks which of the given group IDs the subject is a member of (via the members circle).
  Returns a map of `%{group_id => true}`. Single query.
  """
  def member_of_groups?(subject, group_ids) when is_list(group_ids),
    do:
      Bonfire.Boundaries.Circles.encircled_by_objects_stereoptypes?(
        subject,
        group_ids,
        :group_members
      )

  @doc """
  Batch-resolves the subject's standing in each group: `true` (member), `:requested` (pending join request), or absent. At most two queries.
  """
  def my_membership_states(nil, _group_ids), do: %{}

  def my_membership_states(subject, group_ids) when is_list(group_ids) do
    memberships = member_of_groups?(subject, group_ids)

    case Enum.reject(group_ids, &Map.has_key?(memberships, &1)) do
      [] ->
        memberships

      remaining_ids ->
        if requests = maybe_module(Bonfire.Social.Requests) do
          requests.get_pending!(
            subject,
            Bonfire.Boundaries.Verbs.get_id!(:join),
            remaining_ids,
            preload: false,
            skip_boundary_check: true
          )
          |> Map.new(&{e(&1, :edge, :object_id, nil), :requested})
          |> Map.merge(memberships)
        else
          memberships
        end
    end
  end

  @doc """
  The subject's standing in one group, for its own page: as `my_membership_states/2`, plus `:invited` for someone who may join a group that is otherwise closed to them, or reviews who joins. Else `false`.

  `membership_slug` is the group's, as only those two kinds are asked about (one more boundary check, for people who aren't members). `group` has `character: [:peered]` preloaded by the caller: whether a group hosted elsewhere lets someone in is up to its origin.
  """
  def my_membership_state(subject, group, membership_slug) do
    state = my_membership_states(subject, [id(group)]) |> Map.get(id(group), false)

    if state != true and not is_nil(subject) and
         membership_slug in ["invite_only", "on_request"] and local?(group) and
         Bonfire.Boundaries.can?(subject, :join, group) == true,
       do: :invited,
       else: state
  end

  @doc "Lists visible, active groups the user belongs to, independently of following. Membership and optional `:search` filtering happen before pagination. Pass `ids:` (from `joined_group_ids/1`) when the caller already holds the user's group ids, to list those instead of asking the members circles again."
  def list_joined_groups(current_user, opts \\ []) do
    {ids, opts} = Keyword.pop(opts, :ids)

    Category
    |> Queries.query([:default, type: :group, search: Keyword.get(opts, :search, "")])
    |> then(fn query ->
      case ids do
        nil ->
          member_group_ids =
            Bonfire.Boundaries.Circles.query_object_ids_for_member(current_user, :group_members)

          where(query, [category: category], category.id in subquery(member_group_ids))

        ids ->
          where(query, [category: category], category.id in ^Enum.to_list(ids))
      end
    end)
    # the uploaded image too, or each row that shows it queries for it
    |> proload([:settings, :peered, profile: :icon])
    |> list(Keyword.put(opts, :current_user, current_user))
  end

  @doc """
  Searches the index for groups and topics matching `term`, then loads the hits in one query for `current_user`, which leaves out labels, archived groups and what the viewer may not see, and keeps the index's order. Returns `%{edges: categories, page_info: %{has_next_page: boolean, end_cursor: next_offset_or_nil}}`.

  Returns nil when there is no search backend, or indexing is off (so the index isn't kept up to date), and each caller keeps its own fallback.

  Opts: `current_user`, `limit`, `offset`, `origin: :local | :remote`, `joined: true` for only the groups the viewer is a member of, and `index: "public" | "closed"` (default public), the one search index it reads. Hits from the closed index are checked for the viewer like every hit.
  """
  def search_groups(term, opts \\ []) do
    opts = to_options(opts)
    limit = opts[:limit] || Config.get(:default_pagination_limit, 20)
    offset = opts[:offset] || 0

    # an index that isn't kept up to date can't stand in for the caller's own listing
    with true <- module_enabled?(Bonfire.Search.Indexer),
         %{} = result <-
           maybe_apply(
             Bonfire.Search,
             :search,
             [
               term,
               %{
                 index: if(to_string(opts[:index]) == "closed", do: "closed", else: "public"),
                 raw: true,
                 limit: limit,
                 offset: offset
               },
               [],
               # %{"index_type" => Types.module_to_str(Category)}
               [index_type: Category]
             ],
             fallback_return: nil
           ) do
      hit_ids = result |> e(:hits, []) |> List.wrap() |> Enums.ids()
      has_next_page = length(hit_ids) >= limit

      %{
        edges: load_search_hits(hit_ids, opts),
        page_info: %{
          has_next_page: has_next_page,
          end_cursor: if(has_next_page, do: to_string(offset + limit))
        }
      }
    else
      _ -> nil
    end
  end

  defp load_search_hits([], _opts), do: []

  defp load_search_hits(hit_ids, opts) do
    current_user = current_user(opts)

    Category
    |> Queries.query(
      [:default, type: [:group, :topic], id: hit_ids] ++
        if(opts[:origin] in [:local, :remote], do: [opts[:origin]], else: [])
    )
    |> then(fn query ->
      if opts[:joined] do
        member_group_ids =
          Bonfire.Boundaries.Circles.query_object_ids_for_member(current_user, :group_members)

        where(query, [category: category], category.id in subquery(member_group_ids))
      else
        query
      end
    end)
    |> boundarise(category.id, current_user: current_user, verbs: [:see])
    |> repo().many()
    |> then(fn categories ->
      by_id = Map.new(categories, &{id(&1), &1})
      Enum.flat_map(hit_ids, &List.wrap(by_id[&1]))
    end)
  end

  @doc """
  A query selecting the outbox ids of groups and their topics, for a feed to keep the activities published in them (`Bonfire.Classify.FeedFilters` uses it as `feed_id IN (subquery)`).

  `:all` gives every group and every topic, whether or not the topic sits in a group, local or mirrored. `{:joined, user}` gives the groups the user is a member of, as `list_joined_groups/2` finds them, and those groups' topics. Both go over Category rows, so archived groups (whose row archiving deletes) are left out, even for their members. Not boundarised: the feed checks each activity.

  `{:followed, user}` gives the groups and topics the user follows, and the topics under followed groups (and `excluding:` in `opts` leaves out given group ids and their topics).

  `origin` (`:local` or `:remote`) keeps the groups and topics hosted here, or mirrored from other instances, each by its own `peered` (as `Bonfire.Classify.Category.Queries.filter/2` does), so a topic needs no look at its group. nil keeps both.
  """
  def group_outbox_ids_query(scope, origin \\ nil, opts \\ [])

  def group_outbox_ids_query(:all, origin, _opts) do
    from(category in Category,
      as: :category,
      join: character in assoc(category, :character),
      as: :character,
      where: category.type in [:group, :topic],
      select: character.outbox_id
    )
    |> maybe_filter_origin(origin)
  end

  def group_outbox_ids_query({:joined, user}, origin, _opts) do
    joined_group_ids = joined_group_ids_query(user)

    from(category in Category,
      as: :category,
      join: character in assoc(category, :character),
      as: :character,
      left_join: tree in assoc(category, :tree),
      where:
        category.id in subquery(joined_group_ids) or
          (category.type == :topic and tree.parent_id in subquery(joined_group_ids)),
      select: character.outbox_id
    )
    |> maybe_filter_origin(origin)
  end

  # `{:followed, user}`: what the user follows (a Follow edge, so a mirrored group counts too, whose membership isn't held here): the groups, the topics under them, and topics followed directly. `excluding: ids` leaves out those groups (and the topics under them), for a caller that already holds them, e.g. the sidebar's pinned ones
  def group_outbox_ids_query({:followed, user}, origin, opts) do
    followed_ids = followed_ids_query(user)
    excluding = List.wrap(opts[:excluding])

    from(category in Category,
      as: :category,
      join: character in assoc(category, :character),
      as: :character,
      left_join: tree in assoc(category, :tree),
      where: category.type in [:group, :topic],
      where:
        category.id in subquery(followed_ids) or
          (category.type == :topic and tree.parent_id in subquery(followed_ids)),
      where: category.id not in ^excluding,
      where: is_nil(tree.parent_id) or tree.parent_id not in ^excluding,
      select: character.outbox_id
    )
    |> maybe_filter_origin(origin)
  end

  # without Bonfire.Social there is no federation, so everything is local
  defp local?(object) do
    if social = maybe_module(Bonfire.Social), do: social.is_local?(object), else: true
  end

  # the ActivityPub adapter's helpers, only reached while handling federation, where the module is always present: without it the call fails here rather than at the call site
  defp adapter_utils, do: maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils)

  defp ap_local?(object) do
    if utils = adapter_utils(), do: utils.is_local?(object), else: true
  end

  defp federate_outgoing?(group) do
    if outgoing = maybe_module(Bonfire.Federate.ActivityPub.Outgoing),
      do: outgoing.federate_outgoing?(group),
      else: false
  end

  defp following?(user, group) do
    if follows = maybe_module(Bonfire.Social.Graph.Follows),
      do: follows.following?(user, group),
      else: false
  end

  defp requested?(user, type, object) do
    if requests = maybe_module(Bonfire.Social.Requests),
      do: requests.requested?(user, type, object),
      else: false
  end

  defp followed_ids_query(user) do
    if follows = maybe_module(Bonfire.Social.Graph.Follows) do
      follows.query([subjects: user],
        skip_boundary_check: true,
        preload: :skip
      )
      |> select([edge: edge], edge.object_id)
    end
  end

  @doc """
  The outbox ids of what `user` follows (groups and topics, see `group_outbox_ids_query/3`) that are not in `excluding` (group ids already held), at most `limit` of them, for a caller subscribing to their feeds.
  """
  def followed_outbox_ids(user, excluding \\ [], limit \\ 500)
  def followed_outbox_ids(nil, _excluding, _limit), do: []
  def followed_outbox_ids(_user, _excluding, limit) when limit <= 0, do: []

  def followed_outbox_ids(user, excluding, limit) do
    group_outbox_ids_query({:followed, user}, nil, excluding: excluding)
    |> limit(^limit)
    |> repo().all()
  end

  defp maybe_filter_origin(query, origin) when origin in [:local, :remote],
    do: Queries.filter(query, origin)

  defp maybe_filter_origin(query, _), do: query

  @doc """
  The ids of the groups `user` is a member of, in one query: the same groups `group_outbox_ids_query({:joined, user})` starts from, with no join to their characters nor their topics. Over Category rows, so archived groups are left out. Not boundarised, as these are the user's own memberships. For a page to hold once and reuse (see `list_joined_groups/2`'s `ids:` option).
  """
  def joined_group_ids(nil), do: []
  def joined_group_ids(user), do: repo().all(joined_group_ids_query(user))

  defp joined_group_ids_query(user) do
    from(group in Category,
      where: group.type == :group,
      where:
        group.id in subquery(
          Bonfire.Boundaries.Circles.query_object_ids_for_member(user, :group_members)
        ),
      select: group.id
    )
  end

  @doc """
  Become a member of a group, which is what an AP `Join` means.

  Membership alone: no `Follow` edge is created, so a caller that wants the group's feed as well asks for it, and `join_and_follow_group/3` is the pair. Idempotent, since that pair calls this without checking.

  A group that reviews entry gets a request typed by the `:join` verb rather than a follow standing in for one, which is what lets someone hold a pending request and a real subscription to the same group at once. A group granting neither `:join` nor `:request` refuses, rather than queueing something it will never accept.
  """
  def join_group(current_user, group_or_id, opts \\ []) do
    # a wider list than the `:read` that `Categories.one/2` defaults to, because a members-private but discoverable group shows its "Request to join" button to non-members and the button sends an ID, so a `:read`-only fetch fails for exactly the users this flow exists for. `{:any, …}` rather than a list, which would need ALL of them: this passes for someone holding at least one of the verbs, each judged on its own. Reaching the group is all it decides — whether they may actually join is the gate below. Passing a struct is not boundary-checked here at all, so this also brings the two paths closer.
    with {:ok, group} <-
           maybe_fetch(group_or_id,
             current_user: current_user,
             verbs: {:any, [:see, :read, :request]}
           ),
         group = preload_group(group),
         {:ok, circle} <- members_circle(group) do
      skip? = Keyword.get(opts, :skip_boundary_check, false)

      # a group hosted elsewhere is joined when its origin agrees, whatever it declares about openness: that is a copy of its rules, which it may refuse to honour, so an open one is asked too. What the origin's answer (or a skipped check, as the answer itself is applied with) settles is applied here
      wait_for_origin? = remote_group_to_tell?(group, opts) and not skip?

      cond do
        Bonfire.Boundaries.Circles.is_encircled_by?(current_user, circle) ->
          {:ok, joined()}

        # `:join` is granted positively by the membership dimension (`everyone_may_join` / `locals_may_join`), so the verb already carries the "only the open slugs admit outright" rule that used to be spelled out as a slug list here
        (skip? or Bonfire.Boundaries.can?(current_user, :join, group)) and not wait_for_origin? ->
          encircled =
            Bonfire.Boundaries.Circles.add_to_circles(current_user, circle,
              skip_boundary_check: true
            )

          # membership allows what an invitation did, which would otherwise let them back in after being removed
          remove_invitation(current_user, group)

          # TODO: a direct join makes no activity, so it does not show in the group's moderation log as an approved one does; publish a `:join` activity to the group's log here too
          maybe_pin_to_sidebar(current_user, group)
          maybe_tell_remote_group(current_user, :join, group, opts)
          tell_members_of_join(group, current_user)
          maybe_sync_remote_children(group)

          # the new row's id travels with the answer so an AP caller can tie it to the activity that caused it, without re-deriving which membership it just made
          {:ok, Map.put(joined(), :encircle_id, id(encircled))}

        # already waiting: pressing Join sends both a `Follow` and a `Join` (for software that reads either), and a group that reviews joins reads each as asking to join, so whichever arrives second finds the first request rather than making another, as a member joining again finds their membership
        requested?(
          current_user,
          Bonfire.Boundaries.Verbs.get_id!(:join),
          group
        ) ->
          {:ok, %{requested: true}}

        (wait_for_origin? and Bonfire.Boundaries.can?(current_user, :join, group)) or
            Bonfire.Boundaries.can?(current_user, :request, group) ->
          with {:ok, _} = requested <- request_to_join(current_user, group, opts) do
            maybe_tell_remote_group(current_user, :join, group, opts)
            requested
          end

        true ->
          {:error, :invite_only}
      end
    end
  end

  defp request_to_join(current_user, group, opts) do
    opts =
      opts
      |> Keyword.put_new(:to_feeds, notifications: moderation_recipients(group))
      # TODO: for a group hosted elsewhere its origin decides the join, so nobody here is asked; work out how a local moderator of such a group could decide it (eg. by acting at the origin)
      # addressed to the moderators circle as well as the group, so those who decide on it can read it wherever it appears, including the group's inbox (its moderation page). A request is otherwise addressed to its object alone (`Requests`)
      |> Keyword.put_new(
        :to_circles,
        case moderators_circle(group) do
          {:ok, circle} -> [id(group), id(circle)]
          _ -> [id(group)]
        end
      )

    with requests when not is_nil(requests) <- maybe_module(Bonfire.Social.Requests),
         {:ok, _request} <-
           requests.request(
             current_user,
             Bonfire.Boundaries.Verbs.get_id!(:join),
             group,
             opts
           ) do
      # `member: false` is knowledge rather than a redundant check: a request exists precisely because joining did not happen, and callers rendering a membership state need the answer rather than a missing key
      {:ok, %{requested: true, member: false}}
    end
  end

  @doc """
  Join a group and follow it.

  Unconditional, exactly as `leave_and_unfollow_group/3` is unconditional in reverse: both halves are attempted whatever the actor already holds, which is why each half is idempotent on its own. This is what every caller with a KNOWN intent uses — the UI Join button, the GraphQL mutation, the Masto adapter, `bonfire_ghost` — because someone pressing a control labelled "Join" means both whether or not they already followed. Status decides which control is rendered; intent decides which function is called.
  """
  def join_and_follow_group(current_user, group_or_id, opts \\ []) do
    with {:ok, group} <-
           maybe_fetch(group_or_id,
             current_user: current_user,
             verbs: {:any, [:see, :read, :request]}
           ),
         {:ok, joined} <- join_group(current_user, group, opts),
         {:ok, followed} <- follow_group(current_user, group, opts) do
      {:ok, Map.merge(followed, joined)}
    end
  end

  # what an invitation allows on the group, to see what they're invited to and join it. The posts in it have boundaries of their own, so those for members only stay closed until they join
  @invitation_verbs [:see, :read, :follow, :join]

  @doc """
  Lets in someone who used an invite link to the group that `inviter` made (`Bonfire.Invite.Links.use_link/2`), whether the group reviews joins or takes only invited people.

  Someone here becomes a member and a follower: `{:ok, %{member: true}}`. Someone on another instance is allowed to join, and does so from their own account: `{:ok, %{invited: true}}`. `already: true` is added when there was nothing to do.

  Refused if the inviter may not `:invite` to the group, if the group (or the instance) has blocked the person, as a silence doesn't deny joining, and for a group hosted elsewhere, which its own instance decides on.
  """
  def accept_invite_link(person, group, inviter, _opts \\ [])

  def accept_invite_link(%{} = person, %{} = group, %{} = inviter, _opts) do
    group = preload_group(group)
    person = repo().maybe_preload(person, [:settings, character: [:peered]])

    cond do
      not local?(group) ->
        {:error, :hosted_elsewhere}

      not may_let_in?(inviter, person, group) ->
        {:error, :not_permitted}

      member?(person, group) ->
        {:ok, Map.put(joined(), :already, true)}

      local?(person) ->
        with {:ok, _} <- grant_invitation(person, group),
             {:ok, joined} <- join_and_follow_group(person, group) do
          cancel_join_request(person, group)
          {:ok, joined}
        end

      Bonfire.Boundaries.can?(person, :join, group) == true ->
        {:ok, %{invited: true, already: true}}

      true ->
        with {:ok, _} <- grant_invitation(person, group), do: {:ok, %{invited: true}}
    end
  end

  def accept_invite_link(_person, _group, _inviter, _opts), do: {:error, :not_permitted}

  @doc """
  Invites someone to the group by name (called by `Bonfire.Invite.Links.Invitations`): they are allowed to join, whether the group reviews joins or takes only invited people, and are told in their notifications. Unlike with a link, which they chose to use, they aren't a member until they join. Inviting them again is the same invitation.

  Refused as `accept_invite_link/4` is, and for someone who is already a member (`{:error, :already_member}`). Someone on another instance is told with an ActivityPub `Invite`, or a direct message with a link if their software doesn't read that (`Bonfire.Invite.Links.Invitations.tell_by/3`, where `with_signup: true` lets them sign up here with it), and joins from their own account. They are refused for a group that doesn't federate (`{:error, :not_federated}`), which they couldn't reach.
  """
  def invite(%{} = inviter, %{} = person, %{} = group, opts) do
    group = preload_group(group)
    person = repo().maybe_preload(person, [:settings, character: [:peered]])

    cond do
      not local?(group) ->
        {:error, :hosted_elsewhere}

      not may_let_in?(inviter, person, group) ->
        {:error, :not_permitted}

      member?(person, group) ->
        {:error, :already_member}

      not local?(person) and not reachable_from_elsewhere?(group) ->
        {:error, :not_federated}

      true ->
        do_invite(inviter, person, group, opts)
    end
  end

  defp do_invite(inviter, person, group, opts) do
    existing =
      maybe_apply(Bonfire.Invite.Links.Invitations, :find, [person, group], fallback_return: nil)

    # only a new invitation is sent. Asked before the transaction, as it can make a request
    tell_by =
      if is_nil(existing),
        do:
          maybe_apply(Bonfire.Invite.Links.Invitations, :tell_by, [person, :group, opts],
            fallback_return: nil
          )

    with {:ok, invited} = ok <-
           repo().transact_with(fn ->
             with {:ok, _} <- grant_invitation(person, group),
                  {:ok, invited} <-
                    if(existing,
                      do: {:ok, existing},
                      else:
                        maybe_apply(Bonfire.Invite.Links.Invitations, :record, [
                          inviter,
                          person,
                          group,
                          Keyword.put(opts, :tell_by, tell_by)
                        ])
                    ) do
               # the invitation answers their request to join, if they had made one
               cancel_join_request(person, group)
               {:ok, invited}
             end
           end) do
      # sent once the invitation is stored
      if tell_by == :invite,
        do:
          maybe_apply(Bonfire.Social, :maybe_federate, [
            inviter,
            :invite,
            invited,
            nil,
            [federation_module: __MODULE__, group: group, invitee: person]
          ])

      ok
    end
  end

  # a group that doesn't federate denies everyone on other instances, which no invitation gets around
  defp reachable_from_elsewhere?(group),
    do:
      maybe_apply(Bonfire.Federate.ActivityPub.AdapterUtils, :remotely_reachable?, [group],
        fallback_return: false
      ) == true

  @doc "Whether to offer `user` to invite people to `group` (`invite/4`): they hold `:invite` on it, it is hosted here, and bonfire_invite_links is there to do it. `group` has `character: [:peered]` preloaded by the caller."
  def may_invite?(nil, _group), do: false

  def may_invite?(user, group),
    do:
      local?(group) and module_enabled?(Bonfire.Invite.Links.Web.InviteButtonLive, user) and
        Bonfire.Boundaries.can?(user, :invite, group) == true

  # a silence by the group doesn't deny joining, so blocks are asked about too
  defp may_let_in?(inviter, person, group),
    do:
      Bonfire.Boundaries.can?(inviter, :invite, group) == true and
        not Bonfire.Boundaries.Blocks.is_blocked?(person, :any, current_user: group)

  @doc "The people invited to the group by name who haven't joined yet, for someone who may invite to it (`may_invite?/2`); an empty list for anyone else. `group` has `character: [:peered]` preloaded by the caller."
  def list_invited(user, group) do
    if may_invite?(user, group),
      do:
        maybe_apply(Bonfire.Invite.Links.Invitations, :list_people, [group], fallback_return: []),
      else: []
  end

  @doc "What the page of an invite link to the group shows (`Bonfire.Invite.Links.invitation/2`): the group with what its name, picture and address need, and whether the person is already a member. Checks no boundary, as whoever holds the link may see what it is for."
  def invite_link_preview(group, person) do
    group = preload_group(group, [:profile, :settings])

    %{
      type: :group,
      object: group,
      name: e(group, :profile, :name, nil),
      already: not is_nil(person) and member?(person, group) == true,
      remote: reachable_from_elsewhere?(group)
    }
  end

  # skipping the check of who may configure the group: whoever may invite to it may let someone in, which `accept_invite_link/4` checks
  defp grant_invitation(person, group),
    do:
      Bonfire.Boundaries.Controlleds.grant_verbs(person, group, @invitation_verbs,
        skip_boundary_check: true
      )

  defp remove_invitation(person, group) do
    # an invitation by name also has a record, which would otherwise count as having invited them again later
    maybe_apply(Bonfire.Invite.Links.Invitations, :delete, [person, group], fallback_return: nil)

    Bonfire.Boundaries.Controlleds.remove_verbs(person, group, @invitation_verbs,
      skip_boundary_check: true
    )
  end

  @doc """
  Subscribe to a group's feed without joining it.

  Its own act, which is what lets someone leave a group and keep reading it (`leave_group/3` deliberately keeps the follow). Where a caller means "join", including one acting on a remote `Follow` of a group, use `follow_and_maybe_join_group/3` instead.

  This adds nothing to `Follows.follow/3` but the group-shaped answer. That function already fetches the group, gates on the `:follow` verb (falling back to a request if only `:request` is granted), and is idempotent for someone who already follows, since `do_follow/3` answers `maybe_already_followed/2` on conflict. So the guard `join_and_follow_group/3` depends on — calling this without checking must not raise a duplicate-`Follow` unique-index violation — is kept one level down, and repeating it here would only cost a second query.

  The `:follow` verb has one home and the visibility dimension is what grants it, which is how a group that merely reviews ENTRY still accepts an ordinary follow.

  Answers only what following decided, `following:` or `requested:`, leaving membership to whoever knows it. The coupled entry points merge the two halves.
  """
  def follow_group(current_user, group_or_id, opts \\ []) do
    # for `maybe_sync_remote_children/1` below (an id is passed through as it is, and not synced)
    group_or_id = preload_group(group_or_id)

    follows = maybe_module(Bonfire.Social.Graph.Follows)

    case follows &&
           follows.maybe_follow(
             current_user,
             group_or_id,
             roster_follow_opts(group_or_id) ++ opts
           ) do
      nil ->
        {:error, :not_found}

      # the edge's id travels with the answer so an AP caller can tie it to the activity that caused it
      {:ok, %Bonfire.Data.Social.Follow{id: id}} ->
        # a group we mirror may list topics and subgroups nobody here has met yet
        maybe_sync_remote_children(group_or_id)
        {:ok, %{following: true, follow_id: id}}

      {:ok, _request} ->
        maybe_sync_remote_children(group_or_id)
        {:ok, %{requested: true}}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Stop following a group's feed, keeping membership.

  The reverse of `follow_group/3`, and its own function rather than a bare `Follows.unfollow/3` because the reverse direction is where side effects accumulate, as `leave_group/3` unpinning from the sidebar already shows, and there is nowhere to put them on a pass-through.
  """
  def unfollow_group(current_user, group_or_id, opts \\ []) do
    if follows = maybe_module(Bonfire.Social.Graph.Follows),
      do: follows.unfollow(current_user, group_or_id, opts)

    {:ok, %{following: false}}
  end

  @doc """
  Act on an incoming `Follow` of a group, whose meaning the message itself does not settle.

  From Lemmy a `Follow` means "join"; from Mobilizon it means only "subscribe", and Mobilizon sends `Join` for the other. So the rule is: always do the act you were sent, and add the other half only for someone who was not already following, since a repeat `Follow` (Lemmy re-sends periodically to keep a subscription alive) is the same choice restated rather than a request for more. A `Follow` therefore ALWAYS produces a follow and SOMETIMES also membership, never a join alone, which is why the name says `maybe_join` rather than "and/or".

  Only the AP ingest path needs this, since every other caller knows its own intent. It deliberately does NOT live inside `join_and_follow_group/3`, which would break the UI: a local user who already follows and then presses Join would take the "already holds one" branch and stay a non-member, having just asked to join.

  `invite_only` decides only the join half, being a membership value. A `Follow` of an invite-only group whose visibility permits following is a legitimate subscription, so it is honoured without membership.
  """
  def follow_and_maybe_join_group(current_user, group_or_id, opts \\ []) do
    with {:ok, group} <-
           maybe_fetch(group_or_id,
             current_user: current_user,
             verbs: {:any, [:see, :read, :request]}
           ),
         # an existing follower is restating the same choice, so there is nothing to do and nothing to widen. Membership needs no query of its own: `join_group/3` is idempotent, so a member who was not following simply gets their own membership reported back
         false <- following?(current_user, group),
         {:ok, followed} <- follow_group(current_user, group, opts) do
      case join_group(current_user, group, opts) do
        {:ok, joined} -> {:ok, Map.merge(followed, joined)}
        # `invite_only` decides the join half only, so the subscription stands on its own
        _refused -> {:ok, followed}
      end
    else
      true -> {:ok, %{following: true}}
      other -> other
    end
  end

  defp joined, do: %{member: true}

  @doc """
  Accept a pending join request for a group, adding the requester to its members circle.

  The request is typed by the `:join` verb rather than being a follow awaiting approval. Accepting it also makes the requester a follower, since pressing Join asks for both and the group's posts are delivered to followers: their pending follow request on the group is accepted if they have one, and otherwise they are followed for. For a remote requester that follow is recorded here and not federated, since it would have to be sent as them.

  Refuses any request that is not a join request, and checks the accepter may mediate the group, both before the request is consumed.
  """
  def accept_join_request(admin, request_or_id, opts \\ []) do
    accept_opts = Keyword.merge([current_user: admin, skip_boundary_check: true], opts)
    join_verb = Bonfire.Boundaries.Verbs.get_id!(:join)

    with {:ok, group} <- join_request_group(admin, request_or_id),
         group = preload_group(group, :settings),
         # deleted once accepted, as a follow request is: that also removes its notification from any open feed, so the row cannot be accepted twice
         requests when not is_nil(requests) <- maybe_module(Bonfire.Social.Requests),
         {:ok, follow} <-
           requests.accept_and_delete(request_or_id, join_verb, accept_opts),
         # settings: following the group for them reads their settings (whether they federate)
         requester =
           repo().maybe_preload(
             e(follow, :edge, :subject, nil) || e(follow, :edge, :subject_id, nil),
             :settings
           ),
         {:ok, circle} <- members_circle(group) do
      if requester do
        # asked before they are in
        tell_requester? = joiner_to_tell?(requester, group)

        with {:error, _} = err <-
               Bonfire.Boundaries.Circles.add_to_circles(requester, circle,
                 skip_boundary_check: true
               ) do
          err
        else
          _ ->
            # subject is the requester, not the admin
            maybe_pin_to_sidebar(requester, group)
            maybe_follow_after_join(requester, group, accept_opts)
            maybe_accept_remote_join(requester, group)
            tell_members_of_join(group, requester)
            if tell_requester?, do: tell_joiner_they_joined(requester, group)
            # accepting the request both grants membership and clears the asking
            {:ok, %{member: true, requested: false}}
        end
      else
        error(follow, "Could not find requester from follow request")
      end
    end
  end

  # A remote requester's own instance learns the decision only if we send it: without this their join stays pending there after it was accepted here. Their `Join` is read from the AP store, since the request row does not keep it. An ignored request sends nothing
  defp maybe_accept_remote_join(requester, group) do
    with {:ok, %{local: false, ap_id: requester_ap_id}} <-
           ActivityPub.Actor.get_cached(pointer: requester),
         {:ok, %{ap_id: group_ap_id}} <- ActivityPub.Actor.get_cached(pointer: group),
         %{} = join <-
           ActivityPub.Object.fetch_latest_activity(requester_ap_id, group_ap_id, "Join") do
      # was `Bonfire.Federate.ActivityPub.Outgoing.send_accept(group, join)`, which told the joiner alone
      send_join_accept(group, join)
    end
  end

  # Pressing Join asks to join AND follow (`join_and_follow_group/3`). Where the group's visibility grants non-members no `:follow`, the follow waits as its own request beside the join, so accepting the join settles it too.
  defp maybe_follow_after_join(requester, group, opts) do
    requests = maybe_module(Bonfire.Social.Requests)
    follows = maybe_module(Bonfire.Social.Graph.Follows)

    case requests &&
           requests.get(requester, Bonfire.Data.Social.Follow, group, skip_boundary_check: true) do
      # the requester is told once, of the join: its follow half says nothing of its own
      {:ok, request} when not is_nil(follows) ->
        follows.accept(request, Keyword.put(opts, :notify_requester, false))

      _ ->
        follow_as_member(requester, group)
    end
  end

  # Only someone here has a notifications feed to tell, and only a join they could not make themself was waiting for an answer (one boundary query), so a group that was open to them tells them nothing they did not see happen
  defp joiner_to_tell?(joiner, group) do
    local?(joiner) and not Bonfire.Boundaries.can?(joiner, :join, group)
  end

  # One moderation record with the joiner as its subject: it is in the group's log, and in the joiner's notifications, as the same row. An activity cannot be made with the group as its object, since it is keyed by the id of the object that carries it
  defp tell_joiner_they_joined(joiner, group) do
    if moderations = maybe_module(Bonfire.Social.Moderations),
      do: moderations.record(joiner, :join, group, scope: group, notify: [joiner])
  end

  # the first attempt, which took the group's own id for the activity:
  # defp tell_joiner_they_joined(joiner, group) do
  #   with {:ok, activity} <- Bonfire.Social.Activities.create(joiner, :join, group, Needle.UID.generate(Bonfire.Data.Social.Activity)) do
  #     feeds = Bonfire.Social.FeedActivities.get_publish_feed_ids(notifications: [joiner, group])
  #     Bonfire.Social.FeedActivities.put_in_feeds_and_notify(feeds, activity, [joiner])
  #   end
  # end

  # A member is made a follower because the group's posts are delivered to its followers, and a member they never reach is a member in name only. For a remote member the follow is ours to record and nobody's to send, since it would be a `Follow` signed as them: `Outgoing.maybe_federate/4` already refuses a remote subject, and `incoming: true` says so here rather than queueing an attempt it will drop. A peer that sends `Join` alone (Mobilizon) delivers to members itself and never sends the `Follow`
  defp follow_as_member(member, group) do
    member =
      case is_binary(member) && Bonfire.Common.Needles.get(member, skip_boundary_check: true) do
        {:ok, loaded} -> loaded
        false -> member
        _ -> nil
      end

    member = repo().maybe_preload(member, character: [:peered])

    follows = maybe_module(Bonfire.Social.Graph.Follows)

    if follows && member && not following?(member, group),
      do:
        follows.follow(
          member,
          group,
          roster_follow_opts(group) ++
            [skip_boundary_check: true, incoming: not local?(member)]
        )
  end

  # Following a group says one belongs to it, so where its roster is for its members (`roster_audience/1`) so is the follow: its members and moderators read it, not anyone who reads the follower's activities. Put first in the opts, which wins over the public default in `Follows`
  defp roster_follow_opts(%Category{} = group) do
    if roster_audience(group) == :members do
      circles =
        for {:ok, circle} <- [members_circle(group), moderators_circle(group)], do: id(circle)

      [boundary: "mentions", to_circles: [id(group) | circles]]
    else
      []
    end
  end

  defp roster_follow_opts(_), do: []

  # Whether the actor sent a `Follow` of the group that they have not undone, read from the AP store because that is the only record of who sent what: the follow edge looks the same whether they asked for it or `follow_as_member/2` made it for their membership
  defp sent_own_follow?(activity, group_object) do
    actor = ActivityPub.Object.actor_id_from_data(e(activity, :data, nil))

    case ActivityPub.Object.fetch_latest_activity(
           actor,
           ActivityPub.Object.get_ap_id(group_object),
           "Follow"
         ) do
      %{data: %{"id" => follow_id}} ->
        is_nil(ActivityPub.Object.fetch_latest_activity(actor, follow_id, "Undo"))

      _ ->
        false
    end
  end

  @doc "Leave a group, unfollowing and removing from the members circle."
  def leave_and_unfollow_group(current_user, group_or_id, opts \\ []) do
    with {:ok, left} <- leave_group(current_user, group_or_id, opts) do
      if follows = maybe_module(Bonfire.Social.Graph.Follows),
        do: follows.unfollow(current_user, group_or_id, opts)

      {:ok, Map.put(left, :following, false)}
    end
  end

  @doc """
  Leave a group by removing membership and its sidebar pin, preserving the current follow state.

  Also withdraws a pending join request, since someone leaving a group they asked to join means they no longer want in. The request is typed by the `:join` verb, so it has to be cancelled here rather than riding along with an unfollow as it did when a pending join WAS a pending follow.
  """
  def leave_group(current_user, group_or_id, opts \\ [])

  def leave_group(current_user, id, opts) when is_binary(id) do
    with {:ok, group} <- maybe_fetch(id, current_user: current_user) do
      leave_group(current_user, group, opts)
    end
  end

  def leave_group(current_user, group, opts) do
    group = preload_group(group)

    # whoever leaves is removed from the members circle without a circle check (nobody holds one over a stereotype circle), so the person acting must be the one leaving: a call that names another person as acting is refused. Only what comes FROM the federation (`incoming: true`, the person's own `Leave`, already authenticated as theirs) names no local person acting
    acting = e(opts, :current_user, nil) || current_user

    with true <-
           (Keyword.get(opts, :incoming) == true or uid(acting) == uid(current_user)) ||
             error(:not_permitted, "Only you can leave a group for yourself"),
         {:ok, circle} <- members_circle(group) do
      # read before anything is removed: a `Leave` from someone the group never had, or who never asked, is noise
      was_member? = Bonfire.Boundaries.Circles.is_encircled_by?(current_user, circle)

      tell_remote_group? =
        remote_group_to_tell?(group, opts) and
          (Bonfire.Boundaries.Circles.is_encircled_by?(current_user, circle) or
             requested?(
               current_user,
               Bonfire.Boundaries.Verbs.get_id!(:join),
               group
             ))

      Bonfire.Boundaries.Circles.remove_from_circles(current_user, [circle],
        skip_boundary_check: true
      )

      # leaving also unpins (removes from sidebar)
      Utils.maybe_apply(Bonfire.Social.Pins, :unpin, [current_user, group],
        current_user: current_user
      )

      cancel_join_request(current_user, group)

      # a follow outlives membership only where the group still lets a non-member follow; in a members-only group it was a member's privilege, so it goes with the membership
      if (follows = maybe_module(Bonfire.Social.Graph.Follows)) &&
           following?(current_user, group) &&
           not Bonfire.Boundaries.can?(current_user, :follow, group),
         do: follows.unfollow(current_user, group, incoming: true)

      if tell_remote_group?, do: federate_membership(current_user, :leave, group)
      if was_member?, do: tell_members_of_leave(group, current_user)

      {:ok, %{member: false, requested: false}}
    end
  end

  # A group hosted elsewhere only hears of a local person joining or leaving if we tell it; our mirror records the outcome meanwhile, and the group's answer settles it. Not for an act that came FROM the group (`incoming: true`). A remote person is refused by `Outgoing` itself, since nothing can be sent as them
  defp maybe_tell_remote_group(current_user, verb, group, opts) do
    if remote_group_to_tell?(group, opts), do: federate_membership(current_user, verb, group)
  end

  # names this module because `Outgoing` finds one from `{verb, object_type}`, and nothing claims `{:join, :group}`
  defp federate_membership(current_user, verb, group) do
    if social = maybe_module(Bonfire.Social),
      do: social.maybe_federate(current_user, verb, group, nil, federation_module: __MODULE__)
  end

  # `group` has `character: [:peered]` preloaded by the caller where it binds it (`join_group/3`, `leave_group/3`)
  # A group hosted here telling the servers of its remote members about a change to who is in it, as a group on Mobilizon does for its own: the activity is addressed to the group's members collection, which nothing on our side expands, so the remote members are in `bcc`, and each of their servers hears of it once. Nothing is sent from a group that does not federate or is hosted elsewhere, nor (but for a removal of a remote person) when there is no remote member to tell: costing one query for them, none else with no remote member.
  # `group` has `character: [:peered]` preloaded by the caller where it binds it
  defp member_audience(group, except_ap_ids \\ []) do
    with true <- local?(group),
         true <- federate_outgoing?(group) == true,
         {:ok, group_actor} <- ActivityPub.Actor.get_cached(pointer: group),
         {:ok, circle} <- members_circle(group) do
      bcc =
        circle
        |> Bonfire.Boundaries.Circles.member_ids(:remote, except: [group])
        |> ActivityPub.Actor.list_cached()
        |> Enum.map(& &1.ap_id)
        |> Enum.reject(&(&1 in except_ap_ids))

      {:ok,
       %{
         group: group_actor,
         members_url: ActivityPub.Utils.collection_ap_id("members", id(group)),
         bcc: bcc
       }}
    else
      _ -> :none
    end
  end

  # The id of the `Join` a person made the group with, which is how Mobilizon knows their Member (its URL is that id); the `Follow` of someone who joined by following (Lemmy) instead
  defp member_join_id(person_ap_id, group_ap_id) do
    Enum.find_value(["Join", "Follow"], fn type ->
      case ActivityPub.Object.fetch_latest_activity(person_ap_id, group_ap_id, type) do
        %{data: %{"id" => join_id}} -> join_id
        _ -> nil
      end
    end)
  end

  # one of ours is now a member of a group hosted here: their `Join`, as them, and the group's `Accept` of it where joining is not free (Mobilizon makes a member of a signed `Join`, and holds it for approval where the group is not open)
  defp tell_members_of_join(group, person) do
    with {:ok, %{local: true} = person_actor} <- ActivityPub.Actor.get_cached(pointer: person),
         {:ok, %{bcc: [_ | _] = bcc} = audience} <- member_audience(group),
         {:ok, join} <-
           ActivityPub.join(%{
             actor: person_actor,
             object: audience.group,
             to: [audience.group.ap_id, audience.members_url],
             bcc: bcc
           }) do
      if join_mode(group) != "free" do
        ActivityPub.accept(%{
          actor: audience.group,
          to: [audience.members_url],
          bcc: bcc,
          object: join,
          local: true
        })
      end
    end
  end

  # the group accepting a remote person's `Join`: told to them as it is today, and to the group's other remote members too when it has any
  defp send_join_accept(group, join) do
    joiner = e(join, :data, "actor", nil)

    outgoing = maybe_module(Bonfire.Federate.ActivityPub.Outgoing)

    case outgoing && member_audience(group, List.wrap(joiner)) do
      {:ok, %{bcc: [_ | _] = bcc, members_url: members_url}} ->
        outgoing.send_accept(group, join,
          to: [joiner, members_url],
          bcc: bcc
        )

      _ ->
        if outgoing, do: outgoing.send_accept(group, join)
    end
  end

  # a member of a group hosted here left (or was taken out by their own `Undo` of the `Follow` that made them one): one of ours, with a `Leave` as them; someone elsewhere, with a `Remove` by the group, naming the `Join` they made it with
  defp tell_members_of_leave(group, person) do
    with {:ok, person_actor} <- ActivityPub.Actor.get_cached(pointer: person),
         {:ok, %{bcc: [_ | _] = bcc} = audience} <- member_audience(group, [person_actor.ap_id]) do
      if person_actor.local do
        ActivityPub.leave(%{
          actor: person_actor,
          object: audience.group,
          to: [audience.members_url],
          cc: [audience.group.ap_id],
          bcc: bcc
        })
      else
        with join_id when is_binary(join_id) <-
               member_join_id(person_actor.ap_id, audience.group.ap_id) do
          ActivityPub.remove(%{
            actor: audience.group,
            object: join_id,
            origin: audience.group,
            to: [audience.members_url],
            bcc: bcc
          })
        end
      end
    end
  end

  # a moderator took a member out: a `Remove` by them, naming the `Join` the member made, to the others and to the member themselves if elsewhere (a `Reject` of their `Join`, which Mobilizon drops, was all they got)
  defp tell_members_of_removal(admin, group, person) do
    with {:ok, admin_actor} <- ActivityPub.Actor.get_cached(pointer: admin),
         {:ok, person_actor} <- ActivityPub.Actor.get_cached(pointer: person),
         {:ok, audience} <- member_audience(group, [person_actor.ap_id]),
         true <- not person_actor.local or audience.bcc != [],
         join_id when is_binary(join_id) <-
           member_join_id(person_actor.ap_id, audience.group.ap_id) do
      ActivityPub.remove(%{
        actor: admin_actor,
        object: join_id,
        origin: audience.group,
        to: if(person_actor.local, do: [], else: [person_actor.ap_id]) ++ [audience.members_url],
        bcc: audience.bcc
      })
    end
  end

  @doc """
  Called by whoever deletes memberships of groups behind our back (`Bonfire.Social.Graph.Follows` undoing a `Follow` that conferred one, as Lemmy's `Undo` of a `Follow` ends it) with `{circle_id, person_id}` pairs, after they are gone: a group hosted here tells its other members of each one who was a remote member of it.
  """
  def members_left(pairs) do
    for {circle_id, person_id} <- pairs, group_id = group_of_members_circle(circle_id) do
      with {:ok, group} <- get(group_id, skip_boundary_check: true) do
        group = preload_group(group)
        tell_members_of_leave(group, person_id)
      end
    end

    :ok
  end

  @doc """
  The id of the group whose members circle is `circle_id`, or `nil` when it is the members circle of none.
  """
  def group_of_members_circle(circle_id) do
    stereotype_id = Bonfire.Boundaries.Circles.get_id!(:group_members)

    from(c in Bonfire.Data.Identity.Caretaker,
      join: s in Bonfire.Data.AccessControl.Stereotyped,
      on: s.id == c.id,
      where: c.id == ^circle_id and s.stereotype_id == ^stereotype_id,
      select: c.caretaker_id
    )
    |> repo().one()
  end

  defp remote_group_to_tell?(group, opts) do
    # was `not Bonfire.Social.is_local?(repo().maybe_preload(group, character: [:peered]))`, which preloaded inside the call
    opts[:incoming] != true and not local?(group)
  end

  @doc """
  Withdraw the current user's pending join request, deleting it and its notification so it can no longer be accepted. Any follow or pending follow request is left alone.

  Answers `{:error, :not_found}` when nothing is pending, including a request a moderator already declined.
  """
  def cancel_join_request(current_user, group_or_id) do
    join_verb = Bonfire.Boundaries.Verbs.get_id!(:join)

    if (requests = maybe_module(Bonfire.Social.Requests)) &&
         requested?(current_user, join_verb, group_or_id),
       do: requests.unrequest(current_user, join_verb, group_or_id),
       else: {:error, :not_found}
  end

  @doc """
  Silently decline a join request: it is marked ignored (so it can still be accepted later) and nothing is sent to the requester, who can ask again. Requires `:mediate` on the group, as `accept_join_request/3` does.
  """
  def ignore_join_request(admin, request_or_id, opts \\ []) do
    with requests when not is_nil(requests) <- maybe_module(Bonfire.Social.Requests),
         {:ok, _group} <- join_request_group(admin, request_or_id) do
      requests.mark_ignored(
        request_or_id,
        Keyword.merge([current_user: admin, skip_boundary_check: true], opts)
      )
    end
  end

  # checked before a decision consumes or marks the request, so a refusal leaves it pending. The kind comes from the edge: a follow request on the same group is a `Request` row too
  defp join_request_group(admin, request_or_id) do
    join_verb = Bonfire.Boundaries.Verbs.get_id!(:join)

    requests = maybe_module(Bonfire.Social.Requests)

    case requests && requests.edge(request_or_id) do
      %{table_id: ^join_verb, object_id: group_id} ->
        maybe_fetch_with_verb(admin, :mediate, group_id)

      %{table_id: _} = edge ->
        error(edge, "Only a join request can be decided as one")

      nil ->
        error(request_or_id, "Could not find the join request")
    end
  end

  # pin a group to the user's sidebar (idempotent; Pins handles boundary/federation/notify for Categories). A remote member has no sidebar here
  defp maybe_pin_to_sidebar(current_user, group) do
    if local?(current_user),
      do:
        Utils.maybe_apply(
          Bonfire.Social.Pins,
          :pin,
          [current_user, group, nil, [skip_boundary_check: true]],
          current_user: current_user
        )
  end

  @doc """
  Adds someone to a group's members circle directly, without their asking.

  Useful until we have an invite flow. Only usable by someone who moderates both the group and the instance, and only to add someone local: someone on another instance joins with their own `Follow` or `Join`, which we can't send for them. `skip_boundary_check: true` skips the instance moderator rule, for callers that already decided (eg. a test's setup).
  """
  def add_member(admin, group_or_id, user_or_id, opts \\ []) do
    with {:ok, group, user} <- fetch_group_and_person(admin, group_or_id, user_or_id),
         true <-
           opts[:skip_boundary_check] == true or moderates_instance?(admin) or
             {:error, :not_permitted},
         true <-
           local?(user) or
             error(:not_local, "Only someone on this instance can be added to a group"),
         {:ok, circle} <- members_circle(group) do
      already_member? = Bonfire.Boundaries.Circles.is_encircled_by?(user, circle)
      Bonfire.Boundaries.Circles.add_to_circles(user, circle, skip_boundary_check: true)
      maybe_pin_to_sidebar(user, group)
      if not already_member?, do: tell_members_of_join(group, user)
      {:ok, %{member: true, role: member_role(user, group)}}
    end
  end

  @doc "Whether `user` may add members to `group` directly (`add_member/4`), so a UI offers it only to those it would allow: someone who moderates the group and the instance."
  def can_add_members?(user, group),
    do: Bonfire.Boundaries.can?(user, :mediate, group) == true and moderates_instance?(user)

  defp moderates_instance?(user), do: Bonfire.Boundaries.can?(user, :mediate, :instance) == true

  # what adding a member and a moderator both start with: a group the adder moderates, and the person, with `character.peered` loaded so each one's locality rule and `member_role/2` can tell it without an on-demand (raising) preload
  defp fetch_group_and_person(admin, group_or_id, user_or_id) do
    with {:ok, group} <- maybe_fetch_with_verb(admin, :mediate, group_or_id),
         group = preload_group(group),
         {:ok, user} <- Bonfire.Common.Needles.get(user_or_id, current_user: admin) do
      # settings: adding them follows the group for them, which reads their settings (whether they federate)
      {:ok, group, repo().maybe_preload(user, [:settings, character: [:peered]])}
    end
  end

  @doc """
  Remove someone from a group (moderator/admin only): the group's side of `leave_and_unfollow_group/3`.

  A moderator is demoted first. Then their membership, follow, pending follow and join requests and sidebar pin all go, and the group tells a member on another instance with a `Reject` of their `Follow` and of their `Join`, so their server stops treating them as a member. They can ask to join again.

  Refuses a group hosted elsewhere (`{:error, :hosted_elsewhere}`), whose membership belongs to its own instance, and the group's last moderator (`{:error, :last_moderator}`). Someone with no part in the group (no membership, follow or request) is left alone and nothing is sent.
  """
  def remove_member(admin, group_or_id, user_or_id, _opts \\ []) do
    with {:ok, group, user} <- fetch_group_and_person(admin, group_or_id, user_or_id),
         true <- local?(group) or {:error, :hosted_elsewhere},
         {:ok, circle} <- members_circle(group),
         :ok <- keep_a_moderator(group, user) do
      join_verb = Bonfire.Boundaries.Verbs.get_id!(:join)

      # read before anything is removed, as `leave_group/3` does: removing someone with no part in the group is noise, and must not send a `Reject`
      involved? =
        member?(user, group) or following?(user, group) or
          requested?(user, join_verb, group) or
          requested?(user, Bonfire.Data.Social.Follow, group)

      was_member? = member?(user, group)

      if involved? do
        if id(user) in Enum.map(moderators(group), &id/1),
          do: remove_moderator(admin, group, id(user))

        Bonfire.Boundaries.Circles.remove_from_circles(user, [circle], skip_boundary_check: true)
        if was_member?, do: tell_members_of_removal(admin, group, user)

        if follows = maybe_module(Bonfire.Social.Graph.Follows),
          do: follows.unfollow(user, group, current_user: user)

        if (requests = maybe_module(Bonfire.Social.Requests)) &&
             requested?(user, Bonfire.Data.Social.Follow, group),
           do: requests.unrequest(user, Bonfire.Data.Social.Follow, group)

        cancel_join_request(user, group)

        Utils.maybe_apply(Bonfire.Social.Pins, :unpin, [user, group], current_user: user)

        maybe_reject_remote_membership(group, user)
      end

      # whatever part they had: someone invited who never joined has none
      remove_invitation(user, group)

      {:ok, %{member: false, following: false, requested: false}}
    end
  end

  # not the last one: a group nobody moderates can no longer be run
  defp keep_a_moderator(group, user) do
    if Enum.map(moderators(group), &id/1) == [id(user)],
      do: {:error, :last_moderator},
      else: :ok
  end

  # the person's own server holds the `Follow` and `Join` they sent as accepted, and only a reply changes that: a `Reject` ends an accepted follow on most software (Mastodon, Lemmy, PieFed, Pleroma, Akkoma, Mobilizon), and our own peers read `Reject` of a `Join`
  defp maybe_reject_remote_membership(group, user) do
    with false <- local?(user),
         {:ok, %{ap_id: user_ap_id}} <- ActivityPub.Actor.get_cached(pointer: user),
         {:ok, %{ap_id: group_ap_id}} <- ActivityPub.Actor.get_cached(pointer: group) do
      outgoing = maybe_module(Bonfire.Federate.ActivityPub.Outgoing)

      for type <- ["Follow", "Join"],
          %{} = activity <- [
            ActivityPub.Object.fetch_latest_activity(user_ap_id, group_ap_id, type)
          ],
          outgoing do
        outgoing.send_reject(group, activity)
      end
    end
  end

  @doc """
  Removes a post from a group: the group's boost of it goes, so it leaves the group's feed, while the post itself survives. Allowed to the group's moderators (and admins), and to the post's own author. A post the group itself wrote has no boost to remove, so it's deleted instead (`Bonfire.Social.Objects.delete/2`).
  """
  def remove_post_from_group(current_user, group_or_id, post_or_id, opts \\ []) do
    current_user = repo().maybe_preload(current_user, character: [:peered])

    # looked up as the caller, who is the one viewing it: `unboost/3` would otherwise load an id with the GROUP as viewer
    with {:ok, post} <- Bonfire.Common.Needles.get(post_or_id, current_user: current_user),
         {:ok, group} <- group_to_remove_from(current_user, group_or_id, post),
         :ok <- in_group(group, post) do
      moderations = maybe_module(Bonfire.Social.Moderations)
      boosts = maybe_module(Bonfire.Social.Boosts)

      if author_of?(group, post) do
        # in the group's feed by authorship rather than a boost, so there's nothing to unboost: it leaves the group by being deleted, the same way any delete is
        if objects = maybe_module(Bonfire.Social.Objects),
          do: objects.delete(post, current_user: current_user),
          else: {:error, :not_found}
      else
        group = preload_group(group)

        # one of our moderators removing it from a group hosted elsewhere: the removal goes to the group, and the group's echo of it is what removes it here (`Objects.ap_receive_activity/3`), so it is pending until then, unless asked to apply it now as well
        pending? = !!(moderations && moderations.moderating_elsewhere?(group, current_user))

        with true <- (moderations && boosts && true) || {:error, :not_found},
             {:ok, _} = done <-
               if(pending? and not moderations.apply_now?(opts),
                 do: {:ok, :pending},
                 else: boosts.unboost(group, post)
               ),
             # the moderation log's record of it, a `hide` (reversible: the group can boost it again) in the group's log
             {:ok, record} <-
               moderations.record(current_user, :hide, post,
                 scope: group,
                 pending: pending?
               ) do
          maybe_federate_removal(current_user, post, record)
          done
        end
      end
    end
  end

  # A moderator taking someone's post out of the group also tells the threadiverse the way it understands, since it ignores the group's `Undo{Announce}`: a `Delete` by the moderator, marked a removal by its `summary`, which keeps the post, and points at its record (which is how the group's echo of it is known as ours). Only for one of OUR moderators acting on someone else's post: an author taking their own post out is not a moderation action, and a remote moderator's removal reached us as their own `Delete`, which is not ours to send again
  defp maybe_federate_removal(current_user, post, record) do
    if not author_of?(current_user, post) and local?(current_user) do
      # the UI does not ask for a reason yet, so `Moderations.summary/2` falls back to `hide`'s default
      maybe_apply(
        Bonfire.Federate.ActivityPub.AdapterUtils,
        :publish_moderator_delete,
        [current_user, post, nil, [pointer: record]],
        fallback_return: nil
      )
    end
  end

  @doc "Whether `user` moderates a group, or the group a topic is in: `:mediate` on the group. Not `:pin`, which members of an open group also hold, and which a moderator who never joined (as on a mirrored group) lacks on its topics."
  def moderates?(user, %{type: :topic} = topic) do
    case topic |> repo().maybe_preload(:parent_category) |> e(:parent_category, nil) do
      %{id: _} = group -> moderates?(user, group)
      # a top-level topic has no group, so whoever mediates the topic itself
      _ -> Bonfire.Boundaries.can?(user, :mediate, topic) == true
    end
  end

  def moderates?(user, group), do: Bonfire.Boundaries.can?(user, :mediate, group) == true

  def pin_scopes(user, group_or_topic) do
    with %Category{} = category <- load_for_pins(group_or_topic),
         true <- moderates?(user, category) do
      case {category.type, e(category, :parent_category, nil)} do
        {:topic, %{id: _} = group} -> [topic: category, group: group]
        {:topic, _} -> [topic: category]
        _ -> [group: category]
      end
    else
      _ -> []
    end
  end

  # no boundary check: this only answers where a post sits, `moderates?/2` decides the rest
  defp load_for_pins(id) when is_binary(id) do
    case Bonfire.Common.Needles.get(id, skip_boundary_check: true) do
      {:ok, %Category{} = category} -> load_for_pins(category)
      _ -> nil
    end
  end

  defp load_for_pins(%Category{} = category),
    do: repo().maybe_preload(category, :parent_category)

  defp load_for_pins(%{id: id}), do: load_for_pins(id)
  defp load_for_pins(_), do: nil

  @doc "Whether `remove_post_from_group/3` would allow it, so a UI offers the action only to those it would: the post's author, or someone who moderates the group."
  def can_remove_post_from_group?(current_user, group_or_id, post) do
    author_of?(current_user, post) or
      moderates?(current_user, load_for_pins(group_or_id) || group_or_id)
  end

  # the author takes their own post out of a group they can see; anyone else has to moderate it, or the group a topic is in (`moderates?/2`)
  defp group_to_remove_from(current_user, group_or_id, post) do
    if author_of?(current_user, post),
      do: maybe_fetch(group_or_id, current_user: current_user),
      else: moderated_group_to_remove_from(current_user, group_or_id)
  end

  @doc "Whether `user` moderates `group_or_id` (or the group a topic is in, `moderates?/2`) and `post` is in it (`in_group/2`): what lets a moderator act on someone's report about it. `false` for anything that isn't a group or topic, eg. a user id."
  def moderates_post_in?(user, group_or_id, post) do
    with {:ok, %Category{} = group} <- maybe_fetch(group_or_id, skip_boundary_check: true) do
      moderates?(user, group) and in_group(group, post) == :ok
    else
      _ -> false
    end
  end

  # The group named has to be the post's, or a moderator of one group could write a removal into its log, and have it relayed, for a post in another, and an author for any group they can see: the group wrote it, boosted it (how a post reaches a group, a mirror included), or it was published in it. A post in a topic is the topic's, not its parent group's
  defp in_group(group, post) do
    group_id = id(group)

    if author_of?(group, post) or
         !!((boosts = maybe_module(Bonfire.Social.Boosts)) && boosts.boosted?(group, post)) or
         match?({:ok, _, %{id: ^group_id}}, group_of_object(post)),
       do: :ok,
       else: {:error, :not_in_group}
  end

  defp moderated_group_to_remove_from(current_user, group_or_id) do
    with {:ok, group} <- maybe_fetch(group_or_id, current_user: current_user) do
      cond do
        moderates?(current_user, group) -> {:ok, group}
        # as `maybe_fetch_with_verb/3` answered when the verb was missing: by id the group is not found, given it is not permitted
        is_binary(group_or_id) -> {:error, :not_found}
        true -> {:error, :not_permitted}
      end
    end
  end

  # Media has a direct `creator`, posts the `created` mixin: `preload_creator/2` loads whichever the object has
  defp author_of?(current_user, object) do
    objects = maybe_module(Bonfire.Social.Objects)

    not is_nil(id(current_user)) and not is_nil(objects) and
      id(objects.object_creator(objects.preload_creator(object))) ==
        id(current_user)
  end

  @doc """
  Promote a user to moderator of a group (moderator/admin only).

  Grants the `:moderate` role to the group's *moderators circle*, then
  adds the user to that circle. Because the grant is on the circle, every member of it inherits `:mediate` automatically, so promoting is just circle membership.

  Also makes them a member, because a members-private group's posts are addressed to its members circle, and a moderator who cannot read a post cannot moderate it. Membership only: they are not made to follow the group, nor is it pinned to their sidebar, since neither was asked for.
  """
  def add_moderator(admin, group_or_id, user_or_id, _opts \\ []) do
    with {:ok, group, user} <- fetch_group_and_person(admin, group_or_id, user_or_id),
         :ok <- hosted_here(group),
         # someone local is made a member below, but someone on another instance can't be made one by us (that takes their own `Follow` or `Join`), so they are promoted only once they are a member
         true <-
           local?(user) or member?(user, group) or
             error(:not_member, "Only a member of the group can be made a moderator"),
         {:ok, circle} <- moderators_circle(group),
         {:ok, members} <- members_circle(group) do
      # empower the circle on the group (no-op if already granted)
      Bonfire.Boundaries.Scaffold.Groups.empower_moderators_circle(group, admin)

      # (moved into `empower_moderators_circle/2`, which mirrors' moderator sync and group creation call too)
      # Bonfire.Boundaries.Controlleds.grant_role(circle, group, :moderate,
      #   current_user: admin,
      #   scope: group
      # )

      # TODO: tell the user they were made a moderator, the same way as for a mirror's moderators (`sync_remote_moderators/3`), and on `remove_moderator/4` that they no longer are
      Bonfire.Boundaries.Circles.add_to_circles(user, [circle, members],
        skip_boundary_check: true
      )

      maybe_federate_moderator_change(admin, :add, group, user)
      {:ok, %{role: member_role(user, group)}}
    end
  end

  @doc """
  Demote a moderator of a group (moderator/admin only).

  Removes the user from the moderators circle; since the `:moderate` grant lives on the circle (not the user), losing membership removes the empowerment. Refuses the group's last moderator (`{:error, :last_moderator}`).
  """
  def remove_moderator(admin, group_or_id, user_or_id, _opts \\ []) do
    with {:ok, group} <- maybe_fetch_with_verb(admin, :mediate, group_or_id),
         group = preload_group(group),
         :ok <- hosted_here(group),
         {:ok, user} <- Bonfire.Common.Needles.get(user_or_id, current_user: admin),
         :ok <- keep_a_moderator(group, user),
         {:ok, circle} <- moderators_circle(group) do
      Bonfire.Boundaries.Circles.remove_from_circles(user, [circle], skip_boundary_check: true)
      maybe_federate_moderator_change(admin, :remove, group, user)
      {:ok, true}
    end
  end

  # Who moderates a group, and what it is called, are its origin's to say: a mirror takes both from there (`sync_remote_moderators/2`, `update_remote_actor/2`), and changing either here would change it for our users only, with nothing sent, until the next sync put it back.
  # TODO: for a group hosted elsewhere, send the change to its server as its moderator (`Add`/`Remove` on its moderators collection, `Update` of the group, as Lemmy accepts from a community's moderators), applied here once the group relays it back, as our moderators' removals in a group elsewhere already are
  defp hosted_here(group) do
    if hosted_here?(group),
      do: :ok,
      else: error(:managed_at_origin, "A group hosted on another instance is managed there")
  end

  @doc "Whether the group is hosted on this instance, rather than a mirror of one hosted elsewhere (where its moderators are managed, see `add_moderator/4`)."
  # `group` has `character: [:peered]` preloaded by the caller where it binds it
  # was `Bonfire.Social.is_local?(repo().maybe_preload(group, character: [:peered]))`, which preloaded inside the call
  def hosted_here?(group), do: local?(group)

  # tells the group's followers, so a peer's mirror need not wait for its next refetch. Only for our own groups: a local moderator of a mirrored group has to act at the origin instead
  defp maybe_federate_moderator_change(admin, verb, group, user) do
    # `group` is preloaded where `add_moderator/4` and `remove_moderator/4` bind it; was `is_local?(repo().maybe_preload(group, character: [:peered]))`
    if (social = maybe_module(Bonfire.Social)) && local?(group),
      do:
        social.maybe_federate(admin, verb, group, nil,
          federation_module: __MODULE__,
          moderator: user
        )
  end

  # tells the followers of the group a topic was made in, so a peer's mirror of the group shows it (`ap_publish_activity/4`). Only for our own groups, as for a moderator change
  defp maybe_federate_topic_added(creator, %Category{type: :topic} = topic, %Category{} = group) do
    # `group` is preloaded where `do_create/3` binds it as the parent; was `is_local?(repo().maybe_preload(group, character: [:peered]))`
    if (social = maybe_module(Bonfire.Social)) && local?(group),
      do:
        social.maybe_federate(creator, :add, group, nil,
          federation_module: __MODULE__,
          narrower: topic
        )
  end

  defp maybe_federate_topic_added(_creator, _category, _parent), do: nil

  @doc "Returns true if the user is a member of the group (in the members circle)."
  def member?(current_user, group) do
    case members_circle(group) do
      {:ok, circle} ->
        Bonfire.Boundaries.Circles.is_encircled_by?(current_user, circle)

      _ ->
        following?(current_user, group)
    end
  end

  @doc """
  Returns the membership role of the user in the group:
  `"admin"`, `"moderator"`, `"member"`, or `nil`.
  """
  def member_role(current_user, group) do
    cond do
      e(group, :tree, :custodian_id, nil) == Enums.id(current_user) ->
        "admin"

      Bonfire.Boundaries.can?(current_user, :mediate, group) ->
        "moderator"

      member?(current_user, group) ->
        "member"

      true ->
        nil
    end
  end

  @doc """
  How new members join a group, from its membership dimension.
  Returns `"free"`, `"request"`, or `"invite"`.

  Read from the membership slug's own `join_mode:` in `:preset_dimensions`, so adding a membership slug gives it a join mode in the same place it is defined, rather than in a list elsewhere that has to be found and updated.

  These three values are a public contract, not an internal name: the Mastodon-compatible groups API returns `join_mode` verbatim and derives `Account.locked` from it.
  """
  def join_mode(preset_boundary) when is_binary(preset_boundary) do
    case preset_boundary do
      # legacy PRESET names rather than membership slugs, kept so objects created before the
      # dimensions existed still answer this question
      "visible" ->
        "request"

      "private" ->
        "invite"

      slug ->
        Bonfire.Boundaries.Presets.dimension_slug_meta(:membership, slug)[:join_mode] ||
          (warn(slug, "no join_mode declared for this membership slug, treating as free") &&
             "free")
    end
  end

  def join_mode({preset_boundary, _name}) when is_binary(preset_boundary) do
    join_mode(preset_boundary)
  end

  def join_mode(group) do
    group
    |> Bonfire.Boundaries.Presets.membership_slug()
    |> join_mode()
  end

  @doc """
  Whether Follow is the natural action for a group with this membership, rather than Join or Request.

  Anything but `"request"`: an invite-only announcement channel surfaces Follow as its primary action, and a freely-joinable group offers both.
  """
  def follow_eligible?(membership), do: join_mode(membership) != "request"

  @doc """
  Who may see the list of a group's members, from who can join it.

  `:readers` where anyone can join (`join_mode/1` is `"free"`) and outsiders can read the group: the list is one click away, so hiding it would only look like privacy. `:members` otherwise: where joining needs approval or an invite the list is part of what admission protects, and where outsiders only get a preview of the group there is nothing for them to read.

  The same answer decides what the web, the APIs and the federated `members` collection show.
  """
  def roster_audience(group) do
    if join_mode(group) == "free" and outsiders_can_read?(group), do: :readers, else: :members
  end

  @doc """
  The visibility slug that says who can see the list of members: the group's own when the list is for readers, else `"members:private"`. For printing, through `Bonfire.Boundaries.Presets.dimension_meta/2`, so the wording is the one the group's visibility already has in the settings and the boundary editor.
  """
  def roster_visibility_slug(group) do
    if roster_audience(group) == :readers,
      do: Bonfire.Boundaries.Presets.group_dimension_slugs(group)[:visibility],
      else: "members:private"
  end

  @doc """
  Whether `viewer` (a user, or `nil` when signed out) may see the list of the group's members: `roster_audience/1` readers when they hold `:read` on the group, and members, moderators and instance admins otherwise.

  An instance admin sees the list of a group hosted here, read-only: it gives them no `:mediate` and no access to the group's contents. A mirror's list is its origin's to show, so not there.
  """
  def roster_visible?(group, viewer) do
    case roster_audience(group) do
      :readers ->
        Bonfire.Boundaries.can?(viewer, :read, group) == true

      :members ->
        # not is_nil(viewer) and
        #   (member?(viewer, group) or Bonfire.Boundaries.can?(viewer, :mediate, group) == true)
        # instance admins see the list of the groups hosted here too
        not is_nil(viewer) and
          (member?(viewer, group) or Bonfire.Boundaries.can?(viewer, :mediate, group) == true or
             instance_admin_of_hosted?(viewer, group))
    end
  end

  defp instance_admin_of_hosted?(viewer, group) do
    # `group` has `character: [:peered]` preloaded by the caller of `roster_visible?/2` where it binds it; was `is_local?(repo().maybe_preload(group, character: [:peered]))`
    Bonfire.Common.Utils.maybe_apply(Bonfire.Me.Accounts, :is_admin?, [viewer],
      fallback_return: false
    ) == true and
      local?(group)
  end

  # a preview (`role: :preview_discover`) shows outsiders the group but not what is in it, and `members:private` shows them nothing
  defp outsiders_can_read?(group) do
    slug = Bonfire.Boundaries.Presets.group_dimension_slugs(group)[:visibility]

    not is_nil(slug) and slug != "members:private" and
      Bonfire.Boundaries.Presets.dimension_slug_meta(:visibility, slug)[:role] !=
        :preview_discover
  end

  @doc "Returns the member count for a group via its members circle, or follower count for topics."
  def members_count(group) do
    type = e(group, :type, nil)

    if is_nil(type) or type == :group do
      case members_circle(group) do
        {:ok, circle} -> Bonfire.Boundaries.Circles.count_members(circle)
        _ -> e(group, :character, :follow_count, :object_count, 0)
      end
    else
      e(group, :character, :follow_count, :object_count, 0)
    end
  end

  @doc "Returns member-circle counts for several groups in one query."
  def member_counts(groups) when is_list(groups) do
    Bonfire.Boundaries.Circles.count_members_of_objects(groups, :group_members)
  end

  @doc """
  The first `limit` people (newest first) of one circle of each group, in two queries: `stereotype_by_group` maps a group id to `:group_members` or `:group_moderators`. Returns `%{group_id => [subject]}`; groups with nobody in that circle are left out. Not boundary-checked, as `list_members/2`: the caller decides who may see them (eg. `roster_visible?/2`).
  """
  def first_members(stereotype_by_group, _limit) when stereotype_by_group == %{}, do: %{}

  def first_members(stereotype_by_group, limit) when is_map(stereotype_by_group) do
    wanted =
      MapSet.new(stereotype_by_group, fn {group_id, stereotype} ->
        {group_id, Bonfire.Boundaries.Circles.get_id!(stereotype)}
      end)

    group_by_circle =
      stereotype_by_group
      |> Map.keys()
      |> Bonfire.Boundaries.Circles.stereotype_circle_ids_by_caretaker(
        stereotype_by_group
        |> Map.values()
        |> Enum.uniq()
      )
      |> Enum.filter(fn {group_id, stereotype_id, _circle_id} ->
        MapSet.member?(wanted, {group_id, stereotype_id})
      end)
      |> Map.new(fn {group_id, _stereotype_id, circle_id} -> {circle_id, group_id} end)

    group_by_circle
    |> Map.keys()
    |> Bonfire.Boundaries.Circles.list_member_previews(limit: limit)
    |> Map.new(fn {circle_id, encircles} ->
      {Map.get(group_by_circle, circle_id),
       encircles |> Enum.map(&e(&1, :subject, nil)) |> Enum.reject(&is_nil/1)}
    end)
  end

  @doc "Lists members of a group (via members circle) or topic (via followers), returning user structs."
  def list_members(group_or_topic, opts \\ []) do
    if e(group_or_topic, :type, nil) == :group do
      role = opts[:role]

      circle_result =
        case role do
          "moderator" ->
            Bonfire.Boundaries.Scaffold.Groups.moderators_circle(group_or_topic)

          "admin" ->
            # Admin is the single custodian — skip circle query
            custodian =
              e(group_or_topic, :tree, :custodian, nil) ||
                e(group_or_topic, :tree, :custodian_id, nil)

            if custodian,
              do: {:ok, :custodian, custodian},
              else: {:error, :no_custodian}

          _ ->
            members_circle(group_or_topic)
        end

      case circle_result do
        {:ok, :custodian, custodian} ->
          case (is_struct(custodian) && {:ok, custodian}) ||
                 Bonfire.Common.Needles.get(custodian, opts) do
            {:ok, user} -> %{edges: [user], page_info: %{}}
            _ -> %{edges: [], page_info: %{}}
          end

        {:ok, circle} ->
          # group membership keeps its own rules, as before
          result =
            Bonfire.Boundaries.Circles.list_members(
              circle,
              Keyword.put_new(opts, :skip_boundary_check, true)
            )

          edges =
            e(result, :edges, []) |> Enum.map(&e(&1, :subject, nil)) |> Enum.reject(&is_nil/1)

          %{result | edges: edges}

        _ ->
          []
      end
    else
      result =
        if follows = maybe_module(Bonfire.Social.Graph.Follows),
          do: follows.list_followers(group_or_topic, opts),
          else: []

      edges =
        e(result, :edges, result || [])
        |> Enum.map(&(e(&1, :edge, :subject, nil) || &1))
        |> Enum.reject(&is_nil/1)

      if is_map(result) do
        %{result | edges: edges}
      else
        edges
      end
    end
  end

  @doc "Returns true if new users are configured to auto-join this group on registration."
  def auto_join_new_users?(group) do
    hooks =
      Config.get([Bonfire.Me.Users, :after_signup_hooks], [])

    gid = id(group)

    Enum.any?(hooks, fn
      # matching any hook with the group id first would also read a group's bell hook (`bell_group/2`) as auto-join
      # {_m, _f, [first_arg | _]} -> first_arg == gid
      # only the join hook is auto-join, whatever else is registered for the group
      {_m, :join_and_follow_group, [first_arg | _]} -> first_arg == gid
      _ -> false
    end)
  end

  @doc "Returns true if new users are configured to get the bell on this group (notifications for its new posts) when they sign up."
  def auto_bell_new_users?(group) do
    gid = id(group)

    Config.get([Bonfire.Me.Users, :after_signup_hooks], [])
    |> Enum.any?(fn
      {_m, :bell_group, [first_arg | _]} -> first_arg == gid
      _ -> false
    end)
  end

  @doc "Adds or removes the bell hook for this group from the instance signup hooks setting. Independent of the auto-join hook, which is kept as it is."
  def set_auto_bell_new_users(group_or_id, enabled, opts \\ [])

  def set_auto_bell_new_users(group_or_id, true, opts) do
    hook = {Bonfire.Classify.Categories, :bell_group, [id(group_or_id)]}

    current = Config.get([Bonfire.Me.Users, :after_signup_hooks], [])

    Bonfire.Common.Settings.put(
      [Bonfire.Me.Users, :after_signup_hooks],
      Enum.uniq([hook | current]),
      [scope: :instance] ++ opts
    )
  end

  def set_auto_bell_new_users(group_or_id, false, opts) do
    gid = id(group_or_id)

    updated =
      Config.get([Bonfire.Me.Users, :after_signup_hooks], [])
      |> Enum.reject(fn
        {_m, :bell_group, [first_arg | _]} -> first_arg == gid
        _ -> false
      end)

    Bonfire.Common.Settings.put(
      [Bonfire.Me.Users, :after_signup_hooks],
      updated,
      [scope: :instance] ++ opts
    )
  end

  @doc """
  Signup hook for `set_auto_bell_new_users/3`: turns on this person's bell on the group, so its new posts reach their notifications.

  No boundary check, as for the auto-join hook: it acts on a new account, not on behalf of someone who must be allowed to see the group. `Bonfire.Notify` is asked rather than called, since this extension does not depend on it.
  """
  def bell_group(user, group_id) do
    with {:ok, group} <- get(group_id, [:default, skip_boundary_check: true]) do
      maybe_apply(Bonfire.Notify.Bells, :enable, [user, group], fallback_return: nil)
    end
  end

  @doc "Adds or removes the auto-join hook for this group from the instance signup hooks setting."
  def set_auto_join_new_users(group_or_id, enabled, opts \\ [])

  def set_auto_join_new_users(group_or_id, true, opts) do
    hook =
      {Bonfire.Classify.Categories, :join_and_follow_group,
       [id(group_or_id), [skip_boundary_check: true]]}

    current =
      Config.get([Bonfire.Me.Users, :after_signup_hooks], [])

    Bonfire.Common.Settings.put(
      [Bonfire.Me.Users, :after_signup_hooks],
      Enum.uniq([hook | current]),
      [scope: :instance] ++ opts
    )
  end

  def set_auto_join_new_users(group_or_id, false, opts) do
    gid = id(group_or_id)

    current =
      Config.get([Bonfire.Me.Users, :after_signup_hooks], [])

    updated =
      Enum.reject(current, fn
        # removing any hook with the group id first would also drop the group's bell hook
        # {_m, _f, [first_arg | _]} -> first_arg == gid
        # only the join hook is removed, the bell hook is kept
        {_m, :join_and_follow_group, [first_arg | _]} -> first_arg == gid
        _ -> false
      end)

    Bonfire.Common.Settings.put(
      [Bonfire.Me.Users, :after_signup_hooks],
      updated,
      [scope: :instance] ++ opts
    )
  end

  @doc "Returns deduplicated outbox feed IDs for a category and its subcategories."
  def group_feed_ids(category, subcategories \\ []) do
    ([e(category, :character, :outbox_id, nil) || id(category)] ++
       Enum.map(subcategories, &(e(&1, :character, :outbox_id, nil) || id(&1))))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc """
  The outbox feed ids of a group and its direct subtopics, as the group page scopes its feed. Takes the group (with `:character` preloaded, else its id stands in for its outbox) and opts with `current_user`, which decides the subtopics that are listed.

  Limits: one query for the subtopics, and depth 1 only (no topics of topics). When the caller already holds the subtopics (eg. the group page), call `group_feed_ids/2` with them instead, to skip that query.
  """
  def group_feed_ids_with_subtopics(group, opts \\ []) do
    subcategories =
      list_tree(
        [:default, parent_category: id(group), tree_max_depth: 1, preload: :character],
        current_user: current_user(opts)
      )
      |> e(:edges, [])

    group_feed_ids(group, subcategories)
  end

  def group_and_child_ids(category, subcategories \\ []) do
    ([id(category)] ++
       Enums.ids(subcategories))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc "Filters a list of categories/topics to only those with a name."
  def filter_named(list) do
    Enum.filter(list, &(e(&1, :profile, :name, nil) || e(&1, :name, nil)))
  end

  @doc "Checks whether the current user is allowed to create a group given instance settings."
  def can_create_group?(current_user) do
    # TODO: use instance boundaries instead of settings?
    if Config.get([Bonfire.UI.Groups, :create_groups], :everyone) == :admins and
         !Bonfire.Common.Settings.can_configure_instance?(current_user) do
      {:error, l("Only admins can create groups")}
    else
      :ok
    end
  end

  # defp maybe_fetch(group_or_id, opts)
  defp maybe_fetch(%{id: _} = group, _opts), do: {:ok, group}
  defp maybe_fetch(id, opts) when is_binary(id), do: get(id, opts)

  # Single-query fetch+authz: passes verbs: to get/2 when fetching by ID; when a struct is
  # already available, falls back to a separate can? check to avoid a redundant DB round-trip.
  defp maybe_fetch_with_verb(user, verb, %{id: _} = group) do
    if Bonfire.Boundaries.can?(user, verb, group),
      do: {:ok, group},
      else: {:error, :not_permitted}
  end

  # `verbs:`, since `boundarise` ignores a singular `verb:` and would check only `:read`
  defp maybe_fetch_with_verb(user, verb, id) when is_binary(id) do
    get(id, current_user: user, verbs: [verb])
  end

  def update(user \\ nil, category, attrs, is_local? \\ true)

  # the wrapper is dropped before the merge, not after: a form's own `category[…]` fields (eg. `category[sensitive]`, which `Bonfire.Classify:edit` wraps once more) come back under `:category` and are flattened by this clause again, rather than deleted
  def update(user, %Category{} = category, %{category: %{} = cat_attrs} = attrs, is_local?) do
    __MODULE__.update(
      user,
      category,
      attrs
      |> Map.delete(:category)
      |> Map.merge(cat_attrs),
      is_local?
    )
  end

  def update(user, %Category{} = category, attrs, is_local?) do
    category = preload_group(category)

    # a mirror is updated from its origin (`update_remote_actor/2`, not a local edit); a local edit of one is refused, as its name is its origin's to say
    if Classify.ensure_update_allowed(user, category) and
         (user == :skip_boundary_check or not is_local? or hosted_here(category) == :ok) do
      category = repo().preload(category, [:profile, character: [:actor]])

      attrs = Enums.input_to_atoms(attrs)

      # debug(category)
      # debug(update: attrs)

      with {:ok, category} = done <-
             repo().transact_with(fn ->
               with {:ok, category} <-
                      repo().update(Category.update_changeset(category, attrs, is_local?, user)),
                    {:ok, category} <- maybe_set_sensitive(category, attrs) do
                 # update search index

                 maybe_apply(Bonfire.Search, :maybe_index, [category, nil, user], user)

                 {:ok, category}
               else
                 e ->
                   error(e, "Could not update")
               end
             end) do
        # tells the group's followers elsewhere about the new name, summary or images; after the transaction, so a delivery failure can't undo the edit. Not for a mirror taking its origin's changes (`update_remote_actor/2`), which would speak for someone else's group; its row may not be marked remote yet when it is first created, so this goes by the caller's `is_local?`
        if is_local?, do: Bonfire.Classify.Boundaries.maybe_federate_actor_update(category)
        done
      end
    else
      error(category, "Sorry, you cannot edit this.")
    end
  end

  # the sensitive mark (a content warning on the whole group), only when the attrs say something about it, so an edit of the name leaves it alone. `set_sensitivity/2` checks no permission: `update/4` did, above, and keeps a mirror's mark its origin's to set
  defp maybe_set_sensitive(category, %{sensitive: sensitive}) do
    if objects = maybe_module(Bonfire.Social.Objects),
      do: objects.set_sensitivity(category, sensitive in [true, "true", "on"]),
      else: {:ok, category}
  end

  defp maybe_set_sensitive(category, _attrs), do: {:ok, category}

  # with opts rather than a user, as `Bonfire.Social.Objects.delete/2` calls it: its permission is not checked again, since `Objects.delete/2` already did, and for a mirror the origin's own deletion was verified (its actor is served as a tombstone). So a group deleted at its origin is archived here, for its admin to clean up later
  def soft_delete(%Category{} = c, opts) when is_list(opts), do: archive(c, current_user(opts))

  def soft_delete(%Category{} = c, user) do
    if Classify.ensure_update_allowed(user, c) do
      archive(c, user)
    else
      error("Sorry, you cannot archive this.")
    end
  end

  def soft_delete(id, user) when is_binary(id) do
    with {:ok, c} <- get(id, current_user: user, verbs: [:delete]) do
      soft_delete(c, user)
    end
  end

  defp archive(%Category{} = c, user) do
    maybe_apply(Bonfire.Search, :maybe_unindex, [c])

    # read before archiving, since an archived group is no longer found by the lookups that format its actor
    ap_actor = Bonfire.Classify.Boundaries.local_ap_actor(c)
    # and who to tell, while its followers can still be resolved
    recipients = Bonfire.Classify.Boundaries.archive_recipients(ap_actor)

    with {:ok, c} <-
           repo().transact_with(fn ->
             # archived through its POINTER, so everything that goes through pointers (feeds, search, boundaries, the AP adapter) leaves it out. Needle then deletes its row, losing only its own `type`, which `unarchive/2` gives back when it recreates the row (`Repo.Delete.restore_soft_deleted/2`); its mixins hang off the pointer and stay
             with {:ok, pointer} <-
                    Bonfire.Common.Needles.one(id(c), skip_boundary_check: true),
                  {:ok, _} <- Bonfire.Common.Repo.Delete.soft_delete(pointer) do
               # ⚠️ DISABLED 2026-09-08, still wanted: `:lock` grants `cannot_participate_or_more`, which also denies `:edit`/`:mediate` and so locked mods out of restoring. Needs a `:tag`-only deny; tests parked in `group_archive_test.exs`
               # Bonfire.Boundaries.Blocks.lock(c, current_user: user)

               {:ok, c}
             else
               e ->
                 {:error, e}
             end
           end) do
      # after the transaction, so a delivery failure can't undo the archive
      Bonfire.Classify.Boundaries.maybe_federate_archive(c, user, ap_actor, recipients)

      {:ok, c}
    end
  end

  @doc """
  Irreversibly deletes a group or topic, and federates a `Delete` of its actor.

  Named to pair with `soft_delete/2` so the two cannot be reached for by accident: archiving is reversible (`unarchive/2`) and stays local, because a federated `Delete` is not reversible and would strand every remote mirror as a tombstone we could never undo. This one is the irreversible act, so it is the one that tells other instances.

  Deletion itself goes through the same generic path a user's does (`Objects.maybe_generic_delete/3`), whose epic is what emits the `Delete`.
  """
  def hard_delete(category, opts \\ [])

  def hard_delete(%Category{} = category, opts) do
    user = current_user(opts)

    # TODO: check :delete boundary instead
    if Classify.ensure_update_allowed(user, category) do
      maybe_apply(Bonfire.Search, :maybe_unindex, [category])

      # `character: [:peered]` because the federation act classifies the actor's locality, and that check raises rather than guessing when `peered` is not loaded
      category =
        repo().maybe_preload(category, [:settings, :character, profile: [:icon, :image]])
        |> preload_group()

      maybe_apply(Bonfire.Social.Objects, :maybe_generic_delete, [
        Category,
        category,
        Keyword.merge(opts,
          current_user: user,
          delete_associations: [:settings, :character, :profile, :tree],
          delete_caretaken: true,
          delete_media: [e(category, :profile, :icon, nil), e(category, :profile, :image, nil)]
        )
      ])
    else
      error("Sorry, you cannot delete this.")
    end
  end

  def hard_delete(id, opts) when is_binary(id) do
    with {:ok, category} <- get(id, Keyword.put(opts, :verb, :delete)) do
      hard_delete(category, opts)
    end
  end

  @doc """
  Restores an archived group (`soft_delete/2`): recreates its row, which archiving it through its pointer deleted, and re-indexes it. Gated by the same `ensure_update_allowed/2`, asked about the archived pointer.
  """
  def unarchive(%Category{} = c, user), do: unarchive(id(c), user)

  def unarchive(id, user) when is_binary(id) do
    with {:ok, archived} <- get_archived(id),
         true <-
           Classify.ensure_update_allowed(user, archived, include_deleted: true) ||
             error(:not_permitted, "Sorry, you cannot restore this."),
         {:ok, _} <-
           repo().transact_with(fn ->
             # ⚠️ DISABLED with the lock in `soft_delete/2`, see the note there
             # Bonfire.Boundaries.Blocks.unlock(c, current_user: user)

             Bonfire.Common.Repo.Delete.restore_soft_deleted({Category, id}, %{
               type: archived_type(archived)
             })
           end),
         {:ok, c} <- get(id, skip_boundary_check: true) do
      maybe_apply(Bonfire.Search, :maybe_index, [c, nil, user], user)

      # after the transaction, so a delivery failure can't undo the restore
      Bonfire.Classify.Boundaries.maybe_federate_unarchive(c, user)

      {:ok, c}
    end
  end

  @doc """
  Restores a mirror its origin deleted and then restored (an incoming `Undo{Delete}`, believed once the origin serves the group again): no permission to check here, the origin's act is the authority. The archived copy's row is recreated as `unarchive/2` does.
  """
  def restore_remote(id) do
    with {:ok, archived} <- get_archived(id) do
      Bonfire.Common.Repo.Delete.restore_soft_deleted({Category, uid(id)}, %{
        type: archived_type(archived)
      })
    end
  end

  @doc """
  An archived group, rebuilt from its pointer: archiving deletes the group's row (`soft_delete/2`), so it has only its id and its mixins (profile, character, tree, settings…), which hang off the pointer. Built as a group, since only groups are archived. Not boundarised: callers decide who may see it, eg. with `Classify.ensure_update_allowed/3` and `include_deleted: true`.
  """
  def get_archived(id_or_username) do
    case archived_groups([archived_id(id_or_username)]) do
      [archived] -> {:ok, archived}
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Resolves what the viewer gets of a category: `{:ok, category, :full | :preview | :archived}`, or `{:error, :not_found}`.

  `:see`/`:read` are checked separately: discoverable grants `:see`, unlisted grants `:read`. One boundarised query for the live case: `get/2` already gates on `:read`, which is exactly what a page needs, so the check belongs in the fetch rather than a `skip_boundary_check: true` load followed by a separate decision.

  Archived groups still need the unchecked load, because their rule is NARROWER than `:read`: only someone who could restore one may see it, whereas `:read` would admit anyone who could read the group before it was archived.

  With `settings?: true` (the group's settings were asked for) an instance admin gets the group even when they may not see it, as a preview: they have authority over what the instance hosts, so a group whose own moderators are locked out can still be fixed. Only for the settings, not for the rest of the page, and not for everyone (no `skip_boundary_check` for the visitor).
  """
  def get_visible(id, current_user, opts \\ []) do
    case get(id, [[:default, preload: :follow_count], current_user: current_user]) do
      {:ok, category} ->
        {:ok, category, :full}

      _not_readable ->
        # `:see` without `:read` is what `discoverable` means: you may know this exists, the contents are for members. Such a visitor still lands on the group's own URL and is offered "Request to join", but sees the same preview the groups directory shows rather than a page built for members.
        # Two fused fetches rather than one unchecked load plus a check, and the second only runs once the first has refused — the same shape `Follows.check_follow/3` uses for `:follow` then `:request`.
        case get(id, [
               [:default, preload: :follow_count],
               current_user: current_user,
               verbs: [:see]
             ]) do
          {:ok, category} ->
            {:ok, category, :preview}

          _ ->
            with true <-
                   opts[:settings?] == true and
                     Bonfire.Classify.instance_admin?(current_user),
                 {:ok, category} <-
                   get(id, [
                     [:default, preload: :follow_count],
                     skip_boundary_check: true
                   ]) do
              {:ok, category, :preview}
            else
              _ -> maybe_get_archived(id, current_user)
            end
        end
    end
  end

  defp maybe_get_archived(id, current_user) do
    # an archived group has no row, only its pointer and mixins, so it's rebuilt from those (and only groups are archived, so archived topics/labels stay not-visible); its pointer is deleted, so asking who may restore it has to include deleted ones
    with {:ok, category} <- get_archived(id),
         # only groups have a restore flow, which this page is; archived topics/labels stay not-visible
         #  :group <- archived_type(category),
         true <-
           Bonfire.Classify.ensure_update_allowed(current_user, category, include_deleted: true) do
      {:ok, category, :archived}
    else
      # `{:error, :not_found}` rather than a bare atom: `mounted/3`'s `with` has no `else`, so whatever this returns propagates to `undead_mount`, and an unrecognised value renders "Sorry, this resulted in something unexpected" instead of a not-found page. Being unable to see a group is an ordinary outcome, not a crash.
      _ -> {:error, :not_found}
    end
  end

  # a group's page is reached by its username too, which lives on its character, a mixin that survives archiving
  defp archived_id(id_or_username) do
    uid(id_or_username) ||
      from(c in Bonfire.Data.Identity.Character,
        where: c.username == ^to_string(id_or_username),
        select: c.id
      )
      |> repo().one()
  end

  @doc """
  An archived category's `type`, for restoring it: archiving deleted the row that held it, so it's read from what survives. A group has a members circle (a separate object it caretakes), a topic doesn't. ⚠️ A topic converted from a group keeps its circles (`convert/3`), so it reads as a group.
  """
  def archived_type(id) do
    if Bonfire.Boundaries.Circles.caretakers_with_stereotype([uid(id)], :group_members) != [],
      do: :group,
      else: :topic
  end

  @doc "The archived groups (and topics) among `ids` (a list, or a query selecting ids), as `get_archived/1` builds them."
  def archived_groups([]), do: []

  def archived_groups(ids) when is_list(ids),
    do:
      archived_groups_where(
        dynamic([p], p.id in ^(ids |> Enum.map(&uid/1) |> Enum.reject(&is_nil/1)))
      )

  def archived_groups(%Ecto.Query{} = ids_query),
    do: archived_groups_where(dynamic([p], p.id in subquery(ids_query)))

  defp archived_groups_where(ids_condition) do
    from(p in Needle.Pointer,
      where: p.table_id == ^Needle.Util.table_id(Category) and not is_nil(p.deleted_at),
      where: ^ids_condition,
      select: p.id
    )
    |> repo().all()
    # no `type`: archiving deleted the row holding it, and only restoring needs it back (`archived_type/1`)
    |> Enum.map(&%Category{id: &1})
    |> repo().maybe_preload([
      :tree,
      :settings,
      :created,
      # so the list blurs the icon of a group marked sensitive
      :sensitive,
      profile: [:icon, :image],
      character: [:peered]
    ])
  end

  def update_local_actor(%Category{} = cat, params) do
    with {:ok, cat} <-
           __MODULE__.update(:skip_boundary_check, cat, params, true),
         actor <- format_actor(cat) do
      {:ok, actor}
    end
  end

  # Not needed, and not used: it nested the key a group is given (`actor: %{signing_key: …}`, `Adapter.update_local_actor/2`) under the character, as `Bonfire.Me.Users` does for a user, on the guess that `Category`'s changeset dropped it. The group's key is saved without it (`first_key_test.exs`, "a group with no key yet gets one too", checks it is found again); what was wrong was the actor handed back, which read the key from `actor` where a group keeps it under `character` (`AdapterUtils.format_actor/2`).
  # defp nest_signing_key(%{actor: %{signing_key: keys}} = params) when is_binary(keys) do
  #   params
  #   |> Map.delete(:actor)
  #   |> Enums.deep_merge(%{character: %{actor: %{signing_key: keys}}})
  # end
  #
  # defp nest_signing_key(params), do: params

  def update_local_actor(%{pointer_id: pointer_id}, params) when is_binary(pointer_id) do
    # `:default_incl_deleted` because an ARCHIVED group still has an actor to describe: archiving federates an `Update` saying the group is closed, and serialising that actor generates its keys if it has none — which writes through here. Without this the fetch finds nothing and the update it was archiving to announce never goes out. Same filter `unarchive/2` uses to find the group it is restoring
    with {:ok, cat} <- get(pointer_id, [[:default_incl_deleted], skip_boundary_check: true]) do
      update_local_actor(cat, params)
    end
  end

  # An `%ActivityPub.Actor{}` does not always carry a `pointer_id` — one built by `format_actor/1` does not — so fall back to its username, exactly as `Bonfire.Me.Users` does for the same reason. Reached when the AP library writes back through the adapter, notably `ensure_keys_present/1` generating signing keys the first time an actor is serialised
  def update_local_actor(actor, params) do
    with {:ok, cat} <-
           get(e(actor, :username, nil), [[:default_incl_deleted], skip_boundary_check: true]) do
      update_local_actor(cat, params)
    end
  end

  # returns the updated Category, NOT an actor (unlike `update_local_actor/2`, whose caller is the AP library): callers here are Bonfire-side and thread the local object onwards — `create_remote_actor/1` for one uses the result as the character it returns
  def update_remote_actor(%Category{} = cat, params) do
    cat = preload_group(cat)
    {declarations, params} = Map.pop(params, :remote_declarations)

    with {:ok, cat} <- __MODULE__.update(:skip_boundary_check, cat, params, false) do
      # the category as it is after them, since its type may have changed
      cat =
        case reapply_remote_declarations(cat, declarations) do
          {:ok, %Category{} = updated} -> updated
          _ -> cat
        end
        |> preload_group()

      # and then the topics and subgroups it lists, which may be new: last, since fetching them (inline when Oban runs jobs so, as in tests) files each under this group, which must be done being updated
      # with the actor just fetched or received, so not fetched again for a `narrower` it lacks
      maybe_sync_remote_children(cat, refetch: false)

      # and who moderates it, when this update carries no declarations of the group (the one made right after the mirror is: `reapply_remote_declarations/2` queues it where they are)
      if is_nil(declarations) do
        with {:ok, %{data: %{"attributedTo" => moderators}}} when is_binary(moderators) <-
               ActivityPub.Actor.get_cached(pointer: cat) do
          queue_remote_collection(
            moderators,
            "moderators",
            e(cat, :character, :peered, :canonical_uri, nil)
          )
        end
      end

      {:ok, cat}
    end
  end

  def update_remote_actor(%{pointer_id: pointer_id}, params) do
    with {:ok, cat} <- get(pointer_id, skip_boundary_check: true) do
      update_remote_actor(cat, params)
    end
  end

  # A remote group's own declarations change over time: moderators come and go, and a community can flip `postingRestrictedToMods` or start requiring approval. Applying these only at creation would leave our mirror asserting whatever it declared the day we first saw it, which for the two flags means our boundaries drift out of step with the real community's rules. Lemmy re-syncs its moderators on every fetch for the same reason.
  defp reapply_remote_declarations(_cat, nil), do: :ok

  defp reapply_remote_declarations(cat, %{} = declarations) do
    # a mirror made before 23 August has no type and no group scaffold (`create_remote/2` then set neither), so set it up now, as it would be set up today, before the boundaries below need its circles
    if is_nil(e(cat, :type, nil)) do
      Bonfire.Boundaries.Scaffold.Groups.create_default_boundaries(cat)
      Bonfire.Boundaries.Scaffold.Groups.block_acls(cat)
    end

    # was `sync_remote_moderators(cat, declarations[:attributed_to])`, which read the collection inline
    sync_or_queue_remote_moderators(
      cat,
      declarations[:attributed_to],
      e(cat, :character, :peered, :canonical_uri, nil)
    )

    # before the boundaries below, whose subject is the parent: filed under the parent it names when that one may be followed, else taken out of one it may not be under
    own_uri = e(cat, :character, :peered, :canonical_uri, nil)

    cat =
      case remote_parent(declarations, own_uri) do
        %Category{} = parent -> maybe_file_under(cat, parent)
        _ -> maybe_unfile_refused(cat, own_uri)
      end

    # `replace/4` rather than `apply_changes/4` on purpose: the remote community is the authority on its own rules, so a declaration it has stopped sending must fall back to the default here rather than leaving our mirror asserting what it last said
    Bonfire.Classify.Boundaries.replace(
      cat,
      # the subject `do_create/3` hangs a mirror's grants off, since it has no local creator: its parent for a topic, itself for a group. Without one, the grants that need a subject are silently skipped and every refetch leaves the mirror reading as invite-only
      e(cat, :tree, :parent_id, nil) || cat,
      remote_dims(declarations)
    )

    # its sensitive mark, which the origin may turn on or off, or stop sending (then off, as for its other declarations)
    if objects = maybe_module(Bonfire.Social.Objects),
      do: objects.set_sensitivity(cat, declarations[:sensitive] == true)

    # and what it is now, which it may have changed (eg. turning `postingRestrictedToMods` on or off): its declarations always win for a mirror
    maybe_set_type(cat, remote_type(declarations))
  end

  def format_actor(cat) do
    adapter_utils().format_actor(cat, @federation_type)
  end

  # an `Add`/`Remove` on one of a group's collections: its `narrower` one for a topic made in it (`narrower:`), else its moderators one (`moderator:`)
  def ap_publish_activity(subject, verb, group, opts) when verb in [:add, :remove] do
    case opts[:narrower] do
      %Category{} = topic when verb == :add -> publish_topic_added(subject, group, topic)
      _ -> publish_moderator_change(subject, verb, group, opts)
    end
  end

  # an invitation of someone elsewhere: an `Invite` from the inviter to them alone. `target` says who is invited, which Mobilizon requires
  def ap_publish_activity(subject, :invite, invited, opts) do
    with {:ok, actor} <- ActivityPub.Actor.get_cached(pointer: subject),
         {:ok, group_actor} <- ActivityPub.Actor.get_cached(pointer: opts[:group]),
         {:ok, %{ap_id: invitee_ap_id}} <- ActivityPub.Actor.get_cached(pointer: opts[:invitee]) do
      ActivityPub.invite(%{
        actor: actor,
        object: group_actor,
        to: [invitee_ap_id],
        target: invitee_ap_id,
        pointer: uid(invited)
      })
    end
  end

  def ap_publish_activity(subject, verb, object, _opts),
    do: ap_publish_activity(subject, verb, object)

  # a topic made in the group: an `Add` of it to the group's `narrower` collection by whoever made it, which the group announces to its followers as it does a change to its moderators, so a mirror elsewhere shows the topic without waiting for its next sync. Only a topic the fediverse may see, by the rule the collection itself is served by (`collection_items/2`)
  defp publish_topic_added(subject, group, topic) do
    with true <-
           federate_outgoing?(group) == true ||
             {:ignore, "the group does not federate"},
         true <-
           Bonfire.Boundaries.can?(:activity_pub, :see, topic) == true ||
             {:ignore, "the topic is not one the fediverse may see"},
         {:ok, actor} <- ActivityPub.Actor.get_cached(pointer: subject),
         {:ok, topic_actor} <- ActivityPub.Actor.get_cached(pointer: topic) do
      ActivityPub.add(%{
        actor: actor,
        object: topic_actor.ap_id,
        target: ActivityPub.Utils.collection_ap_id("narrower", id(group))
      })
    end
  end

  # a moderator promoted or demoted: an `Add`/`Remove` on the group's moderators collection by the moderator who acted, which the group then announces to its followers (see `ActivityPub.add/2`), as Lemmy does
  defp publish_moderator_change(subject, verb, group, opts) do
    # the outgoing gate checked the moderator who acted, not the group, so a nonfederated group would otherwise publish who moderates it
    with true <-
           federate_outgoing?(group) == true ||
             {:ignore, "the group does not federate"},
         target when is_binary(target) <-
           adapter_utils().moderators_collection_ap_id(group) ||
             {:ignore, "the group does not publish its moderators"},
         {:ok, actor} <- ActivityPub.Actor.get_cached(pointer: subject),
         {:ok, moderator} <- ActivityPub.Actor.get_cached(pointer: opts[:moderator]) do
      params = %{actor: actor, object: moderator.ap_id, target: target}

      case verb do
        :add -> ActivityPub.add(params)
        :remove -> ActivityPub.remove(params)
      end
    end
  end

  # a local person joining or leaving a group hosted elsewhere, reached through `Bonfire.Social.maybe_federate/3` so the usual outgoing gates apply
  def ap_publish_activity(subject, verb, group) when verb in [:join, :leave] do
    with {:ok, actor} <- ActivityPub.Actor.get_cached(pointer: subject),
         {:ok, group_actor} <- ActivityPub.Actor.get_cached(pointer: group) do
      case verb do
        :join ->
          case invite_to_accept(subject, group, group_actor) do
            nil -> ActivityPub.join(%{actor: actor, object: group_actor})
            invite -> accept_received_invite(subject, actor, group, group_actor, invite)
          end

        :leave ->
          ActivityPub.leave(%{actor: actor, object: group_actor})
      end
    end
  end

  # TODO: other verbs like update
  def ap_publish_activity(subject, _verb, category) do
    category = repo().preload(category, [:character, :profile])

    with {:ok, subject_actor} <- ActivityPub.Actor.get_cached(pointer: subject) do
      # debug(message.activity.tags)

      recipients =
        [
          e(category, :parent_category, nil) || e(category, :tree, :parent, nil),
          # || category.also_known_as_id
          e(category, :also_known_as, nil)
        ]
        |> Enums.filter_empty([])
        |> ActivityPub.Actor.list_cached()
        |> Enum.map(& &1.ap_id)

      attrs = %{
        actor: subject_actor,
        # parent category
        context: List.first(recipients),
        object: format_actor(category),
        to: recipients,
        pointer: Types.uid(category)
      }

      ActivityPub.create(attrs)
    else
      e ->
        error(e, "Subject actor not found")
    end
  end

  # the software (nodeinfo name) that expects an `Accept` of its `Invite` rather than a `Join`
  @accept_invite_software ["mobilizon"]

  # the `Invite` the person was sent to the group, if their invitation still stands and the group's software expects an answer to that
  defp invite_to_accept(person, group, group_actor) do
    with %{id: invited_id} <-
           maybe_apply(Bonfire.Invite.Links.Invitations, :find, [person, group],
             fallback_return: nil
           ),
         %{name: software} when software in @accept_invite_software <-
           ActivityPub.Instances.software(group_actor.ap_id),
         {:ok, %{local: false, data: %{"type" => "Invite"}} = invite} <-
           ActivityPub.Object.get_cached(pointer: invited_id) do
      invite
    else
      _ -> nil
    end
  end

  # nothing answers an `Accept`, as they had been let in already, so the join waiting here is settled once it is sent
  defp accept_received_invite(person, actor, group, group_actor, %{data: data} = invite) do
    with {:ok, _} = sent <-
           ActivityPub.accept(%{
             actor: actor,
             object: invite,
             to: [ActivityPub.Object.get_ap_id(data["actor"]), group_actor.ap_id]
           }),
         {:ok, group} <- settle_join(person, group, true) do
      maybe_sync_remote_members(group, person)
      sent
    end
  end

  @doc """
  Receives a remote actor joining, following or leaving one of our groups.

  A `Follow` is ambiguous and nothing in the message settles it: Lemmy means "join" by it, Mobilizon means only "subscribe" and sends `Join` for the other. `follow_and_maybe_join_group/3` implements the reading, which is to do the act that was sent and add the other half only for an actor who held neither.

  `Join` means membership, and nothing is sent back as a `Follow`. The member is still made a follower HERE, unfederated, because the group's posts are delivered to its followers, whereas Mobilizon (which sends `Join` alone) delivers to its members collection. `Leave` drops membership and that follow with it, but keeps a follow they sent themselves, which is what lets someone keep reading a group after leaving it.

  An `invite_only` group refuses, and we answer nothing at all: a `Reject` would be more honest but it resets the sender's button and invites the same request again, and silence is what Mobilizon does too.

  ## A group as the object of an activity

  Receives a group that arrives as the OBJECT of an activity, e.g. a `Create{Group}`.

  That is the same thing as meeting its actor, with the same fields, policy flags and moderators, so it resolves through the actor path rather than mapping AS2 a second time. Mapping it here separately is what let the two drift: this clause used to pass the raw AS2 map through as `category:` with a hardcoded boundary, so a community that arrived this way had no name, no summary and none of its declared policy.
  """
  def ap_receive_activity(actor, %{data: %{"type" => type}} = activity, object)
      when type in ["Follow", "Join", "Leave"] do
    # the actor is resolved FIRST because the group is then fetched as them: `skip_boundary_check` has no business on an activity from a stranger, and a group they cannot see must be neither actable nor confirmed to exist by what comes back
    with {:ok, follower} <- adapter_utils().return_pointable(actor),
         {:ok, group} <- group_from_ap_object(object, follower) do
      # the acts stay gated for the same reason: it is what refuses a `Join` to an `invite_only` group, wherever it came from
      case type do
        "Follow" ->
          follow_and_maybe_join_group(follower, group)

        "Join" ->
          with {:ok, %{member: true}} = ok <- join_group(follower, group) do
            follow_as_member(follower, group)
            ok
          end

        "Leave" ->
          receive_leave(follower, group, activity, object)
      end
      |> link_membership_records(activity)
      |> maybe_accept_activity(type, group, activity)
    else
      # not a group hosted here: its members are its own instance's to decide, so only what its origin vouches for is copied
      {:cancel, _} = cancelled -> receive_mirror_membership(type, actor, object, cancelled)
      other -> other
    end
  end

  # An `Undo` of a `Join` of a group is a `Leave` of it. The activity is the `Undo` and its object the `Join` that is undone, so the group is the one that `Join` named.
  def ap_receive_activity(actor, %{data: %{"type" => "Undo"}} = activity, %{
        data: %{"type" => "Join", "object" => joined}
      }) do
    with group_ap_id when is_binary(group_ap_id) <- ActivityPub.Object.get_ap_id(joined),
         {:ok, group_object} <- ActivityPub.Actor.get_cached(ap_id: group_ap_id),
         {:ok, follower} <- adapter_utils().return_pointable(actor) do
      case group_from_ap_object(group_object, follower) do
        {:ok, group} ->
          receive_leave(follower, group, activity, group_object)

        {:cancel, _} = cancelled ->
          receive_mirror_membership("Leave", actor, group_object, cancelled)

        other ->
          other
      end
    else
      _ ->
        {:no_federation_module_match, "an Undo of a Join of something that is no group of ours"}
    end
  end

  # An invitation to a group hosted elsewhere, for each of our people it is addressed to by name: they are told, and may ask to join, which the group's own instance then decides on. Taken only from someone on that instance, which decides who there may invite (the rule Mobilizon has too).
  def ap_receive_activity(inviter, %{data: %{"type" => "Invite"} = data}, group_object) do
    with {:ok, %Category{} = group} <-
           adapter_utils().get_or_fetch_character_by_ap_id(
             ActivityPub.Object.get_ap_id(group_object)
           ),
         group = preload_group(group),
         true <- not local?(group) || {:cancel, "an invitation from elsewhere to a group of ours"},
         {:ok, inviter} <- adapter_utils().return_pointable(inviter),
         inviter = repo().maybe_preload(inviter, character: [:peered]),
         true <-
           same_origin?(inviter, group) ||
             {:cancel, "an invitation to a group from someone its instance does not vouch for"} do
      # what is returned is linked to the `Invite`, which is how it is found when they join (`received_invite/2`)
      maybe_apply(Bonfire.Invite.Links.Invitations, :local_invitees, [data], fallback_return: [])
      |> Enum.map(&record_invitation_from_elsewhere(inviter, &1, group))
      |> Enum.find({:ok, :skipped}, &match?({:ok, %{id: _}}, &1))
    else
      {:cancel, _} = cancelled -> cancelled
      other -> error(other, "could not take an invitation to a group")
    end
  end

  # The answer to an `Invite` we sent (by its id, or as Mobilizon's `Member` with that id: `object` is the `Invite` we hold), from the person it was sent to: accepting makes them a member, if they are still allowed to join.
  def ap_receive_activity(actor, %{data: %{"type" => type}} = activity, %{
        data: %{"type" => "Invite", "object" => group_ap_id} = invite
      })
      when type in ["Accept", "Reject"] do
    with {:ok, person} <- adapter_utils().return_pointable(actor),
         true <-
           ActivityPub.Object.get_ap_id(activity.data["actor"]) in List.wrap(invite["to"]) ||
             {:cancel, "an answer to an invitation from someone it was not sent to"},
         {:ok, group_object} <-
           ActivityPub.Actor.get_cached(ap_id: ActivityPub.Object.get_ap_id(group_ap_id)),
         {:ok, group} <- group_from_ap_object(group_object, person) do
      if type == "Accept" do
        with {:ok, %{member: true}} = ok <- join_group(person, group) do
          follow_as_member(person, group)
          link_membership_records(ok, activity)
        end
      else
        remove_invitation(person, group)
        {:ok, group}
      end
    end
  end

  # The `Accept` of a join to a group we mirror that is not one of ours (Mobilizon sends it to the group's members, with the `Member` as its object), and a moderator's `Update` of a member's role: applied when the origin vouches for the actor (the group itself, or a listed moderator on its host), and for the group the `Member` names, if we mirror it.
  def ap_receive_activity(actor, %{data: %{"type" => type}}, %{
        data: %{"type" => "Member", "actor" => member_actor, "object" => group_ap_id} = member
      })
      when type in ["Accept", "Update"] do
    with {:ok, group} <- mirrored_group_named(group_ap_id),
         true <-
           vouched_by_origin?(actor, group) ||
             error(
               actor,
               "refusing a change to the members of a mirror from an actor its origin does not vouch for"
             ),
         {:ok, person} <-
           adapter_utils().get_or_fetch_character_by_ap_id(
             ActivityPub.Object.get_ap_id(member_actor)
           ) do
      apply_member_role(group, person, member["role"])
    end
  end

  # Mobilizon's `Remove` of a member names the Member URL, which is served to the group's members only: read as one of ours who is a member there, and the person it names is taken out. The same authority as above. When none of ours is a member the URL cannot be read, and the next of ours accepted there copies the list again.
  def ap_receive_activity(
        actor,
        %{data: %{"type" => "Remove", "origin" => origin}},
        %{data: %{"type" => "Member", "id" => member_url}}
      ) do
    with {:ok, group} <- mirrored_group_named(origin),
         true <-
           vouched_by_origin?(actor, group) ||
             error(
               actor,
               "refusing a removal from the members of a mirror from an actor its origin does not vouch for"
             ),
         {:ok, member} <- fetch_member_as_one_of_ours(group, member_url),
         true <-
           ActivityPub.Object.get_ap_id(member["object"]) == ActivityPub.Object.get_ap_id(origin) ||
             error(member, "the Member named by a removal is not of the group that sent it"),
         {:ok, person} <-
           adapter_utils().get_character_by_ap_id(ActivityPub.Object.get_ap_id(member["actor"])) do
      remove_from_member_circles(group, person)
    else
      other ->
        warn(other, "could not apply a removal from the members of #{member_url}")
        other
    end
  end

  # A group hosted elsewhere answering a local person's `Join`. The answer settles what our mirror recorded while waiting: `Accept` makes them a member and clears the pending request, `Reject` drops either. Sends nothing back (`incoming: true`), since the group already knows.
  #
  # The answered `Join` may be someone else's (a group telling its members it admitted a person whose `Join` it sent them): that is applied to our copy of its members, if the origin vouches for the answer.
  def ap_receive_activity(
        group,
        %{data: %{"type" => type} = answer},
        %{data: %{"type" => "Join", "actor" => joiner_ap_id} = join}
      )
      when type in ["Accept", "Reject"] do
    # the answered `Join` is found by its id alone, so this is what stops a third party answering for a group the person asked to join: only the group, or a moderator it lists on its host, may
    # was `ActivityPub.Object.get_ap_id(join["object"]) == answering`, which refused a moderator's answer too
    with {:ok, mirror} <- mirrored_group_named(join["object"]),
         true <-
           vouched_by_origin?(group, mirror) ||
             rejection_from_origin_host?(type, answer, group, mirror) ||
             error(join, "refusing an answer to a Join from an actor it was not sent to"),
         {:ok, joiner} <-
           adapter_utils().get_or_fetch_character_by_ap_id(joiner_ap_id) do
      if match?({:ok, %{local: true}}, ActivityPub.Actor.get_cached(pointer: joiner)) do
        with {:ok, group} <- get(id(mirror), skip_boundary_check: true),
             {:ok, _} = settled <- settle_join(joiner, group, type == "Accept") do
          if type == "Accept", do: maybe_sync_remote_members(group, joiner)
          settled
        end
      else
        if type == "Accept",
          do: add_to_member_circles(mirror, joiner, "member"),
          else: remove_from_member_circles(mirror, joiner)
      end
    end
  end

  # Handles a change to who moderates a community, which arrives as an `Add` or `Remove` targeting the collection the community's `attributedTo` names.
  #
  # Applied as a MUTATION (the activity's `object` added to or removed from the moderators circle, with no collection read) when the origin vouches for it: the actor is the group itself, or a listed moderator on the group's host. Any other actor with standing (an account on the host, or a moderator listed on another host) only makes us re-read the collection, and what we then adopt is what the origin publishes rather than what the activity claimed. The re-syncs on creation, on every actor fetch and on a refused moderation action stay, so a delivery we missed is corrected.
  #
  # Commented out, as the mutation above is the path for an actor the origin vouches for:
  # # Applied as a RE-SYNC of that collection rather than as a mutation: idempotent, self-correcting after a delivery we missed, and what we end up asserting is what the origin publishes rather than what an activity claimed. Lemmy itself re-syncs its whole list on every fetch.
  #
  # Three things are verified first, and all matter. The community must DECLARE the targeted collection as its own, since a collection cannot say whose it is (all three we captured are a bare `OrderedCollection`), so the group's own `attributedTo` is the only link and an activity naming an unrelated community fails it. It must be a group we MIRROR: who moderates a group hosted here is for its own moderators to say, not for an activity to rewrite. And the actor must have authority over that community, because otherwise a stranger could make us re-fetch on demand even though the state we adopt is the origin's.
  #
  # The activity's `target` is only the pointer to that collection (its id, pinned to the group's own `attributedTo` by the first check): what is read is the group's own, never a list written into the activity, which `Incoming` leaves as it is when it is not a bare URL.
  def ap_receive_activity(actor, %{data: %{"type" => type} = data}, _object)
      when type in ["Add", "Remove"] do
    case group_declaring_collection(data, "narrower") do
      %Category{} = group -> receive_narrower_change(actor, type, group, data)
      nil -> receive_moderators_change(actor, data)
    end
  end

  def ap_receive_activity(creator, activity, %{data: %{"id" => ap_id, "type" => type}} = object)
      when is_binary(ap_id) and is_binary(type) do
    if type in ActivityPub.Config.supported_actor_types() do
      maybe_module(Bonfire.Federate.ActivityPub.Adapter).maybe_create_remote_actor(ap_id)
    else
      ap_receive_unrecognised(creator, activity, object)
    end
  end

  def ap_receive_activity(creator, activity, object),
    do: ap_receive_unrecognised(creator, activity, object)

  defp record_invitation_from_elsewhere(inviter, person, group) do
    invitations = maybe_module(Bonfire.Invite.Links.Invitations)

    cond do
      is_nil(invitations) or member?(person, group) ->
        {:ok, :skipped}

      existing = invitations.find(person, group) ->
        {:ok, existing}

      true ->
        repo().transact_with(fn ->
          with {:ok, _} <- grant_invitation(person, group),
               do: invitations.record(inviter, person, group)
        end)
    end
  end

  defp receive_leave(follower, group, activity, group_object) do
    with {:ok, _} = ok <- leave_group(follower, group) do
      if (follows = maybe_module(Bonfire.Social.Graph.Follows)) &&
           following?(follower, group) &&
           not sent_own_follow?(activity, group_object),
         do: follows.unfollow(follower, group, incoming: true)

      ok
    end
  end

  # What a group we only mirror hears of a person: their own `Leave` removes them, and a `Join` from someone on the group's host adds them to an open group (a moderated one waits for its moderator's `Accept`). Anything else stays refused as before. Applied to the circles directly, never through `join_group/3` or `leave_group/3`, so nothing is followed, pinned or sent.
  defp receive_mirror_membership("Leave", person, %{data: %{"id" => group_ap_id}}, cancelled) do
    with {:ok, group} <- mirrored_group_named(group_ap_id),
         {:ok, person} <- adapter_utils().return_pointable(person) do
      remove_from_member_circles(group, person)
    else
      _ -> cancelled
    end
  end

  defp receive_mirror_membership("Join", person, %{data: %{"id" => group_ap_id}}, cancelled) do
    with {:ok, group} <- mirrored_group_named(group_ap_id),
         {:ok, person} <- adapter_utils().return_pointable(person),
         true <- same_origin?(person, group) and join_mode(group) == "free" do
      add_to_member_circles(group, person, "member")
    else
      _ -> cancelled
    end
  end

  defp receive_mirror_membership(_type, _person, _group, cancelled), do: cancelled

  # A Member URL is the id of the `Join` that made the member, so one we were told of (we hold the `Join`) needs no fetch: a group may not serve it to us (a Bonfire group serves its public objects only), nor still hold it (Mobilizon removes the member before it says so)
  defp fetch_member_as_one_of_ours(group, member_url) do
    case ActivityPub.Object.get_cached(ap_id: member_url) do
      {:ok, %{data: %{"type" => "Join"} = join}} -> {:ok, join}
      _ -> fetch_member_url_as_one_of_ours(group, member_url)
    end
  end

  defp fetch_member_url_as_one_of_ours(group, member_url) do
    with {:ok, circle} <- members_circle(group),
         [one_of_ours | _] <- Bonfire.Boundaries.Circles.member_ids(circle, :local),
         {:ok, one_of_ours} <- ActivityPub.Actor.get_cached(pointer: one_of_ours) do
      ActivityPub.Federator.Fetcher.fetch_remote_object_from_id(member_url,
        skip_contain_origin_check: true,
        current_actor: {:ok, one_of_ours}
      )
    else
      [] -> {:error, :no_member_of_ours}
      other -> other
    end
  end

  # the group, if we mirror it: a group hosted here is never changed by what another instance says of its members
  defp mirrored_group_named(group_ap_id) do
    with ap_id when is_binary(ap_id) <- ActivityPub.Object.get_ap_id(group_ap_id),
         {:ok, %Category{} = group} <-
           adapter_utils().get_character_by_ap_id(ap_id),
         group = preload_group(group),
         false <- local?(group) do
      {:ok, group}
    else
      other -> {:error, {:not_a_mirrored_group, other}}
    end
  end

  @member_roles ~w(member moderator administrator creator)
  @moderator_roles ~w(moderator administrator creator)

  # a role Mobilizon gives to members (and the moderating ones also go in the moderators circle, which is where "moderator" is read from); any other (a pending or refused one) is not a member
  defp apply_member_role(group, person, role) when role in @member_roles,
    do: add_to_member_circles(group, person, role)

  defp apply_member_role(group, person, _role), do: remove_from_member_circles(group, person)

  defp add_to_member_circles(group, person, role) do
    with {:ok, circle} <- members_circle(group),
         {:ok, moderators} <- moderators_circle(group) do
      Bonfire.Boundaries.Circles.add_to_circles(person, circle, skip_boundary_check: true)

      if role in @moderator_roles do
        Bonfire.Boundaries.Circles.add_to_circles(person, moderators, skip_boundary_check: true)
        Bonfire.Boundaries.Scaffold.Groups.empower_moderators_circle(group)
      else
        Bonfire.Boundaries.Circles.remove_from_circles(person, [moderators],
          skip_boundary_check: true
        )
      end

      {:ok, group}
    end
  end

  defp remove_from_member_circles(group, person) do
    with {:ok, circle} <- members_circle(group),
         {:ok, moderators} <- moderators_circle(group) do
      Bonfire.Boundaries.Circles.remove_from_circles(person, [circle, moderators],
        skip_boundary_check: true
      )

      {:ok, group}
    end
  end

  @doc """
  A group hosted elsewhere answered a local person's `Follow`. Where following IS joining (Lemmy, PieFed, Mbin, NodeBB), the group never answers the `Join` sent alongside, so its answer to the `Follow` settles a pending join request too. Such a group's actor declares no `members` collection, which software that answers joins itself does (Mobilizon, Smithereen, Bonfire). Not `openness`: `Transformer.fix_openness/1` fills that in on storage for any actor stating `manuallyApprovesFollowers`. Does nothing without a pending join request, since following alone is not joining.
  """
  def follow_answered(follower, group, accepted?) do
    with {:ok, %{local: false, data: %{"type" => "Group"} = data}} <-
           ActivityPub.Actor.get_cached(pointer: group),
         false <- Map.has_key?(data, "members"),
         {:ok, group} <- get(id(group), skip_boundary_check: true),
         # an Accept settles only a join still waiting, where a Reject also takes back a membership the group had granted (a removed member)
         true <-
           not accepted? or
             requested?(
               follower,
               Bonfire.Boundaries.Verbs.get_id!(:join),
               group
             ) do
      settle_join(follower, group, accepted?)
    else
      _ -> nil
    end
  end

  # The group's answer settles what our mirror recorded while waiting: accepting makes them a member and clears the pending request, rejecting drops either. Sends nothing back (`incoming: true`), since the group already knows.
  # An `Accept` settles only a join still waiting here: the answered `Join` stays stored after they leave and is found by its id alone, so one arriving after they left or withdrew must not put them back. Someone an open group admitted at once is already a member with no request, so there is nothing for its instant `Accept` to settle.
  # The new membership state is pushed to the joiner's open pages showing the join pending (`tell_joiner_pages/3`), rather than waiting for their next page load.
  defp settle_join(joiner, group, true = _accepted?) do
    # for the record that tells them (`tell_joiner_they_joined/2`), which classifies the group as local or not
    group = preload_group(group)

    if requested?(joiner, Bonfire.Boundaries.Verbs.get_id!(:join), group) do
      # asked before they are in
      tell_joiner? = joiner_to_tell?(joiner, group)

      with {:ok, _} <- join_group(joiner, group, skip_boundary_check: true, incoming: true) do
        cancel_join_request(joiner, group)
        if tell_joiner?, do: tell_joiner_they_joined(joiner, group)
        tell_joiner_pages(joiner, group, true)
        {:ok, group}
      end
    else
      info(id(joiner), "no join waiting for this Accept, nothing to settle")
      {:ok, group}
    end
  end

  defp settle_join(joiner, group, false = _accepted?) do
    with {:ok, _} <- leave_group(joiner, group, incoming: true) do
      tell_joiner_pages(joiner, group, false)
      {:ok, group}
    end
  end

  # the joiner's open pages showing the join pending change when the answer arrives (`Requests.answered_topic/2`): each join button for the group, and the group's own page, whose `my_group_membership` the hero passes to its button and would otherwise put back on its next render
  defp tell_joiner_pages(joiner, group, member?) do
    if requests = maybe_module(Bonfire.Social.Requests),
      do:
        requests.broadcast_answered(
          joiner,
          group,
          Bonfire.Classify.Web.JoinButtonLive,
          %{my_membership: member?},
          [{{Bonfire.Classify.LiveHandler, :refresh_membership}, id(group)}]
        )
  end

  # The first of ours accepted into a group hosted elsewhere makes our copy of its member list (see `sync_remote_members/2`), when the group declares one and either our copy holds no remote member yet (so a read that failed is tried again at the next accepted join) or no other member of ours is in it (so a list that changed while nobody here was in the group is read again). Nothing is stored to decide this, and a group with more members than `[Bonfire.Classify.Categories, :remote_members_sync_max]` by its own count is left alone.
  defp maybe_sync_remote_members(group, joiner) do
    with {:ok, %{local: false, ap_id: group_ap_id, data: %{"members" => members} = data}}
         when is_binary(members) <-
           ActivityPub.Actor.get_cached(pointer: group),
         {:ok, %{local: true}} <- ActivityPub.Actor.get_cached(pointer: joiner),
         true <- within_remote_members_limit?(data["memberCount"]),
         {:ok, circle} <- members_circle(group),
         true <-
           not Bonfire.Boundaries.Circles.member_exists?(circle, :remote, except: [group]) or
             not Bonfire.Boundaries.Circles.member_exists?(circle, :local, except: [joiner]) do
      # read as the joiner (a group may serve its members to its members only), a page being ten members at most for Mobilizon, and handed back to `handle_remote_collection/2`
      max = remote_members_sync_max()

      ActivityPub.Federator.Workers.RemoteFetcherWorker.enqueue("fetch_collection", %{
        "id" => members,
        "collection_type" => "members",
        "owner" => group_ap_id,
        "user_id" => id(joiner),
        "fetch_collection_entries" => "none",
        "max_items" => max,
        "max_pages" => div(max, 10) + 2,
        "max_total" => max
      })

      # was `Bonfire.Classify.RemoteMembersSyncWorker.enqueue(group, joiner)`
    else
      _ -> :skip
    end
  end

  defp within_remote_members_limit?(count) when is_integer(count),
    do: count <= remote_members_sync_max()

  # a group stating no count is checked against the total its collection states, once that is read
  defp within_remote_members_limit?(_), do: true

  # set from the GROUP_REMOTE_MEMBERS_SYNC_MAX env var by `Bonfire.Classify.RuntimeConfig`
  defp remote_members_sync_max,
    do: Config.get([__MODULE__, :remote_members_sync_max], 150, :bonfire_classify)

  @doc """
  Copies the member list of a group hosted elsewhere into the members circle of its mirror: the `entries` of its `members` collection, which the fetch job read as one of ours who is a member there (a group may serve its members to its members only) and the adapter hands here, with the AP id of the group as `owner`. Returns `:ok` when it applied the list, even if it named nobody we could resolve.

  An item of the list is a person's id, or a `Member` that names the group, with a role: the roles of those who moderate (`moderator`, `administrator`, `creator`) also put the person in the mirror's moderators circle. Every person is added as they are, never through `join_group/3`, so nothing is followed, pinned or sent.

  It reconciles: a remote person in the circle whom the list does not name is removed, from both circles, but only when the list named somebody we could resolve (an origin that could not be read is no reason to empty the circle). Nobody of ours is removed.

  Nothing is read when the group's own count, or the list's total, is over `[Bonfire.Classify.Categories, :remote_members_sync_max]` (the former checked before queueing the job, the latter by the job).
  """
  def handle_remote_collection(%{type: "members", owner: group_ap_id}, entries) do
    # Moved to the generic fetch job (`RemoteFetcherWorker`, op `fetch_collection`), which reads the collection as the joiner, signed, skipping it when its total is over the limit, and hands the items here through the adapter. What was here:
    # max = remote_members_sync_max()
    #
    # with {:ok, group} <- get(group_id, skip_boundary_check: true),
    #      {:ok, %{ap_id: group_ap_id, data: %{"members" => members_url}}} <-
    #        ActivityPub.Actor.get_cached(pointer: group),
    #      {:ok, joiner_actor} <- ActivityPub.Actor.get_cached(pointer: joiner_id),
    #      {:ok, circle} <- members_circle(group),
    #      {:ok, moderators} <- moderators_circle(group),
    #      as_joiner = [current_actor: {:ok, joiner_actor}],
    #      {:ok, root} <-
    #        ActivityPub.Federator.Fetcher.fetch_remote_object_from_id(
    #          members_url,
    #          [skip_contain_origin_check: true] ++ as_joiner
    #        ),
    #      :ok <- check_members_total(root["totalItems"], max),
    #      {:ok, entries} <-
    #        ActivityPub.Federator.Fetcher.fetch_collection(
    #          root,
    #          [mode: true, fetch_collection_entries: :none, max_items: max, max_pages: max] ++
    #            as_joiner
    #        ) do
    with {:ok, group} <- mirrored_group_named(group_ap_id),
         {:ok, circle} <- members_circle(group),
         {:ok, moderators} <- moderators_circle(group) do
      people =
        entries
        |> Enum.flat_map(&member_entry(&1, group_ap_id))
        |> Enum.flat_map(fn {ap_id, role} ->
          case adapter_utils().get_or_fetch_character_by_ap_id(ap_id) do
            {:ok, person} ->
              [{person, role}]

            other ->
              warn(other, "skipping a member we could not resolve: #{ap_id}")
              []
          end
        end)

      Enum.each(people, fn {person, role} ->
        Bonfire.Boundaries.Circles.add_to_circles(person, circle, skip_boundary_check: true)

        if role in @moderator_roles do
          Bonfire.Boundaries.Circles.add_to_circles(person, moderators, skip_boundary_check: true)
          Bonfire.Boundaries.Scaffold.Groups.empower_moderators_circle(group)
        end
      end)

      if people != [] do
        stale =
          Bonfire.Boundaries.Circles.member_ids(circle, :remote,
            except: [group | Enum.map(people, &id(elem(&1, 0)))]
          )

        if stale != [],
          do:
            Bonfire.Boundaries.Circles.remove_from_circles(stale, [circle, moderators],
              skip_boundary_check: true
            )
      end

      :ok
    end
  end

  # The moderators of a mirrored group, fetched by the generic fetch job: the people the origin lists, applied as `sync_remote_moderators/3` applies what it reads inline (it takes the items as they are)
  def handle_remote_collection(%{type: "moderators", owner: group_ap_id}, items) do
    with {:ok, group} <- mirrored_group_named(group_ap_id),
         {:ok, _moderators} <- sync_remote_moderators(group, items) do
      :ok
    end
  end

  # The topics and subgroups of a mirrored group, fetched by the generic fetch job: each one listed is mirrored as any actor is, and filed under the group it names as its own `broader` (`remote_parent/2`), as `sync_remote_children/2` has them fetched. One that can't be resolved is skipped
  def handle_remote_collection(%{type: "narrower", owner: group_ap_id}, items) do
    with {:ok, group} <- mirrored_group_named(group_ap_id) do
      # as many as the instance takes of any collection (`queued_children/1`), and the interval of the sync taken now that it was read
      queued = queued_children(items)
      mark_remote_children_synced(group, queued)

      for topic_ap_id <- queued do
        case adapter_utils().get_or_fetch_character_by_ap_id(topic_ap_id) do
          {:ok, _topic} -> :ok
          other -> warn(other, "skipping a topic we could not resolve: #{topic_ap_id}")
        end
      end

      :ok
    end
  end

  # Moved to the fetch job (`max_total`):
  # defp check_members_total(total, max) when is_integer(total) and total > max,
  #   do: {:cancel, "more members than the limit for copying them"}
  #
  # defp check_members_total(_total, _max), do: :ok

  # An item of a members collection is a person's id, or a `Member` (Mobilizon's), which counts when it names this group and a role of someone who belongs to it
  defp member_entry(%{"type" => "Member", "role" => role} = member, group_ap_id)
       when role in @member_roles do
    if ActivityPub.Object.get_ap_id(member["object"]) == group_ap_id,
      do: [{ActivityPub.Object.get_ap_id(member["actor"]), role}],
      else: []
  end

  defp member_entry(%{"type" => "Member"}, _group_ap_id), do: []

  defp member_entry(person, _group_ap_id) do
    case ActivityPub.Object.get_ap_id(person) do
      ap_id when is_binary(ap_id) -> [{ap_id, "member"}]
      _ -> []
    end
  end

  # Only for an act that actually completed. A `Join` that became a REQUEST is answered later by the moderator's decision (`accept_join_request/3`), and an `invite_only` refusal is answered not at all: `Reject` would be more honest but it resets the sender's button and invites the same request again, and silence is what Mobilizon does. `Leave` needs no reply.
  defp maybe_accept_activity({:ok, result} = ok, type, group, activity) do
    completed? =
      case type do
        "Follow" -> e(result, :following, false)
        "Join" -> e(result, :member, false)
        _ -> false
      end

    # was `if completed?, do: Bonfire.Federate.ActivityPub.Outgoing.send_accept(group, activity)`, which answered a `Join` to the joiner alone
    if completed? do
      if type == "Join",
        do: send_join_accept(group, activity),
        else: maybe_module(Bonfire.Federate.ActivityPub.Outgoing).send_accept(group, activity)
    end

    ok
  end

  defp maybe_accept_activity(other, _type, _group, _activity), do: other

  # Ties the records this activity created back to it, the same link `link_ap_object/3` already makes for incoming OBJECTS and has never made for memberships.
  #
  # It is what lets an `Undo` mean "remove what this activity created" rather than re-deriving a follow from actor plus object and then guessing whether the membership came with it. That guess is unanswerable in general: for Lemmy a `Follow` IS joining, for Mobilizon it is only subscribing, and the same `Undo{Follow}` has to mean opposite things to each. Linked, there is nothing to guess.
  #
  # **Best effort, deliberately.** The act has already happened by the time this runs, so a failed link must not fail it, and `Undo` must not depend on the link existing: every follow made before this, and any whose link did not get written, has none. What a missing link costs is precision, and `Undo` falls back to re-deriving the follow and leaving membership alone, which is the conservative half of the guess and matches what happened before any of this.
  defp link_membership_records({:ok, %{encircle_id: encircle_id}} = ok, activity)
       when is_binary(encircle_id) do
    maybe_module(Bonfire.Federate.ActivityPub.Incoming).link_ap_object(activity, encircle_id,
      local?: false
    )

    ok
  rescue
    e ->
      # never fail an accepted membership over its bookkeeping
      error(e, "could not link the membership to the activity that created it")
      ok
  end

  defp link_membership_records(other, _activity), do: other

  # only a LOCAL group: somebody joining a group hosted elsewhere is that instance's business (our mirror learns the outcome from the group's own answer, and an `Accept` in its name is not ours to send), and an object with no pointer here is not ours to act on
  defp group_from_ap_object(%{pointer_id: pointer_id}, follower) when is_binary(pointer_id) do
    with {:ok, group} <-
           maybe_fetch(pointer_id, current_user: follower, verbs: {:any, [:see, :read, :request]}),
         group = preload_group(group) do
      # a refusal a retry won't change, so the delivery job is cancelled rather than retried
      # was `Bonfire.Social.is_local?(repo().maybe_preload(group, character: [:peered]))`, which preloaded inside the call: the group is preloaded where it is fetched, above
      if local?(group),
        do: {:ok, group},
        else: {:cancel, "not a group hosted here, so not ours to act on"}
    end
  end

  # a refusal a retry won't change either, so cancelled rather than retried
  defp group_from_ap_object(_object, _follower), do: {:cancel, "no local group to act on"}

  defp receive_moderators_change(actor, %{"type" => type} = data) do
    with {:ok, group} <- moderated_group_for_collection(data),
         true <-
           may_trigger_resync?(actor, group) ||
             error(actor, "refusing a moderator change from an actor with no standing here") do
      if vouched_by_origin?(actor, group) and apply_moderator_mutation(type, group, data) do
        {:ok, group}
      else
        with {:ok, moderators} <-
               sync_remote_moderators(
                 group,
                 adapter_utils().collection_target_id(data)
               ) do
          info(fn -> length(moderators) end, "re-synced the moderators of a mirrored group")
          {:ok, group}
        end
      end
    end
  end

  # A group that declares no moderators (Mobilizon) has none to vouch for a Reject of a pending join. One from an account on its host, attributed to it, is taken, since at worst it clears a request. Only a Reject: an Accept admits, so it still needs the origin to vouch
  defp rejection_from_origin_host?("Reject", %{"attributedTo" => attributed_to}, actor, mirror),
    do:
      same_origin?(actor, mirror) and
        ActivityPub.Object.get_ap_id(attributed_to) == URIs.canonical_url(mirror)

  defp rejection_from_origin_host?(_type, _answer, _actor, _mirror), do: false

  # The origin vouches for a change sent by the group itself, or by one of its listed moderators on its own host. An account on the host that is not listed is not enough.
  defp vouched_by_origin?(actor, group),
    do:
      uid(actor) == uid(group) or
        (same_origin?(actor, group) and listed_moderator?(actor, group))

  # Adds (an `Add`, fetching a person we do not know) or removes (a `Remove`, looking up only) the activity's `object` in the moderators circle. False when it could not be applied, so the caller re-syncs instead.
  defp apply_moderator_mutation(type, group, %{"object" => object}) do
    ap_id = if is_map(object), do: object["id"], else: object

    with true <- is_binary(ap_id),
         {:ok, circle} <- moderators_circle(group) do
      case type do
        "Add" ->
          case adapter_utils().get_or_fetch_character_by_ap_id(ap_id) do
            {:ok, character} ->
              Bonfire.Boundaries.Circles.add_to_circles(character, circle,
                skip_boundary_check: true
              )

              Bonfire.Boundaries.Scaffold.Groups.empower_moderators_circle(group)
              true

            other ->
              warn(other, "could not resolve the moderator an Add names: #{ap_id}")
              false
          end

        "Remove" ->
          case adapter_utils().get_character_by_ap_id(ap_id) do
            {:ok, character} ->
              Bonfire.Boundaries.Circles.remove_from_circles(character, circle,
                skip_boundary_check: true
              )

            # not known here, so not a moderator here
            _ ->
              nil
          end

          true
      end
    else
      _ -> false
    end
  end

  defp apply_moderator_mutation(_type, _group, _data), do: false

  defp ap_receive_unrecognised(creator, _activity, object) do
    attrs = %{
      # TODO: boundaries
      boundary: "public_remote",
      # to_circles: "public",
      # TODO: map the fields
      category: e(object, :data, nil)
    }

    create(creator, attrs, false)
  end

  @doc """
  The local categories that the `Category` items in an incoming object's `tag` point at (FEP-9b2b), matched by their AP id.

  Only items of type `Category` are read. A `Hashtag`, a `Mention` and the like are other readers' business. An `id` that names no local category matches nothing, which includes every remote one.

  An item that no local category matches, and that has a `name`, becomes a new local topic when the creator is local. A remote creator makes none here. The `id` of such an item is not kept.

  ## Examples

      iex> Bonfire.Classify.Categories.ap_receive_category_tags(nil, nil)
      []

      iex> Bonfire.Classify.Categories.ap_receive_category_tags([%{"type" => "Hashtag", "name" => "#jazz"}], nil)
      []
  """
  def ap_receive_category_tags(tags, creator, opts \\ []) do
    for %{"type" => "Category"} = item <- List.wrap(tags),
        %Category{} = category <-
          List.wrap(
            local_category_by_item(item) || maybe_create_local_category(item, creator, opts)
          ) do
      category
    end
    |> Enums.uniq_by_id()
  end

  defp maybe_create_local_category(item, creator, opts) do
    if opts[:username_suffix] || opts[:label_schemes],
      do: maybe_create_named_category(item, creator, opts),
      else: maybe_create_local_topic(item, creator)
  end

  # as a topic or a label (by its scheme), with the caller's suffix on its username, through `get_or_create_topic/3` (so found again by that username, the instance moderators administering it, a local poster its creator)
  defp maybe_create_named_category(%{"name" => name} = item, creator, opts)
       when is_binary(name) do
    name = String.trim(name)

    if name != "" and ap_local?(creator) do
      label? = label_scheme?(item, opts[:label_schemes])

      case get_or_create_topic(
             %{
               name: name,
               username: clean_username(name) <> (opts[:username_suffix] || "")
             }
             |> Enums.maybe_put(:type, if(label?, do: :label))
             |> Enums.maybe_put(:parent_category, if(label?, do: opts[:label_parent])),
             creator,
             skip_parent_create_check: label? and opts[:skip_parent_create_check] == true
           ) do
        {:ok, category} ->
          category

        other ->
          error(other, "Could not make the category #{name}")
          nil
      end
    end
  end

  defp maybe_create_named_category(_item, _creator, _opts), do: nil

  defp label_scheme?(%{"inScheme" => scheme}, schemes)
       when is_binary(scheme) and is_list(schemes),
       do: Enum.any?(schemes, &String.ends_with?(scheme, &1))

  defp label_scheme?(_item, _schemes), do: false

  defp local_category_by_item(%{"id" => iri}) when is_binary(iri),
    do: local_category_by_ap_id(iri)

  defp local_category_by_item(_item), do: nil

  # Made by the local creator, who is the actor the object is attributed to: they administer it, so may tag it, and, as with any topic they make, follow it and have it pinned to their sidebar. It has no parent, so its boundary is the one `init_boundaries` gives a top-level topic.
  defp maybe_create_local_topic(%{"name" => name}, creator) when is_binary(name) do
    name = String.trim(name)

    if name != "" and ap_local?(creator) do
      existing_local_topic(name) || create_local_topic(creator, name)
    end
  end

  defp maybe_create_local_topic(_item, _creator), do: nil

  # A topic that an earlier post of the same category made. Its username is what the name gives (a later one with the same name would get `name2`, `name3`...), so that username is looked up before another topic is made. Only a topic counts, as a user or a group can hold the username too.
  # (or a label, when that is the type wanted)
  defp existing_local_topic(name, type \\ :topic) do
    case get(clean_username(name), skip_boundary_check: true) do
      {:ok, %Category{type: ^type} = topic} -> topic
      _ -> nil
    end
  end

  defp create_local_topic(creator, name) do
    case create(creator, %{type: :topic, name: name}) do
      {:ok, %Category{} = category} ->
        # nobody set it up by hand, so the instance's moderators administer it, as its creator does: their `:moderate` on the instance does not reach objects
        # Bonfire.Boundaries.Controlleds.grant_role(
        #   Bonfire.Boundaries.Scaffold.Instance.mod_circle(),
        #   category,
        #   :administer,
        #   current_user: creator,
        #   scope: category
        # )
        grant_instance_mods_administer(category, creator)

        category

      other ->
        warn(other, "could not create a local topic for an incoming Category tag")
        nil
    end
  end

  # nobody set it up by hand, so the instance's moderators administer it: their `:moderate` on the instance does not reach objects
  defp grant_instance_mods_administer(category, caretaker) do
    Bonfire.Boundaries.Controlleds.grant_role(
      Bonfire.Boundaries.Scaffold.Instance.mod_circle(),
      category,
      :administer,
      current_user: caretaker,
      skip_boundary_check: true,
      scope: category
    )
  end

  # @doc """
  # The local mirror of a category defined elsewhere, found by `iri`, the IRI that names it (eg. a value of the FEP-8a8e vocabulary, `https://w3id.org/fep/8a8e/category#MUSIC`), and made as a remote topic the first time it is needed. `attrs` gives its `name` and `username`, as a remote category gets no generated username.
  #
  # `creator` is recorded as who it came from (eg. the author of the first event to name it) but does not administer it; the instance's moderators do. Local users may follow it; remote ones follow the category at its origin, not this copy.
  # """
  # def get_or_create_mirror(iri, attrs, creator \\ nil) when is_binary(iri) do
  #   with {:ok, %{id: id}} <-
  #          maybe_apply(Bonfire.Federate.ActivityPub.Peered, :get_by_uri, [iri],
  #            fallback_return: {:error, :not_found}
  #          ),
  #        {:ok, %Category{} = category} <- get(id, skip_boundary_check: true) do
  #     {:ok, category}
  #   else
  #     _ -> create_mirror(iri, attrs, creator)
  #   end
  # end
  #
  # defp create_mirror(iri, attrs, creator) do
  #   with {:ok, %Category{} = category} <-
  #          create(creator, Map.put(attrs, :type, :topic), false),
  #        {:ok, _} <-
  #          maybe_apply(Bonfire.Federate.ActivityPub.Peered, :save_canonical_uri, [category, iri],
  #            fallback_return: {:error, :no_federation}
  #          ) do
  #     grant_instance_mods_administer(category, nil)
  #     {:ok, category}
  #   else
  #     other -> error(other, "could not make a mirror of #{iri}")
  #   end
  # end
  # replaced: a value of a shared vocabulary (eg. FEP-8a8e's `MUSIC`) is used by this instance's own events too, so it is a local topic, not a mirror of something remote

  @doc """
  The local topic with the username `attrs[:username]`, made the first time it is needed, with `attrs`'s `name`: for a value of a shared vocabulary that objects are classified by (eg. `music_events` for FEP-8a8e's `MUSIC`), which this instance's own objects use as remote ones do.

  A local `creator` (eg. the poster of the first event to name it) is its creator, who administers, follows and pins it as with any topic they make; with a remote one (or none) it has no creator. Either way the instance's moderators administer it.

  `attrs[:parent_category]` may be a function, called only if the topic is made, so a parent that is itself made on demand is made only then.

  `opts` go to `create/3`: `skip_parent_create_check: true` is for a parent the calling code supplies itself, which the creator needs no `:create` on.

  A topic reserved with `reserve_topics/2` is brought back rather than made, with its parent if that was reserved too, and keeps the creator it had (none).
  """
  def get_or_create_topic(%{username: username} = attrs, creator \\ nil, opts \\ [])
      when is_binary(username) do
    # a topic, or a label when `attrs[:type]` says so
    type = attrs[:type] || :topic

    with nil <- existing_local_topic(username, type),
         {:error, _} <- revive_reserved_topic(username, type) do
      create_topic(attrs, creator, opts)
    else
      %Category{} = topic ->
        {:ok, topic}

      # reserved with no parent: put under the one it is made with now
      {:ok, %Category{} = revived} ->
        {:ok, maybe_put_under(revived, attrs[:parent_category])}
    end
  end

  # a topic with no parent put under `parent` (or what a function gives), as `create/2` would have
  defp maybe_put_under(topic, parent) when is_function(parent, 0),
    do: maybe_put_under(topic, parent.())

  defp maybe_put_under(%Category{} = topic, %Category{} = parent) do
    topic = repo().preload(topic, :tree)
    parent = repo().preload(parent, :tree)

    # if is_nil(e(topic, :tree, :parent_id, nil)) and e(parent, :tree, nil) do
    #   with {:ok, tree} <-
    #          (topic.tree || %Bonfire.Classify.Tree{id: topic.id})
    #          # its custodian is the one it has, else the parent, as `Tree.put_tree/3` makes it when it has no creator
    #          |> Bonfire.Classify.Tree.changeset(%{
    #            parent: parent,
    #            custodian_id: e(topic, :tree, :custodian_id, nil) || parent.id
    #          })
    #          |> repo().insert_or_update() do
    #     %{topic | tree: tree}
    #   else
    #     e ->
    #       error(e, "could not put the topic under its parent")
    #       topic
    #   end
    # else
    #   topic
    # end
    # its tree row replaced rather than updated, as for a mirror, since the parent's children counts are kept by insert and delete triggers
    if is_nil(e(topic, :tree, :parent_id, nil)) and e(parent, :tree, nil),
      do: maybe_file_under(topic, parent),
      else: topic
  end

  defp maybe_put_under(topic, _no_parent), do: topic

  @doc """
  Reserves the usernames of topics that are made only when first needed (eg. the topics of a vocabulary's values, `music_events`), so nobody else takes them meanwhile: each is made, with `attrs`'s `name` and `username` and the instance moderators administering it, then archived, which keeps its username, profile and grants (`get_or_create_topic/2` brings it back, and puts it under the parent it is given then). With no parent: archiving a parent would delete its children's tree rows (the tree's `parent_id` is a strong pointer to the parent's row). A username already held (by anything, live or archived) is skipped, so it can run again.
  """
  def reserve_topics(topics_attrs) when is_list(topics_attrs) do
    for attrs <- topics_attrs, {:ok, topic} <- [reserve_topic(attrs)], do: topic
  end

  defp reserve_topic(%{username: username} = attrs) do
    if username_held?(username) do
      :skip
    else
      # made and archived together: a failure in between would leave it live, and holding the username, so never reserved
      repo().transact_with(fn ->
        with {:ok, topic} <- create_topic(attrs, nil),
             {:ok, _} <- soft_delete(topic, current_user: nil) do
          {:ok, topic}
        end
      end)
    end
  end

  # by a character of anything, live or archived
  defp username_held?(username) do
    from(c in Bonfire.Data.Identity.Character, where: c.username == ^username, select: 1)
    |> repo().exists?()
  end

  # a reserved (archived) topic with this username, brought back
  # as the type it was reserved as (archiving deleted the row that held it)
  defp revive_reserved_topic(username, type) do
    with {:ok, %{id: id}} <- get_archived(username),
         {:ok, _} <-
           Bonfire.Common.Repo.Delete.restore_soft_deleted({Category, id}, %{type: type}) do
      get(id, skip_boundary_check: true)
    end
  end

  # a local creator is its creator; with a remote one (or none) it has none. A `parent_category` given as a function is called only now
  defp create_topic(attrs, creator, opts \\ []) do
    creator =
      if creator && ap_local?(creator), do: creator

    attrs =
      case attrs do
        %{parent_category: fun} when is_function(fun, 0) ->
          Enums.maybe_put(Map.delete(attrs, :parent_category), :parent_category, fun.())

        _ ->
          attrs
      end

    # with {:ok, %Category{} = topic} <- create(creator, Map.put(attrs, :type, :topic)) do
    with {:ok, %Category{} = topic} <- create(creator, Map.put_new(attrs, :type, :topic), opts) do
      grant_instance_mods_administer(topic, creator)
      {:ok, topic}
    end
  end

  # The local category an AP id names, or nil for anything else: a remote IRI, a local one that matches nothing, one that is not a category.
  defp local_category_by_ap_id(iri) do
    case adapter_utils().get_local_character_by_ap_id(iri) do
      {:ok, %Category{} = category} -> category
      %Category{} = category -> category
      _ -> nil
    end
  end

  # The group that DECLARES this collection, among the actors the activity names. A collection does not say whose it is, so the declaration is the only link, and checking it is what stops an attacker pointing an `Add` at a community they have nothing to do with.
  # It must also actually be a group: a `Person` can have an `attributedTo` too, and that is not a moderator list.
  defp moderated_group_for_collection(data) do
    case adapter_utils().collection_target_id(data) do
      target when is_binary(target) ->
        adapter_utils().collection_owner_candidates(data)
        |> Enum.find_value(fn candidate ->
          with {:ok, %{data: %{"attributedTo" => ^target}}} <-
                 ActivityPub.Actor.get_cached(ap_id: candidate),
               {:ok, %Bonfire.Classify.Category{} = found} <-
                 adapter_utils().get_character_by_ap_id(candidate),
               # nil for one hosted here, which falls to the error below
               %Bonfire.Classify.Category{} = group <- mirrored_group_of(found) do
            {:ok, group}
          else
            _ -> nil
          end
        end) ||
          error(target, "no group we mirror declares this collection as its moderators")

      _ ->
        error(data, "a moderator change has to name the collection it changes")
    end
  end

  # The category, local or mirrored, among those an activity is addressed to, whose actor declares the activity's `target` as its `property` collection. Read from the actors we hold, never fetched, as `Incoming` routes by it
  defp group_declaring_collection(data, property) do
    with target when is_binary(target) <-
           adapter_utils().collection_target_id(data) do
      adapter_utils().collection_owner_candidates(data)
      |> Enum.find_value(fn candidate ->
        with {:ok, %{data: %{^property => ^target}}} <-
               ActivityPub.Actor.get_cached(ap_id: candidate),
             {:ok, %Category{} = found} <-
               adapter_utils().get_character_by_ap_id(candidate) do
          found
        else
          _ -> nil
        end
      end)
    else
      _ -> nil
    end
  end

  # A topic made in a group we mirror, sent by the group's host as an `Add` to its `narrower` collection (`ap_publish_activity/4`). A topic we don't hold is fetched before this is reached (`Incoming` fetches an activity's object), and filed in the group when it names that group as its `broader`, as any mirror is (`remote_parent/2`). One we held already but not in this group (eg. mirrored before it was in the group) is fetched again here, which files it by the same rule, but only for an actor with standing in the group (`may_trigger_resync?/2`), since that makes us fetch. Our own groups are filed into here already, so an `Add` to one of theirs changes nothing.
  defp receive_narrower_change(actor, "Add", group, data) do
    with %Category{} = group <-
           mirrored_group_of(group) ||
             {:ignore, "a topic added to one of our groups is filed here already"},
         true <-
           may_trigger_resync?(actor, group) ||
             error(actor, "refusing a topic added to a group by an actor with no standing there"),
         topic_ap_id when is_binary(topic_ap_id) <- ActivityPub.Utils.ap_id(data["object"]),
         {:ok, %Category{} = topic} <-
           adapter_utils().get_or_fetch_character_by_ap_id(topic_ap_id),
         topic = repo().maybe_preload(topic, :tree) do
      {:ok, maybe_refetch_unfiled(topic, group, topic_ap_id)}
    end
  end

  # TODO: a `Remove` from `narrower` is ignored because nothing sends one yet. When something does, it should unfile the topic from the group, for the actor the origin vouches for (the same standing check as for a moderator change: `vouched_by_origin?/2`)
  defp receive_narrower_change(_actor, _type, _group, _data),
    do: {:ignore, "a topic taken out of a group elsewhere is left where it is"}

  # `topic` has `:tree` preloaded by the caller where it binds it
  defp maybe_refetch_unfiled(topic, group, topic_ap_id) do
    # was `e(repo().maybe_preload(topic, :tree), :tree, :parent_id, nil) == id(group)`, which preloaded inside the call
    if e(topic, :tree, :parent_id, nil) == id(group) do
      topic
    else
      with {:ok, _} <- ActivityPub.Actor.update_actor(topic_ap_id, nil, true),
           {:ok, refetched} <- get(id(topic), skip_boundary_check: true) do
        refetched
      else
        _ -> topic
      end
    end
  end

  def indexing_object_format(%{id: _} = obj) do
    # |> IO.inspect
    obj =
      repo().maybe_preload(
        obj,
        [:profile, :tag, :parent_category, character: [:peered]],
        false
      )

    %{
      "id" => obj.id,
      "index_type" => e(obj, :facet, nil) || Types.module_to_str(Category),
      "prefix" => e(obj, :prefix, nil) || e(obj, :tag, :prefix, "+"),
      "parent" => indexing_object_format_parent(Map.get(obj, :parent_category)),
      "profile" => Bonfire.Me.Profiles.indexing_object_format(obj.profile),
      "character" => Bonfire.Me.Characters.indexing_object_format(obj.character)
    }

    # |> IO.inspect
  end

  def indexing_object_format(_), do: nil

  def indexing_object_format_parent(%{id: _} = obj) do
    # |> IO.inspect
    obj =
      repo().maybe_preload(
        obj,
        [:profile, :parent_category],
        false
      )

    %{
      "id" => obj.id,
      "index_type" => e(obj, :facet, nil) || Types.module_to_str(Category),
      "parent" => indexing_object_format_parent(Map.get(obj, :parent_category)),
      "name" => indexing_object_format_name(obj)
    }

    # |> IO.inspect
  end

  def indexing_object_format_parent(_), do: nil

  def indexing_object_format_name(object), do: e(object, :profile, :name, nil)
end
