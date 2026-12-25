defmodule Goodmao2.Repo.Migrations.HashSessionTokens do
  use Ecto.Migration

  # Session tokens were stored as they are in the cookie, so a leaked backup held every open
  # session. Hashing the rows in place keeps everyone signed in: the cookie still holds the raw
  # value. Emailed tokens are hashed already.
  def up do
    execute("UPDATE users_tokens SET token = sha256(token) WHERE context = 'session'")
  end

  # The raw values are gone; older code would look for them and find none. Sign in again.
  def down do
    execute("DELETE FROM users_tokens WHERE context = 'session'")
  end
end
