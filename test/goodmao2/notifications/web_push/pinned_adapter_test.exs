defmodule Goodmao2.Notifications.WebPush.PinnedAdapterTest do
  # Not async: it counts the children of the global `Req.FinchSupervisor`.
  use ExUnit.Case, async: false

  alias Goodmao2.Notifications.WebPush.PinnedAdapter

  defmodule PushEndpoint do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(%Plug.Conn{request_path: "/slow"} = conn, _opts) do
      Process.sleep(2_000)
      send_resp(conn, 201, "")
    end

    def call(conn, _opts) do
      {:ok, body, conn} = read_body(conn)
      # HTTP/1.1 names the host in a header; HTTP/2, which Mint picks over TLS, in `:authority`.
      host =
        case get_req_header(conn, "host") do
          [host] -> host
          [] -> conn.host
        end

      conn
      |> put_resp_header("x-seen-host", host)
      |> put_resp_header("x-seen-body", body)
      |> send_resp(201, String.duplicate("x", 100_000))
    end
  end

  setup do
    server = start_supervised!({Bandit, plug: PushEndpoint, ip: :loopback, port: 0})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    %{port: port}
  end

  defp post(port, path, opts \\ []) do
    Req.post(
      [
        url: "http://127.0.0.1:#{port}#{path}",
        headers: [{"host", "push.example.com"}, {"ttl", "60"}],
        body: "ciphertext",
        adapter: PinnedAdapter,
        retry: false,
        decode_body: false
      ] ++ opts
    )
  end

  test "returns the status and headers, naming the real host while dialing the pinned IP", %{
    port: port
  } do
    assert {:ok, %Req.Response{status: 201} = resp} = post(port, "/push")
    # Mint adds a non-default port; production only allows 443, which it leaves off.
    assert Req.Response.get_header(resp, "x-seen-host") == ["push.example.com:#{port}"]
    assert Req.Response.get_header(resp, "x-seen-body") == ["ciphertext"]
    # The body is never read: only the head matters.
    assert resp.body in ["", nil]
  end

  test "starts no Finch pool, however many hostnames it is sent to", %{port: port} do
    before = DynamicSupervisor.count_children(Req.FinchSupervisor).active

    for n <- 1..5 do
      Req.post!(
        url: "http://127.0.0.1:#{port}/push",
        headers: [{"host", "h#{n}.example.com"}],
        body: "x",
        adapter: PinnedAdapter,
        retry: false
      )
    end

    assert DynamicSupervisor.count_children(Req.FinchSupervisor).active == before
  end

  test "gives up at the deadline rather than waiting on a silent endpoint", %{port: port} do
    assert {:error, %Mint.TransportError{reason: :timeout}} =
             post(port, "/slow", receive_timeout: 200)
  end

  describe "TLS" do
    # The adapter trusts `:public_key.cacerts_get/0`, the store OTP loads from the OS. These
    # tests swap in their own certificates with `cacerts_load/1` and put the OS store back.
    setup do
      on_exit(fn -> :public_key.cacerts_load() end)
      :ok
    end

    test "connects when the chain reaches a trusted root and the name matches" do
      %{port: port, root: root} = start_tls_endpoint("push.example.com")
      trust([root])

      assert {:ok, %Req.Response{status: 201} = resp} = post_tls(port, "push.example.com")
      assert Req.Response.get_header(resp, "x-seen-host") == ["push.example.com"]
    end

    test "refuses a certificate issued for another name" do
      %{port: port, root: root} = start_tls_endpoint("other.example.com")
      trust([root])

      assert {:error, %Mint.TransportError{reason: {:tls_alert, {:bad_certificate, why}}}} =
               post_tls(port, "push.example.com")

      assert to_string(why) =~ "hostname_check_failed"
    end

    # CVE-2026-144982: Mint 1.11's default `partial_chain` let the server's own certificate
    # anchor the path when the store held it, and a path anchored at the peer is never checked
    # against the hostname. A server holding that key passed as any host.
    test "a server certificate in the trust store does not stand in for the hostname check" do
      %{port: port, peer: peer} = start_tls_endpoint("other.example.com")
      trust([peer])

      assert {:error, %Mint.TransportError{reason: {:tls_alert, {:unknown_ca, _}}}} =
               post_tls(port, "push.example.com")
    end

    # Mint's handler would also anchor at a store intermediate. The OS store holds roots, so
    # the adapter keeps OTP's rule: a path ends at a trusted root or not at all.
    test "an intermediate alone in the trust store is not an anchor" do
      %{port: port, intermediate: intermediate} = start_tls_endpoint("push.example.com")
      trust([intermediate])

      assert {:error, %Mint.TransportError{reason: {:tls_alert, {:unknown_ca, _}}}} =
               post_tls(port, "push.example.com")
    end
  end

  @rsa {:rsa, 2048, 65_537}

  defp start_tls_endpoint(name) do
    san = {:Extension, {2, 5, 29, 17}, false, [{:dNSName, String.to_charlist(name)}]}

    %{server_config: server_config} =
      :public_key.pkix_test_data(%{
        # RSA: Bandit's TLS server cannot offer the test data's default EC certificate.
        server_chain: %{
          root: [key: @rsa],
          intermediates: [[key: @rsa]],
          peer: [key: @rsa, extensions: [san]]
        },
        client_chain: %{root: [], intermediates: [], peer: []}
      })

    # The server's `cacerts` are the client's root (for client certificates), then the
    # server's own intermediate and root.
    [_client_root, intermediate, root] = Keyword.fetch!(server_config, :cacerts)

    server =
      start_supervised!(
        {Bandit,
         plug: PushEndpoint,
         scheme: :https,
         ip: :loopback,
         port: 0,
         thousand_island_options: [
           transport_options: [
             cert: [Keyword.fetch!(server_config, :cert), intermediate],
             key: Keyword.fetch!(server_config, :key)
           ]
         ]},
        id: :tls_endpoint
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    %{
      port: port,
      root: root,
      intermediate: intermediate,
      peer: Keyword.fetch!(server_config, :cert)
    }
  end

  defp trust(ders) do
    path =
      Path.join(System.tmp_dir!(), "pinned-adapter-#{System.unique_integer([:positive])}.pem")

    pem = :public_key.pem_encode(for der <- ders, do: {:Certificate, der, :not_encrypted})
    File.write!(path, pem)
    on_exit(fn -> File.rm(path) end)
    :ok = :public_key.cacerts_load(String.to_charlist(path))
  end

  defp post_tls(port, hostname) do
    Req.post(
      url: "https://127.0.0.1:#{port}/push",
      headers: [{"host", hostname}],
      body: "ciphertext",
      adapter: PinnedAdapter,
      retry: false,
      decode_body: false
    )
  end

  test "a refused connection is an error, not a crash" do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)

    assert {:error, %Mint.TransportError{}} = post(port, "/push")
  end
end
