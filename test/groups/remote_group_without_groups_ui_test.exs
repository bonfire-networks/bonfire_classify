# Only where neither the groups nor the topics UI is installed, as in the social flavour: with either, a group has its own pages, which are tested in `bonfire_ui_groups` and `bonfire_ui_topics`. `module_exists?` rather than `extension_enabled?`, as the router uses it to decide whether to add the fallback pages these tests open
if Bonfire.Common.Extend.extension_enabled?(:bonfire_classify) and
     not Bonfire.Common.Extend.module_exists?(Bonfire.UI.Groups) and
     not Bonfire.Common.Extend.module_exists?(Bonfire.UI.Topics) do
  defmodule Bonfire.Classify.RemoteGroupWithoutGroupsUITest do
    @moduledoc """
    A group hosted elsewhere (a Lemmy community), on an instance with no groups or topics UI: someone here can find it, follow it, and see what it announces.
    """
    use Bonfire.Classify.ConnCase, async: false
    use Bonfire.Common.Utils
    use Bonfire.Common.Repo

    import PhoenixTest
    import Tesla.Mock

    alias Bonfire.Federate.ActivityPub.Simulate, as: APSimulate
    alias Bonfire.Social.Graph.Follows

    @community "https://lemmy.local/c/technology"
    @handle "technology@lemmy.local"
    @post_title "DDR5 scalper bots now outnumber RAM shoppers 10 to 1"

    setup do
      Process.put(:federating, true)

      announce = fixture("announce_create_page_text.json")
      post = announce["object"]["object"]

      served = %{
        @community => fixture("community_actor.json"),
        "#{@community}/moderators" => fixture("moderators_collection.json"),
        post["id"] => post,
        post["attributedTo"] => person(post["attributedTo"]),
        "https://lemmy.local/u/MinutePhrase" => person("https://lemmy.local/u/MinutePhrase")
      }

      # `mock_global`, since the search looks the group up in the LiveView's own async task
      mock_global(fn
        %{method: :get, url: "https://lemmy.local/.well-known/webfinger" <> _} ->
          json(APSimulate.webfingered("technology", @community))

        %{method: :get, url: url} ->
          case served[url] do
            nil -> %Tesla.Env{status: 404, body: ""}
            body -> json(body)
          end

        %{method: :post} ->
          %Tesla.Env{status: 202, body: ""}
      end)

      account = fake_account!()
      me = fake_user!(account)

      {:ok, conn: conn(user: me, account: account), me: me, announce: announce}
    end

    # not every flavour without the groups UI has search
    if Bonfire.Common.Extend.extension_enabled?(:bonfire_search) do
      test "searching for its handle finds it, and the result opens its page", %{conn: conn} do
        conn
        |> visit("/search?s=!#{@handle}")
        |> wait_async()
        |> click_link("[data-role=search_group_hit]", "Technology")
        |> wait_async()
        |> assert_has("[data-id=follow]", text: "Follow")
        |> assert_has("[data-id=profile_hero]", text: "Technology")
      end
    end

    test "following it from its page shows the follow as requested until the group accepts", %{
      conn: conn,
      me: me
    } do
      group = mirror!()

      conn
      |> visit(path(group))
      |> wait_async()
      |> click_button("[data-id=follow]", "Follow")
      |> wait_async()
      |> assert_has("[data-id=unfollow]", text: "Requested")

      refute Follows.following?(me, group), "control: the group has not answered"
      assert Bonfire.Social.Requests.requested?(me, :follow, group)
    end

    test "once the group accepts, its page shows that they follow it", %{conn: conn, me: me} do
      group = mirror!()
      follow_accepted!(me, group)

      conn
      |> visit(path(group))
      |> wait_async()
      |> assert_has("[data-id=unfollow]", text: "Following")
    end

    test "a post it announces shows on its page", %{conn: conn, me: me, announce: announce} do
      group = mirror!()
      follow_accepted!(me, group)
      receive!(announce)

      conn
      |> visit(path(group))
      |> wait_async()
      |> assert_has("article", text: @post_title)
    end

    test "a post it announces shows in its follower's feed, and not in someone else's", %{
      conn: conn,
      me: me,
      announce: announce
    } do
      group = mirror!()
      follow_accepted!(me, group)
      receive!(announce)

      conn
      |> visit("/feed/my")
      |> wait_async()
      |> assert_has("article", text: @post_title)

      other_account = fake_account!()

      conn(user: fake_user!(other_account), account: other_account)
      |> visit("/feed/my")
      |> wait_async()
      |> refute_has("article", text: @post_title)
    end

    defp mirror! do
      assert {:ok, group} =
               Bonfire.Federate.ActivityPub.Adapter.maybe_create_remote_actor(%{
                 "id" => @community
               })

      assert %Bonfire.Classify.Category{} = group
      repo().maybe_preload(group, [:profile, character: [:peered]])
    end

    # follows the group, then receives its `Accept`, as Lemmy sends one for every follow
    defp follow_accepted!(me, group) do
      assert {:ok, _} = Follows.follow(me, group)
      {:ok, actor} = ActivityPub.Actor.get_cached(pointer: me)

      assert [follow] =
               ActivityPub.Object
               |> repo().all()
               |> Enum.filter(
                 &(&1.local and &1.data["type"] == "Follow" and &1.data["actor"] == actor.ap_id and
                     ActivityPub.Object.get_ap_id(&1.data["object"]) == @community)
               )

      receive!(%{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "type" => "Accept",
        "id" => "https://lemmy.local/activities/accept/#{System.unique_integer([:positive])}",
        "actor" => @community,
        "object" => follow.data["id"],
        "to" => [actor.ap_id]
      })

      assert Follows.following?(me, group), "control: the group accepted the follow"
    end

    defp receive!(activity),
      do: assert({:ok, _} = ActivityPub.Federator.Transformer.handle_incoming(activity))

    defp person(ap_id),
      do: APSimulate.actor_json(ap_id, ap_id |> String.split("/") |> List.last())

    # the captures belong to the federation extension's tests. Only its files are read, as its `test/support` isn't compiled when this extension's tests run
    defp fixture(name) do
      ["extensions", "deps"]
      |> Enum.map(&Path.join([&1, "bonfire_federate_activitypub/test/fixtures/lemmy", name]))
      |> Enum.find(&File.exists?/1)
      |> File.read!()
      |> Jason.decode!()
    end
  end
end
