defmodule Goodmao2.Backup.SnapshotsTest do
  # Not async: some tests point the Repo configuration at another database, which every
  # pg_dump/psql call here reads.
  use ExUnit.Case, async: false

  import Bitwise

  alias Goodmao2.Backup
  alias Goodmao2.Backup.Snapshots

  @moduletag :tmp_dir
  @gib 1024 * 1024 * 1024

  setup %{tmp_dir: base} do
    media = Path.join(base, "media")
    put(media, "007/7", "photo seven")
    put(media, "avatars/pet-1", "avatar")
    put(media, "_staging/rawrawrawrawrawraw", "raw upload with GPS")
    # As the service writes them (UMask=0077).
    for rel <- ["007/7", "avatars/pet-1"], do: File.chmod!(Path.join(media, rel), 0o600)

    %{media: media, root: Path.join(base, "daily")}
  end

  test "a backup holds a checked dump, the media and a manifest", %{media: media, root: root} do
    assert {:ok, %{files: 2, copied: 2, linked: 0} = backup} = create(root, media, at(30))

    assert backup.path == Path.join(root, "20260916T043000Z")
    assert {:ok, _} = Backup.verify_dump(Path.join(backup.path, "db.dump"))
    assert File.read!(Path.join(backup.path, "media/007/7")) == "photo seven"
    assert File.read!(Path.join(backup.path, "media/avatars/pet-1")) == "avatar"
    assert :ok = Snapshots.verify(backup.path)
    assert Snapshots.list(root) == [backup.path]
    refute File.exists?(Path.join(root, ".lock"))

    manifest = backup.path |> Path.join("MANIFEST.json") |> File.read!() |> Jason.decode!()
    assert manifest["media"]["files"] == 2
    assert manifest["checksums"]["entries"] == 3
  end

  test "raw staged uploads, which still carry GPS, are left out", %{media: media, root: root} do
    {:ok, backup} = create(root, media)
    refute File.exists?(Path.join(backup.path, "media/_staging"))
    refute File.read!(Path.join(backup.path, "CHECKSUMS.sha256")) =~ "_staging"
  end

  # The store is 0600; a copy that kept that would be unreadable to the off-host pull.
  test "the backup group can read everything and others nothing", ctx do
    {:ok, backup} = create(ctx.root, ctx.media)
    {:ok, dump} = dump(Path.join(ctx.tmp_dir, "predeploy"))

    for rel <- ~w(db.dump MANIFEST.json CHECKSUMS.sha256 media/007/7 media/avatars/pet-1) do
      assert mode(Path.join(backup.path, rel)) == 0o640, rel
    end

    for rel <- ["", "media", "media/007", "media/avatars"] do
      assert mode(Path.join(backup.path, rel)) == 0o750, rel
    end

    assert mode(dump.path) == 0o640
  end

  test "unchanged files are linked to the previous backup, changed ones copied", ctx do
    {:ok, first} = create(ctx.root, ctx.media, at(0))
    avatar = put(ctx.media, "avatars/pet-1", "newava")
    File.touch!(avatar, System.os_time(:second) + 3600)
    put(ctx.media, "008/8", "photo eight")

    assert {:ok, %{files: 3, linked: 1, copied: 2} = second} = create(ctx.root, ctx.media, at(1))
    assert inode(first, "media/007/7") == inode(second, "media/007/7")
    assert File.read!(Path.join(first.path, "media/avatars/pet-1")) == "avatar"
    assert File.read!(Path.join(second.path, "media/avatars/pet-1")) == "newava"
  end

  test "a linked file keeps its first checksum, so rot is not certified", ctx do
    {:ok, first} = create(ctx.root, ctx.media, at(0))
    stored = Path.join(first.path, "media/007/7")
    %{mtime: mtime} = File.stat!(stored, time: :posix)
    File.write!(stored, "photo SEVEN")
    File.touch!(stored, mtime)

    assert {:ok, %{linked: 2} = second} = create(ctx.root, ctx.media, at(1))
    assert {:error, message} = Snapshots.verify(second.path)
    assert message =~ "media/007/7 does not match"
  end

  test "a shortened checksum list does not verify", ctx do
    {:ok, backup} = create(ctx.root, ctx.media)
    list = Path.join(backup.path, "CHECKSUMS.sha256")
    File.write!(list, list |> File.read!() |> String.split("\n") |> hd() |> Kernel.<>("\n"))
    assert {:error, "CHECKSUMS.sha256 does not match" <> _} = Snapshots.verify(backup.path)
  end

  test "retention counts backups and never runs after a refused one", ctx do
    {:ok, oldest} = create(ctx.root, ctx.media, at(0), keep: 2)
    {:ok, middle} = create(ctx.root, ctx.media, at(1), keep: 2)

    full = fn _ -> {:ok, %{free: 2 * @gib, total: 100 * @gib}} end

    assert {:error, "Not enough free space" <> _} =
             create(ctx.root, ctx.media, at(2), keep: 1, free_space: full)

    assert Snapshots.list(ctx.root) == [middle.path, oldest.path]

    {:ok, newest} = create(ctx.root, ctx.media, at(3), keep: 2)
    assert newest.removed == [oldest.path]
    assert Snapshots.list(ctx.root) == [newest.path, middle.path]
    assert :ok = Snapshots.verify(newest.path)
  end

  test "a failed dump leaves nothing behind and keeps the earlier backups", ctx do
    {:ok, good} = create(ctx.root, ctx.media, at(0))

    with_database("goodmao2_no_such_database", fn ->
      assert {:error, "pg_dump failed" <> _} = create(ctx.root, ctx.media, at(1), keep: 1)
    end)

    assert File.ls!(ctx.root) == [Path.basename(good.path)]
  end

  test "a file that cannot be read fails the backup instead of being left out", ctx do
    File.chmod!(Path.join(ctx.media, "007/7"), 0o000)
    assert {:error, message} = create(ctx.root, ctx.media)
    assert message =~ "permission denied"
    assert File.ls!(ctx.root) == []

    File.chmod!(Path.join(ctx.media, "007/7"), 0o600)
    File.chmod!(Path.join(ctx.media, "avatars"), 0o000)
    assert {:error, _} = create(ctx.root, ctx.media)
    File.chmod!(Path.join(ctx.media, "avatars"), 0o700)
  end

  test "one run at a time; what a crashed run left is cleared", ctx do
    lock = Path.join(ctx.root, ".lock")
    put(ctx.root, ".lock", System.pid())
    assert {:error, "Another backup is running" <> _} = create(ctx.root, ctx.media)
    assert File.exists?(lock)

    File.write!(lock, "2147483647")
    put(ctx.root, ".incomplete-20260101T000000Z/db.dump", "half")
    assert {:ok, backup} = create(ctx.root, ctx.media)
    assert File.ls!(ctx.root) == [Path.basename(backup.path)]
  end

  test "symlinks are not followed", ctx do
    File.ln_s!("/etc/hostname", Path.join(ctx.media, "007/link"))
    assert {:ok, %{files: 2}} = create(ctx.root, ctx.media)
  end

  test "pre-deploy dumps are labelled, checked and pruned", ctx do
    root = Path.join(ctx.tmp_dir, "predeploy")

    [first | rest] =
      for m <- 0..2, do: elem(dump(root, keep: 2, now: at(m), label: "v1.0.#{m}"), 1).path

    assert Path.basename(first) == "20260916T040000Z-v1.0.0.dump"
    assert Snapshots.list_dumps(root) == Enum.reverse(rest)

    for label <- ["../escape", "v1 2", "", String.duplicate("a", 65)] do
      assert {:error, "Invalid label" <> _} = dump(root, label: label)
    end
  end

  describe "restore" do
    setup do
      repo = Application.fetch_env!(:goodmao2, Goodmao2.Repo)
      # template0 cannot carry objects someone added to template1.
      scratch = Keyword.merge(repo, database: "#{repo[:database]}_restore", template: "template0")
      Ecto.Adapters.Postgres.storage_down(scratch)
      :ok = Ecto.Adapters.Postgres.storage_up(scratch)
      on_exit(fn -> Ecto.Adapters.Postgres.storage_down(scratch) end)
      %{scratch: scratch[:database]}
    end

    test "brings back the database and the media, privately", ctx do
      {:ok, backup} = create(ctx.root, ctx.media)
      File.rm_rf!(Path.join(ctx.media, "avatars"))
      put(ctx.media, "009/9", "added since")

      with_database(ctx.scratch, fn ->
        assert {:ok, %{files: 2}} = Snapshots.restore(backup.path, media_dir: ctx.media)
        assert sql("select count(*) > 0 from schema_migrations") == "t"
      end)

      assert File.read!(Path.join(ctx.media, "avatars/pet-1")) == "avatar"
      assert mode(Path.join(ctx.media, "avatars/pet-1")) == 0o600
      assert mode(Path.join(ctx.media, "avatars")) == 0o700
      assert File.read!(Path.join(ctx.media, "009/9")) == "added since"
    end

    # What a pre-deploy dump is for. `pg_restore --clean` fails here: it knows nothing of the
    # new table, whose foreign key stops `pets` from being dropped.
    test "undoes a migration that added a table referring to an old one", ctx do
      {:ok, dump} = dump(Path.join(ctx.tmp_dir, "predeploy"))

      with_database(ctx.scratch, fn ->
        assert {:ok, _} = Backup.restore_db(dump.path)
        sql("create table later (id int, pet_id bigint references pets(id))")

        assert {:ok, _} = Backup.restore_db(dump.path)

        assert sql("select to_regclass('later') is null and to_regclass('pets') is not null") ==
                 "t"

        # A dump of what was restored must itself restore.
        {:ok, again} = dump(Path.join(ctx.tmp_dir, "again"))
        assert {:ok, _} = Backup.restore_db(again.path)
      end)
    end

    test "a damaged backup changes nothing", ctx do
      {:ok, backup} = create(ctx.root, ctx.media)
      File.write!(Path.join(backup.path, "db.dump"), "not a dump")

      with_database(ctx.scratch, fn ->
        sql("create table survivor (id int)")
        assert {:error, message} = Snapshots.restore(backup.path, media_dir: ctx.media)
        assert message =~ "db.dump does not match"
        assert {:error, _} = Backup.restore_db(Path.join(backup.path, "db.dump"))
        assert sql("select to_regclass('survivor') is not null") == "t"
      end)

      assert {:error, "Not a complete backup" <> _} =
               Snapshots.restore(ctx.tmp_dir, media_dir: ctx.media)
    end
  end

  test "the release commands raise, so systemd and the deploy see a failure", ctx do
    assert_raise RuntimeError, ~r/backup failed: :keep must be/, fn ->
      Goodmao2.Release.snapshot_backup(ctx.root, keep: 0)
    end

    assert_raise RuntimeError, ~r/dump failed: Invalid label/, fn ->
      Goodmao2.Release.predeploy_dump(ctx.root, label: "../x")
    end

    File.mkdir_p!(Goodmao2.Media.Storage.storage_dir())

    assert_raise RuntimeError, ~r/restore failed: Not a complete backup/, fn ->
      Goodmao2.Release.restore_snapshot(ctx.root)
    end
  end

  # Debian's wrapper picks the client version by whether it is told a host. Told for one tool
  # and not the other, two installed majors give a pg_restore too old for pg_dump's output.
  test "pg_dump and pg_restore are both told the host", ctx do
    bin = Path.join(ctx.tmp_dir, "bin")
    log = Path.join(ctx.tmp_dir, "calls")

    for tool <- ~w(pg_dump pg_restore psql) do
      path = put(bin, tool, ~s(#!/bin/sh\necho "${0##*/} $*" >> "#{log}"\n))
      File.chmod!(path, 0o755)
    end

    original = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> original)
    on_exit(fn -> System.put_env("PATH", original) end)

    {:ok, _} = Backup.dump_db(Path.join(ctx.tmp_dir, "db.dump"))
    {:ok, _} = Backup.restore_db(Path.join(ctx.tmp_dir, "db.dump"))

    calls = log |> File.read!() |> String.split("\n", trim: true) |> Enum.filter(&(&1 =~ ~r/^p/))
    assert length(calls) == 4
    assert Enum.all?(calls, &(&1 =~ " -h localhost -p 5432"))
  end

  test "a DATABASE_URL becomes arguments, with the password kept off the command line" do
    assert {[{"PGPASSWORD", "p@ss"}], args} =
             Backup.pg_env(url: "ecto://goodmao:p%40ss@localhost/goodmao2_prod")

    assert args == ~w(-U goodmao -h localhost -p 5432 -d goodmao2_prod)
  end

  test "free space is read from the filesystem", %{tmp_dir: base} do
    assert {:ok, %{free: free, total: total}} = Backup.free_space(base)
    assert free > 0 and free <= total
  end

  defp create(root, media, now \\ at(30), extra \\ []) do
    Snapshots.create(root, Keyword.merge([media_dir: media, now: now] ++ plenty(), extra))
  end

  defp dump(root, extra \\ []), do: Snapshots.dump_database(root, Keyword.merge(plenty(), extra))

  defp plenty, do: [free_space: fn _ -> {:ok, %{free: 100 * @gib, total: 200 * @gib}} end]
  defp at(minute), do: DateTime.new!(~D[2026-09-16], Time.new!(4, minute, 0))
  defp mode(path), do: File.stat!(path).mode &&& 0o777
  defp inode(backup, rel), do: File.stat!(Path.join(backup.path, rel)).inode

  defp put(root, rel, content) do
    path = Path.join(root, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    path
  end

  defp sql(statement) do
    {env, args} = Backup.pg_env(Application.fetch_env!(:goodmao2, Goodmao2.Repo))
    {output, 0} = System.cmd("psql", args ++ ["-X", "-At", "-c", statement], env: env)
    String.trim(output)
  end

  defp with_database(database, fun) do
    original = Application.fetch_env!(:goodmao2, Goodmao2.Repo)
    Application.put_env(:goodmao2, Goodmao2.Repo, Keyword.put(original, :database, database))

    try do
      fun.()
    after
      Application.put_env(:goodmao2, Goodmao2.Repo, original)
    end
  end
end
