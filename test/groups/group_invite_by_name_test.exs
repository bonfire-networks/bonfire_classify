if Bonfire.Common.Extend.extension_enabled?(:bonfire_invite_links) do
  defmodule Bonfire.Classify.GroupInviteByNameTest do
    @moduledoc "Inviting someone to a group by name (`Categories.invite/4`): they are allowed to join and told, and decide for themselves."
    use Bonfire.Classify.DataCase, async: true
    use Bonfire.Common.Utils

    alias Bonfire.Boundaries.Blocks
    alias Bonfire.Classify.Categories
    alias Bonfire.Classify.Simulate
    alias Bonfire.Invite.Links.Invitations
    alias Bonfire.Me.Fake

    setup do
      # nothing here federates; group changes otherwise start federation tasks with no DB ownership
      Process.put(:federating, false)
      moderator = Fake.fake_user!()

      {:ok, moderator: moderator, person: Fake.fake_user!(), group: group!(moderator)}
    end

    defp group!(creator, membership \\ "invite_only") do
      Simulate.fake_group!(creator, %{
        membership: membership,
        visibility: "members:private",
        participation: "group_members",
        default_content_visibility: "members:private"
      })
    end

    for membership <- ["invite_only", "on_request"] do
      test "someone invited to a group that is #{membership} can read the group but not its members' posts, isn't a member until they join, and then needs no approval",
           %{moderator: moderator, person: person} do
        group = group!(moderator, unquote(membership))
        post = Simulate.fake_post_in_group!(moderator, group, "<p>for members</p>")
        refute Bonfire.Boundaries.can?(person, :read, group) == true

        assert {:ok, _} = Categories.invite(moderator, person, group, [])
        refute Categories.member?(person, group)
        assert Bonfire.Boundaries.can?(person, :read, group) == true
        refute Bonfire.Boundaries.can?(person, :read, post) == true
        # control
        assert Bonfire.Boundaries.can?(moderator, :read, post) == true

        assert {:ok, %{member: true}} = Categories.join_and_follow_group(person, id(group))
        assert Categories.member?(person, group)
      end
    end

    test "inviting someone again is the same invitation", %{
      moderator: moderator,
      person: person,
      group: group
    } do
      assert {:ok, _} = Categories.invite(moderator, person, group, [])
      assert %{id: invitation_id} = Invitations.find(person, group)

      assert {:ok, _} = Categories.invite(moderator, person, group, [])
      assert %{id: ^invitation_id} = Invitations.find(person, group)
    end

    test "only new invitations are counted", %{
      moderator: moderator,
      person: person,
      group: group
    } do
      other = Fake.fake_user!()

      invite =
        &Invitations.invite_all(moderator, group, %{"people" => Enum.map(&1, fn p -> id(p) end)})

      assert {1, []} = invite.([person])
      assert {1, []} = invite.([person, other])
      assert {0, []} = invite.([person, other])
    end

    test "inviting someone who had asked to join answers their request, and they can join", %{
      moderator: moderator,
      person: person
    } do
      group = group!(moderator, "on_request")
      assert {:ok, %{requested: true}} = Categories.join_group(person, id(group))
      assert %{} = states = Categories.my_membership_states(person, [id(group)])
      assert states[id(group)] == :requested

      assert {:ok, _} = Categories.invite(moderator, person, group, [])
      assert Categories.my_membership_states(person, [id(group)]) == %{}

      assert {:ok, %{member: true}} = Categories.join_and_follow_group(person, id(group))
    end

    test "someone who joined and was removed needs a new invitation, and can get one", %{
      moderator: moderator,
      person: person,
      group: group
    } do
      assert {:ok, _} = Categories.invite(moderator, person, group, [])
      assert {:ok, _} = Categories.join_and_follow_group(person, id(group))
      assert Invitations.find(person, group) == nil, "membership replaces the invitation"

      assert {:ok, _} = Categories.remove_member(moderator, group, person)
      assert {:error, _} = Categories.join_and_follow_group(person, group)

      assert {:ok, _} = Categories.invite(moderator, person, group, [])
      assert %{} = Invitations.find(person, group)
      assert {:ok, %{member: true}} = Categories.join_and_follow_group(person, group)
    end

    test "who is invited is listed for someone who may invite, and nobody else", %{
      moderator: moderator,
      person: person,
      group: group
    } do
      assert {:ok, _} = Categories.invite(moderator, person, group, [])

      assert [listed] = Categories.list_invited(moderator, group)
      assert id(listed) == id(person)
      assert Categories.list_invited(person, group) == []
      assert Categories.list_invited(nil, group) == []
    end

    test "is refused to an ordinary member, and to someone outside the group", %{
      moderator: moderator,
      person: person,
      group: group
    } do
      member = Fake.fake_user!()

      assert {:ok, _} =
               Categories.add_member(moderator, group, id(member), skip_boundary_check: true)

      for inviter <- [member, Fake.fake_user!()] do
        assert {:error, :not_permitted} = Categories.invite(inviter, person, group, [])
      end

      refute Bonfire.Boundaries.can?(person, :join, group) == true
      assert Invitations.find(person, group) == nil

      # control: the same person can be invited by someone who may
      assert {:ok, _} = Categories.invite(moderator, person, group, [])
      assert Bonfire.Boundaries.can?(person, :join, group) == true
    end

    test "says so for someone who is already a member", %{moderator: moderator, group: group} do
      member = Fake.fake_user!()

      assert {:ok, _} =
               Categories.add_member(moderator, group, id(member), skip_boundary_check: true)

      assert {:error, :already_member} = Categories.invite(moderator, member, group, [])
      assert Invitations.find(member, group) == nil
    end

    for type <- [:silence, :ghost] do
      test "is refused for someone the group has banned with a #{type}", %{
        moderator: moderator,
        person: person,
        group: group
      } do
        assert {:ok, _} =
                 Blocks.block(person, unquote(type),
                   current_user: moderator,
                   on_behalf_of: group
                 )

        assert {:error, :not_permitted} = Categories.invite(moderator, person, group, [])
        assert Invitations.find(person, group) == nil
        assert {:error, _} = Categories.join_and_follow_group(person, group)

        # control: someone who isn't banned
        assert {:ok, _} = Categories.invite(moderator, Fake.fake_user!(), group, [])
      end
    end
  end
end
