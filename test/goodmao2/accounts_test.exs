defmodule Goodmao2.AccountsTest do
  use Goodmao2.DataCase
  use Oban.Testing, repo: Goodmao2.Repo

  alias Goodmao2.Accounts

  import Goodmao2.AccountsFixtures
  alias Goodmao2.Accounts.{User, UserToken}

  describe "get_user_by_email/1" do
    test "does not return the user if the email does not exist" do
      refute Accounts.get_user_by_email("unknown@example.com")
    end

    test "returns the user if the email exists" do
      %{id: id} = user = user_fixture()
      assert %User{id: ^id} = Accounts.get_user_by_email(user.email)
    end
  end

  describe "get_user_by_email_and_password/2" do
    test "does not return the user if the email does not exist" do
      refute Accounts.get_user_by_email_and_password("unknown@example.com", "hello world!")
    end

    test "does not return the user if the password is not valid" do
      user = user_fixture() |> set_password()
      refute Accounts.get_user_by_email_and_password(user.email, "invalid")
    end

    test "returns the user if the email and password are valid" do
      %{id: id} = user = user_fixture() |> set_password()

      assert %User{id: ^id} =
               Accounts.get_user_by_email_and_password(user.email, valid_user_password())
    end
  end

  describe "get_user!/1" do
    test "raises if id is invalid" do
      assert_raise Ecto.NoResultsError, fn ->
        Accounts.get_user!(-1)
      end
    end

    test "returns the user with the given id" do
      %{id: id} = user = user_fixture()
      assert %User{id: ^id} = Accounts.get_user!(user.id)
    end
  end

  describe "register_user/1" do
    test "requires email to be set" do
      {:error, changeset} = Accounts.register_user(%{})

      assert %{email: ["can't be blank"]} = errors_on(changeset)
    end

    test "validates email when given" do
      {:error, changeset} = Accounts.register_user(%{email: "not valid"})

      assert %{email: ["must have the @ sign and no spaces"]} = errors_on(changeset)
    end

    test "validates maximum values for email for security" do
      too_long = String.duplicate("db", 100)
      {:error, changeset} = Accounts.register_user(%{email: too_long})
      assert "should be at most 160 character(s)" in errors_on(changeset).email
    end

    test "validates email uniqueness" do
      %{email: email} = user_fixture()
      {:error, changeset} = Accounts.register_user(%{email: email})
      assert "has already been taken" in errors_on(changeset).email

      # Now try with the uppercased email too, to check that email case is ignored.
      {:error, changeset} = Accounts.register_user(%{email: String.upcase(email)})
      assert "has already been taken" in errors_on(changeset).email
    end

    test "registers users without password" do
      email = unique_user_email()
      {:ok, user} = Accounts.register_user(valid_user_attributes(email: email))
      assert user.email == email
      assert is_nil(user.hashed_password)
      assert is_nil(user.confirmed_at)
      assert is_nil(user.password)
    end

    # The two tests below need an empty users table, but test_helper.exs commits the suite's
    # admin, so each removes it inside its own (rolled-back) sandbox. That is safe only
    # because this module is not async.
    test "the first registered account becomes the sole administrator" do
      remove_all_users()
      {:ok, first} = Accounts.register_user(valid_user_attributes())
      {:ok, second} = Accounts.register_user(valid_user_attributes())
      assert first.is_admin
      refute second.is_admin
    end

    test "the database enforces a single administrator (closes the first-registration race)" do
      remove_all_users()
      {:ok, _first} = Accounts.register_user(valid_user_attributes())
      {:ok, second} = Accounts.register_user(valid_user_attributes())
      refute second.is_admin

      # The partial unique index (users_single_admin_index) rejects a second admin row —
      # the guard that makes two concurrent first registrations converge on one admin.
      assert_raise Ecto.ConstraintError, fn ->
        second |> Ecto.Changeset.change(is_admin: true) |> Repo.update()
      end
    end
  end

  describe "register_user/1 site-owner gate" do
    # The gate applies to the first account only, so the table must start empty (see the
    # comment on the first-registration tests above).
    setup do
      remove_all_users()
      Application.put_env(:goodmao2, :site_owner_email, "owner@example.com")
      on_exit(fn -> Application.delete_env(:goodmao2, :site_owner_email) end)
    end

    test "refuses the first account to anyone but the configured site owner" do
      assert Accounts.register_user(valid_user_attributes(email: "intruder@example.com")) ==
               {:error, :not_site_owner}
    end

    test "allows the configured site owner (case-insensitively) to register first as admin" do
      assert {:ok, user} =
               Accounts.register_user(valid_user_attributes(email: "Owner@Example.com"))

      assert user.is_admin
    end

    test "does not gate later accounts once the first exists" do
      {:ok, _owner} = Accounts.register_user(valid_user_attributes(email: "owner@example.com"))
      assert {:ok, _second} = Accounts.register_user(valid_user_attributes())
    end
  end

  defp handle_errors(handle) do
    %User{}
    |> User.profile_changeset(%{"handle" => handle}, validate_unique: false)
    |> errors_on()
    |> Map.get(:handle, [])
  end

  describe "handle rules (parity with GoodMao)" do
    test "rejects a handle that does not start with a letter or number" do
      assert "must start with a letter or number" in handle_errors("_johndoe")
      assert "must start with a letter or number" in handle_errors(".johndoe")
    end

    test "rejects a handle that ends with a dot" do
      assert "may not end with a dot" in handle_errors("johndoe.")
    end

    test "rejects a reserved handle" do
      assert "is reserved" in handle_errors("everyone")
      assert "is reserved" in handle_errors("administrator")
    end

    test "accepts a valid handle with interior dots and underscores" do
      assert handle_errors("dr_lin") == []
      assert handle_errors("j.doe_2") == []
    end
  end

  describe "sudo_mode?/2" do
    test "validates the authenticated_at time" do
      now = DateTime.utc_now()

      assert Accounts.sudo_mode?(%User{authenticated_at: DateTime.utc_now()})
      assert Accounts.sudo_mode?(%User{authenticated_at: DateTime.add(now, -19, :minute)})
      refute Accounts.sudo_mode?(%User{authenticated_at: DateTime.add(now, -21, :minute)})

      # minute override
      refute Accounts.sudo_mode?(
               %User{authenticated_at: DateTime.add(now, -11, :minute)},
               -10
             )

      # not authenticated
      refute Accounts.sudo_mode?(%User{})
    end
  end

  describe "change_user_email/3" do
    test "returns a user changeset" do
      assert %Ecto.Changeset{} = changeset = Accounts.change_user_email(%User{})
      assert changeset.required == [:email]
    end
  end

  describe "deliver_user_update_email_instructions/3" do
    setup do
      %{user: user_fixture()}
    end

    test "sends token through notification", %{user: user} do
      token =
        extract_user_token(fn url ->
          Accounts.deliver_user_update_email_instructions(user, "current@example.com", url)
        end)

      {:ok, token} = Base.url_decode64(token, padding: false)
      assert user_token = Repo.get_by(UserToken, token: :crypto.hash(:sha256, token))
      assert user_token.user_id == user.id
      assert user_token.sent_to == user.email
      assert user_token.context == "change:current@example.com"
    end
  end

  describe "update_user_email/2" do
    setup do
      user = unconfirmed_user_fixture()
      email = unique_user_email()

      token =
        extract_user_token(fn url ->
          Accounts.deliver_user_update_email_instructions(%{user | email: email}, user.email, url)
        end)

      %{user: user, token: token, email: email}
    end

    test "updates the email with a valid token", %{user: user, token: token, email: email} do
      assert {:ok, %{email: ^email}} = Accounts.update_user_email(user, token)
      changed_user = Repo.get!(User, user.id)
      assert changed_user.email != user.email
      assert changed_user.email == email
      refute Repo.get_by(UserToken, user_id: user.id)
    end

    test "does not update email with invalid token", %{user: user} do
      assert Accounts.update_user_email(user, "oops") ==
               {:error, :transaction_aborted}

      assert Repo.get!(User, user.id).email == user.email
      assert Repo.get_by(UserToken, user_id: user.id)
    end

    test "does not update email if user email changed", %{user: user, token: token} do
      assert Accounts.update_user_email(%{user | email: "current@example.com"}, token) ==
               {:error, :transaction_aborted}

      assert Repo.get!(User, user.id).email == user.email
      assert Repo.get_by(UserToken, user_id: user.id)
    end

    test "does not update email if token expired", %{user: user, token: token} do
      {1, nil} = Repo.update_all(UserToken, set: [inserted_at: ~N[2020-01-01 00:00:00]])

      assert Accounts.update_user_email(user, token) ==
               {:error, :transaction_aborted}

      assert Repo.get!(User, user.id).email == user.email
      assert Repo.get_by(UserToken, user_id: user.id)
    end
  end

  describe "change_user_password/3" do
    test "returns a user changeset" do
      assert %Ecto.Changeset{} = changeset = Accounts.change_user_password(%User{})
      assert changeset.required == [:password]
    end

    test "allows fields to be set" do
      changeset =
        Accounts.change_user_password(
          %User{},
          %{
            "password" => "new valid password"
          },
          hash_password: false
        )

      assert changeset.valid?
      assert get_change(changeset, :password) == "new valid password"
      assert is_nil(get_change(changeset, :hashed_password))
    end
  end

  describe "update_user_password/2" do
    setup do
      %{user: user_fixture()}
    end

    test "validates password", %{user: user} do
      {:error, changeset} =
        Accounts.update_user_password(user, %{
          password: "not valid",
          password_confirmation: "another"
        })

      assert %{
               password: ["should be at least 12 character(s)"],
               password_confirmation: ["does not match password"]
             } = errors_on(changeset)
    end

    test "validates maximum values for password for security", %{user: user} do
      too_long = String.duplicate("db", 100)

      {:error, changeset} =
        Accounts.update_user_password(user, %{password: too_long})

      assert "should be at most 72 character(s)" in errors_on(changeset).password
    end

    test "updates the password", %{user: user} do
      {:ok, {user, expired_tokens}} =
        Accounts.update_user_password(user, %{
          password: "new valid password"
        })

      assert expired_tokens == []
      assert is_nil(user.password)
      assert Accounts.get_user_by_email_and_password(user.email, "new valid password")
    end

    test "deletes all tokens for the given user", %{user: user} do
      _ = Accounts.generate_user_session_token(user)

      {:ok, {_, _}} =
        Accounts.update_user_password(user, %{
          password: "new valid password"
        })

      refute Repo.get_by(UserToken, user_id: user.id)
    end
  end

  describe "update_user_password/3 (current-password gated)" do
    setup do
      %{user: set_password(user_fixture())}
    end

    test "updates the password when the current password is correct", %{user: user} do
      _ = Accounts.generate_user_session_token(user)

      {:ok, {updated, expired_tokens}} =
        Accounts.update_user_password(user, valid_user_password(), %{
          password: "new valid password"
        })

      assert is_nil(updated.password)
      assert expired_tokens != []
      refute Repo.get_by(UserToken, user_id: user.id)
      assert Accounts.get_user_by_email_and_password(user.email, "new valid password")
    end

    test "rejects a wrong current password and rotates no tokens", %{user: user} do
      _ = Accounts.generate_user_session_token(user)

      {:error, changeset} =
        Accounts.update_user_password(user, "wrong current password", %{
          password: "new valid password"
        })

      assert "is not valid" in errors_on(changeset).current_password
      # nothing changed: the old password still works and the token is intact
      assert Accounts.get_user_by_email_and_password(user.email, valid_user_password())
      assert Repo.get_by(UserToken, user_id: user.id)
    end

    test "still enforces the new-password rules", %{user: user} do
      {:error, changeset} =
        Accounts.update_user_password(user, valid_user_password(), %{
          password: "short",
          password_confirmation: "mismatch"
        })

      errors = errors_on(changeset)
      assert "should be at least 12 character(s)" in errors.password
      assert "does not match password" in errors.password_confirmation
    end
  end

  describe "generate_user_session_token/1" do
    setup do
      %{user: user_fixture()}
    end

    test "generates a token", %{user: user} do
      token = Accounts.generate_user_session_token(user)
      assert user_token = Repo.get_by(UserToken, token: UserToken.hash_session_token(token))
      assert user_token.context == "session"
      refute Repo.get_by(UserToken, token: token)
      refute inspect(user_token) =~ inspect(user_token.token)
      assert user_token.authenticated_at != nil

      # Creating the same token for another user should fail
      assert_raise Ecto.ConstraintError, fn ->
        Repo.insert!(%UserToken{
          token: user_token.token,
          user_id: user_fixture().id,
          context: "session"
        })
      end
    end

    test "duplicates the authenticated_at of given user in new token", %{user: user} do
      user = %{user | authenticated_at: DateTime.add(DateTime.utc_now(:second), -3600)}
      token = Accounts.generate_user_session_token(user)
      assert user_token = Repo.get_by(UserToken, token: UserToken.hash_session_token(token))
      assert user_token.authenticated_at == user.authenticated_at
      assert DateTime.compare(user_token.inserted_at, user.authenticated_at) == :gt
    end
  end

  describe "get_user_by_session_token/1" do
    setup do
      user = user_fixture()
      token = Accounts.generate_user_session_token(user)
      %{user: user, token: token}
    end

    test "returns user by token", %{user: user, token: token} do
      assert {session_user, token_inserted_at} = Accounts.get_user_by_session_token(token)
      assert session_user.id == user.id
      assert session_user.authenticated_at != nil
      assert token_inserted_at != nil
    end

    test "does not return user for invalid token" do
      refute Accounts.get_user_by_session_token("oops")
    end

    test "does not return user for expired token", %{token: token} do
      dt = ~N[2020-01-01 00:00:00]
      {1, nil} = Repo.update_all(UserToken, set: [inserted_at: dt, authenticated_at: dt])
      refute Accounts.get_user_by_session_token(token)
    end
  end

  describe "get_user_by_magic_link_token/1" do
    setup do
      user = user_fixture()
      {encoded_token, _hashed_token} = generate_user_magic_link_token(user)
      %{user: user, token: encoded_token}
    end

    test "returns user by token", %{user: user, token: token} do
      assert session_user = Accounts.get_user_by_magic_link_token(token)
      assert session_user.id == user.id
    end

    test "does not return user for invalid token" do
      refute Accounts.get_user_by_magic_link_token("oops")
    end

    test "does not return user for expired token", %{token: token} do
      {1, nil} = Repo.update_all(UserToken, set: [inserted_at: ~N[2020-01-01 00:00:00]])
      refute Accounts.get_user_by_magic_link_token(token)
    end
  end

  describe "login_user_by_magic_link/1" do
    test "confirms user and expires tokens" do
      user = unconfirmed_user_fixture()
      refute user.confirmed_at
      {encoded_token, hashed_token} = generate_user_magic_link_token(user)

      assert {:ok, {user, [%{token: ^hashed_token}]}} =
               Accounts.login_user_by_magic_link(encoded_token)

      assert user.confirmed_at
    end

    test "returns user and (deleted) token for confirmed user" do
      user = user_fixture()
      assert user.confirmed_at
      {encoded_token, _hashed_token} = generate_user_magic_link_token(user)
      assert {:ok, {^user, []}} = Accounts.login_user_by_magic_link(encoded_token)
      # one time use only
      assert {:error, :not_found} = Accounts.login_user_by_magic_link(encoded_token)
    end

    test "a token that is not base64url, or not a string, is an unknown link, not a crash" do
      assert {:error, :not_found} = Accounts.login_user_by_magic_link("not base64 !!")
      assert {:error, :not_found} = Accounts.login_user_by_magic_link(%{"nested" => "map"})
      assert {:error, :not_found} = Accounts.login_user_by_magic_link(["list"])
    end

    test "raises when unconfirmed user has password set" do
      user = unconfirmed_user_fixture()

      {1, nil} =
        Repo.update_all(from(u in User, where: u.id == ^user.id),
          set: [hashed_password: "hashed"]
        )

      {encoded_token, _hashed_token} = generate_user_magic_link_token(user)

      assert_raise RuntimeError, ~r/magic link log in is not allowed/, fn ->
        Accounts.login_user_by_magic_link(encoded_token)
      end
    end
  end

  describe "request_login_link_for_email/2" do
    test "an address longer than any account's is dropped: no limiter entry, no job" do
      table = :registration_email_rate
      before = :ets.info(table, :size)
      huge = String.duplicate("a", 1_000_000) <> "@example.com"

      assert Accounts.request_login_link_for_email(huge) == :ok

      assert :ets.info(table, :size) == before
      refute_enqueued(worker: Goodmao2.Accounts.LoginLinkWorker)
    end

    test "a long non-ASCII address an account can have still gets its link" do
      # 160 characters is the account cap, but up to 4 bytes each in UTF-8.
      email = String.duplicate("貓", 150) <> "@ex.tw"
      user = user_fixture(%{email: email})
      assert byte_size(email) > 160

      assert Accounts.request_login_link_for_email(email) == :ok
      assert_enqueued(worker: Goodmao2.Accounts.LoginLinkWorker, args: %{"user_id" => user.id})
    end

    test "the limiter keys on a fixed-size digest, never the address itself" do
      email = "digest-#{System.unique_integer([:positive])}@example.com"
      assert Accounts.request_login_link_for_email(email) == :ok

      keys = :ets.tab2list(:registration_email_rate) |> Enum.map(&elem(&1, 0))
      refute email in keys
      assert :crypto.hash(:sha256, email) in keys
    end
  end

  describe "delete_user_session_token/1" do
    test "deletes the token" do
      user = user_fixture()
      token = Accounts.generate_user_session_token(user)
      assert Accounts.delete_user_session_token(token) == :ok
      refute Accounts.get_user_by_session_token(token)
    end
  end

  describe "deliver_login_instructions/2" do
    setup do
      %{user: unconfirmed_user_fixture()}
    end

    test "sends token through notification", %{user: user} do
      token =
        extract_user_token(fn url ->
          Accounts.deliver_login_instructions(user, url)
        end)

      {:ok, token} = Base.url_decode64(token, padding: false)
      assert user_token = Repo.get_by(UserToken, token: :crypto.hash(:sha256, token))
      assert user_token.user_id == user.id
      assert user_token.sent_to == user.email
      assert user_token.context == "login"
    end
  end

  describe "inspect/2 for the User module" do
    test "does not include password" do
      refute inspect(%User{password: "123456"}) =~ "password: \"123456\""
    end
  end

  describe "delete_expired_tokens/0" do
    setup do
      %{user: user_fixture()}
    end

    defp insert_token(user, context, inserted_at) do
      %UserToken{
        token: :crypto.strong_rand_bytes(32),
        context: context,
        sent_to: user.email,
        user_id: user.id
      }
      |> Repo.insert!()
      |> Ecto.Changeset.change(inserted_at: inserted_at)
      |> Repo.update!()
    end

    test "keeps tokens still inside their validity window", %{user: user} do
      now = DateTime.utc_now(:second)
      insert_token(user, "session", DateTime.add(now, -13, :day))
      insert_token(user, "login", DateTime.add(now, -10, :minute))
      insert_token(user, "change:new@example.com", DateTime.add(now, -6, :day))

      assert Accounts.delete_expired_tokens() == 0
      assert Repo.aggregate(UserToken, :count) == 3
    end

    test "deletes tokens past their per-context window, keeps the rest", %{user: user} do
      now = DateTime.utc_now(:second)

      # Expired: session > 14d, login > 15m, change:* > 7d.
      insert_token(user, "session", DateTime.add(now, -15, :day))
      insert_token(user, "login", DateTime.add(now, -16, :minute))
      insert_token(user, "change:new@example.com", DateTime.add(now, -8, :day))

      # Fresh — must survive.
      fresh = insert_token(user, "session", DateTime.add(now, -1, :day))

      assert Accounts.delete_expired_tokens() == 3
      assert [survivor] = Repo.all(UserToken)
      assert survivor.id == fresh.id
    end

    test "never sweeps an unknown context", %{user: user} do
      now = DateTime.utc_now(:second)
      insert_token(user, "session", DateTime.add(now, -30, :day))
      other = insert_token(user, "api", DateTime.add(now, -30, :day))

      assert Accounts.delete_expired_tokens() == 1
      assert [survivor] = Repo.all(UserToken)
      assert survivor.id == other.id
    end
  end

  describe "update_timeline_page_size/2" do
    test "persists a whitelisted size" do
      user = user_fixture()
      # New users start at the default.
      assert user.timeline_page_size == 25

      assert {:ok, updated} = Accounts.update_timeline_page_size(user, 100)
      assert updated.timeline_page_size == 100
      assert Accounts.get_user!(user.id).timeline_page_size == 100
    end

    test "rejects an out-of-range size" do
      user = user_fixture()
      assert {:error, changeset} = Accounts.update_timeline_page_size(user, 999)
      assert %{timeline_page_size: _} = errors_on(changeset)
      # The stored value is unchanged.
      assert Accounts.get_user!(user.id).timeline_page_size == 25
    end
  end

  describe "vet profiles" do
    test "submit_vet_profile creates a pending profile" do
      user = user_fixture()
      assert {:ok, profile} = Accounts.submit_vet_profile(user, valid_vet_profile_attributes())
      assert profile.verification_status == "pending"
      refute Accounts.verified_vet?(user)
    end

    test "verified_vet? is true only for a verified profile" do
      user = user_fixture()
      refute Accounts.verified_vet?(user)

      vet_profile_fixture(user)
      refute Accounts.verified_vet?(user)

      verified_vet_profile_fixture(user)
      assert Accounts.verified_vet?(user)
    end

    test "resubmitting a verified profile returns it to pending" do
      user = user_fixture()
      verified_vet_profile_fixture(user)
      assert Accounts.verified_vet?(user)

      assert {:ok, profile} =
               Accounts.submit_vet_profile(
                 user,
                 valid_vet_profile_attributes(%{"clinic_name" => "New Clinic"})
               )

      assert profile.verification_status == "pending"
      assert is_nil(profile.verified_at)
      assert is_nil(profile.verified_by_admin_id)
      refute Accounts.verified_vet?(user)
    end

    test "an admin can verify and reject; a non-admin cannot" do
      admin = admin_fixture()
      user = user_fixture()
      profile = vet_profile_fixture(user)

      assert Accounts.verify_vet_profile(user_fixture(), profile) == {:error, :unauthorized}

      assert {:ok, verified} = Accounts.verify_vet_profile(admin, profile)
      assert verified.verification_status == "verified"
      assert verified.verified_by_admin_id == admin.id
      assert verified.verified_at

      assert {:ok, rejected} = Accounts.reject_vet_profile(admin, verified)
      assert rejected.verification_status == "rejected"
    end

    # The admin's review page holds the profile it loaded; the applicant may re-submit different
    # credentials before the verdict lands. Verifying must not bless details nobody reviewed.
    test "a verdict on a profile changed since it was reviewed is refused" do
      admin = admin_fixture()
      user = user_fixture()
      reviewed = vet_profile_fixture(user)

      {:ok, _} =
        Accounts.submit_vet_profile(
          user,
          valid_vet_profile_attributes(%{"license_number" => "SWAPPED-0001"})
        )

      assert Accounts.verify_vet_profile(admin, reviewed) == {:error, :stale}
      refute Accounts.verified_vet?(user)
      assert Accounts.reject_vet_profile(admin, reviewed) == {:error, :stale}

      # Reviewing the current submission works.
      [current] = Enum.filter(Accounts.list_pending_vet_profiles(), &(&1.user_id == user.id))
      assert {:ok, _} = Accounts.verify_vet_profile(admin, current)
      assert Accounts.verified_vet?(user)
    end

    test "list_pending_vet_profiles returns only pending profiles" do
      pending_user = user_fixture()
      pending = vet_profile_fixture(pending_user)
      verified_vet_profile_fixture(user_fixture())

      ids = Enum.map(Accounts.list_pending_vet_profiles(), & &1.id)
      assert ids == [pending.id]
    end
  end
end
