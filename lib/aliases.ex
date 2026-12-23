defmodule Bonfire.Social.Graph.Aliases do
  @moduledoc """
  Implements aliases (i.e. "also known as") for characters in Bonfire.

  This module provides functionality for managing aliases, including adding,
  removing, and querying aliases. It also implements ActivityPub federation
  for the "Move" activity.
  """

  alias Bonfire.Data.Identity.Alias

  # alias Bonfire.Me.Boundaries
  # alias Bonfire.Me.Characters
  # alias Bonfire.Me.Users

  # alias Bonfire.Social.Activities
  alias Bonfire.Social.Edges
  # alias Bonfire.Social.FeedActivities
  # alias Bonfire.Social.Feeds
  alias Bonfire.Social
  alias Bonfire.Social.Graph.Follows

  # alias Bonfire.Data.Identity.User
  # alias Ecto.Changeset
  # alias Needle.Changesets
  # import Bonfire.Boundaries.Queries
  import Untangle
  use Arrows
  use Bonfire.Common.Utils
  use Bonfire.Common.Repo

  @behaviour Bonfire.Common.QueryModule
  @behaviour Bonfire.Common.ContextModule
  def schema_module, do: Alias
  def query_module, do: __MODULE__

  @behaviour Bonfire.Federate.ActivityPub.FederationModules
  def federation_module,
    do: [
      "Move"
    ]

  @doc """
  Checks if an alias relationship exists between a subject and a target.

  ## Examples

      iex> Bonfire.Social.Graph.Aliases.exists?(subject, target)
      true

  """
  # TODO: privacy
  def exists?(subject, target),
    # current_user: subject)
    do: Edges.exists?(__MODULE__, subject, target, skip_boundary_check: true)

  @doc """
  Retrieves an alias between a subject and an object, if one exists

  ## Examples

      iex> Bonfire.Social.Graph.Aliases.get(subject, object)
      {:ok, %Alias{}}

  """
  def get(subject, object, opts \\ []),
    do: Edges.get(__MODULE__, subject, object, opts)

  def get!(subject, object, opts \\ []),
    do: Edges.get!(__MODULE__, subject, object, opts)

  @doc """
  Adds an alias to a user, linking it to a another character.

  ## Examples

      iex> Bonfire.Social.Graph.Aliases.add(user, target)
      {:ok, %Alias{}}

  """
  def add(user, target, opts \\ [])

  def add(%{} = user, target, opts) when is_struct(target) do
    with {:ok, result} <- do_add(user, target, opts) do
      # debug(result, "add or request result")
      {:ok, result}
    end
  end

  def add(%{} = user, target, opts) when is_binary(target) do
    opts =
      Keyword.merge(opts,
        return_html_as_fallback: true,
        rel_me_urls: rel_me_urls(user)
      )
      |> debug("urllls")

    # the HTML fallback comes back as `{:ok, %{body: _}}`, which must reach the `else` below, not be taken for a character
    # with {:ok, target} <-
    with adapter_utils when is_atom(adapter_utils) <-
           maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils) || {:error, :not_found},
         {:ok, target} when not is_map_key(target, :body) <-
           adapter_utils.get_by_url_ap_id_or_username(
             target,
             opts
           ) do
      add(user, target, opts)
    else
      {:ok, %{body: _} = response} ->
        info(target, "was not an AP actor, add as URL instead")
        body = Unfurl.Fetcher.decode_body(response)

        add_link_preview(
          user,
          target,
          fn url, opts -> Unfurl.unfurl_html(url, body, opts) end,
          opts
        )

      {:error, e} ->
        if handle?(target) do
          # error(e, l("Couldn't find a remote profile with that name"))
          error(e, "could not find an AP actor for the handle `#{target}`")
          {:error, l("Couldn't find a remote profile with that name")}
        else
          info(e, "could not find an AP actor for `#{target}`, maybe add as URL instead")
          add_link_preview(user, target, nil, opts)
        end

        # info(e, "could not find an AP actor for `#{target}`, maybe add as URL instead")
        # add_link_preview(user, target, nil, opts)
    end
  end

  def add(%{} = user, {:provider, provider, provider_name, user_external_url, params}, opts) do
    opts = to_options(opts)

    meta = %{
      metadata: %{
        "name" => provider_name,
        provider => Enums.filter_empty(params, nil),
        verified: [Types.uid(user)]
      }
      # marking OpenID/oAuth links as verified, for the user who signed in
    }

    add_link(user, user_external_url, provider, meta, opts)
  end

  # `@user@host` or `user@host`, without a URL scheme
  defp handle?(target), do: Regex.match?(~r/^@?[^@\s\/:]+@[^@\s\/:]+$/, String.trim(target))

  defp add_link_preview(user, target, fetch_fn, opts) do
    # add_link(user, target, "link", %{}, opts)
    with %{} = media <-
           maybe_apply(Bonfire.Files.Media, :maybe_fetch_and_save, [
             user,
             target,
             opts
             |> Keyword.merge(
               fetch_fn: fetch_fn,
               type_fn: fn meta ->
                 # e(meta, "wikibase", "publicationTitle", nil) || 
                 (e(meta, "facebook", "site_name", nil) ||
                    e(meta, "oembed", "provider_name", nil) ||
                    e(meta, "other", "expected-hostname", nil) ||
                    URI.parse(target).host ||
                    "link")
                 |> String.replace("www.", "")
                 |> String.replace_trailing(".com", "")
               end
             )
           ]) do
      add(user, record_rel_me(user, media, opts), opts)
    else
      e -> error(e, l("Could not find or save the link"))
    end
  end

  defp add_link(%{} = user, external_url, type, meta, opts) do
    trigger_fun = fn target ->
      maybe_apply(
        Config.get([__MODULE__, :triggers, :add_link, type]),
        :trigger,
        [:add_link, user, target],
        opts
      )
    end

    files_media = maybe_module(Bonfire.Files.Media)

    with {:error, :not_found} <- files_media && files_media.get_by_path(external_url),
         {:ok, target} <-
           files_media.insert(
             user,
             external_url,
             %{media_type: to_string(type), size: 0},
             meta
             |> Map.put(:url, external_url)
           )
           |> debug() do
      trigger_fun.(target)
      add(user, target, opts)
    else
      {:ok, %{} = existing_media} ->
        # `meta` is what the provider reported (not user input), so refreshing a Media another user created is not a user write
        with {:ok, target} <-
               files_media.update(
                 user,
                 existing_media,
                 keep_other_verified(meta, existing_media),
                 skip_boundary_check: true
               ) do
          trigger_fun.(target)
          add(user, target, opts)
        end

      e ->
        error(e)
    end
  end

  # the users a link was already verified for stay listed when another user signs in with it
  defp keep_other_verified(%{metadata: %{verified: ids} = metadata} = meta, existing_media)
       when is_list(ids),
       do: %{
         meta
         | metadata: %{
             metadata
             | verified: Enum.uniq(verified_ids(existing_media.metadata, "verified") ++ ids)
           }
       }

  defp keep_other_verified(meta, _existing_media), do: meta

  # adds the user to the users the page's rel=me links say the link is verified for (the check is the same as `Unfurl.Parser.RelMe`'s, run on the links stored from the page, so a link another user already saved needs no new fetch), and keeps the ones listed already
  defp record_rel_me(user, %{metadata: %{} = metadata} = media, opts) do
    metadata = Enums.stringify_keys(metadata, true)

    with %{} = rel_me <- metadata["rel_me"],
         user_id when is_binary(user_id) <- Types.uid(user) do
      listed = verified_ids(metadata, "rel_me")
      hrefs = List.wrap(rel_me["urls"])
      verified? = Enum.any?(List.wrap(opts[:rel_me_urls]), &(&1 in hrefs))
      ids = if verified?, do: Enum.uniq(listed ++ [user_id]), else: listed

      if rel_me["verified"] == ids do
        media
      else
        metadata = put_in(metadata, ["rel_me", "verified"], ids)

        # what is saved is the page's own links, not user input, so another user's Media may be refreshed
        case maybe_apply(Bonfire.Files.Media, :update, [
               user,
               media,
               %{metadata: metadata},
               [skip_boundary_check: true]
             ]) do
          {:ok, media} -> media
          e -> error(e, "could not save who the link is verified for")
        end
      end
    else
      _ -> media
    end
  end

  defp record_rel_me(_user, media, _opts), do: media

  @doc """
  The addresses of a user's profile that a page's rel=me link must point to, for the link to count as verified for them.

  Limitation: only the local profile addresses, not other places the user may put on their page (eg. a handle on another instance).
  """
  def rel_me_urls(user), do: [URIs.url_path(user), URIs.canonical_url(user)]

  # the ids listed under `key` ("verified" for a sign-in provider, "rel_me" for the page's rel=me); an old `true` lists nobody, see `Bonfire.Social.Graph.VerifiedLinksMigration`
  defp verified_ids(metadata, "rel_me") do
    case Enums.stringify_keys(metadata, true) do
      %{"rel_me" => %{"verified" => ids}} when is_list(ids) -> ids
      _ -> []
    end
  end

  defp verified_ids(metadata, key) do
    case Enums.stringify_keys(metadata, true) do
      %{^key => ids} when is_list(ids) -> ids
      _ -> []
    end
  end

  @doc """
  Whether a link media's `metadata` says the link is verified for `user`: the user's id is listed under `rel_me.verified` (the page links back to their profile, see `add/3`) or `verified` (they signed in with the provider).

  Limitations: a link verified before the lists existed (stored as `true`) is verified for nobody, and a listed user stays listed even if the page stops linking back. Use `users_with_verified_link_on_host/1` to find users from a host instead.
  """
  def verified_for?(metadata, user) do
    # an id is compared as it is, so one that isn't a ULID is just not listed
    case if(is_binary(user), do: user, else: Types.uid(user)) do
      id when is_binary(id) ->
        id in verified_ids(metadata, "rel_me") or id in verified_ids(metadata, "verified")

      _ ->
        false
    end
  end

  defp do_add(%_user_struct{} = user, %{} = target, opts) do
    repo().transact_with(fn ->
      case create(user, target, opts) do
        {:ok, add} ->
          Social.maybe_federate(user, :update, add)

          {:ok, add}

        e ->
          error(e)
      end
    end)
    |> case do
      # eg. already aliased: look it up now that the aborted transaction is over
      {:error, _} = e ->
        case get(user, target, skip_boundary_check: true) do
          {:ok, _} = existing -> existing
          _ -> e
        end

      other ->
        other
    end
  rescue
    e in Ecto.ConstraintError ->
      error(e)
      get(user, target, skip_boundary_check: true)
  end

  @doc """
  Removes an alias relationship between a user and a target.

  ## Examples

      iex> Bonfire.Social.Graph.Aliases.remove(user, target)

  """
  def remove(user, %{} = target) do
    if exists?(user, target) do
      Edges.delete_by_both(user, Alias, target)

      # If the target is a Media nothing else references, delete it too
      maybe_delete_media(user, target)

      # TODO: update AP user?
      # Social.maybe_federate(user, :update, user)
      # ap_publish_activity(user, :update, target)
    else
      error("Does not exist")
    end
  end

  def remove(%{} = user, target) when is_binary(target) do
    with {:ok, target} <-
           Bonfire.Common.Needles.get(target,
             current_user: user,
             skip_boundary_check: true
           ) do
      remove(user, target)
    end
  end

  # A Media is shared by everyone who aliases (or attaches) the same URL, so it is deleted only once no other alias or object holds it, and only if the user may modify it.
  defp maybe_delete_media(user, %{__struct__: Bonfire.Files.Media} = target) do
    with files_media when not is_nil(files_media) <- maybe_module(Bonfire.Files.Media),
         false <- files_media.referenced_elsewhere?(target) do
      files_media.hard_delete(nil, target, current_user: user)
    else
      _ -> :ok
    end
  end

  defp maybe_delete_media(_user, _), do: :ok

  # TODO: abstract the next few functions into Edges

  @doc """
  Retrieves all aliases for a given subject.

  ## Examples

      iex> Bonfire.Social.Graph.Aliases.all_by_subject(user)
      [%Alias{}, ...]

  """
  def all_by_subject(user, opts \\ []) do
    opts
    # |> Keyword.put_new(:current_user, user)
    |> Keyword.put_new(:skip_boundary_check, true)
    |> Keyword.put_new(:preload, :object)
    |> query([subjects: user], ...)
    |> repo().many()
  end

  @doc """
  Retrieves all aliased objects for a given subject.

  ## Examples

      iex> Bonfire.Social.Graph.Aliases.all_objects_by_subject(user)
      [%Object{}, ...]

  """
  def all_objects_by_subject(user, opts \\ []) do
    all_by_subject(user, opts)
    |> Enum.map(&e(&1, :edge, :object, nil))
  end

  @doc """
  The users who have a link on `host` (or a subdomain of it, or its `www.` form) among their aliases that is verified for them: the link media's metadata lists the user under `rel_me.verified` (the page links back to their profile, see `add/3`) or `verified` (they signed in with the provider), see `verified_for?/2`.

  Reads the metadata of every link media aliased that lists someone, with no index on it, so use it for an occasional lookup, not in a feed. Limitation: a link verified before the lists existed (stored as `true`) counts for nobody. Returns users, or `[]` when there is none or `bonfire_files` isn't there.
  """
  def users_with_verified_link_on_host(host) when is_binary(host) and host != "" do
    host = String.downcase(host)

    with media when not is_nil(media) <- maybe_module(Bonfire.Files.Media) do
      from(a in Alias,
        join: e in assoc(a, :edge),
        join: m in ^media,
        on: m.id == e.object_id,
        where:
          fragment(
            "jsonb_typeof(?->'rel_me'->'verified') = 'array' AND (?->'rel_me'->'verified') <> '[]'::jsonb",
            m.metadata,
            m.metadata
          ) or
            fragment(
              "jsonb_typeof(?->'verified') = 'array' AND (?->'verified') <> '[]'::jsonb",
              m.metadata,
              m.metadata
            ),
        select: {e.subject_id, m.path, m.metadata}
      )
      |> repo().all()
      # a link counts for the users it is listed for, not for everyone who aliases it
      |> Enum.filter(fn {subject_id, path, metadata} ->
        host_of?(path, host) and verified_for?(metadata, subject_id)
      end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq()
      |> Enum.flat_map(fn id ->
        case maybe_apply(Bonfire.Me.Users, :by_id, [id]) do
          {:ok, user} -> [user]
          _ -> []
        end
      end)
    else
      _ -> []
    end
  end

  def users_with_verified_link_on_host(_), do: []

  defp host_of?(url, host) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: link_host} when is_binary(link_host) ->
        link_host = String.downcase(link_host)

        link_host == host or String.ends_with?(link_host, "." <> host) or
          String.ends_with?(host, "." <> link_host)

      _ ->
        false
    end
  end

  defp host_of?(_, _), do: false

  @doc """
  Retrieves all aliases for a given object (i.e target).

  ## Examples

      iex> Bonfire.Social.Graph.Aliases.all_by_object(object)
      [%Alias{}, ...]

  """
  def all_by_object(object, opts \\ []) do
    opts
    |> Keyword.put_new(:skip_boundary_check, true)
    |> Keyword.put_new(:preload, :subject)
    |> query([objects: object], ...)
    |> repo().many()
  end

  @doc """
  Retrieves all alias subjects for a given object (i.e target).

  ## Examples

      iex> Bonfire.Social.Graph.Aliases.all_subjects_by_object(object)
      [%Subject{}, ...]

  """
  def all_subjects_by_object(object, opts \\ [])

  def all_subjects_by_object({:provider, provider, user_external_url, _params}, opts) do
    opts = opts ++ [skip_boundary_check: true]

    if files_media = maybe_module(Bonfire.Files.Media) do
      files_media.one([path: user_external_url, media_type: to_string(provider)], opts)
      |> debug("found a match?")
      ~> all_subjects_by_object(opts)
    else
      []
    end
  end

  def all_subjects_by_object(object, opts) do
    all_by_object(object, opts)
    |> Enum.map(&e(&1, :edge, :subject, nil))
  end

  defp query_base(filters, opts) do
    filters = e(opts, :filters, []) ++ filters

    Edges.query_parent(Alias, filters, debug(opts))
    |> query_filter(Keyword.drop(filters, [:objects, :subjects]))

    # |> debug("follows query")
  end

  def query(filters, opts) do
    query_base(filters, opts)
  end

  @doc """
  Lists aliases for the current user.

  ## Examples

      iex> Bonfire.Social.Graph.Aliases.list_my_aliases(current_user)
      [%Alias{}, ...]

  """
  def list_my_aliases(current_user, opts \\ []) do
    to_options(opts)
    |> Keyword.put(:current_user, current_user)
    |> list_aliases(
      current_user,
      ...
    )
  end

  @doc """
  Lists aliases for a given user.

  ## Examples

      iex> Bonfire.Social.Graph.Aliases.list_aliases(user)
      [%Alias{}, ...]

  """
  def list_aliases(user, opts \\ []) do
    opts = to_options(opts) ++ [skip_boundary_check: true, preload: :object_profile]

    [subjects: uid!(user), object_types: opts[:type]]
    |> debug()
    |> query(opts)
    |> where([object: object], object.id not in ^e(opts, :exclude_ids, []))
    |> debug()
    |> repo().many_maybe_paginated(opts[:paginate], opts)
    # follow pointers
    |> repo().maybe_preload([edge: [:object]], opts)
    |> debug()
  end

  @doc """
  Lists entities who aliased the current user.

  ## Examples

      iex> Bonfire.Social.Graph.Aliases.list_my_aliased(current_user)
      [%AliasedEntity{}, ...]

  """
  def list_my_aliased(current_user, opts \\ []),
    do:
      list_aliased(
        current_user,
        Keyword.put(to_options(opts), :current_user, current_user)
      )

  @doc """
  Lists entities who aliased a a given user.

  ## Examples

      iex> Bonfire.Social.Graph.Aliases.list_aliased(user)
      [%AliasedEntity{}, ...]

  """
  def list_aliased(user, opts \\ []) do
    opts = to_options(opts) ++ [skip_boundary_check: true, preload: :subject]

    [objects: uid(user), subject_types: opts[:type]]
    |> query(opts)
    |> where([subject: subject], subject.id not in ^e(opts, :exclude_ids, []))
    # |> maybe_with_user_profile_only(opts)
    |> repo().many_maybe_paginated(opts[:paginate], opts)
  end

  # defp maybe_with_user_profile_only(q, true),
  #   do: where(q, [user_profile: p], not is_nil(p.id))

  # defp maybe_with_user_profile_only(q, _), do: q

  # def changeset(:create, subject, target, boundary) do
  #   Changesets.cast(%Alias{}, %{}, [])
  #   |> Edges.put_assoc(subject, target, :add, boundary)
  # end

  defp create(%{} = user, target, opts) do
    insert(user, target, opts)
  end

  defp insert(subject, object, options) do
    Edges.changeset_base(Alias, subject, object, options)
    |> Edges.insert(subject, object)
  end

  ### ActivityPub integration

  @doc """
  Initiates a move operation for migrating a local user to another instance.

  ## Examples

      iex> Bonfire.Social.Graph.Aliases.move(subject, target)
      {:ok, :moved}

  """
  # NOTE: no preload here — an `%ActivityPub.Actor{}` is not an Ecto schema (a previous
  # `maybe_preload(target, :edge)` here always raised UndefinedFunctionError when reached)
  def move(subject, %ActivityPub.Actor{} = target) do
    with {:ok, actor} <-
           ActivityPub.Actor.get_cached(pointer: subject)
           |> debug("from actor") do
      ActivityPub.move(actor, target)
    else
      e ->
        error(e, "Could not federate")
        raise "Could not federate the move"
    end
  end

  def move(subject, %Alias{} = target) do
    target = repo().maybe_preload(target, :edge)

    move(
      subject || e(target, :edge, :subject, nil) || e(target, :edge, :subject_id, nil),
      e(target.edge, :object, nil) || e(target, :edge, :object_id, nil)
    )
  end

  def move(subject, target) do
    with {:ok, target} <-
           ActivityPub.Actor.get_cached(pointer: target)
           |> debug("aliased actor") do
      move(subject, target)
    end
  end

  @doc """
  Publishes an ActivityPub activity for a move operation.

  ## Examples

      iex> Bonfire.Social.Graph.Aliases.ap_publish_activity(subject, :move, target)

  """
  def ap_publish_activity(subject, :move, target) do
    move(subject, target)
  end

  def ap_publish_activity(subject, _, _target) do
    ActivityPub.Actor.get_cached(pointer: subject)
    ~> ActivityPub.Actor.invalidate_cache()

    # TODO: send an Update activity to target
  end

  @doc """
  Processes an incoming ActivityPub Move activity.

  ## Examples

      iex> Bonfire.Social.Graph.Aliases.ap_receive_activity(subject, activity, origin_object)
      {:ok, :moved}

  """
  def ap_receive_activity(
        subject,
        %{data: %{"type" => "Move", "target" => target} = data} = _activity,
        origin_object
      ) do
    info(data, "Follows: attempt to process an incoming Move activity...")

    debug(origin_object, "origin")
    debug(target, "target")

    with adapter_utils when is_atom(adapter_utils) <-
           maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils) || {:error, :not_found},
         {:ok, origin_character} <-
           adapter_utils.get_or_fetch_character_by_ap_id(origin_object),
         # the TARGET needs resolving just as the origin does: it arrives as an ap id in the activity's JSON, and following an `%ActivityPub.Actor{}` rather than its local mirror writes that actor's UUID into `Grant.subject_id`, which is a ULID column
         {:ok, target_character} <-
           adapter_utils.get_or_fetch_character_by_ap_id(target),
         true <- id(origin_character) == id(subject),
         [:ok] <- move_following(origin_character, target_character) |> Enum.uniq() do
      {:ok, :moved}
    else
      result when is_list(result) ->
        if result
           |> debug("move_result")
           |> Enum.uniq() == [:error],
           do: {:error, :move_failed},
           else: {:ok, :moved_partially}

      {:error, _} = e ->
        e

      false ->
        error("Invalid move activity, subject and object don't match")
    end
  end

  defp move_following(origin, target) do
    Follows.all_subjects_by_object(origin)
    # |> repo().maybe_preload(character: :peered)
    # |> Enum.filter(&Social.is_local?/1)
    |> Enum.map(fn third_party_subject ->
      # someone who already follows the target is the commonest case here, not an error: people often follow both accounts around a move. A strict follow would fail for them, and the `with` would then skip the unfollow below, leaving them attached to the account that moved away
      with {:ok, _} <- Follows.maybe_follow(third_party_subject, target),
           {:ok, _} <- Follows.unfollow(third_party_subject, origin) do
        :ok
      else
        # A follower on another server: their follow is theirs to move, and the `Undo{Follow}` would have to be signed with their key. So this one did not move, which is what the caller counts, but it is the expected answer rather than a fault and does not deserve an error log.
        {:ignore, reason} ->
          debug(reason, "leaving this follower where they are")
          :error

        e ->
          error(e)
          :error
      end
    end)
  end
end
