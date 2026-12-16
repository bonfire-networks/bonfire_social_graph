defmodule Bonfire.Social.Graph.AliasesVerifiedTest do
  @moduledoc "A link media is shared by everyone who aliases the same URL, so what says a link is verified lists the users it is verified for: the users whose profile the page links back to with rel=me, or who signed in with the provider. Someone else aliasing the same URL is not on the list."
  use Bonfire.Social.Graph.DataCase, async: false
  @moduletag :backend

  alias Bonfire.Social.Graph.Aliases
  alias Bonfire.Files.Media

  defp host, do: "venue#{System.unique_integer([:positive])}.example.org"

  # a page that links back to each of `users`' profiles with rel=me, as a page that is theirs does
  defp page(users) do
    links =
      Enum.map_join(users, fn user ->
        ~s(<a rel="me" href="#{Bonfire.Common.URIs.canonical_url(user)}">me</a>)
      end)

    ~s(<html><head><title>A venue page</title><meta name="description" content="A venue"></head><body>#{links}</body></html>)
  end

  defp serve(url, html) do
    # unfurl's favicon lookup uses Req, which Tesla.Mock doesn't intercept
    Process.put(:req_adapter, fn request -> {request, Req.Response.new(status: 404)} end)

    Tesla.Mock.mock_global(fn
      %{url: ^url} ->
        %Tesla.Env{
          status: 200,
          headers: [{"content-type", "text/html; charset=utf-8"}],
          body: html
        }

      _ ->
        %Tesla.Env{status: 404, body: ""}
    end)
  end

  defp stored(url) do
    assert {:ok, media} = Media.get_by_path(url)
    media
  end

  defp verified_ids(users), do: users |> Enum.map(& &1.id) |> Enum.sort()

  test "a link whose page links back to the user lists that user" do
    a = fake_user!()
    url = "https://#{host()}/me"
    serve(url, page([a]))

    assert {:ok, _} = Aliases.add(a, url)

    media = stored(url)
    assert media.metadata["rel_me"]["verified"] == [a.id]
    assert Aliases.verified_for?(media.metadata, a)
  end

  test "another user who aliases the same URL is not listed, and the first stays" do
    a = fake_user!()
    b = fake_user!()
    host = host()
    url = "https://#{host}/me"
    serve(url, page([a]))

    assert {:ok, _} = Aliases.add(a, url)
    assert {:ok, _} = Aliases.add(b, url)

    media = stored(url)
    assert media.metadata["rel_me"]["verified"] == [a.id]
    assert Aliases.verified_for?(media.metadata, a)
    refute Aliases.verified_for?(media.metadata, b)
    assert verified_ids(Aliases.users_with_verified_link_on_host(host)) == [a.id]
  end

  test "a page that links back to both lists both, whoever added first" do
    a = fake_user!()
    b = fake_user!()
    url = "https://#{host()}/us"
    serve(url, page([a, b]))

    assert {:ok, _} = Aliases.add(a, url)
    assert {:ok, _} = Aliases.add(b, url)

    media = stored(url)
    assert Enum.sort(media.metadata["rel_me"]["verified"]) == Enum.sort([a.id, b.id])
  end

  test "a user who aliases the URL first and is not linked back to is listed later when they are" do
    a = fake_user!()
    b = fake_user!()
    host = host()
    url = "https://#{host}/me"
    serve(url, page([a]))

    assert {:ok, _} = Aliases.add(b, url)
    assert Aliases.users_with_verified_link_on_host(host) == []

    assert {:ok, _} = Aliases.add(a, url)
    assert verified_ids(Aliases.users_with_verified_link_on_host(host)) == [a.id]
  end

  test "a link verified before the list existed (stored as true) is verified for nobody" do
    a = fake_user!()
    host = host()
    url = "https://#{host}/old"

    {:ok, media} =
      Media.insert(a, url, %{media_type: "link", size: 0}, %{
        url: url,
        metadata: %{"rel_me" => %{"urls" => [], "verified" => true}, "verified" => true}
      })

    assert {:ok, _} = Aliases.add(a, media)

    refute Aliases.verified_for?(media.metadata, a)
    assert Aliases.users_with_verified_link_on_host(host) == []
  end

  defp sign_in_link(user, url),
    do: Aliases.add(user, {:provider, :orcid, "ORCID", url, %{"sub" => "someone"}})

  test "a provider link lists the user who signed in, not another who aliases the same URL" do
    a = fake_user!()
    b = fake_user!()
    host = host()
    url = "https://#{host}/profile"
    serve(url, "<html><head><title>x</title></head><body></body></html>")

    assert {:ok, _} = sign_in_link(a, url)
    assert {:ok, _} = Aliases.add(b, url)

    media = stored(url)
    assert media.metadata["verified"] == [a.id]
    assert Aliases.verified_for?(media.metadata, a)
    refute Aliases.verified_for?(media.metadata, b)
    assert verified_ids(Aliases.users_with_verified_link_on_host(host)) == [a.id]
  end

  test "two users who signed in with the same provider link are both listed" do
    a = fake_user!()
    b = fake_user!()
    url = "https://#{host()}/profile"
    serve(url, "<html><head><title>x</title></head><body></body></html>")

    assert {:ok, _} = sign_in_link(a, url)
    assert {:ok, _} = sign_in_link(b, url)

    assert stored(url).metadata["verified"] |> Enum.sort() == Enum.sort([a.id, b.id])
  end
end
