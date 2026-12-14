defmodule Goodmao2.Notifications.WebPush.PinnedAdapter do
  @moduledoc """
  The `Req` adapter `SafeClient` sends Web Push through: one Mint connection per request,
  opened to the already-validated IP, closed when the status and headers are in.

  Req's default adapter (Finch) cannot do this safely. Pinning the IP while keeping the
  endpoint's hostname for SNI needs per-request `connect_options`, and Req turns each distinct
  set of them into a new Finch instance under `Req.FinchSupervisor`, named by a freshly
  created atom, that is never stopped — and each of its per-IP pools lives forever too
  (`pool_max_idle_time` defaults to `:infinity`). The hostname is browser-supplied, so a user
  who registered endpoints under a wildcard domain could mint a permanent pool, atom and set of
  ETS tables per push, until the node ran out. A push is one short POST, so it pools nothing.

  The URL's host is the pinned IP; the `host` header carries the real name, which Mint uses
  for SNI, certificate verification and the request's `Host`. Only the status and headers are
  read — the body never matters — and the whole exchange runs under one deadline.
  """

  @connect_timeout 5_000
  @default_receive_timeout 10_000

  @doc false
  def run(%Req.Request{} = request) do
    case send_request(request) do
      {:ok, status, headers} ->
        {request, Req.Response.new(status: status, headers: headers)}

      {:error, exception} ->
        {request, exception}
    end
  end

  defp send_request(%Req.Request{url: %URI{} = url} = request) do
    {hostname, headers} = pop_host(request.headers)
    deadline = now_ms() + Map.get(request.options, :receive_timeout, @default_receive_timeout)

    with {:ok, conn} <- connect(url, hostname || url.host) do
      try do
        with {:ok, conn, ref} <-
               Mint.HTTP.request(conn, "POST", request_path(url), headers, body(request)) do
          await_head(conn, ref, deadline, nil, nil)
        end
        |> case do
          {:ok, _conn, status, resp_headers} -> {:ok, status, resp_headers}
          {:error, _conn, reason} -> {:error, reason}
        end
      after
        Mint.HTTP.close(conn)
      end
    end
  end

  defp connect(%URI{scheme: scheme, host: address, port: port}, hostname) do
    scheme = String.to_existing_atom(scheme)

    transport_opts =
      case scheme do
        # Peer verification is Mint's default, but a dependency default is not a contract:
        # state it, so a future client change cannot silently downgrade it. That goes for the
        # whole rule, not only `verify_peer`: which certificate may anchor the path, and what
        # it is checked against.
        #
        # `partial_chain` is OTP's own default. Mint replaces it with a handler that accepts
        # any certificate in the store as an anchor, and up to 1.11 that included the peer's
        # own certificate, which skipped the hostname check (CVE-2026-144982). The store here
        # is the OS's root CAs, so every real chain reaches a root and needs no partial chain.
        :https ->
          [
            timeout: @connect_timeout,
            verify: :verify_peer,
            cacerts: :public_key.cacerts_get(),
            partial_chain: fn _chain -> :unknown_ca end,
            server_name_indication: String.to_charlist(hostname),
            customize_hostname_check: [
              match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
            ]
          ]

        :http ->
          [timeout: @connect_timeout]
      end

    Mint.HTTP.connect(scheme, address, port,
      hostname: hostname,
      mode: :passive,
      transport_opts: transport_opts
    )
  end

  # Reads until the response's status and headers are both in, then stops: nothing downstream
  # reads the body, and a hostile endpoint could otherwise stream one for as long as it liked.
  defp await_head(conn, _ref, _deadline, status, headers)
       when is_integer(status) and is_list(headers),
       do: {:ok, conn, status, headers}

  defp await_head(conn, ref, deadline, status, headers) do
    remaining = deadline - now_ms()

    if remaining <= 0 do
      {:error, conn, %Mint.TransportError{reason: :timeout}}
    else
      with {:ok, conn, responses} <- Mint.HTTP.recv(conn, 0, remaining) do
        {status, headers, done?} = collect(responses, ref, status, headers)

        if done? and is_nil(headers),
          do: {:error, conn, %Mint.HTTPError{reason: :closed, module: Mint.HTTP1}},
          else: await_head(conn, ref, deadline, status, headers)
      else
        {:error, conn, reason, _responses} -> {:error, conn, reason}
      end
    end
  end

  defp collect(responses, ref, status, headers) do
    Enum.reduce(responses, {status, headers, false}, fn
      {:status, ^ref, s}, {_, h, d} -> {s, h, d}
      {:headers, ^ref, h}, {s, nil, d} -> {s, h, d}
      {:done, ^ref}, {s, h, _} -> {s, h, true}
      _other, acc -> acc
    end)
  end

  defp pop_host(%{} = headers) do
    {host, rest} = Map.pop(headers, "host")
    flat = for {name, values} <- rest, value <- List.wrap(values), do: {name, value}
    {host && List.first(host), flat}
  end

  defp request_path(%URI{path: path, query: query}) do
    path = if path in [nil, ""], do: "/", else: path
    if query, do: path <> "?" <> query, else: path
  end

  defp body(%Req.Request{body: nil}), do: ""
  defp body(%Req.Request{body: body}) when is_binary(body), do: body
  defp body(%Req.Request{body: body}), do: IO.iodata_to_binary(body)

  defp now_ms, do: System.monotonic_time(:millisecond)
end
