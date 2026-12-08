if Bonfire.Common.Extend.extension_enabled?(:bonfire_classify) do
  defmodule Bonfire.Classify.CategoryExtraInfoTest do
    @moduledoc """
    A category carries its own `extra_info`, stored once, on the category and not on its character as well (both share the category's id, so a second row would break the key).
    """
    use Bonfire.Classify.DataCase, async: true
    import Bonfire.Me.Fake
    use Bonfire.Common.Utils

    @moduletag :backend

    alias Bonfire.Classify.Categories

    test "creating a category with extra_info stores it once and reads it back" do
      creator = fake_user!()

      assert {:ok, category} =
               Categories.create(creator, %{
                 name: "with extra info",
                 extra_info: %{info: %{"a" => 1}}
               })

      assert {:ok, found} = Categories.one(id: category.id, current_user: creator)

      assert %{"a" => 1} ==
               found
               |> Bonfire.Common.Repo.preload(:extra_info, force: true)
               |> e(:extra_info, :info, nil)
    end
  end
end
