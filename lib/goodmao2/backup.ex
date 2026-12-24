defmodule Goodmao2.Backup do
  @moduledoc """
  The PostgreSQL command-line side of backups (ADR-0022): dump, verify and restore, plus the
  free-space reading a backup checks before it starts. `Goodmao2.Backup.Snapshots` builds the
  backups; `Goodmao2.Release` is how production calls either, since Mix is not in a release.

  Functions return `{:ok, result}` or `{:error, message}`.
  """

  @kib 1024
  @mib 1024 * 1024
  @gib 1024 * 1024 * 1024

  # Empties the database for a restore, and leaves `public` as PostgreSQL creates it, so the
  # next dump does not carry a schema of our own making.
  @reset_schema """
  DROP SCHEMA public CASCADE;
  CREATE SCHEMA public;
  ALTER SCHEMA public OWNER TO pg_database_owner;
  GRANT USAGE ON SCHEMA public TO PUBLIC;
  """

  @doc "Dumps the database with `pg_dump -Fc` into the file `path`."
  def dump_db(path) do
    {env, args} = pg_env(repo_config())
    run("pg_dump", ["-Fc", "-f", path | args], env, path)
  end

  @doc "Checks that a dump is complete and readable by listing its table of contents."
  def verify_dump(path), do: read_dump(["--list", "-f", "/dev/null", path], path)

  # Reading a dump contacts no server, but the host is still given: Debian's wrapper runs the
  # newest installed client when it sees one, as it does for `pg_dump` above, and otherwise the
  # default local cluster's. With two majors installed the older one cannot read the dump.
  defp read_dump(args, path) do
    {_env, connection} = pg_env(Keyword.take(repo_config(), [:url, :hostname, :port]))
    host = connection |> Enum.chunk_every(2) |> Enum.filter(&(hd(&1) in ["-h", "-p"]))
    run("pg_restore", List.flatten(host) ++ args, [], path)
  end

  @doc """
  Replaces the configured database's contents with a dump. **Stop the service first.**

  The `public` schema is dropped and rebuilt rather than cleaned object by object
  (`pg_restore --clean`): that drops only what the dump knows, so a table a later migration
  added, referring to an older one, blocks it — and undoing a migration is what a pre-deploy
  dump is for. It is one transaction: a restore that fails leaves the database as it was.
  """
  # sobelow_skip ["Traversal.FileModule"]
  def restore_db(path) do
    sql = Path.join(System.tmp_dir!(), "goodmao2-restore-#{Ecto.UUID.generate()}.sql")

    try do
      with {:ok, _} <- verify_dump(path),
           # Private before it holds anything: it is every account's data in plain SQL.
           :ok <- File.write(sql, "", [:exclusive]),
           :ok <- File.chmod(sql, 0o600),
           {:ok, _} <- read_dump(["--no-owner", "--no-comments", "-f", sql, path], path) do
        {env, args} = pg_env(repo_config())
        flags = ~w(-X -q --single-transaction -v ON_ERROR_STOP=1 -c) ++ [@reset_schema, "-f", sql]
        run("psql", args ++ flags, env, path)
      else
        {:error, reason} when is_atom(reason) ->
          {:error, "Cannot write #{sql}: #{:file.format_error(reason)}"}

        error ->
          error
      end
    after
      File.rm(sql)
    end
  end

  @doc "Free and total bytes on the filesystem holding `path`, from `df -Pk`."
  def free_space(path) do
    with {:ok, output} <- capture("df", ["-Pk", path], []),
         [_header, line | _] <- String.split(output, "\n", trim: true),
         # Filesystem, 1024-blocks, Used, Available, Capacity, Mounted on.
         [_fs, total, _used, available | _] <- String.split(line),
         {total, ""} <- Integer.parse(total),
         {available, ""} <- Integer.parse(available) do
      {:ok, %{free: available * 1024, total: total * 1024}}
    else
      {:error, message} -> {:error, message}
      _ -> {:error, "Could not read the free space for #{path}"}
    end
  end

  @doc """
  The environment and arguments PostgreSQL's tools need for a Repo configuration, given as a
  `:url` (production) or separate keys. The password goes only into `PGPASSWORD`: a command
  line is readable by every account on the host.
  """
  def pg_env(config) do
    config = Keyword.merge(config, parse_url(config[:url]))
    env = if config[:password], do: [{"PGPASSWORD", to_string(config[:password])}], else: []

    args =
      for {flag, value} <- [
            {"-U", config[:username]},
            {"-h", config[:hostname] || "localhost"},
            {"-p", config[:port] || 5432},
            {"-d", config[:database]}
          ],
          value,
          arg <- [flag, to_string(value)],
          do: arg

    {env, args}
  end

  @doc "A human-readable size."
  def format_size(bytes) when bytes < @kib, do: "#{bytes} B"
  def format_size(bytes) when bytes < @mib, do: "#{Float.round(bytes / @kib, 1)} KB"
  def format_size(bytes) when bytes < @gib, do: "#{Float.round(bytes / @mib, 1)} MB"
  def format_size(bytes), do: "#{Float.round(bytes / @gib, 2)} GB"

  defp repo_config, do: Application.fetch_env!(:goodmao2, Goodmao2.Repo)

  defp parse_url(nil), do: []

  defp parse_url(url) do
    uri = URI.parse(url)
    {username, password} = userinfo(uri.userinfo)

    [
      username: username,
      password: password,
      hostname: uri.host,
      port: uri.port,
      database: uri.path && String.trim_leading(uri.path, "/")
    ]
    |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
  end

  defp userinfo(nil), do: {nil, nil}

  defp userinfo(userinfo) do
    case String.split(userinfo, ":", parts: 2) do
      [username, password] -> {URI.decode(username), URI.decode(password)}
      [username] -> {URI.decode(username), nil}
    end
  end

  defp run(command, args, env, result) do
    with {:ok, _output} <- capture(command, args, env), do: {:ok, result}
  end

  # sobelow_skip ["CI.System"]
  # The commands are literals in this module; the arguments are paths and database settings from
  # the operator and the configuration, passed as a list, so no shell reads them.
  defp capture(command, args, env) do
    if System.find_executable(command) do
      case System.cmd(command, args, env: env, stderr_to_stdout: true) do
        {output, 0} -> {:ok, output}
        {output, code} -> {:error, "#{command} failed (exit code #{code}):\n#{output}"}
      end
    else
      {:error, "#{command} not found in PATH"}
    end
  end
end
