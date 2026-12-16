defmodule Bonfire.Social.Graph.Repo.Migrations.VerifiedLinksUsers do
  @moduledoc """
  Backfill: a link verified before links listed the users they are verified for (`metadata.rel_me.verified` or `metadata.verified` stored as `true`) gets the list of those users. Selection and logic live in (and are tested via) `Bonfire.Social.Graph.VerifiedLinksMigration`. No page is fetched.

  Limitation: nothing records which users signed in with a provider link, so only the user who made the link media is listed for it; a later user who signed in with the same link is not.

  Does nothing where there are no link media (`bonfire_files` isn't installed).
  """
  use Ecto.Migration
  alias EctoSparkles.DataMigration

  alias Bonfire.Social.Graph.VerifiedLinksMigration

  # what `use DataMigration` sets, which is not used here so that `up/0` can hand the runner this migration's repo
  @behaviour DataMigration
  @disable_ddl_transaction true
  @disable_migration_lock true

  # the migration's own repo, so the update acts on the database being migrated
  def up do
    if media_table?(), do: DataMigration.Runner.run(__MODULE__, repo: repo()), else: :ok
  end

  def down, do: :ok

  defp media_table? do
    match?(
      %{rows: [[true]]},
      repo().query!("SELECT to_regclass('bonfire_files_media') IS NOT NULL")
    )
  end

  @impl DataMigration
  def base_query, do: VerifiedLinksMigration.base_query()

  @impl DataMigration
  def config do
    %DataMigration.Config{batch_size: 200, throttle_ms: 100, repo: Bonfire.Common.Repo}
  end

  @impl DataMigration
  def migrate(rows, opts), do: VerifiedLinksMigration.migrate(rows, opts)
end
