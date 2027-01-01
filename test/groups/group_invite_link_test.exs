if Bonfire.Common.Extend.extension_enabled?(:bonfire_classify) do
  defmodule Bonfire.Classify.GroupInviteLinkTest do
    @moduledoc "What an invite link does for a group: `Categories.accept_invite_link/4` makes the person a member and a follower, whether the group reviews joins or takes only invited people, and never someone it has banned."
    use Bonfire.Classify.DataCase, async: true
    use Bonfire.Common.Utils

    alias Bonfire.Boundaries
    alias Bonfire.Boundaries.Blocks
    alias Bonfire.Classify.Categories
    alias Bonfire.Classify.Simulate
    alias Bonfire.Me.Fake
    alias Bonfire.Social.Graph.Follows

    setup do
      # nothing here federates; group changes otherwise start federation tasks with no DB ownership
      Process.put(:federating, false)
      {:ok, moderator: Fake.fake_user!(), person: Fake.fake_user!()}
    end

    defp group!(creator, membership, visibility \\ "global") do
      Simulate.fake_group!(creator, %{
        membership: membership,
        visibility: visibility,
        participation: "group_members",
        default_content_visibility: if(visibility == "global", do: "public", else: visibility)
      })
    end

    defp join_requested?(person, group),
      do: Bonfire.Social.Requests.requested?(person, Boundaries.Verbs.get_id!(:join), group)

    for {membership, visibility} <- [
          {"on_request", "global"},
          {"invite_only", "global"},
          {"invite_only", "members:private"}
        ] do
      test "lets someone into a group that is #{membership} and #{visibility}", %{
        moderator: moderator,
        person: person
      } do
        group = group!(moderator, unquote(membership), unquote(visibility))
        refute Categories.member?(person, group)

        assert {:ok, %{member: true}} = Categories.accept_invite_link(person, group, moderator)

        assert Categories.member?(person, group)
        assert Follows.following?(person, group)
      end
    end

    test "a request to join that was waiting goes once they are in", %{
      moderator: moderator,
      person: person
    } do
      group = group!(moderator, "on_request")

      assert {:ok, %{requested: true}} = Categories.join_group(person, group)
      assert join_requested?(person, group), "control: they asked to join"

      assert {:ok, %{member: true}} = Categories.accept_invite_link(person, group, moderator)

      assert Categories.member?(person, group)
      refute join_requested?(person, group)
    end

    for type <- [:silence, :ghost] do
      test "refuses someone the group has banned with a #{type}, and still lets in someone else",
           %{moderator: moderator, person: person} do
        group = group!(moderator, "invite_only")

        assert {:ok, _} =
                 Blocks.block(person, unquote(type),
                   current_user: moderator,
                   on_behalf_of: group
                 )

        assert {:error, _} = Categories.accept_invite_link(person, group, moderator)
        refute Categories.member?(person, group)

        other = Fake.fake_user!()
        assert {:ok, %{member: true}} = Categories.accept_invite_link(other, group, moderator)
        assert Categories.member?(other, group)
      end
    end

    test "someone on another instance is let in once they join from there, and can't read members-only posts before",
         %{moderator: moderator} do
      # only while faking them, as it is refused when not federating
      Process.put(:federating, true)
      Tesla.Mock.mock(fn env -> ActivityPub.Test.HttpRequestMock.request(env) end)
      person = Bonfire.Social.Fake.fake_remote_user!()
      Process.put(:federating, false)
      refute Bonfire.Social.is_local?(person), "control: a person on another instance"

      group =
        Simulate.fake_group!(moderator, %{
          membership: "invite_only",
          visibility: "global",
          participation: "group_members",
          default_content_visibility: "members:private"
        })

      post = Simulate.fake_post_in_group!(moderator, group)
      refute Boundaries.can?(person, :join, group), "control: only invited people may join"

      assert {:ok, %{invited: true}} = Categories.accept_invite_link(person, group, moderator)

      refute Categories.member?(person, group), "they join from their own account"
      assert Boundaries.can?(person, :join, group)
      assert Boundaries.can?(person, :follow, group)
      refute Boundaries.can?(person, :read, post)

      assert {:ok, %{member: true}} = Categories.join_group(person, group)
      assert Categories.member?(person, group)
      assert Boundaries.can?(person, :read, post), "control: members can read it"
    end

    test "someone removed after joining by link can't join again without one", %{
      moderator: moderator,
      person: person
    } do
      group = group!(moderator, "invite_only")

      assert {:ok, %{member: true}} = Categories.accept_invite_link(person, group, moderator)
      assert Categories.member?(person, group)

      assert {:ok, %{member: false}} = Categories.remove_member(moderator, group, id(person))
      refute Categories.member?(person, group)

      refute Boundaries.can?(person, :join, group)
      assert {:error, _} = Categories.join_group(person, group)
      refute Categories.member?(person, group)
    end
  end
end
