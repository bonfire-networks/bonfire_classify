defmodule Bonfire.Classify.TopicLive do
  use Bonfire.UI.Common.Web, :stateless_component

  prop object, :any

  def preloads(),
    do: [
      :character,
      :profile,
      parent_category: [:profile, :character]
    ]

  def name(object) do
    e(
      debug(object),
      :name,
      e(
        object,
        :profile,
        :name,
        e(
          object,
          :post_content,
          :name,
          e(object, :title, "Unidentified category")
        )
      )
    )
  end

  # TODO: preload?
  # TODO: unused, breadcrumbs for a topic's parents are not rendered by the template
  # defp crumbs(%{name: name, parent: grandparent} = _parent) do
  #   crumbs(grandparent) <> crumb_link(name)
  # end
  #
  # defp crumbs(%{name: name}) do
  #   crumb_link(name)
  # end
  #
  # defp crumbs(_) do
  #   ""
  # end

  def crumb_link(name) do
    "<a data-phx-link='redirect' data-phx-link-state='push' href='/+#{name}' target='_top'>#{name}</a> > "
  end
end
