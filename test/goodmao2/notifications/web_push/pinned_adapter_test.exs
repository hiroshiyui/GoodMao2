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
      [host] = get_req_header(conn, "host")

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

  test "a refused connection is an error, not a crash" do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)

    assert {:error, %Mint.TransportError{}} = post(port, "/push")
  end
end
