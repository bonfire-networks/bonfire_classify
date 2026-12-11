if Bonfire.Common.Extend.extension_enabled?(:bonfire_classify) do
  defmodule Bonfire.Classify.GroupJoinBoundaryTest do
    @moduledoc """
    Who may JOIN a group is a boundary question, answered by the `:join` verb.

    Joining and following are gated by different dimensions: following by the group's VISIBILITY (may this actor see and read it), joining by its MEMBERSHIP (open / on_request / invite_only). The `:join` verb is what carries the second, and it is granted positively — an ACL that says who may join — rather than by revoking something broader, so nothing has to be taken back to express a narrower rule.

    That positive-only shape is why `on_request` needs no negative grant of its own: it simply does not grant `:join`, while still granting the `:request` that lets someone ask. Asking is the default across membership values that mean yes, `open` included; `invite_only` grants neither verb, which is the same "no" one step firmer.
    """
    use Bonfire.Classify.DataCase, async: false
    use Bonfire.Common.Utils

    alias Bonfire.Boundaries.Presets
    alias Bonfire.Classify.Simulate
    alias Bonfire.Me.Fake

    setup do
      # nothing here federates; publishing/boundary changes otherwise spawn federation tasks with no DB ownership in tests
      Process.put(:federating, false)

      :ok
    end

    defp group_with(creator, membership) do
      group = Simulate.fake_group!(creator, %{type: :group})

      :ok =
        Bonfire.Classify.Boundaries.replace(group, creator, %{
          membership: membership,
          visibility: "global",
          participation: "anyone",
          default_content_visibility: "public"
        })

      group
    end

    test "an open group grants :join" do
      creator = Fake.fake_user!()
      joiner = Fake.fake_user!()

      group = group_with(creator, "open")

      assert Bonfire.Boundaries.can?(joiner, :join, group) == true,
             "an open group is one anybody may join without asking, which is what the verb has to say"
    end

    test "a group that reviews joins does not grant :join, but does grant :request" do
      creator = Fake.fake_user!()
      joiner = Fake.fake_user!()

      group = group_with(creator, "on_request")

      refute Bonfire.Boundaries.can?(joiner, :join, group) == true,
             "if this granted `:join`, approval would be decided by whoever wrote the join code rather than by the boundary"

      assert Bonfire.Boundaries.can?(joiner, :request, group) == true,
             "the point of `on_request` is that asking is allowed, which is a different verb from joining"
    end

    test "a group for local people lets locals join, and people on other instances neither join nor ask" do
      creator = Fake.fake_user!()
      local = Fake.fake_user!()

      group = group_with(creator, "local:members")

      assert Presets.membership_slug(group) == "local:members",
             "control: the group reads back as the membership it was made with"

      assert Bonfire.Boundaries.can?(local, :join, group) == true,
             "control: a local person joins directly"

      Process.put(:federating, true)
      Tesla.Mock.mock(fn env -> ActivityPub.Test.HttpRequestMock.request(env) end)
      {:ok, remote} = Bonfire.Federate.ActivityPub.Simulate.fake_remote_user()

      refute Bonfire.Social.is_local?(remote), "control: a person on another instance"

      refute Bonfire.Boundaries.can?(remote, :join, group) == true

      refute Bonfire.Boundaries.can?(remote, :request, group) == true,
             "local:members means locals only, so a person elsewhere may not ask either"
    end

    test "an invite-only group grants neither" do
      creator = Fake.fake_user!()
      joiner = Fake.fake_user!()

      group = group_with(creator, "invite_only")

      refute Bonfire.Boundaries.can?(joiner, :join, group) == true

      refute Bonfire.Boundaries.can?(joiner, :request, group) == true,
             "invite-only means the answer is no and asking will not change it, so the ask should not be offered either"
    end
  end
end
