# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Classify.Category.Queries do
  use Bonfire.Common.Repo
  import Untangle

  alias Bonfire.Classify.Category

  import Bonfire.Common.Repo.Utils, only: [match_admin: 0]
  alias Bonfire.Common.Types

  def query(q \\ Category)

  def query(filters) when is_list(filters), do: query(Category, filters)

  def query(:count) do
    from(c in Category, as: :category)
  end

  def query(Category) do
    from(category in Category,
      as: :category
    )
    |> join_all()
  end

  def query(%Ecto.Query{from: Category} = query) do
    join_all(query)
  end

  # def query_tree(query \\ Tree, filters \\ []) 
  # def query_tree(Tree, filters) do
  #   from(tree in Tree,
  #     as: :tree
  #   )
  #   |> query_tree(filters)
  # end
  # def query_tree(%Ecto.Query{} = query, filters) do
  #   # for joining on Tree query
  #   query
  #   |> join(:left, [main], category in Category, as: :category, on: category.id == main.id)
  #   |> join_extra()
  #   |> filter(filters)
  # end

  def query(q, filters), do: filter(query(q), filters)

  defp join_all(%Ecto.Query{} = query) do
    from([category: category] in query,
      left_join: tr in assoc(category, :tree),
      as: :tree,
      left_join: pt in assoc(category, :parent_category),
      as: :parent_category
    )
    |> join_extra()
  end

  defp join_extra(%Ecto.Query{} = query) do
    # FIXME: use `proload` to only join what we need to preload
    from([category: category] in query,
      left_join: tg in assoc(category, :tag),
      as: :tag,
      left_join: p in assoc(category, :profile),
      as: :profile,
      left_join: c in assoc(category, :character),
      as: :character,
      select_merge: %{name: p.name},
      select_merge: %{summary: p.summary},
      select_merge: %{username: c.username}
      # select_merge: %{canonical_url: c.canonical_url}
    )
  end

  def queries(query, base_filters, data_filters, count_filters) do
    base_q = query(query, base_filters)
    data_q = filter(base_q, data_filters)
    count_q = filter(base_q, count_filters)
    {data_q, count_q}
  end

  def join_to(q, table_or_tables, jq \\ :left)

  ## many

  def join_to(q, tables, jq) when is_list(tables) do
    Enum.reduce(tables, q, &join_to(&2, &1, jq))
  end

  @doc "Filter the query according to arbitrary criteria"
  def filter(q, filter_or_filters)

  ## many

  def filter(q, filters) when is_list(filters) do
    # IO.inspect(filters)
    Enum.reduce(filters, q, &filter(&2, &1))
  end

  ## by join

  def filter(q, {:join, {rel, jq}}), do: join_to(q, rel, jq)

  def filter(q, {:join, rel}), do: join_to(q, rel)

  ## by field values

  def filter(q, {:id, id}) when is_binary(id) or is_map(id) do
    where(q, [category: f], f.id == ^Types.uid(id))
  end

  def filter(q, {:id, ids}) when is_list(ids) do
    where(q, [category: f], f.id in ^Types.uids(ids))
  end

  def filter(q, {:username, username}) when is_binary(username) do
    where(q, [character: a], a.username == ^username)
  end

  def filter(q, {:username, usernames}) when is_list(usernames) do
    where(q, [character: a], a.username in ^usernames)
  end

  def filter(q, {:search, ""}), do: q

  def filter(q, {:search, term}) when is_binary(term) do
    pattern = "%" <> String.replace(term, ["%", "_", "\\"], fn char -> "\\" <> char end) <> "%"

    where(
      q,
      [profile: profile, character: character],
      ilike(profile.name, ^pattern) or ilike(character.username, ^pattern)
    )
  end

  def filter(q, {:name, name}) when is_binary(name) do
    where(q, [category: f, profile: p], f.name == ^name)
  end

  # TODO: duplicates of the two `{:id, ...}` clauses near the top, which match the same args
  # def filter(q, {:id, id}) when is_binary(id),
  #   do: where(q, [category: c], c.id == ^id)
  #
  # def filter(q, {:id, ids}) when is_list(ids),
  #   do: where(q, [category: c], c.id in ^ids)

  def filter(q, {:id, {:gte, id}}) when is_binary(id),
    do: where(q, [category: c], c.id >= ^id)

  def filter(q, {:id, {:lte, id}}) when is_binary(id),
    do: where(q, [category: c], c.id <= ^id)

  # get children of category
  def filter(q, {:parent_category, id}) when is_binary(id) or is_map(id),
    do: where(q, [tree: t], t.parent_id == ^Types.uid(id))

  def filter(q, {:parent_category, ids}) when is_list(ids),
    do: where(q, [tree: t], t.parent_id in ^Types.uids(ids))

  # get by caretaker
  # def filter(q, {:caretaker, id}) when is_binary(id),
  #   do: where(q, [category: t], t.caretaker_id == ^id)

  # def filter(q, {:caretaker, ids}) when is_list(ids),
  #   do: where(q, [category: t], t.caretaker_id in ^ids)

  def filter(q, :toplevel) do
    top_level_category = System.get_env("TOP_LEVEL_CATEGORY", "")

    if not is_nil(top_level_category) and top_level_category != "" do
      where(q, [tree: t], t.parent_id == ^top_level_category)
    else
      where(q, [tree: t], is_nil(t.parent_id))
    end
  end

  def filter(q, {:type, type}) when is_atom(type),
    do: where(q, [category: c], c.type == ^type)

  def filter(q, {:type, types}) when is_list(types),
    do: where(q, [category: c], c.type in ^types)

  # copied from `EctoMaterializedPath.where_depth`
  def filter(q, {:tree_max_depth, tree_max_depth})
      when is_integer(tree_max_depth) and tree_max_depth >= 0 do
    where(q, [tree: tree], fragment("CARDINALITY(?) <= ?", field(tree, :path), ^tree_max_depth))
  end

  def filter(q, :default) do
    filter(
      q,
      # :not_deleted, (a deleted category's row is removed with its pointer, so there is nothing to filter)
      preload: :tree,
      preload: :tag,
      preload: :profile,
      preload: :character,
      preload: :parent_category,
      preload: :sensitive
    )
  end

  def filter(q, :default_incl_deleted) do
    filter(
      q,
      preload: :tree,
      preload: :tag,
      preload: :profile,
      preload: :character,
      preload: :parent_category,
      preload: :sensitive
    )
  end

  # whether the group or topic is marked sensitive (`Categories.sensitive?/1`), left-joined so an unmarked one (no mixin row) still matches
  def filter(q, {:preload, :sensitive}) do
    proload(q, [:sensitive])
  end

  def filter(q, {:preload, :tree}) do
    preload(q, [tree: t], tree: t)
  end

  def filter(q, {:preload, :tag}) do
    preload(q, [tag: p], tag: p)
  end

  def filter(q, {:preload, :profile}) do
    preload(q, [profile: p], profile: p)
  end

  def filter(q, {:preload, :character}) do
    # also load `character.peered` for locality classification (canonical_url / is_local?)
    preload(q, [character: c], character: c)
    |> proload(character: [:peered])
  end

  def filter(q, {:preload, :parent_category}) do
    preload(q, [parent_category: pt], parent_category: pt)
  end

  def filter(q, {:preload, :follow_count}) do
    proload(q, character: [:follow_count])
  end

  # def filter(q, {:user, _user}), do: q

  def filter(q, {:user, match_admin()}), do: q

  # TODO: apply boundaries
  # def filter(q, {:user, %User{id: id} = user}) do
  #   q
  #   |> join_to(follow: id)
  #   |> where([category: o, follow: f], not is_nil(o.published_at) or not is_nil(f.id))
  # end

  # def filter(q, {:user, %{id: _id} = _user}) do
  #   q
  #   |> where([category: o], not is_nil(o.published_at))
  # end

  def filter(q, {:user, nil}) do
    # private
    # filter(q, ~w(not_deleted not_disabled)a)
    q
  end

  ## by locality

  # hosted on this instance, ie. no `Peered` row (federated mirrors have one)
  def filter(q, :local) do
    q
    |> reusable_join(:left, [character: c], peered in assoc(c, :peered), as: :peered)
    |> where([peered: p], is_nil(p.id))
  end

  # federated from another instance, ie. the mirror of `:local`
  def filter(q, :remote) do
    q
    |> reusable_join(:left, [character: c], peered in assoc(c, :peered), as: :peered)
    |> where([peered: p], not is_nil(p.id))
  end

  # pagination

  def filter(q, {:limit, limit}), do: limit(q, ^limit)

  def filter(q, {:page, [desc: [id: %{after: [id], limit: limit}]]}) do
    filter(q, order: [desc: :id], id: {:lte, id}, limit: limit + 2)
  end

  def filter(q, {:page, [desc: [id: %{before: [id], limit: limit}]]}) do
    filter(q, order: [desc: :id], id: {:gte, id}, limit: limit + 2)
  end

  def filter(q, {:page, [desc: [id: %{limit: limit}]]}) do
    filter(q, order: [desc: :id], limit: limit + 1)
  end

  def filter(q, {:page, [asc: [id: %{after: [id], limit: limit}]]}) do
    filter(q, order: [asc: :id], id: {:gte, id}, limit: limit + 2)
  end

  def filter(q, {:page, [asc: [id: %{before: [id], limit: limit}]]}) do
    filter(q, order: [asc: :id], id: {:lte, id}, limit: limit + 2)
  end

  def filter(q, {:page, [asc: [id: %{limit: limit}]]}) do
    filter(q, order: [asc: :id], limit: limit + 1)
  end

  def filter(q, {:order, [asc: :id]}), do: order_by(q, [category: r], asc: r.id)

  def filter(q, {:order, [desc: :id]}),
    do: order_by(q, [category: r], desc: r.id)

  def filter(q, {:skip_boundary_check, _}) do
    q
  end

  def filter(q, filter) do
    warn(filter, "Unknown query filter")
    q
  end
end
