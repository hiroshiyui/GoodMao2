defmodule Goodmao2Web.LocaleControllerTest do
  use Goodmao2Web.ConnCase, async: true

  defp switch(conn, referer) do
    conn
    |> put_req_header("referer", referer)
    |> get(~p"/locale/ja_JP")
    |> redirected_to()
  end

  test "returns to the page the visitor switched from", %{conn: conn} do
    assert switch(conn, "http://www.example.com/users/log-in") == "/users/log-in"
  end

  test "another site's referer goes home", %{conn: conn} do
    assert switch(conn, "https://evil.example/users/log-in") == "/"
  end

  test "a path a browser could read as another host goes home, without an error", %{conn: conn} do
    for path <- ["//evil.example/x", "/\\\\evil.example", "/\tx"] do
      assert switch(conn, "http://www.example.com" <> path) == "/"
    end
  end
end
