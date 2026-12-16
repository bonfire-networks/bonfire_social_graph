defmodule Bonfire.Social.Graph.VerifiedLinksMigrationTest do
  @moduledoc "Links verified before the lists of users existed (stored as `true`) get the users they are verified for: for a rel=me link, the aliasing users the page's saved rel=me links point to; for a sign-in provider link, the user who signed in with it. No page is fetched."
  use Bonfire.Social.Graph.DataCase, async: false
  @moduletag :backend

  alias Bonfire.Social.Graph.Aliases
  alias Bonfire.Social.Graph.VerifiedLinksMigration
  alias Bonfire.Files.Media

  defp url, do: "https://venue#{System.unique_integer([:positive])}.example.org/me"

  # a link saved by the code before the lists existed, aliased by `users`
  defp old_link(creator, url, metadata, users) do
    {:ok, media} =
      Media.insert(creator, url, %{media_type: "link", size: 0}, %{url: url, metadata: metadata})

    for user <- users, do: assert({:ok, _} = Aliases.add(user, media))
    media
  end

  defp run,
    do:
      VerifiedLinksMigration.migrate(Bonfire.Common.Repo.all(VerifiedLinksMigration.base_query()))

  defp stored(url) do
    assert {:ok, media} = Media.get_by_path(url)
    media.metadata
  end

  test "a rel=me link saved as true lists the aliasing user the page links back to, not the other" do
    a = fake_user!()
    b = fake_user!()
    url = url()

    old_link(
      a,
      url,
      %{"rel_me" => %{"urls" => [Bonfire.Common.URIs.canonical_url(a)], "verified" => true}},
      [a, b]
    )

    run()

    metadata = stored(url)
    assert metadata["rel_me"]["verified"] == [a.id]
    assert Aliases.verified_for?(metadata, a)
    refute Aliases.verified_for?(metadata, b)
  end

  test "a sign-in provider link saved as true lists the user who signed in, not another who aliases it" do
    a = fake_user!()
    b = fake_user!()
    url = url()

    old_link(a, url, %{"name" => "ORCID", "orcid" => %{"sub" => "x"}, "verified" => true}, [a, b])

    run()

    assert stored(url)["verified"] == [a.id]
  end

  test "a link saved as true whose saved rel=me links point to none of its users gets an empty list" do
    a = fake_user!()
    url = url()

    old_link(
      a,
      url,
      %{"rel_me" => %{"urls" => ["https://elsewhere.example.org/x"], "verified" => true}},
      [a]
    )

    run()

    assert stored(url)["rel_me"]["verified"] == []
  end

  test "a second run changes nothing, and a link that already lists users is left as it is" do
    a = fake_user!()
    b = fake_user!()
    old = url()
    listed = url()
    links_to_a = %{"urls" => [Bonfire.Common.URIs.canonical_url(a)]}

    old_link(a, old, %{"rel_me" => Map.put(links_to_a, "verified", true)}, [a])
    old_link(a, listed, %{"rel_me" => Map.put(links_to_a, "verified", [b.id])}, [a, b])

    run()
    first = stored(old)
    assert first["rel_me"]["verified"] == [a.id]

    run()
    assert stored(old) == first
    assert stored(listed)["rel_me"]["verified"] == [b.id]
  end

  test "no page is fetched" do
    a = fake_user!()
    url = url()

    old_link(
      a,
      url,
      %{"rel_me" => %{"urls" => [Bonfire.Common.URIs.canonical_url(a)], "verified" => true}},
      [a]
    )

    test_pid = self()

    Tesla.Mock.mock_global(fn env ->
      send(test_pid, {:requested, env.url})
      %Tesla.Env{status: 404, body: ""}
    end)

    run()

    refute_received {:requested, _}
    assert stored(url)["rel_me"]["verified"] == [a.id]
  end
end
