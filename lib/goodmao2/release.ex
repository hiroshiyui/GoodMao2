defmodule Goodmao2.Release do
  @moduledoc """
  Used for executing DB release tasks when run in production without Mix
  installed: migrations, and the backups of ADR-0022.

  Everything here raises on failure, so `bin/goodmao2 eval` exits non-zero and systemd or the
  deploy playbook sees it.
  """
  alias Goodmao2.Backup
  alias Goodmao2.Backup.Snapshots

  @app :goodmao2

  def migrate do
    load_app()

    for repo <- repos() do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end

  def rollback(repo, version) do
    load_app()
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  @doc """
  Makes the scheduled backup in `root` and keeps the newest `:keep`
  (`Goodmao2.Backup.Snapshots.create/2`). `goodmao2-backup.service` runs it nightly.
  """
  def snapshot_backup(root, opts \\ []) do
    load_app()
    result = ok!(Snapshots.create(root, Keyword.take(opts, [:keep])), "backup failed")

    IO.puts("backup: #{result.path}")

    IO.puts(
      "database dump: #{Backup.format_size(result.db_bytes)}; media: #{result.files} files " <>
        "(#{result.copied} copied, #{result.linked} hard-linked)"
    )

    Enum.each(result.removed, &IO.puts("removed: #{&1}"))
  end

  @doc """
  Dumps the database into `root` before a deploy migrates it, keeping the newest `:keep`.
  `:label` names the dump, e.g. the release tag.
  """
  def predeploy_dump(root, opts \\ []) do
    load_app()

    result =
      ok!(Snapshots.dump_database(root, Keyword.take(opts, [:keep, :label])), "dump failed")

    IO.puts("database dump: #{result.path} (#{Backup.format_size(result.bytes)})")
    Enum.each(result.removed, &IO.puts("removed: #{&1}"))
  end

  @doc """
  Restores a backup folder: the database is overwritten, the media copied back.
  **Stop the service first.**
  """
  def restore_snapshot(path) do
    load_app()
    result = ok!(Snapshots.restore(path), "restore failed")
    IO.puts("restored the database from #{result.database}")
    IO.puts("restored #{result.files} media files into #{result.media}")
  end

  @doc "Restores only the database, from a pre-deploy dump. **Stop the service first.**"
  def restore_db(path) do
    load_app()
    ok!(Backup.restore_db(path), "restore failed")
    IO.puts("restored the database from #{path}")
  end

  defp ok!({:ok, result}, _what), do: result
  defp ok!({:error, message}, what), do: raise("#{what}: #{message}")

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    # Many platforms require SSL when connecting to the database
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(@app)
  end
end
