defmodule Bonfire.Social.Graph.Follows do
  @moduledoc """
  Module for handling follow relationships in the Bonfire social graph.
  """

  alias Bonfire.Data.Social.Follow
  alias Bonfire.Data.Social.Request
  alias Bonfire.Data.Edges.Edge

  # alias Bonfire.Me.Boundaries
  alias Bonfire.Me.Characters
  # alias Bonfire.Me.Users

  alias Bonfire.Social.Activities
  alias Bonfire.Social.Edges
  alias Bonfire.Social.FeedActivities
  # alias Bonfire.Social.Feeds
  alias Bonfire.Social
  alias Bonfire.Social.Requests

  # alias Bonfire.Data.Identity.User
  # alias Ecto.Changeset
  # alias Needle.Changesets
  import Bonfire.Boundaries.Queries
  import Untangle
  use Arrows
  use Bonfire.Common.Utils
  use Bonfire.Common.Repo

  @behaviour Bonfire.Common.QueryModule
  @behaviour Bonfire.Common.ContextModule
  def schema_module, do: Follow
  def query_module, do: Follow

  @behaviour Bonfire.Federate.ActivityPub.FederationModules
  def federation_module,
    do: [
      "Follow",
      {"Create", "Follow"},
      {"Undo", "Follow"},
      {"Delete", "Follow"},
      {"Accept", "Follow"},
      {"Reject", "Follow"}
    ]

  @hashtag_table_id "7HASHTAG1SPART0FF01KS0N0MY"

  @skip_warn_filters [
    :preload,
    :objects,
    :subjects,
    :activity_types,
    :preload_type,
    :object_types,
    :exclude_object_types,
    :subject_types,
    :current_user,
    :current_account,
    :id,
    :table_id,
    :after,
    :before,
    :paginate,
    :paginate?,
    :return,
    :stream_callback
  ]

  @doc """
  Checks if a subject is following an object.

  ## Parameters

  - `subject`: The subject (follower)
  - `object`: The object (followed)

  ## Returns

  Boolean indicating if the subject is following the object.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.following?(user, profile)
      true
  """

  # TODO: privacy
  def following?(subject, object),
    # current_user: subject)
    do: Edges.exists?(__MODULE__, subject, object, verbs: [:follow], skip_boundary_check: true)

  @doc """
  Checks if a follow request has been made.

  ## Parameters

  - `subject`: The subject (requester)
  - `object`: The object (requested)

  ## Returns

  Boolean indicating if a follow request exists.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.requested?(user, profile)
      true
  """
  def requested?(subject, object),
    do: Requests.requested?(subject, Follow, object)

  @doc """
  Checks the follow relationship status between a subject and an object.

  ## Parameters

  - `subject`: The subject (follower or requester)
  - `object`: The object (followed or requested)
  - `opts`: Additional options

  ## Returns

  - `Follow` if the subject is following the object
  - `Request` if the subject has requested to follow the object
  - `false` if there is no relationship

  ## Examples

      iex> Bonfire.Social.Graph.Follows.follow_status(user, user2)
      Follow

      iex> Bonfire.Social.Graph.Follows.follow_status(user, user3)
      Request
  """
  def follow_status(subject, object, _opts \\ []) do
    follow_table_id = Bonfire.Common.Types.table_id(Follow)

    # Create a single query that checks both Follow and Request tables
    query =
      from e in Edge,
        where: e.subject_id in ^Types.uids(subject) and e.object_id in ^Types.uids(object),
        left_join: f in Follow,
        on: f.id == e.id,
        left_join: r in Request,
        on: r.id == e.id and e.table_id == ^follow_table_id and is_nil(r.ignored_at),
        select: {f.id, r.id},
        limit: 1

    case repo().one(query) do
      {followed, _} when not is_nil(followed) -> Follow
      {_, requested} when not is_nil(requested) -> Request
      _ -> false
    end
  end

  @doc "`{followers, following}` for `user`, accepted follows only, in one query. Not read from `Bonfire.Data.Social.FollowCount`, which counts pending requests too."
  def follow_counts(user) do
    user_id = uid(user)

    from(e in accepted_follow_edges(),
      where: e.object_id == ^user_id or e.subject_id == ^user_id,
      select:
        {filter(count(e.id), e.object_id == ^user_id),
         filter(count(e.id), e.subject_id == ^user_id)}
    )
    |> repo().one()
  end

  # a pending request is an edge with Follow's table_id but no Follow row, so the join leaves it out
  defp accepted_follow_edges do
    from(e in Edge,
      join: f in Follow,
      on: f.id == e.id,
      where: e.table_id == ^Types.table_id(Follow)
    )
  end

  @doc "`follow_counts/1` for many ids: `%{id => %{object_count: followers, subject_count: following}}`, accepted follows only. Ids with none map to zeros."
  def follow_counts_many(ids) do
    ids = ids |> Types.uids() |> Enum.uniq()

    if ids == [] do
      %{}
    else
      accepted = accepted_follow_edges()

      followers =
        from(e in accepted,
          where: e.object_id in ^ids,
          group_by: e.object_id,
          select: {e.object_id, count(e.id)}
        )
        |> repo().all()
        |> Map.new()

      following =
        from(e in accepted,
          where: e.subject_id in ^ids,
          group_by: e.subject_id,
          select: {e.subject_id, count(e.id)}
        )
        |> repo().all()
        |> Map.new()

      Map.new(ids, fn id ->
        {id, %{object_count: Map.get(followers, id, 0), subject_count: Map.get(following, id, 0)}}
      end)
    end
  end

  @doc "Number of follow requests waiting for `user` (not accepted, not ignored)."
  def count_requests(user) do
    case uid(user) do
      nil ->
        0

      user_id ->
        from(r in Request,
          join: e in assoc(r, :edge),
          where: e.object_id == ^user_id,
          where: e.table_id == ^Types.table_id(Follow),
          where: is_nil(r.ignored_at),
          select: count(r.id)
        )
        |> repo().one() || 0
    end
  end

  @doc "`{users, total}`: up to `limit` people `viewer` follows who follow `target`, for \"Followed by\". Not boundary-checked, like the followers pages; if follows become hideable, this must respect it."
  def familiar_followers(viewer, target, limit \\ 3) do
    viewer_id = uid(viewer)
    target_id = uid(target)
    follow_table_id = Types.table_id(Follow)

    # rooted at User (only people, not groups or other followable things), so the profiles load in the same query and in its order; the table_id predicates let Postgres use the follows' partial unique index on (subject_id, object_id, table_id)
    rows =
      from(user in Bonfire.Data.Identity.User,
        as: :user,
        join: mine in Edge,
        on:
          mine.object_id == user.id and mine.subject_id == ^viewer_id and
            mine.table_id == ^follow_table_id,
        join: my_follow in Follow,
        on: my_follow.id == mine.id,
        join: theirs in Edge,
        on:
          theirs.subject_id == user.id and theirs.object_id == ^target_id and
            theirs.table_id == ^follow_table_id,
        join: their_follow in Follow,
        on: their_follow.id == theirs.id,
        where: user.id != ^target_id and user.id != ^viewer_id,
        order_by: [desc: mine.id],
        limit: ^limit,
        # the total in the same query, counted before the limit
        select: {user, over(count(user.id))}
      )
      |> Bonfire.Me.Users.Queries.user_proloads(:default)
      |> repo().all()

    case rows do
      [{_, total} | _] -> {Enum.map(rows, &elem(&1, 0)), total}
      [] -> {[], 0}
    end
  end

  @doc """
  Follows someone or something. In case of success, publishes to feeds and federates.

  If the user is not permitted to follow the object, or the object is
  a remote actor, it will instead send a request to follow.

  ## Parameters

  - `user`: The user who wants to follow
  - `object`: The object to be followed
  - `opts`: Additional options

  ## Returns

  `{:ok, result}` on success, `{:error, reason}` on failure.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.follow(me, user2)
      {:ok, %Follow{}}

      iex> Bonfire.Social.Graph.Follows.follow(me, user3)
      {:ok, %Request{}}
  """
  def follow(follower, object, opts \\ [])

  def follow(%{} = follower, object, opts) do
    follower = repo().preload(follower, [:character, :peered])
    opts = Keyword.put_new(to_options(opts), :current_user, follower)

    case check_follow(follower, object, opts) do
      {:local, loaded_object} ->
        info("following local, do the follow")
        follow_with_side_effects(follower, loaded_object, opts)

      # Note: we now rely on Boundaries to this instead:
      # if Social.is_local?(follower) do
      #   info("remote following local, attempting a request")
      #   Requests.request(follower, Follow, loaded_object, opts)
      # else
      #   info("local following local, attempting follow")
      #   follow_with_side_effects(follower, loaded_object, opts)
      # end

      {:remote, loaded_object} ->
        if Social.is_local?(follower) do
          info(
            "local following remote, attempting a request instead of follow (which *may* be auto-accepted by the remote instance)"
          )

          Requests.request(follower, Follow, loaded_object, opts)
        else
          warn("remote following remote, we don't record these at the moment")
          {:error, :not_permitted}
        end

      {:error, :self_follow} ->
        error("cannot follow yourself, not creating a request")
        {:error, :self_follow}

      {:request, loaded_object} ->
        info("not permitted to follow, but permitted to ask, so requesting")
        Requests.request(follower, Follow, loaded_object, opts)

      {:error, :not_permitted} ->
        info("not permitted to follow, and not permitted to ask either")
        {:error, :not_permitted}
    end
  end

  @doc """
  Makes sure a follow exists, returning the existing one if it does, and following otherwise.

  For callers that mean "be following this" rather than "record a new follow", where a repeat is ordinary rather than exceptional: Lemmy re-sends its `Follow` periodically to keep a subscription alive, and anything that couples following to another act (joining a group, say) issues it without knowing whether one is already there.

  Answering from the existing row costs one indexed lookup and skips the boundary check, the transaction and the side effects, none of which have anything to decide about an act that already happened. Going through `follow/3` instead costs four round trips, an `Ecto.ConstraintError` with its stacktrace and an error log line, all for a normal occurrence.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.maybe_follow(me, already_followed)
      {:ok, %Follow{}}
  """
  def maybe_follow(follower, object, opts \\ []) do
    case get(follower, object, skip_boundary_check: true) do
      {:ok, existing} -> {:ok, existing}
      _ -> follow(follower, object, opts)
    end
  end

  @doc "The GraphQL mutation for `action` (`:follow` or `:unfollow`), taking the followed object's id (`$id`): run by the Mastodon API's follow and unfollow, and by `nomad/4` through GraphQL, so both send the same."
  def graphql_document(:follow), do: "mutation($id: String!) { follow(id: $id) { id } }"
  def graphql_document(:unfollow), do: "mutation($id: String!) { unfollow(id: $id) }"

  @doc "Runs `action` (`:follow` or `:unfollow`) through `Bonfire.Federate.ActivityPub.Nomad`, as `follow/3` or `unfollow/3` do: for a local `current_user` it runs them; through our GraphQL API (`graphql_document/1`) when the opts ask for it (`nomad_transport: :graphql`); for a user from elsewhere with a token for their server's Mastodon API in `opts` (`mastodon_api_token`), it acts through that API; for anyone else, it refuses (`{:error, {:not_supported, action, transport}}`)."
  def nomad(action, subject, object, opts \\ [])

  def nomad(:follow = action, follower, object, opts) do
    if nomad = maybe_module(Bonfire.Federate.ActivityPub.Nomad) do
      nomad.run(action, [follower, object, opts],
        local: &follow/3,
        graphql: {graphql_document(action), &graphql_variables/3},
        mastodon_api: action
      )
    else
      {:error, :not_found}
    end
  end

  def nomad(:unfollow = action, user, object, opts) do
    if nomad = maybe_module(Bonfire.Federate.ActivityPub.Nomad) do
      nomad.run(action, [user, object, opts],
        local: &unfollow/3,
        graphql: {graphql_document(action), &graphql_variables/3},
        mastodon_api: action
      )
    else
      {:error, :not_found}
    end
  end

  # the followed object as the API that runs the document can find it: its URI as given, or for a remote Bonfire (a token for its API) our object's canonical URL, as its ids are not ours; else our id
  defp graphql_variables(_subject, address, _opts) when is_binary(address),
    do: %{"id" => address}

  defp graphql_variables(_subject, object, opts) do
    if is_binary(opts[:bonfire_graphql_token]),
      do: %{"id" => Bonfire.Common.URIs.canonical_url(object)},
      else: %{"id" => uid(object)}
  end

  @doc """
  Follows multiple objects at once, optimizing some operations.

  ## Parameters

  - `follower`: The user who wants to follow
  - `objects`: List of objects to be followed
  - `opts`: Additional options

  ## Returns

  `[{"object1_id", {:ok, result}}, {"object2_id", {:error, msg}}, ...]`

  ## Examples

      iex> batch_follow(me, [user1, user2])
      [{:ok, %Follow{}, ...], {:ok, %Request{}}]
  """
  def batch_follow(%{} = follower, objects, opts \\ []) when is_list(objects) do
    follower = repo().preload(follower, [:character, :peered])
    opts = Keyword.put_new(to_options(opts), :current_user, follower)

    # Group objects by follow type
    objects_to_action =
      Enum.map(objects, &check_follow(follower, &1, opts))
      |> debug("mapped")
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> debug("objects_to_action")

    # # Handle local follows in bulk
    # only these are followed now, so only these get the circle and graph side effects (the originals may be bare ids, or people who are only asked)
    local_objects = objects_to_action[:local] || []

    follows =
      local_objects
      |> Enum.map(fn object ->
        #  FIXME: don't recompute follower's feed_ids every iteration
        opts_for_object = opts_for_follow(follower, object, opts)
        {id(object), do_follow(follower, object, opts_for_object)}
      end)
      |> do_side_effects(follower, local_objects, opts)

    # Remote objects become requests because the far side decides; `:request` ones because following was refused but asking is permitted. Objects that permit neither are absent from both groups and so are simply not acted on.
    requests =
      ((objects_to_action[:remote] || []) ++ (objects_to_action[:request] || []))
      |> Enum.map(fn object ->
        {id(object), Requests.request(follower, Follow, object, opts)}
      end)

    follows ++ requests
  end

  defp skip_boundary_check_type?(object) do
    types = Application.get_env(:bonfire_social_graph, :skip_boundary_check_types, [])

    Enum.any?(types, fn type ->
      Bonfire.Common.Types.object_type(object) == type
    end)
  end

  defp check_follow(follower, object, opts) do
    # debug(opts)
    # debug(id(follower))
    # debug(id(object))
    skip? = skip_boundary_check?(opts, object)
    # debug(skip?)
    skip? =
      skip? == true ||
        (skip? == :admins and
           maybe_apply(Bonfire.Me.Accounts, :is_admin?, follower, fallback_return: nil) == true) ||
        skip_boundary_check_type?(object)

    opts =
      opts
      # always `:follow`, as the struct path's `permitted_follow_or_request/3` asks: a caller-supplied `:verbs` was honoured here only, so the two paths could answer differently, and no caller passes one
      |> Keyword.put(:verbs, [:follow])
      |> Keyword.put_new(:current_user, follower)
      |> Keyword.put_new(:skip_boundary_check, skip?)
      |> info("check_follow opts")

    follower_id = Enums.id(follower)

    # Bonfire.Boundaries.Debug.debug_user_circles(follower)
    # |> info("load_query circles for current_user")

    # Bonfire.Boundaries.Debug.debug_object_acls(follower) |> info("load_query circles on object")
    # Bonfire.Boundaries.Debug.debug_object_acls(object) |> info("load_query ACLs on object")

    case uid(object |> info("object to look up")) |> info("object uid to look up") do
      id when id == follower_id ->
        error(follower_id, "cannot follow yourself")
        {:error, :self_follow}

      # already loaded, so nothing to fetch: one query answers `:follow` and `:request` together
      id when is_binary(id) and is_struct(object) ->
        permitted_follow_or_request(follower, object, skip?)

      # only an id: `load_pointer/2` fuses the fetch with the `:follow` check into a single query, so asking about `:request` is deferred to the path where it was refused
      id when is_binary(id) ->
        case Bonfire.Boundaries.load_pointer(id, opts) |> debug("loaded_pointer") do
          loaded when is_struct(loaded) ->
            local_or_remote_object(loaded)

          _ ->
            # following was refused, so ask the same question again for `:request`. `load_pointer/2` fuses fetching with the check, so this stays one query and yields the loaded object, which the request needs anyway.
            case Bonfire.Boundaries.load_pointer(id, Keyword.put(opts, :verbs, [:request]))
                 |> debug("loaded_pointer for request") do
              loaded when is_struct(loaded) -> {:request, loaded}
              _ -> {:error, :not_permitted}
            end
        end

      # not an id: a URI or a handle (as a client that knows only the address gives it), fetched through federation if not known here yet; else a username
      _ ->
        case object_by_address(object, opts) do
          found when is_struct(found) -> check_follow(follower, found, opts)
          _ -> {:error, :not_permitted}
        end
    end
  end

  # not an id: a URL is what it names, else a username (`user@host`, or a local one), through federation, which fetches either if not known here yet; `nil` if nothing
  defp object_by_address("http" <> _ = url, _opts),
    do: through_federation(:get_or_fetch_and_create_by_uri, url)

  defp object_by_address(username, opts) when is_binary(username) do
    through_federation(:get_or_fetch_and_create_by_username, username) ||
      maybe_apply(Characters, :by_username, [username, opts], fallback_return: nil)
  end

  defp object_by_address(_address, _opts), do: nil

  defp through_federation(fun, address) do
    case maybe_apply(Bonfire.Federate.ActivityPub.AdapterUtils, fun, [address],
           fallback_return: nil
         ) do
      {:ok, found} when is_struct(found) -> found
      found when is_struct(found) -> found
      _ -> nil
    end
  end

  defp opts_for_follow(%{} = follower, %{} = object, opts) do
    # the follower too, when this follow answers a request of theirs they had to wait on (`accept_follow/2`): they are told it was granted
    notified = if opts[:notify_requester], do: [object, follower], else: [object]

    to_feeds = [
      # we include follows in feeds, since user has control over whether or not they want to see them in settings
      outbox: [follower],
      notifications: notified
    ]

    to_feeds_ids = FeedActivities.get_publish_feed_ids(to_feeds)

    # compute notification-only feed IDs separately so we only notify who is meant to be told: the followed user, and the follower of a request that was granted
    notify_feed_ids =
      FeedActivities.get_publish_feed_ids(notifications: notified)
      |> uids()

    Keyword.merge(
      [
        # TODO: make configurable (currently public is required so follows can be listed by AP adapter)
        boundary: "public",
        # also allow the followed user to see it
        to_circles: [id(object)],
        # put it in our outbox and their notifications
        to_feeds: to_feeds,
        # FIXME: should not compute feed ids twice (also done when casting the edge activity)
        to_feeds_ids: to_feeds_ids,
        notify_feed_ids: notify_feed_ids
      ],
      opts
    )
  end

  defp follow_with_side_effects(%{} = follower, %{} = object, opts) do
    opts = opts_for_follow(follower, object, opts)

    case do_follow(follower, object, opts) do
      # nothing happened, so nothing is pushed or federated: the feed entry is already there and re-federating would try to insert an AP object that exists
      {:already, follow} ->
        {:ok, follow}

      {:ok, follow} ->
        with [ok: follow] <- do_side_effects([follow], follower, [object], opts) do
          maybe_apply(Bonfire.Social.LivePush, :emit_live, [
            follow,
            opts[:to_feeds_ids],
            [
              # shown as being about who was followed, rather than about the follow
              object: object,
              push_to_thread: false,
              notify: opts[:notify_feed_ids] || true
            ]
          ])

          {:ok, follow}
        end

      other ->
        other
    end
  end

  # Notes for future refactor:
  # * Make it pay attention to options passed in
  # * When we start allowing to follow things that aren't users, we might need to adjust the circles.
  # * Figure out how to avoid the advance lookup and ensuing race condition.
  defp do_follow(%{} = follower, %{} = object, opts) do
    # the "did they already follow?" recovery has to happen AFTER the transaction, not inside it: a duplicate follow trips the unique index, which aborts the transaction, and Postgres then refuses every further command in it (`25P02`), so a lookup attempted in there cannot see the follow that is sitting right in the table. Recovering outside is what makes a repeat follow idempotent rather than an `{:error, :not_found}` that no caller can act on.
    case repo().transact_with(fn -> create(follower, object, opts) end) do
      {:ok, follow} ->
        {:ok, follow}

      e ->
        error(e)

        case maybe_already_followed(follower, object) do
          # distinguished from a fresh follow so the caller can skip the side effects of an act that did not happen
          {:ok, existing} -> {:already, existing}
          other -> other
        end
    end
  end

  def do_side_effects(follows, follower, objects, opts) do
    # bust the cache for computing feeds
    invalidate_followed_outboxes_cache(id(follower))

    # NOTE: skipping the push for batch follows for now, to avoid spamming feeds
    # to_feed_ids = FeedActivities.get_publish_feed_ids(to_feeds)
    #   if to_feed_ids !=[], do: maybe_apply(Bonfire.Social.LivePush, :push_activity_object, [
    #     to_feed_ids,
    #     follow,
    #     object,
    #     [push_to_thread: false, notify: true]
    #   ])

    ## Batch insert into circles

    follower_type = Types.object_type(follower)

    if follower_type == Bonfire.Data.Identity.User do
      user_objects =
        Enum.filter(objects, fn object ->
          case Types.object_type(object) do
            Bonfire.Data.Identity.User -> true
            _ -> false
          end
        end)

      Bonfire.Boundaries.Circles.add_to_circles(
        objects,
        Bonfire.Boundaries.Circles.get_stereotype_circles(follower, :followed),
        skip_boundary_check: true
      )

      Bonfire.Boundaries.Circles.add_to_circles(
        follower,
        Bonfire.Boundaries.Circles.get_stereotype_circles(
          user_objects,
          :followers
        ),
        skip_boundary_check: true
      )

      # insert into graph database
      Bonfire.Social.Graph.graph_add(follower, user_objects, Follow)
    end

    # Handle federation
    if opts[:incoming] != true do
      Enum.map(follows, fn
        {object_id, {:ok, follow}} ->
          {object_id, Social.maybe_federate_and_gift_wrap_activity(follower, follow)}

        {:ok, %Follow{} = follow} ->
          Social.maybe_federate_and_gift_wrap_activity(follower, follow)

        %Follow{} = follow ->
          Social.maybe_federate_and_gift_wrap_activity(follower, follow)

        other ->
          other
      end)
    else
      Enum.map(follows, fn
        {object_id, {:ok, follow}} ->
          {object_id, follow}

        {:ok, %Follow{} = follow} ->
          {:ok, follow}

        %Follow{} = follow ->
          {:ok, follow}

        other ->
          other
      end)
    end
  end

  @doc """
  Accepts a follow request, publishes to feeds and federates.

  ## Parameters

  - `subject`: The requester
  - `opts`: Additional options including the current user

  ## Returns

  `{:ok, follow}` on success, `{:error, reason}` on failure.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.accept_from(requester, current_user: acceptor)
      {:ok, %Follow{}}
  """
  def accept_from(subject, opts) do
    Requests.get(subject, Follow, current_user_required!(opts), opts)
    |> debug()
    ~> accept(opts)
  end

  @doc """
  Accepts a follow request, publishes to feeds and federates.

  Callers that list asks without telling them apart (a notification's Accept button) send every kind here, so a join or quote request is handed on to what accepts it, and any other kind is refused while still pending. Accepted as a follow, a join request would make a follower and no member.

  ## Parameters

  - `request`: A `Request` struct or its ID
  - `opts`: Additional options including the current user

  ## Returns

  `{:ok, follow}` on success (or whatever the handed-on accept answers), `{:error, reason}` on failure.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.accept(request, current_user: acceptor)
      {:ok, %Follow{}}
  """
  def accept(request, opts) do
    follow_table = Bonfire.Common.Types.table_id(Follow)
    join_verb = Bonfire.Boundaries.Verbs.get_id!(:join)
    quote_verb = Bonfire.Social.Quotes.quote_verb_id()

    # loaded once, through the permission-checked fetch, then passed on as a struct so nothing downstream loads it again
    with {:ok, request} <- Requests.requested(request, opts) do
      case Requests.edge(request) do
        %{table_id: ^follow_table} = edge ->
          with :ok <- may_decide_follow_request?(edge, opts), do: accept_follow(request, opts)

        %{table_id: ^join_verb} ->
          decide_join_request(:accept_request, :accept_join_request, request, opts) ||
            error(request, l("Groups are not enabled, so a join request cannot be accepted"))

        %{table_id: ^quote_verb} ->
          Bonfire.Social.Quotes.accept(request, opts)

        nil ->
          error(request, l("Could not find the request to accept"))

        edge ->
          error(
            edge,
            l("Sorru, this is not a kind of request that enabled extensions know how to accept")
          )
      end
    end
  end

  # A request to join is for an event (asking to attend it) or for a group. Events are asked first: they answer `:not_for_events` for any other, which goes on to the group. Neither extension being enabled is `nil`.
  defp decide_join_request(event_fun, group_fun, request, opts) do
    admin = current_user_required!(opts)

    case maybe_apply(Bonfire.Gatherings.RSVPs, event_fun, [admin, request, opts],
           fallback_return: :not_for_events
         ) do
      :not_for_events ->
        maybe_apply(Bonfire.Classify.Categories, group_fun, [admin, request, opts],
          fallback_return: nil
        )

      decided ->
        decided
    end
  end

  # Only the one asked (or a moderator of a group asked to be followed) answers a follow request: the requester can read their own request, so being able to load it is not enough
  defp may_decide_follow_request?(%{object_id: object_id}, opts) do
    current_user = current_user_required!(opts)

    if skip_boundary_check?(opts) == true or object_id == id(current_user) or
         Bonfire.Boundaries.can?(current_user, :mediate, object_id) do
      :ok
    else
      error(object_id, :not_permitted)
    end
  end

  defp accept_follow(request, opts) do
    debug(opts, "opts")

    with {:ok, %{edge: %{object: object, subject: follower}} = request} <-
           Requests.accept_and_delete(request, Follow, opts),
         # asked before the follow exists. A caller whose own follow is only half of something else (a join) says `notify_requester: false`, and tells them once itself
         opts =
           Keyword.put(
             opts,
             :notify_requester,
             Keyword.get(opts, :notify_requester, true) and requester_to_notify?(follower, object)
           ),
         {:ok, follow} <-
           follow_with_side_effects(follower, object, opts) |> debug("accept_do_follow"),
         :ok <-
           if(opts[:incoming] != true,
             do:
               Requests.ap_publish_activity(
                 e(follow.edge, :object, nil) || follow.edge.object_id,
                 {:accept_to, follower},
                 request
               ),
             else: :ok
           ) do
      {:ok, follow}
    else
      e ->
        error(e, l("An error occurred while accepting the follow request"))
    end
  end

  # Only someone here has a notifications feed to tell, and only a follow they could not make themself was waiting for an answer (one boundary query), so an account that is open to followers tells them nothing they did not see happen
  defp requester_to_notify?(follower, object) do
    # not a group: following one is joining it, where being let in is told once, as a member
    not group?(object) and Social.is_local?(follower) and
      not Bonfire.Boundaries.can?(follower, :follow, object)
  end

  # a pointer to a category is told apart by its type, which `object_type/1` reads from the category's own table
  defp group?(object), do: Types.object_type(object) == :group

  def reject(follower, followed, opts \\ []) do
    incoming? = opts[:incoming] == true

    case Requests.get(follower, Follow, followed, skip_boundary_check: true) do
      {:ok, request} ->
        with {:ok, _} <- end_request(request, follower, followed, opts), do: {:ok, request}

      # an incoming Reject can reach this twice for one answer, and the first already ended the request: nothing left to end is the answer it wanted, where ignoring it again (the old behaviour, which kept the request) found it every time
      {:error, :not_found} when incoming? ->
        {:ok, nil}

      other ->
        other
    end
  end

  # The followed account's own answer (`incoming: true`) ends the request, as an accept does, so the requester can ask again and their button no longer shows it. A local decline (the followed here ignoring or rejecting) only marks it ignored, which stays silent to the requester
  defp end_request(request, follower, followed, opts) do
    if opts[:incoming] == true do
      Requests.unrequest(follower, Follow, followed)
    else
      # this was for an incoming Reject too, which left the request behind, still counted as pending by the requester's button
      ignore(request, opts ++ [current_user: followed])
    end
  end

  @doc """
  Unfollows someone or something.

  ## Parameters

  - `user`: The user who wants to unfollow
  - `object`: The object to be unfollowed
  - `opts`: Additional options

  ## Returns

  `{:ok, _}` from each of its three success paths, or `{:error, _}` when there was neither a follow nor a pending request to undo.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.unfollow(me, user2)
      {:ok, 1}
  """
  def unfollow(user, object, opts \\ [])

  def unfollow(user, %{} = object, opts) do
    if following?(user, object) do
      deleted_edges =
        Edges.delete_by_both(user, Follow, object)
        |> debug("deleted")

      # delete the follow activity & feed entries
      deleted_activities = Activities.delete_by_subject_verb_object(user, :follow, object)

      invalidate_followed_outboxes_cache(id(user))

      Bonfire.Boundaries.Circles.get_stereotype_circles(user, :followed)
      ~> Bonfire.Boundaries.Circles.remove_from_circles(object, ..., skip_boundary_check: true)

      Bonfire.Boundaries.Circles.get_stereotype_circles(object, :followers)
      ~> Bonfire.Boundaries.Circles.remove_from_circles(user, ..., skip_boundary_check: true)

      Bonfire.Social.Graph.graph_remove(user, object, Follow)

      # a bell on someone is only offered while following them, so it goes with the follow
      Bonfire.Common.Utils.maybe_apply(Bonfire.Notify.Bells, :disable, [user, object],
        fallback_return: nil
      )

      if opts[:incoming] != true,
        do: ap_publish_activity(user, :delete, object),
        else: Enums.first_ok_or_error([deleted_edges, deleted_activities])
    else
      if requested?(user, object) do
        with {:ok, _} = unrequested <- Requests.unrequest(user, Follow, object) do
          # the remote is still holding the Follow we sent, and only an Undo of it withdraws the request there: otherwise accepting it later makes us follow someone we chose not to
          if opts[:incoming] != true, do: ap_publish_activity(user, :delete, object)

          unrequested
        end
      else
        error("Cannot unfollow because not following")
      end
    end
  end

  def unfollow(%{} = user, object, opts) when is_binary(object) do
    with {:ok, object} <-
           Bonfire.Common.Needles.get(object,
             current_user: user,
             skip_boundary_check: true
           ) do
      unfollow(user, object, opts)
    end
  end

  @doc """
  Ignores a follow request.

  As with `accept/2`, a join request is handed on to the group, which checks the decider may mediate it.

  ## Parameters

  - `request`: The request to ignore
  - `opts`: Additional options

  ## Returns

  Result of the ignore operation.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.ignore(request, current_user: user)
      {:ok, ignored_request}
  """
  def ignore(request, opts) do
    join_verb = Bonfire.Boundaries.Verbs.get_id!(:join)
    follow_table = Bonfire.Common.Types.table_id(Follow)

    # loaded once, as in `accept/2`
    with {:ok, request} <- Requests.requested(request, opts) do
      case Requests.edge(request) do
        %{table_id: ^join_verb} ->
          decide_join_request(:decline_request, :ignore_join_request, request, opts) ||
            error(request, l("Groups are not enabled, so a join request cannot be declined"))

        %{table_id: ^follow_table} = edge ->
          with :ok <- may_decide_follow_request?(edge, opts), do: Requests.ignore(request, opts)

        _ ->
          Requests.ignore(request, opts)
      end
    end
  end

  @doc """
  Gets a follow relationship between a subject and an object, if one exists.

  ## Parameters

  - `subject`: The subject (follower)
  - `object`: The object (followed)
  - `opts`: Additional options

  ## Returns

  `{:ok, follow}` if found, `{:error, :not_found}` otherwise.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.get(user, profile)
      {:ok, %Follow{}}
  """
  def get(subject, object, opts \\ []),
    do: Edges.get(__MODULE__, subject, object, opts)

  @doc """
    Gets a follow relationship between a subject and an object, raising an error if not found.
  """
  def get!(subject, object, opts \\ []),
    do: Edges.get!(__MODULE__, subject, object, opts)

  # TODO: abstract the next few functions into Edges

  @doc """
  Lists all follows by a subject.

  ## Parameters

  - `user`: The user whose follows to list
  - `opts`: Additional options

  ## Returns

  List of follows.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.all_by_subject(user)
      [%Follow{}, ...]
  """
  def all_by_subject(user, opts \\ []) do
    opts
    # |> Keyword.put_new(:current_user, user)
    |> Keyword.put_new(:preload, :object_character)
    |> query([subjects: user], ...)
    |> repo().many()
    |> debug("follows by subject")
  end

  @doc """
  Whether this user follows anybody at all.

  For callers that only want the yes or no, such as offering somebody a nudge to follow their first person: Postgres stops at the first row, and nothing is loaded or preloaded to be thrown away.

      iex> Bonfire.Social.Graph.Follows.any_by_subject?(user)
      true
  """
  def any_by_subject?(user) do
    query([subjects: user], skip_boundary_check: true)
    |> repo().exists?()
  end

  @doc """
  Lists all objects followed by a subject.

  ## Parameters

  - `user`: The user whose followed objects to list
  - `opts`: Additional options

  ## Returns

  List of followed objects.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.all_objects_by_subject(user)
      [%FollowedObject{}, ...]
  """
  def all_objects_by_subject(user, opts \\ []) do
    all_by_subject(user, opts)
    |> Enum.map(&(e(&1, :edge, :object, nil) || &1))
  end

  @doc """
  Lists all follows for an object.

  ## Parameters

  - `user`: The object whose followers to list
  - `opts`: Additional options

  ## Returns

  List of follows.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.all_by_object(user)
      [%Follow{}, ...]
  """
  def all_by_object(user, opts \\ []) do
    opts
    # |> Keyword.put_new(:current_user, user)
    |> Keyword.put_new(:preload, :subject_character)
    |> query([objects: user], ...)
    |> where([edge: edge], edge.subject_id not in ^e(opts, :exclude_ids, []))
    |> repo().many()
    |> debug("follows by object")
  end

  @doc """
  Lists all subjects following an object.

  ## Parameters

  - `user`: The object whose followers to list
  - `opts`: Additional options

  ## Returns

  List of follower subjects.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.all_subjects_by_object(user)
      [%FollowerSubject{}, ...]
  """
  def all_subjects_by_object(user, opts \\ []) do
    all_by_object(user, opts)
    |> Enum.map(&(e(&1, :edge, :subject, nil) || &1))
  end

  @doc """
  One page of follower subject ids for an object, paged and ordered in SQL (newest follow
  first), keeping `all_subjects_by_object/2` visibility semantics.
  Opts: `page:` (default 1), `page_size:` (default 10), plus the usual follow-query opts.
  """
  def page_follower_ids(object, opts \\ []) do
    opts = to_options(opts)

    followers_ids_query(object, opts)
    |> page_of_ids(opts)
  end

  @doc "Number of followers of an object (same visibility semantics as `page_follower_ids/2`), counted in SQL."
  def count_followers(object, opts \\ []) do
    opts = to_options(opts)

    followers_ids_query(object, opts)
    |> count_edge_ids()
  end

  @doc "Followed-side sibling of `page_follower_ids/2`: one page of followed object ids for a subject."
  def page_followed_ids(subject, opts \\ []) do
    opts = to_options(opts)

    followed_ids_query(subject, opts)
    |> page_of_ids(opts)
  end

  @doc """
  Which of these objects a subject follows, as their ids, in one query (a batch `following?/2`). Requests still waiting are not follows, so are not in it. No boundary check, as in `following?/2`: whose follow it is is the question asked.
  """
  def followed_ids(subject, objects) do
    case objects |> List.wrap() |> Enum.map(&uid/1) |> Enum.reject(&is_nil/1) do
      [] ->
        []

      object_ids ->
        query([subjects: subject, objects: object_ids],
          preload: :object_id_only,
          skip_boundary_check: true
        )
        |> repo().many()
        |> List.flatten()
    end
  end

  @doc "Number of objects a subject follows — see `count_followers/2`."
  def count_followed(subject, opts \\ []) do
    opts = to_options(opts)

    followed_ids_query(subject, opts)
    |> count_edge_ids()
  end

  defp followers_ids_query(object, opts) do
    opts
    |> Keyword.put_new(:preload, :subject_id_only)
    |> then(&query([objects: object], &1))
    |> where([edge: edge], edge.subject_id not in ^e(opts, :exclude_ids, []))
  end

  defp followed_ids_query(subject, opts) do
    opts
    |> Keyword.put_new(:preload, :object_id_only)
    |> then(&query([subjects: subject], &1))
  end

  defp page_of_ids(q, opts) do
    # clamp: pages are 1-based, and `(page - 1) * page_size` must never reach SQL as a negative
    # OFFSET (Postgres rejects it) — callers may pass user-supplied page numbers
    page = max(opts[:page] || 1, 1)
    page_size = max(opts[:page_size] || 10, 1)

    q
    |> order_by([edge: edge], desc: edge.id)
    |> limit(^page_size)
    |> offset(^((page - 1) * page_size))
    |> repo().many()
    |> List.flatten()
  end

  defp count_edge_ids(q) do
    q
    |> Ecto.Query.exclude(:select)
    |> Ecto.Query.exclude(:order_by)
    |> Ecto.Query.exclude(:preload)
    |> Ecto.Query.exclude(:distinct)
    |> select([edge: edge], count(edge.id))
    |> repo().one() || 0
  end

  @doc """
  Lists all followed outboxes for a user.

  ## Parameters

  - `user`: The user whose followed outboxes to list
  - `opts`: Additional options

  ## Returns

  List of followed outbox IDs.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.all_followed_outboxes(user)
      ["outbox_id_1", ...]

      iex> Bonfire.Social.Graph.Follows.all_followed_outboxes(user, include_followed_categories: true)
      ["outbox_id_1", "category_outbox_id_1", ...]
  """

  def all_followed_outboxes(user, opts \\ []) do
    Cache.maybe_apply_cached(
      &fetch_all_followed_outboxes/2,
      [user, opts],
      opts ++ [cache_key: "my_followed:#{opts[:include_followed_categories] == true}:#{id(user)}"]
    )
  end

  defp invalidate_followed_outboxes_cache(user) do
    Cache.remove("my_followed:true:#{id(user)}")
    Cache.remove("my_followed:false:#{id(user)}")
  end

  defp fetch_all_followed_outboxes(user, opts) do
    :telemetry.span([:bonfire, :follows, :fetch_all_followed_outboxes], %{}, fn ->
      result =
        if(opts[:include_followed_categories] != true,
          do: opts ++ [filters: [exclude_object_types: Bonfire.Classify.Category]],
          else: opts
        )
        |> all_objects_by_subject(user, ...)
        |> debug("fetched followed objects")
        |> Enum.map(
          &(e(&1, :character, :outbox_id, nil) ||
              (e(&1, :table_id, nil) == @hashtag_table_id && id(&1)) || nil)
        )
        |> Enum.reject(&is_nil/1)

      {result, %{count: length(result)}}
    end)
  end

  # defp query_base(filters, opts) do
  #   vis = filter_invisible(current_user(opts))
  #   from(f in Follow, join: v in subquery(vis), on: f.id == v.object_id)
  #   |> proload(:edge)
  #   |> query_filter(filters)
  # end

  defp query_base(filters, opts) do
    filters = e(opts, :filters, []) ++ filters

    Edges.query_parent(Follow, filters, opts)
    |> query_filter(Keyword.drop(filters, @skip_warn_filters))

    # |> debug("follows query")
  end

  @doc """
  Queries follows based on filters and options.

  ## Parameters

  - `filters`: List of filters to apply to the query
  - `opts`: Additional query options

  ## Returns

  An Ecto query for follows.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.query([my: :objects], current_user: user)
      # following

      iex> Bonfire.Social.Graph.Follows.query([my: :followers], current_user: user)
      # followers
  """
  def query([my: :objects], opts),
    do: query([subjects: current_user_required!(opts)], opts)

  def query([my: :followers], opts),
    do: query([objects: current_user_required!(opts)], opts)

  def query(filters, opts) do
    query_base(filters, opts)
  end

  @doc """
  Lists followed objects for the current user.

  ## Parameters

  - `current_user`: The current user
  - `opts`: Additional options

  ## Returns

  List of followed objects.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.list_my_followed(current_user)
      [%Object{}, ...]
  """
  def list_my_followed(current_user, opts \\ []),
    do:
      list_followed(
        current_user,
        Keyword.put(to_options(opts), :current_user, current_user)
      )

  @doc """
  Lists followed objects for a given user.

  ## Parameters

  - `user`: The user whose followed objects to list
  - `opts`: Additional options

  ## Returns

  List of followed objects.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.list_followed(user)
      [%Object{}, ...]
  """
  def list_followed(user, opts \\ []) do
    # TODO: configurable boundaries for follows
    opts =
      to_options(opts) ++
        [
          skip_boundary_check: true,
          preload: opts[:preload] || :object_profile
        ]

    [
      subjects: uid(user),
      object_types: opts[:type],
      exclude_object_types: opts[:exclude_object_types]
    ]
    |> query(opts)
    |> where([object: object], object.id not in ^e(opts, :exclude_ids, []))
    |> debug("listing followed query")
    # |> maybe_with_followed_profile_only(opts)
    |> repo().many_maybe_paginated(opts[:paginate], opts)
  end

  @doc """
  Lists followers for the current user.

  ## Parameters

  - `current_user`: The current user
  - `opts`: Additional options

  ## Returns

  List of followers.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.list_my_followers(current_user)
      [%User{}, ...]
  """
  def list_my_followers(current_user, opts \\ []),
    do:
      list_followers(
        current_user,
        Keyword.put(to_options(opts), :current_user, current_user)
      )

  @doc """
  Lists followers for a given user.

  ## Parameters

  - `user`: The user whose followers to list
  - `opts`: Additional options

  ## Returns

  List of followers.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.list_followers(user)
      [%User{}, ...]
  """
  def list_followers(user, opts \\ []) do
    opts =
      to_options(opts) ++ [skip_boundary_check: true, preload: opts[:preload] || :subject_profile]

    [objects: uid(user), subject_types: opts[:type]]
    |> query(opts)
    |> where([edge: edge], edge.subject_id not in ^e(opts, :exclude_ids, []))
    # |> maybe_with_follower_profile_only(opts)
    |> repo().many_maybe_paginated(opts[:paginate], opts)
  end

  # defp maybe_with_follower_profile_only(q, true),
  #   do: where(q, [follower_profile: p], not is_nil(p.id))

  # defp maybe_with_follower_profile_only(q, _), do: q

  # def changeset(:create, subject, object, boundary) do
  #   Changesets.cast(%Follow{}, %{}, [])
  #   |> Edges.put_assoc(subject, object, :follow, boundary)
  # end

  # defp local_or_remote_object(id) when is_binary(id) do
  #   Bonfire.Common.Needles.get(id, skip_boundary_check: true)
  #   ~> local_or_remote_object()
  # end
  # Used when the object is ALREADY loaded, so no fetch is needed and one query can answer both verbs at once.
  # Whether asking is allowed is a real question, not a fallback: `cannot_request`, `cannot_participate_or_request` and an `invite_only` group granting no `:request` all mean "you may not even ask". `permitted_verbs_on/3` keeps negative precedence and circle expansion in SQL, which is where deciding this from grouped grant rows in Elixir would drop a denial.
  defp permitted_follow_or_request(_follower, object, true = _skip?),
    do: local_or_remote_object(object)

  defp permitted_follow_or_request(follower, object, _skip?) do
    verbs =
      Bonfire.Boundaries.Queries.permitted_verbs_on(follower, object, [:follow, :request])
      |> debug("permitted verbs for follow")

    cond do
      :follow in verbs -> local_or_remote_object(object)
      :request in verbs -> {:request, object}
      true -> {:error, :not_permitted}
    end
  end

  defp local_or_remote_object(object) do
    # `prune: true` because this list is a superset across everything that can be followed, and not all of it is actor-shaped: a Hashtag has no `character`, no `peered` and no `created`, so asking for them unpruned raises rather than answering the locality question these preloads are here for
    object =
      repo().maybe_preload(object, [:character, :peered, created: [creator: :peered]],
        prune: true
      )
      |> info("preloaded object for follow")

    if Social.is_local?(object) |> info("local_or_remote_object is local?") do
      {:local, object}
    else
      {:remote, object}
    end
  end

  defp maybe_already_followed(user, object) do
    case get(user, object, skip_boundary_check: true) do
      {:ok, follow} ->
        debug("the user already follows this object")
        {:ok, follow}

      _e ->
        debug("the user DOES NOT already follows this object, check if a request exists")
        Requests.get(user, Follow, object, skip_boundary_check: true)
    end
  end

  defp create(%{} = follower, object, opts) do
    Edges.insert(Follow, follower, :follow, object, opts)
  rescue
    e in Ecto.ConstraintError ->
      # only report it: the transaction is aborted by this point, so looking the existing follow up has to wait until `do_follow/3` is outside it
      error(e)
  end

  ### ActivityPub integration

  @doc """
  Publishes an ActivityPub activity for a follow-related action.

  ## Parameters

  - `subject`: The subject of the activity
  - `verb`: The verb of the activity (e.g., :delete)
  - `follow`: The follow object or ID

  ## Returns

  `{:ok, activity}` on success, `{:error, reason}` on failure.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.ap_publish_activity(user, :delete, follow)
      {:ok, %ActivityPub.Activity{}}
  """
  def ap_publish_activity(subject, :delete, %Follow{edge: edge}) do
    ap_publish_activity(
      subject || e(edge, :subject, nil) || edge.subject_id,
      :delete,
      e(edge, :object, nil) || edge.object_id
    )
  end

  def ap_publish_activity(subject, :delete, object) do
    with {:ok, follower} <-
           ActivityPub.Actor.get_cached(pointer: subject),
         {:ok, ap_object} <-
           ActivityPub.Actor.get_cached(pointer: object) do
      # Only the FOLLOWER's own instance can undo their follow over the wire. The `local: true` below describes the activity we are building, and `ActivityPub.maybe_federate/3` gates on that flag rather than on the actor, so without this the queue would try to deliver a remote subject's `Undo{Follow}` as them.
      # Reached whenever we drop a follow that is not ours to drop, e.g. ghosting severs THEIR follow of ME. The local record still goes, we just have nothing to send about it.
      # Tested for `== false` rather than truthiness because `local` is nil on a tombstoned actor (`ActivityPub.Actor:516`), and reading that as remote would silently stop federating unfollows that work today.
      # `{:ignore, reason}` is the shape the federation paths already use for a deliberate non-send (`Outgoing.ap_publish/4`, `ActivityPub.Federator.Workers.Worker`, and `maybe_follow/3` below), and it is neither of the two wrong answers here: `{:ok, _}` would claim an activity that does not exist, and `{:error, _}` would report a fault when nothing went wrong. It also lets `Aliases.move_following/2` count this follower as unmoved on purpose rather than by failing to match a tuple.
      if follower.local == false do
        {:ignore, "Not our follow to undo, so nothing to federate"}
      else
        ActivityPub.unfollow(%{actor: follower, object: ap_object, local: true})
      end
    end
  end

  def ap_publish_activity(subject, _verb, follow) do
    error_msg = l("Could not federate the follow")

    follow = repo().maybe_preload(follow, :edge)

    with {:ok, follower} <-
           ActivityPub.Actor.get_cached(
             pointer:
               subject || e(follow, :edge, :subject, nil) || e(follow, :edge, :subject_id, nil)
           )
           |> info("follower actor"),
         {:ok, object} <-
           ActivityPub.Actor.get_cached(
             pointer: e(follow.edge, :object, nil) || e(follow, :edge, :object_id, nil)
           )
           |> info("followed actor"),
         {:ok, activity} <-
           ActivityPub.follow(%{
             actor: follower,
             object: object,
             local: true,
             pointer: uid(follow)
           }) do
      {:ok, activity}
    else
      {:error, :not_found} ->
        error("Actor not found", error_msg)
        {:ok, :ignore}

      {:reject, reason} ->
        {:reject, reason}

      e ->
        error(e, error_msg)
        raise error_msg
    end
  end

  @doc """
  Receives and processes an ActivityPub activity related to follows.

  ## Parameters

  - `follower`: The follower
  - `activity`: The ActivityPub activity
  - `object`: The object of the activity

  ## Returns

  `{:ok, result}` on success, `{:ignore, reason}` on failure or when ignored.

  ## Examples

      iex> Bonfire.Social.Graph.Follows.ap_receive_activity(follower, activity, object)
      {:ok, %Follow{}}
  """
  def ap_receive_activity(
        follower,
        %{data: %{"type" => "Follow"} = data} = activity,
        object
      )
      when is_binary(follower) or is_struct(follower) do
    info(data, "Follows: attempt to record an incoming follow...")

    outgoing = maybe_module(Bonfire.Federate.ActivityPub.Outgoing)

    with adapter_utils when is_atom(adapter_utils) <-
           maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils) || {:error, :not_found},
         {:ok, followed} <- adapter_utils.get_or_fetch_character_by_ap_id(object),
         # check if not already following
         false <- following?(follower, followed),
         {:ok, %Follow{} = follow} <-
           follow(follower, followed, current_user: follower, incoming: true) do
      (outgoing && outgoing.send_accept(object, activity))
      |> debug("Follow was auto-accepted")

      {:ok, follow}
    else
      true ->
        warn("Federated follow already exists")
        # reaffirm that the follow has gone through when following? was already == true
        outgoing && outgoing.send_accept(object, activity)

      {:ok, %Request{} = request} ->
        info("Follow was requested and remains pending")
        {:ok, request}

      e ->
        error(e, "Could not follow")
        {:ignore, "Could not follow"}
    end
  end

  def ap_receive_activity(
        followed,
        %{data: %{"type" => "Accept"} = _data} = _activity,
        %{data: %{"actor" => ap_follower}} = _object
      ) do
    info(followed, "Accept incoming request")

    with adapter_utils when is_atom(adapter_utils) <-
           maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils) || {:error, :not_found},
         {:ok, follower} <- adapter_utils.get_or_fetch_character_by_ap_id(ap_follower) do
      with {:ok, request} <-
             Requests.get(follower, Follow, followed, skip_boundary_check: true),
           {:ok, accepted} <- accept(request, current_user: followed, incoming: true) do
        debug(accepted, "acccccepted")

        tell_requester_answered(follower, followed, true)

        # where following IS joining, a remote group never answers the `Join` sent alongside, so this answer settles it too
        maybe_apply(Bonfire.Classify.Categories, :follow_answered, [follower, followed, true],
          fallback_return: nil
        )

        {:ok, accepted}
      else
        {:error, :not_found} ->
          case following?(follower, followed) do
            false ->
              error("No such Follow")

            true ->
              # already followed
              {:ok, nil}
          end

        e ->
          error(e)
      end
    else
      {:error, :not_found} ->
        error(ap_follower, "No actor found for the follower")

      e ->
        error(e)
    end
  end

  def ap_receive_activity(
        followed,
        %{data: %{"type" => "Reject"} = _data} = _activity,
        %{data: %{"actor" => follower}} = _object
      ) do
    with adapter_utils when is_atom(adapter_utils) <-
           maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils) || {:error, :not_found},
         {:ok, follower} <- adapter_utils.get_or_fetch_character_by_ap_id(follower) do
      # see the `Accept` clause above
      maybe_apply(Bonfire.Classify.Categories, :follow_answered, [follower, followed, false],
        fallback_return: nil
      )

      result =
        case following?(follower, followed) do
          false ->
            reject(follower, followed, incoming: true)

          true ->
            request =
              with {:ok, request} <- reject(follower, followed, incoming: true) do
                request
                |> debug("rejected previously accepted request")
              end

            unfollow(follower, followed, incoming: true)
            |> debug("unfollow rejected follow")

            {:ok, request}
        end

      tell_requester_answered(follower, followed, false)

      result
    end
  end

  def ap_receive_activity(
        follower,
        %{data: %{"type" => "Undo"} = _data} = _activity,
        %{data: %{"object" => followed_ap_id}} = undone
      ) do
    with {:ok, object} <-
           Bonfire.Federate.ActivityPub.AdapterUtils.get_or_fetch_character_by_ap_id(
             followed_ap_id
           ),
         {:ok, _} = unfollowed <- unfollow(follower, object, incoming: true) do
      undo_what_it_created(undone)
      unfollowed
    end
  end

  # the follower's open pages showing the request pending change when the answer arrives (`Requests.answered_topic/2`): Following after an Accept, Follow again after a Reject
  defp tell_requester_answered(follower, followed, accepted?) do
    Requests.broadcast_answered(
      follower,
      followed,
      Bonfire.UI.Social.Graph.FollowButtonLive,
      %{my_follow: accepted?}
    )
  end

  # `Undo` means undo what the activity did, which for some peers can be more than the follow itself: eg. where following IS joining (Lemmy sends no `Leave` at all), the `Follow` conferred a membership, and leaving that behind stands someone in a group they have left with no way out.
  #
  # Nothing here knows about groups. It asks only what this activity created, which is recorded by whoever created it linking the record to the activity, the same `Peered` link ingest already makes for objects. A peer that distinguishes (Mobilizon) links its membership to the `Join` instead, so undoing a `Follow` finds nothing and the follow alone goes, which is right for them.
  #
  # Absence is the ordinary case, not an error: every follow made before this link existed has none, and those degrade to unfollow-only, exactly as before.
  defp undo_what_it_created(undone) do
    case e(undone, :data, "id", nil) || e(undone, :ap_id, nil) do
      ap_id when is_binary(ap_id) ->
        if(peered = maybe_module(Bonfire.Federate.ActivityPub.Peered),
          do: peered.list_by_canonical_uris([ap_id]),
          else: []
        )
        |> Enum.map(&id/1)
        |> Enum.reject(&is_nil/1)
        |> delete_memberships()

      _ ->
        :ok
    end
  end

  # deliberately narrow: `link_ap_object/3` writes a `Peered` for every object ingest creates, so deleting everything that's linked would remove posts on an `Undo{Create}`. Only memberships are undone here
  defp delete_memberships([]), do: :ok

  defp delete_memberships(ids) do
    # read first, to tell whoever owns the circles (a group hosted here tells its other members) once they are gone
    pairs =
      repo().all(
        from(e in Bonfire.Data.AccessControl.Encircle,
          where: e.id in ^ids,
          select: {e.circle_id, e.subject_id}
        )
      )

    repo().delete_many(from(e in Bonfire.Data.AccessControl.Encircle, where: e.id in ^ids))

    maybe_apply(Bonfire.Classify.Categories, :members_left, [pairs], fallback_return: nil)

    :ok
  end
end
