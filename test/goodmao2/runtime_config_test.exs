defmodule Goodmao2.RuntimeConfigTest do
  @moduledoc "Production settings that no other test would load."
  # Sets process-wide environment variables.
  use ExUnit.Case, async: false

  @env %{
    "DATABASE_URL" => "ecto://user:pass@localhost/db",
    "SECRET_KEY_BASE" => String.duplicate("x", 64),
    "PHX_HOST" => "example.com",
    "MEDIA_STORAGE_DIR" => "/var/lib/example",
    "AWS_SES_REGION" => "us-east-1",
    "AWS_SES_ACCESS_KEY_ID" => "test",
    "AWS_SES_SECRET_ACCESS_KEY" => "test",
    "MAILER_FROM_EMAIL" => "no-reply@example.com"
  }

  test "production listens on loopback only, where nginx proxies to it" do
    before = Map.new(@env, fn {key, _} -> {key, System.get_env(key)} end)
    on_exit(fn -> System.put_env(before) end)
    System.put_env(@env)

    config = Config.Reader.read!("config/runtime.exs", env: :prod)

    assert config[:goodmao2][Goodmao2Web.Endpoint][:http][:ip] == {127, 0, 0, 1}
  end
end
