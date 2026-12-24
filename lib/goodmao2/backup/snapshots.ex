defmodule Goodmao2.Backup.Snapshots do
  @moduledoc """
  Scheduled backups, kept as complete folders with count-based retention
  ([ADR-0022](doc/adr/0022-backups-are-complete-folders.md); ported from Baudrate's ADR 0028).

  `create/2` writes `<root>/<YYYYMMDDTHHMMSSZ>/` (UTC):

    * `db.dump` — `pg_dump -Fc`, checked with `pg_restore --list`.
    * `media/` — the media store (photos, videos, avatars) **without `_staging`**: raw uploads
      there still carry EXIF/GPS. A file whose size and modification time match its copy in the
      previous backup is hard-linked to that copy, so a week of backups costs about one copy of
      the media.
    * `CHECKSUMS.sha256` — every file above, in the format `sha256sum -c` reads.
    * `MANIFEST.json` — version, time, sizes, and the checksum list's own SHA-256.

  `dump_database/2` writes a single `<timestamp>-<label>.dump`, taken before migrations.

  Rules that keep a small, shared server safe:

    * **Complete or absent.** A backup is built under `.incomplete-…` and renamed once every
      step has succeeded; a file that cannot be read fails the run rather than being left out.
    * **Never fill the disk.** A run refuses to start if it would leave less than 1 GiB or 10%
      of the filesystem free: a full disk stops PostgreSQL, which is worse than a missed backup.
    * **Retention counts backups, not days,** and runs only after a new one has succeeded, so
      failing backups can never remove the last good ones.
    * **One run at a time,** through a lock file holding the OS process id.
  """

  alias Goodmao2.Backup
  alias Goodmao2.Media.Storage

  @backup_name ~r/\A\d{8}T\d{6}Z\z/
  @dump_name ~r/\A\d{8}T\d{6}Z(-[A-Za-z0-9._-]+)?\.dump\z/
  @label ~r/\A[A-Za-z0-9._-]{1,64}\z/
  @checksums "CHECKSUMS.sha256"
  @manifest "MANIFEST.json"
  @gib 1024 ** 3
  # Assumed for the first dump, when there is no earlier one to measure.
  @first_dump_estimate 256 * 1024 ** 2

  # Set explicitly, never left to the caller's umask or copied from the source: the store is
  # 0600, and the backup group (the off-host pull) has to read these. Nobody else may.
  @dir_mode 0o2750
  @file_mode 0o640

  @doc """
  Creates a backup in `root`, then keeps the newest `:keep` (default 7).

  `:media_dir`, `:now` and `:free_space` exist for tests.
  """
  def create(root, opts \\ []) do
    keep = Keyword.get(opts, :keep, 7)
    media = Keyword.get_lazy(opts, :media_dir, &Storage.storage_dir/0)

    with :ok <- validate_keep(keep),
         :ok <- validate_dir(media) do
      guarded(root, fn root ->
        previous = List.first(list(root))
        plan = plan(media, previous)
        needed = dump_estimate(previous && Path.join(previous, "db.dump")) + plan.copy_bytes

        with {:ok, path, result} <-
               build(root, timestamp(opts), needed, opts, &write_backup(&1, plan)) do
          {:ok, Map.merge(result, %{path: path, removed: prune(list(root), keep)})}
        end
      end)
    end
  end

  @doc """
  Writes a checked `<timestamp>-<label>.dump` into `root`, then keeps the newest `:keep`
  (default 3). `:label` may use letters, digits, `.`, `_` and `-`.
  """
  def dump_database(root, opts \\ []) do
    keep = Keyword.get(opts, :keep, 3)
    label = Keyword.get(opts, :label)

    with :ok <- validate_keep(keep),
         :ok <- validate_label(label) do
      guarded(root, fn root ->
        name = Enum.join([timestamp(opts) | List.wrap(label)], "-") <> ".dump"
        needed = dump_estimate(List.first(list_dumps(root)))

        with {:ok, path, bytes} <- build(root, name, needed, opts, &write_dump/1) do
          {:ok, %{path: path, bytes: bytes, removed: prune(list_dumps(root), keep)}}
        end
      end)
    end
  end

  @doc """
  Restores a folder made by `create/2`: checks every file against its recorded checksum, then
  overwrites the database and copies the media back. Media added since the backup is left in
  place. **Stop the service first.**
  """
  # sobelow_skip ["Traversal.FileModule"]
  def restore(backup, opts \\ []) do
    media = Keyword.get_lazy(opts, :media_dir, &Storage.storage_dir/0)
    dump = Path.join(backup, "db.dump")

    with :ok <- validate_dir(media),
         :ok <- verify(backup),
         {:ok, _} <- Backup.restore_db(dump) do
      saved = Path.join(backup, "media")
      {dirs, files} = walk(saved)

      # Back to the store's own private modes, whatever umask the operator's shell has.
      Enum.each(dirs, &make_dir(Path.join(media, &1), 0o700))

      Enum.each(files, fn {rel, stat} ->
        copy(Path.join(saved, rel), Path.join(media, rel), stat, 0o600)
      end)

      {:ok, %{database: dump, media: media, files: length(files)}}
    end
  rescue
    e in File.Error -> {:error, Exception.message(e)}
  end

  @doc "Checks a backup against its manifest and checksum list."
  # sobelow_skip ["Traversal.FileModule"]
  def verify(backup) do
    with {:ok, json} <- File.read(Path.join(backup, @manifest)),
         {:ok, %{"checksums" => %{"sha256" => recorded}}} <- Jason.decode(json),
         {:ok, list} <- File.read(Path.join(backup, @checksums)) do
      cond do
        # Checked first: a truncated list would certify a truncated backup.
        hex(:crypto.hash(:sha256, list)) != recorded ->
          {:error, "#{@checksums} does not match the manifest in #{backup}"}

        bad = Enum.find(parse_checksums(list), fn {rel, sum} -> not intact?(backup, rel, sum) end) ->
          {:error, "#{elem(bad, 0)} does not match its recorded checksum in #{backup}"}

        true ->
          :ok
      end
    else
      _ -> {:error, "Not a complete backup: #{backup}"}
    end
  end

  @doc "Complete backups in `root`, newest first."
  def list(root), do: entries(root, @backup_name, &File.dir?/1)

  @doc "Complete dumps in `root`, newest first."
  def list_dumps(root), do: entries(root, @dump_name, &File.regular?/1)

  # -- building ---------------------------------------------------------------------------

  # Runs `write` on a hidden path and renames it into place only if everything succeeded.
  # sobelow_skip ["Traversal.FileModule"]
  defp build(root, name, needed, opts, write) do
    target = Path.join(root, name)
    building = Path.join(root, ".incomplete-" <> name)

    try do
      with :ok <- ensure_absent(target),
           :ok <- check_space(root, needed, opts),
           {:ok, result} <- write.(building) do
        File.rename!(building, target)
        {:ok, target, result}
      end
    after
      File.rm_rf(building)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp write_dump(path) do
    with {:ok, _} <- Backup.dump_db(path),
         {:ok, _} <- Backup.verify_dump(path) do
      File.chmod!(path, @file_mode)
      {:ok, File.stat!(path).size}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp write_backup(dir, plan) do
    File.mkdir_p!(dir)
    dump = Path.join(dir, "db.dump")

    with {:ok, db_bytes} <- write_dump(dump) do
      media = Path.join(dir, "media")
      File.mkdir_p!(media)
      Enum.each(plan.dirs, &File.mkdir_p!(Path.join(media, &1)))

      stored = Enum.flat_map(plan.files, &store(&1, plan, media))
      linked = Enum.count(stored, fn {_rel, action, _bytes} -> action == :link end)

      counts = %{
        files: length(stored),
        linked: linked,
        copied: length(stored) - linked,
        bytes: stored |> Enum.map(&elem(&1, 2)) |> Enum.sum()
      }

      manifest = %{
        version: to_string(Application.spec(:goodmao2, :vsn) || "unknown"),
        created_at: DateTime.utc_now(:second),
        database: %{file: "db.dump", bytes: db_bytes},
        media: counts,
        checksums: write_checksums(dir, stored, plan.previous)
      }

      write_file(Path.join(dir, @manifest), Jason.encode_to_iodata!(manifest, pretty: true))

      # Last, once nothing more is created inside: the setgid bit a directory inherits (which
      # gives new files the backup group) is dropped by a chmod from outside that group.
      Enum.each([dir, media | Enum.map(plan.dirs, &Path.join(media, &1))], fn path ->
        File.chmod!(path, @dir_mode)
      end)

      {:ok, Map.put(counts, :db_bytes, db_bytes)}
    end
  end

  # Decides per file between a link to the previous backup and a copy, so the free-space check
  # knows how much is about to be written.
  defp plan(media, previous) do
    {dirs, files} = walk(media)

    files =
      for {rel, stat} <- files do
        {rel, if(linkable?(previous, rel, stat), do: :link, else: :copy), stat}
      end

    copy_bytes = for({_rel, :copy, stat} <- files, do: stat.size) |> Enum.sum()
    %{source: media, previous: previous, dirs: dirs, files: files, copy_bytes: copy_bytes}
  end

  defp linkable?(nil, _rel, _stat), do: false

  defp linkable?(previous, rel, stat) do
    match?(
      {:ok, %File.Stat{type: :regular, size: size, mtime: mtime}}
      when size == stat.size and mtime == stat.mtime,
      File.lstat(Path.join([previous, "media", rel]), time: :posix)
    )
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp store({rel, :link, stat}, plan, media) do
    case File.ln(Path.join([plan.previous, "media", rel]), Path.join(media, rel)) do
      :ok -> [{rel, :link, stat.size}]
      {:error, _} -> store({rel, :copy, stat}, plan, media)
    end
  end

  defp store({rel, :copy, stat}, plan, media) do
    case copy(Path.join(plan.source, rel), Path.join(media, rel), stat, @file_mode) do
      :ok -> [{rel, :copy, stat.size}]
      # Deleted since the plan was made, by its owner or the orphan janitor.
      :gone -> []
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp copy(source, target, stat, mode) do
    case File.cp(source, target) do
      :ok ->
        File.chmod!(target, mode)
        # Kept, so the next backup can recognise the file as unchanged.
        File.touch!(target, stat.mtime)
        :ok

      {:error, :enoent} ->
        :gone

      {:error, reason} ->
        raise File.Error, reason: reason, action: "copy", path: source
    end
  end

  # Directories (parents first) and regular files below `root`, as relative paths. Symlinks are
  # not followed. Anything unreadable raises: a backup that skips it would look complete.
  defp walk(root) do
    {dirs, files} = root |> walk("") |> Enum.split_with(&is_binary/1)
    {dirs, files}
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp walk(root, parent) do
    root
    |> Path.join(parent)
    |> File.ls!()
    |> Enum.sort()
    |> Enum.map(&if(parent == "", do: &1, else: Path.join(parent, &1)))
    |> Enum.reject(&(&1 == Path.basename(Storage.staging_root())))
    |> Enum.flat_map(fn rel ->
      case File.lstat(Path.join(root, rel), time: :posix) do
        {:ok, %File.Stat{type: :directory}} -> [rel | walk(root, rel)]
        {:ok, %File.Stat{type: :regular} = stat} -> [{rel, stat}]
        {:ok, _symlink_or_special} -> []
        {:error, :enoent} -> []
        {:error, reason} -> raise File.Error, reason: reason, action: "read", path: rel
      end
    end)
  end

  # -- checksums --------------------------------------------------------------------------

  # A hard-linked file keeps the checksum the previous backup recorded. Hashing it again would
  # read the bytes as they are now, and so certify a file that had rotted on disk.
  # sobelow_skip ["Traversal.FileModule"]
  defp write_checksums(dir, stored, previous) do
    known = previous_checksums(previous)

    sums =
      for {rel, action} <- [{"db.dump", :copy} | Enum.map(stored, &media_entry/1)] do
        {rel, (action == :link && known[rel]) || sha256(Path.join(dir, rel))}
      end

    contents = sums |> Enum.sort() |> Enum.map_join(fn {rel, sum} -> "#{sum}  #{rel}\n" end)
    write_file(Path.join(dir, @checksums), contents)
    %{file: @checksums, sha256: hex(:crypto.hash(:sha256, contents)), entries: length(sums)}
  end

  defp media_entry({rel, action, _bytes}), do: {Path.join("media", rel), action}

  defp previous_checksums(nil), do: %{}

  # sobelow_skip ["Traversal.FileModule"]
  defp previous_checksums(previous) do
    case File.read(Path.join(previous, @checksums)) do
      {:ok, list} -> Map.new(parse_checksums(list))
      {:error, _} -> %{}
    end
  end

  defp parse_checksums(list) do
    for <<sum::binary-size(64), "  ", rel::binary>> <- String.split(list, "\n"), do: {rel, sum}
  end

  defp intact?(backup, rel, sum) do
    path = Path.join(backup, rel)
    File.regular?(path) and sha256(path) == sum
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp sha256(path) do
    path
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> hex()
  end

  defp hex(digest), do: Base.encode16(digest, case: :lower)

  # -- safety -----------------------------------------------------------------------------

  # sobelow_skip ["Traversal.FileModule"]
  defp guarded(root, fun) do
    File.mkdir_p!(root)
    lock = Path.join(root, ".lock")

    with :ok <- take_lock(lock) do
      try do
        # What a crash or power cut left behind is never a backup and only takes space.
        for name <- File.ls!(root), String.starts_with?(name, ".incomplete-") do
          File.rm_rf!(Path.join(root, name))
        end

        fun.(root)
      after
        File.rm(lock)
      end
    end
  rescue
    e in [File.Error, File.RenameError] -> {:error, Exception.message(e)}
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp take_lock(lock) do
    unless holder_alive?(lock), do: File.rm(lock)

    case File.write(lock, System.pid(), [:exclusive]) do
      :ok -> :ok
      {:error, :eexist} -> {:error, "Another backup is running (#{lock})"}
      {:error, reason} -> {:error, "Cannot create #{lock}: #{:file.format_error(reason)}"}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp holder_alive?(lock) do
    case File.read(lock) do
      {:ok, pid} -> pid =~ ~r/\A\d+\z/ and File.exists?("/proc/#{pid}")
      {:error, _} -> false
    end
  end

  defp check_space(root, needed, opts) do
    free_space = Keyword.get(opts, :free_space, &Backup.free_space/1)

    with {:ok, %{free: free, total: total}} <- free_space.(root) do
      margin = max(@gib, div(total, 10))

      if free - needed >= margin do
        :ok
      else
        {:error,
         "Not enough free space in #{root}: #{Backup.format_size(free)} free, this backup " <>
           "needs about #{Backup.format_size(needed)} and must leave " <>
           "#{Backup.format_size(margin)}. No backup was made and none was removed."}
      end
    end
  end

  # Twice the last dump, for growth since.
  defp dump_estimate(nil), do: @first_dump_estimate

  defp dump_estimate(dump) do
    case File.stat(dump) do
      {:ok, %File.Stat{size: size}} -> 2 * size
      {:error, _} -> @first_dump_estimate
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp prune(complete, keep) do
    removed = Enum.drop(complete, keep)
    Enum.each(removed, &File.rm_rf!/1)
    removed
  end

  defp entries(root, pattern, type?) do
    case File.ls(root) do
      {:ok, names} ->
        for(name <- names, name =~ pattern, path = Path.join(root, name), type?.(path), do: path)
        |> Enum.sort(:desc)

      {:error, _} ->
        []
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp write_file(path, contents) do
    File.write!(path, contents)
    File.chmod!(path, @file_mode)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp make_dir(path, mode) do
    unless File.dir?(path) do
      File.mkdir_p!(path)
      File.chmod!(path, mode)
    end
  end

  defp ensure_absent(path) do
    if File.exists?(path), do: {:error, "#{path} already exists"}, else: :ok
  end

  defp validate_dir(path) do
    if File.dir?(path), do: :ok, else: {:error, "Media directory not found: #{path}"}
  end

  defp validate_keep(keep) when is_integer(keep) and keep >= 1, do: :ok
  defp validate_keep(keep), do: {:error, ":keep must be a positive integer, got #{inspect(keep)}"}

  defp validate_label(nil), do: :ok

  defp validate_label(label) do
    if is_binary(label) and label =~ @label,
      do: :ok,
      else: {:error, "Invalid label: #{inspect(label)}"}
  end

  defp timestamp(opts) do
    opts
    |> Keyword.get_lazy(:now, &DateTime.utc_now/0)
    |> Calendar.strftime("%Y%m%dT%H%M%SZ")
  end
end
