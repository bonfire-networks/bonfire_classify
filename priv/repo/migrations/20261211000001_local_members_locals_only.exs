defmodule Bonfire.Classify.Repo.Migrations.LocalMembersLocalsOnly do
  @moduledoc false
  use Ecto.Migration

  # Takes the grant to ask to join off the groups only local people may join, as `local:members` no longer carries it.
  def up, do: Bonfire.Classify.Boundaries.LocalMembersLocalsOnlyDataMigration.up()
  def down, do: :ok
end
