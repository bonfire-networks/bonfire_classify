defmodule Bonfire.Classify.Web.JoinButtonLive do
  @moduledoc """
  Join/leave button for groups. Handles group membership (members circle) separately from
  following the group's feed. Shows an optional follow/unfollow toggle for the feed once
  the user is a member (or for open groups).
  """
  use Bonfire.UI.Common.Web, :stateful_component

  alias Bonfire.Classify.Categories

  prop object_id, :string, default: nil

  # set in a feed row, where several rows can be about the same group (eg. its follows and join requests in its inbox), so the follow button's id stays unique, as `CategoryActionsLive` does for this button's own id
  prop activity_id, :string, default: nil

  # the group, when the caller has it loaded: passed on to the follow toggle, whose bell shows without following for a local group
  prop object, :any, default: nil
  prop object_name, :any, default: nil
  # nil (not "on_request") so update_many's preload runs when caller omits the prop
  prop membership, :string, default: nil
  prop path, :any, default: nil

  # nil = loading, false = not member, :requested = pending, :invited = not a member but may join without asking (only set by the group's own page, for the `combined` layout), true = member
  prop my_membership, :any, default: nil

  # optional follow state for the feed (passed through to embedded FollowButtonLive)
  prop my_follow, :any, default: nil

  prop moderators, :any, default: []

  prop container_class, :css_class, default: "flex gap-2"
  prop class, :css_class, default: nil

  # Already-joined state in the combined layout: a state, not a call to action, so callers can render it neutral
  prop class_joined, :css_class, default: nil
  prop disabled, :boolean, default: false
  prop hide_icon, :boolean, default: false
  prop hide_text, :boolean, default: false
  prop showing_within, :any, default: nil
  prop combined, :boolean, default: false
  # for callers that place their own follow button, so the group doesn't get two
  prop hide_follow, :boolean, default: false

  def inner_follow_visible?(my_membership, membership, showing_within) do
    showing_within != :list and
      (my_membership == true or
         (Categories.follow_eligible?(membership) and my_membership != :requested))
  end

  # Wrapper layout space is needed when either the join branch or the inner
  # follow renders. Without this guard the empty wrapper claims `flex-1` space
  # in a flex-row parent and leaves a ghost cell next to a sibling button.
  def wrapper_visible?(my_membership, membership, showing_within) do
    join_button_visible?(my_membership, membership) or
      inner_follow_visible?(my_membership, membership, showing_within)
  end

  defp join_button_visible?(my_membership, membership) do
    my_membership != false or membership != "invite_only"
  end

  # unnamed groups fall back to "this group" in `open_withdrawal`
  def group_name(object_name, object),
    do: object_name || e(object, :profile, :name, nil) || e(object, :name, nil)

  def update_many(assigns_sockets),
    do:
      Bonfire.Classify.LiveHandler.update_many(assigns_sockets, caller_module: __MODULE__)
      # a pending join listens for the group's answer, which then reaches this button through `ComponentID`
      |> Bonfire.UI.Common.listen_for_request_answers(:my_membership)

  # TODO: unused, nothing in the module or its template passes a clone context
  # defp set_clone_context({_, o}) do
  #   [{:clone_context, o}]
  # end
  #
  # defp set_clone_context(%{id: id}) do
  #   [{:clone_context, id}]
  # end
  #
  # defp set_clone_context(other) do
  #   warn(other, "cannot clone_context, expected a tuple or a map with an ID")
  #   []
  # end
end
