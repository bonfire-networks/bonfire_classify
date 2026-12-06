defmodule Bonfire.Boundaries.Scaffold.Groups.DataMigration do
  @moduledoc """
  Backfills the `group_members` stereotype circle for all existing groups (Categories with
  `type: :group`) that were created before the scaffold was introduced.

  Safe to re-run: groups that already have a members circle are excluded by the query,
  so the batch shrinks to zero naturally.
  """

  import Ecto.Query
  use Bonfire.Common.Utils
  alias EctoSparkles.DataMigration
  use DataMigration

  @impl DataMigration
  def base_query do
    # Query all groups — get_or_create_stereotype_circle is idempotent,
    # so running this on groups that already have a members circle is safe.
    # the groups themselves, with the settings that granting the moderators' role and `migrate_dcv` read (one settings query per batch)
    from(c in Bonfire.Classify.Category,
      where: c.type == :group,
      preload: [:settings]
    )
  end

  @impl DataMigration
  def config do
    %DataMigration.Config{
      async: true,
      batch_size: 500,
      throttle_ms: 1_000,
      repo: Bonfire.Common.Repo,
      first_id: "00000000000000000000000000"
    }
  end

  @impl DataMigration
  def migrate(results) do
    Enum.each(results, fn group ->
      # backfill existing followers into the members circle
      case Bonfire.Boundaries.Scaffold.Groups.create_default_boundaries(group) do
        {:ok, circle} ->
          if(follows = maybe_module(Bonfire.Social.Graph.Follows),
            do:
              follows.list_followers(group,
                preload: :subject_id_only,
                paginate: false
              ),
            else: []
          )
          |> List.flatten()
          |> Enum.each(fn follower ->
            Bonfire.Boundaries.Circles.add_to_circles(follower, circle, skip_boundary_check: true)
          end)

          migrate_dcv(group)

          # a group scaffolded here never had the members circle's role on it, so its members would read only through global ACLs that no longer grant read
          Bonfire.Classify.Boundaries.GroupMemberAccessDataMigration.grant_member_access(group)

        other ->
          # a skipped group is not a silent one: its circles or moderators' role failed, and this is the only place that says so
          error(other, "Could not scaffold the group #{inspect(group)}, skipping it")
      end

      Process.sleep(100)
    end)
  end

  # Slugs that were renamed after groups had already stored one, owned by the migration named for
  # the rename. A renamed slug is no longer a key in `:preset_acls`, so without this it would fall
  # through the binary clause below as "a name we do not recognise" and be left as it was.
  @renamed_dcv_slugs Bonfire.Classify.Boundaries.DcvSlugRenameDataMigration.renamed_slugs()

  # Backfills default_content_visibility for existing groups.
  # If stored as a slug that has since been renamed, store the new one.
  # If nil, derive from existing boundary preset and store as ACL ID.
  defp migrate_dcv(group) do
    existing = Bonfire.Common.Settings.get([:default_content_visibility], nil, scope: group)

    new_value =
      case existing do
        # Rename old slug → new slug, then resolve to ACL ID
        slug when is_map_key(@renamed_dcv_slugs, slug) ->
          resolve_dcv_to_acl_id(@renamed_dcv_slugs[slug])

        # A slug is a name we know, so ask the config rather than measuring the string: a
        # length test cannot tell one from an ACL id, since a Needle UID is 26 characters
        # and passes any "looks short enough to be a slug" guard.
        slug when is_binary(slug) ->
          if Map.has_key?(Bonfire.Common.Config.get!(:preset_acls), slug) do
            resolve_dcv_to_acl_id(slug)
          else
            # an ACL id this migration already wrote, or a name we do not recognise. Either way there is nothing to convert, and rewriting it would only churn the row
            nil
          end

        # nil — derive from preset
        nil ->
          slug =
            case Bonfire.Boundaries.Presets.preset_boundary_from_acl(
                   group,
                   Bonfire.Classify.Category
                 ) do
              {preset, _} when preset in ["open", "visible"] -> "nonfederated"
              preset when preset in ["open", "visible"] -> "nonfederated"
              {preset, _} when preset in ["private"] -> "members:private"
              preset when preset in ["private"] -> "members:private"
              _ -> "nonfederated"
            end

          resolve_dcv_to_acl_id(slug)

        # not a string and not nil, so nothing this function knows how to convert
        _ ->
          nil
      end

    if new_value do
      Bonfire.Common.Settings.put([:default_content_visibility], new_value,
        # `base_query` selects a plain `%{id: _}` map, which `Settings` refuses as a scope (only the client sends one), so pass the id
        scope: group.id,
        skip_boundary_check: true
      )
    end
  end

  defp resolve_dcv_to_acl_id(slug) do
    case Bonfire.Common.Config.get!(:preset_acls)[slug] do
      [acl_name | _] -> Bonfire.Boundaries.Acls.get_id(acl_name)
      _ -> slug
    end
  end
end
