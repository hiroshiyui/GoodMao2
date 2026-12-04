defmodule Goodmao2Web.SocketFrameLimitTest do
  # Talks to the test server over a real socket (the one the browser tests use): the limit lives
  # in the transport, below anything a LiveView test can reach.
  use ExUnit.Case, async: true

  @path "/live/websocket?vsn=2.0.0"

  defp port, do: Goodmao2Web.Endpoint.config(:http)[:port]

  defp connect! do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port(), [:binary, active: false], 5_000)
    key = Base.encode64(:crypto.strong_rand_bytes(16))

    :ok =
      :gen_tcp.send(socket, [
        "GET #{@path} HTTP/1.1\r\n",
        "Host: localhost:#{port()}\r\n",
        "Upgrade: websocket\r\nConnection: Upgrade\r\n",
        "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\n\r\n"
      ])

    {:ok, response} = :gen_tcp.recv(socket, 0, 5_000)
    assert response =~ "101 Switching Protocols"
    socket
  end

  # A client text frame: FIN + text opcode, masked (a zero mask leaves the payload as is).
  defp text_frame(payload) do
    size = byte_size(payload)

    length =
      cond do
        size < 126 -> <<1::1, size::7>>
        size < 65_536 -> <<1::1, 126::7, size::16>>
        true -> <<1::1, 127::7, size::64>>
      end

    [<<0x81>>, length, <<0::32>>, payload]
  end

  defp heartbeat(padding) do
    Jason.encode!(["1", "1", "phoenix", "heartbeat", %{"pad" => padding}])
  end

  defp recv_until(socket, pattern, acc \\ "") do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, data} ->
        acc = acc <> data
        if acc =~ pattern, do: {:ok, acc}, else: recv_until(socket, pattern, acc)

      {:error, reason} ->
        {:error, reason, acc}
    end
  end

  # Bandit logs the refused frame at :error.
  @tag :capture_log
  test "a frame well over any legitimate size is refused with 1009 (message too big)" do
    socket = connect!()
    :ok = :gen_tcp.send(socket, text_frame(heartbeat(String.duplicate("x", 2_000_000))))

    # A close frame (0x88) carrying status 1009.
    assert {:ok, data} = recv_until(socket, <<0x88>>)
    assert :binary.match(data, <<0x88>>) != :nomatch
    assert :binary.match(data, <<1009::16>>) != :nomatch
  end

  test "a large frame still under the cap is handled normally" do
    socket = connect!()
    :ok = :gen_tcp.send(socket, text_frame(heartbeat(String.duplicate("x", 500_000))))

    assert {:ok, data} = recv_until(socket, "phx_reply")
    assert data =~ ~s("status":"ok")
  end
end
