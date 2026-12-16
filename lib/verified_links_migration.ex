defmodule Bonfire.Social.Graph.VerifiedLinksMigration do
  @moduledoc """
  Logic for the one-off backfill that gives the links verified before `Bonfire.Social.Graph.Aliases` listed the users they are verified for (stored as `true`) their list. Kept in `lib/` (rather than inline in the migration file) so it is unit-testable. The migration file delegates here.

  For a rel=me link (`metadata.rel_me.verified`), the users who alias the link and whose profile address is among the rel=me links saved from the page (`metadata.rel_me.urls`) are listed: the same check `Aliases.add/3` runs, with no fetch. For a sign-in provider link (`metadata.verified`), the user who made the link media is listed if they still alias it: nothing else records who signed in with it.

  Limitations: the saved rel=me links are from the page's first fetch, so a page that linked back to someone later isn't seen; a second user who signed in with the same provider link is not listed (they can sign in again); a link nobody is confirmed for gets an empty list.
  """
  import Ecto.Query

  @media "bonfire_files_media"
  @edge "bonfire_data_edges_edge"

  @doc "Selects the link media still holding `true` for who it is verified for, with the metadata and creator the check needs."
  def base_query do
    from(m in @media,
      where:
        fragment("(?->'rel_me'->'verified') = 'true'::jsonb", m.metadata) or
          fragment("(?->'verified') = 'true'::jsonb", m.metadata),
      select: %{id: m.id, creator_id: m.creator_id, metadata: m.metadata}
    )
  end

  @doc "Replaces the `true` of the given link media rows with the ids of the users it is verified for, in the repo given as `opts[:repo]` (a migration passes the one it runs on), else the normal one. A link media that no longer holds `true` is left as it is."
  def migrate(rows, opts \\ []) do
    repo = Keyword.get(opts, :repo, Bonfire.Common.Repo)
    subjects = subjects_by_media(repo, Enum.map(rows, & &1.id))

    Enum.each(rows, fn %{id: id, metadata: metadata} = row ->
      subject_ids = Map.get(subjects, id, [])

      new =
        metadata
        |> list_rel_me(subject_ids)
        |> list_provider(row, subject_ids)

      if new != metadata do
        repo.update_all(from(m in @media, where: m.id == ^id),
          set: [metadata: new]
        )
      end
    end)
  end

  # the users who alias each link media, as ids
  defp subjects_by_media(_repo, []), do: %{}

  defp subjects_by_media(repo, media_ids) do
    alias_table = Needle.ULID.dump!(Bonfire.Data.Identity.Alias.__pointers__(:table_id))

    from(e in @edge,
      where: e.table_id == ^alias_table and e.object_id in ^media_ids,
      select: {e.object_id, e.subject_id}
    )
    |> repo.all()
    |> Enum.group_by(&elem(&1, 0), &load_id(elem(&1, 1)))
  end

  defp list_rel_me(%{"rel_me" => %{"verified" => true} = rel_me} = metadata, subject_ids) do
    hrefs = List.wrap(rel_me["urls"])
    ids = Enum.filter(subject_ids, &links_back?(&1, hrefs))
    put_in(metadata, ["rel_me", "verified"], ids)
  end

  defp list_rel_me(metadata, _subject_ids), do: metadata

  defp list_provider(%{"verified" => true} = metadata, %{creator_id: creator_id}, subject_ids) do
    creator = load_id(creator_id)
    Map.put(metadata, "verified", if(creator in subject_ids, do: [creator], else: []))
  end

  defp list_provider(metadata, _row, _subject_ids), do: metadata

  defp links_back?(user_id, hrefs) do
    case Bonfire.Common.Utils.maybe_apply(Bonfire.Me.Users, :by_id, [user_id]) do
      {:ok, user} ->
        # what the profile addresses are built from
        user = Bonfire.Common.Repo.maybe_preload(user, [:character, :shared_user])
        Enum.any?(Bonfire.Social.Graph.Aliases.rel_me_urls(user), &(&1 in hrefs))

      _ ->
        false
    end
  end

  defp load_id(nil), do: nil

  defp load_id(raw) do
    case Needle.ULID.load(raw) do
      {:ok, id} -> id
      _ -> nil
    end
  end
end
