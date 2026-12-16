defmodule Bonfire.Social.Graph.FollowsTest do
  use Bonfire.DataCase, async: true

  alias Bonfire.Social.Graph.Follows
  alias Bonfire.Social.Bonfire.Social.FeedLoader

  alias Bonfire.Me.Fake

  test "can follow" do
    me = Fake.fake_user!()
    followed = Fake.fake_user!()
    assert {:ok, %{edge: edge} = follow} = Follows.follow(me, followed)
    # debug(follow)
    # debug(activity)
    assert edge.subject_id == me.id
    assert edge.object_id == followed.id
  end

  test "can batch follow" do
    me = Fake.fake_user!()
    followed = Fake.fake_user!()
    followed2 = Fake.fake_user!()
    id = id(followed)
    id2 = id(followed)

    assert [{id, {:ok, %{edge: edge}}}, {id2, {:ok, %{edge: edge2}}}] =
             Follows.batch_follow(me, [followed, followed2])

    # debug(follow)
    # debug(activity)
    assert edge.subject_id == me.id
    assert edge.object_id == followed.id
    assert edge2.object_id == followed2.id
  end

  test "can get my follow, ignoring boundary checks" do
    me = Fake.fake_user!()
    followed = Fake.fake_user!()
    assert {:ok, follow} = Follows.follow(me, followed)

    assert {:ok, fetched_follow} = Follows.get(me, followed, skip_boundary_check: true)

    assert fetched_follow.id == follow.id
  end

  test "can get my follow" do
    me = Fake.fake_user!()
    followed = Fake.fake_user!()
    assert {:ok, follow} = Follows.follow(me, followed)

    assert {:ok, fetched_follow} = Follows.get(me, followed)

    assert fetched_follow.id == follow.id
  end

  test "can check if I am following someone or not" do
    me = Fake.fake_user!()
    followed = Fake.fake_user!()
    assert false == Follows.following?(me, followed)

    assert {:ok, follow} = Follows.follow(me, followed)

    assert true == Follows.following?(me, followed)
  end

  # Repeating a follow is ordinary rather than exceptional: Lemmy re-sends its `Follow`
  # periodically to keep a subscription alive, and any caller that couples following to another
  # act (joining a group, say) issues it without knowing whether one is already there. So the
  # second call answers with the follow that exists, and answers it the same way as the first.
  test "following someone I already follow returns the existing follow" do
    me = Fake.fake_user!()
    followed = Fake.fake_user!()

    assert {:ok, %{id: first_id}} = Follows.follow(me, followed)
    assert {:ok, %{id: second_id}} = Follows.follow(me, followed)

    assert second_id == first_id, "a repeat must not create a second edge"
    assert Follows.following?(me, followed)
  end

  test "can unfollow someone" do
    me = Fake.fake_user!()
    followed = Fake.fake_user!()
    assert {:ok, follow} = Follows.follow(me, followed)

    Follows.unfollow(me, followed)
    assert false == Follows.following?(me, followed)
  end

  test "which of some people follow me, leaving out requests still waiting" do
    me = Fake.fake_user!()
    follower = Fake.fake_user!()
    stranger = Fake.fake_user!()
    assert {:ok, _} = Follows.follow(follower, me)
    # the other direction doesn't count
    assert {:ok, _} = Follows.follow(me, stranger)

    locked = Fake.fake_user!("locked", %{}, request_before_follow: true)
    assert {:ok, _} = Follows.follow(follower, locked)

    assert Follows.follower_ids(me, [follower, stranger]) == [follower.id]
    assert Follows.follower_ids(locked, [follower]) == []
    assert Follows.follower_ids(me, []) == []
  end

  test "which of some people I asked to follow, ignored requests included" do
    me = Fake.fake_user!()
    followed = Fake.fake_user!()
    waiting = Fake.fake_user!("waiting", %{}, request_before_follow: true)
    ignoring = Fake.fake_user!("ignoring", %{}, request_before_follow: true)
    assert {:ok, _} = Follows.follow(me, followed)
    assert {:ok, _} = Follows.follow(me, waiting)
    assert {:ok, request} = Follows.follow(me, ignoring)
    assert {:ok, _} = Follows.ignore(request, current_user: ignoring)

    assert Enum.sort(Follows.requested_ids(me, [followed, waiting, ignoring])) ==
             Enum.sort([waiting.id, ignoring.id])

    assert Follows.requested_ids(me, []) == []
  end

  test "can list my followed" do
    me = Fake.fake_user!()
    followed = Fake.fake_user!()
    assert {:ok, follow} = Follows.follow(me, followed)

    assert %{edges: [fetched_follow]} = Follows.list_my_followed(me)

    assert fetched_follow.id == follow.id
  end

  # The user picker (`UserSelectorLive.load_followed/2`) lists everyone I follow, unpaginated and filtered by type.
  test "can list my followed of a type, unpaginated" do
    me = Fake.fake_user!()
    followed = Fake.fake_user!()
    assert {:ok, _follow} = Follows.follow(me, followed)

    assert [fetched_follow] =
             Follows.list_my_followed(me, paginate: false, type: Bonfire.Data.Identity.User)

    assert fetched_follow.edge.object.id == followed.id
  end

  test "can list my followers, ignoring boundaries" do
    me = Fake.fake_user!()
    follower = Fake.fake_user!()
    assert {:ok, follow} = Follows.follow(follower, me)

    assert %{edges: [fetched_follow]} = Follows.list_my_followers(me, skip_boundary_check: true)

    assert fetched_follow.id == follow.id
  end

  test "can list my followers, with boundaries enforced" do
    me = Fake.fake_user!()
    follower = Fake.fake_user!()
    assert {:ok, follow} = Follows.follow(follower, me)

    assert %{edges: [fetched_follow]} = Follows.list_my_followers(me)

    assert fetched_follow.id == follow.id
  end

  test "can list someone's followers and followed" do
    me = Fake.fake_user!()
    someone = Fake.fake_user!()
    assert {:ok, follow} = Follows.follow(me, someone)

    assert %{edges: [fetched_follow]} = Follows.list_followers(someone, current_user: me)

    assert fetched_follow.id == follow.id

    assert %{edges: [fetched_follow]} = Follows.list_followers(someone, current_user: me)

    assert fetched_follow.id == follow.id
  end

  # because follows are being excluded from the feed query
  test "follow appears in followed's notifications" do
    follower = Fake.fake_user!()
    followed = Fake.fake_user!()
    assert {:ok, follow} = Follows.follow(follower, followed)

    assert %{edges: [fetched_follow]} = Follows.list_followers(followed, current_user: follower)

    assert fetched_follow.id == follow.id

    assert %{edges: [notification | _]} =
             Bonfire.Social.FeedLoader.feed(:notifications, current_user: followed)

    assert notification.activity.object_id == followed.id

    # assert activity = repo().maybe_preload(notification.activity, object: [:profile])

    # debug(followed: followed)
    # debug(notifications: activity)
  end

  test "cannot follow yourself - returns error without creating a request" do
    me = Fake.fake_user!()

    assert {:error, :self_follow} = Follows.follow(me, me)

    refute Follows.following?(me, me)
    refute Follows.requested?(me, me)
  end

  test "following someone does not create a self-referencing notification for the follower" do
    follower = Fake.fake_user!()
    followed = Fake.fake_user!()
    assert {:ok, _follow} = Follows.follow(follower, followed)

    # the followed user should get a notification
    assert %{edges: [notification | _]} =
             Bonfire.Social.FeedLoader.feed(:notifications, current_user: followed)

    assert notification.activity.object_id == followed.id
    assert notification.activity.subject_id == follower.id

    # the follower should NOT get a self-referencing notification
    case Bonfire.Social.FeedLoader.feed(:notifications, current_user: follower) do
      %{edges: notifications} when is_list(notifications) ->
        Enum.each(notifications, fn notif ->
          refute notif.activity.subject_id == notif.activity.object_id,
                 "found self-referencing notification where subject == object"
        end)

      _ ->
        :ok
    end
  end

  describe "any_by_subject?/1" do
    test "flips to true once the user follows somebody" do
      me = Fake.fake_user!()
      other = Fake.fake_user!()
      refute Follows.any_by_subject?(me)

      assert {:ok, _follow} = Follows.follow(me, other)

      assert Follows.any_by_subject?(me)
    end

    test "stays false for the person being followed" do
      me = Fake.fake_user!()
      other = Fake.fake_user!()

      assert {:ok, _follow} = Follows.follow(me, other)

      refute Follows.any_by_subject?(other)
    end
  end
end
