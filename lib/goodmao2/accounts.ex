defmodule Goodmao2.Accounts do
  @moduledoc """
  Users, authentication, and the second factor.

  Built on `phx.gen.auth`'s scope-based auth — the caller is always
  `socket.assigns.current_scope.user`, never a globally-fetched "current user" — and extended
  with a public `@handle`, a `display_name`, a `timezone` preference, and `is_admin`.

  The invariants worth knowing before changing anything here:

    * **The first registered user becomes the sole administrator**
      ([ADR-0016](../../doc/adr/0016-scope-based-auth-and-first-user-admin.md)), enforced by a
      partial unique index rather than a read-then-write, so a concurrent double registration
      cannot mint two admins. Admin is a **global role only** — it grants no access to pet
      data, and no query here or in `Pets` branches on it for that purpose.

    * **Two-factor gates every primary-auth path**
      ([ADR-0013](../../doc/adr/0013-second-factor-authentication.md)). Magic-link and
      password login both funnel through `login_next_step/1`; a user owing a factor gets a
      pending marker and **no `"session"` token** until `UserAuth.complete_2fa_login/2`. So
      *"2FA passed" ≡ "a session token exists"* — there is no separate boolean to desync.
      2FA is **required for the admin** (`can_remove_second_factor?/2` refuses their last
      one) and opt-in for everyone else.

    * **Second-factor material never rests in plaintext.** TOTP secrets are AES-256-GCM
      encrypted (`TwoFactor`/`TotpVault`), recovery codes are HMAC-SHA256 hashes consumed by
      an atomic conditional update, and a consumed TOTP code cannot be replayed inside its
      own window (`totp_last_used_at` → `since:`). Security-key credentials are **hard
      deleted** — the deliberate exception to the soft-delete rule, since a revoked key must
      never authenticate again.

    * **The `vet` role is only grantable to a verified `VetProfile`** (`verified_vet?/1`),
      checked by `Pets.grant_access/3` on grant *and* re-grant
      ([ADR-0012](../../doc/adr/0012-vet-access-model.md)).

  Abuse throttles (`LoginRateLimiter`, `RegistrationRateLimiter`) are per-address ETS sliding
  windows that deliberately add **no enumeration oracle**: a throttled login returns the same
  generic error as a wrong password.
  """

  import Ecto.Query, warn: false
  require Logger
  alias Goodmao2.Repo

  alias Goodmao2.Accounts.{User, UserToken, UserNotifier, VetProfile}

  ## Database getters

  @doc """
  Gets a user by email.

  ## Examples

      iex> get_user_by_email("foo@example.com")
      %User{}

      iex> get_user_by_email("unknown@example.com")
      nil

  """
  def get_user_by_email(email) when is_binary(email) do
    Repo.get_by(User, email: email)
  end

  @doc """
  Gets a user by email and password.

  ## Examples

      iex> get_user_by_email_and_password("foo@example.com", "correct_password")
      %User{}

      iex> get_user_by_email_and_password("foo@example.com", "invalid_password")
      nil

  """
  def get_user_by_email_and_password(email, password)
      when is_binary(email) and is_binary(password) do
    user = Repo.get_by(User, email: email)
    if User.valid_password?(user, password), do: user
  end

  @doc """
  Gets a single user.

  Raises `Ecto.NoResultsError` if the User does not exist.

  ## Examples

      iex> get_user!(123)
      %User{}

      iex> get_user!(456)
      ** (Ecto.NoResultsError)

  """
  def get_user!(id), do: Repo.get!(User, id)

  @doc "Gets a user by id, or `nil` if none exists (non-raising)."
  def get_user(id), do: Repo.get(User, id)

  @doc """
  Loads the given user ids as an `%{id => %User{}}` map.

  For labelling audit references (e.g. the editor of a log revision) in one query; unknown
  or `nil` ids are simply absent from the map.
  """
  def get_users_map(ids) when is_list(ids) do
    ids = ids |> Enum.reject(&is_nil/1) |> Enum.uniq()

    from(u in User, where: u.id in ^ids)
    |> Repo.all()
    |> Map.new(&{&1.id, &1})
  end

  ## Administration (site overview)

  @doc "Total number of registered users — for the admin site overview."
  def count_users, do: Repo.aggregate(User, :count)

  @doc """
  The configured site-owner email that gates first-account registration, or `nil`
  when registration is open (the first account to register becomes the administrator).
  Mirrors the check in `authorize_first_registration/2`.
  """
  def site_owner_email do
    case Application.get_env(:goodmao2, :site_owner_email) do
      owner when is_binary(owner) and owner != "" -> owner
      _ -> nil
    end
  end

  ## User registration

  @doc """
  Registers a user.

  ## Examples

      iex> register_user(%{field: value})
      {:ok, %User{}}

      iex> register_user(%{field: bad_value})
      {:error, %Ecto.Changeset{}}

  """
  def register_user(attrs) do
    # The first registered account becomes the sole global administrator. On a public
    # deploy that is a race an attacker can win, so when `:site_owner_email` is
    # configured only that address may create the first account (checked before any
    # insert). Returns `{:error, :not_site_owner}` otherwise.
    first? = not Repo.exists?(User)

    with :ok <- authorize_first_registration(first?, attrs) do
      insert_registration(attrs, first?)
    end
  end

  defp insert_registration(attrs, false) do
    %User{} |> User.email_changeset(attrs) |> Repo.insert()
  end

  # `first?` and the insert are not one atomic step, so two concurrent first registrations
  # can both see an empty table — the `users_single_admin_index` partial unique index is the
  # real single-admin guard (ADR-0016). If we lose that race the winner is already admin, so
  # retry this signup as an ordinary (non-admin) account rather than failing it.
  defp insert_registration(attrs, true) do
    changeset =
      %User{}
      |> User.email_changeset(attrs)
      |> Ecto.Changeset.change(is_admin: true)
      |> Ecto.Changeset.unique_constraint(:is_admin, name: :users_single_admin_index)

    case Repo.insert(changeset) do
      {:error, %Ecto.Changeset{} = failed} = error ->
        if Keyword.has_key?(failed.errors, :is_admin),
          do: insert_registration(attrs, false),
          else: error

      ok ->
        ok
    end
  end

  defp authorize_first_registration(false, _attrs), do: :ok

  defp authorize_first_registration(true, attrs) do
    case Application.get_env(:goodmao2, :site_owner_email) do
      owner when is_binary(owner) and owner != "" ->
        email = attrs[:email] || attrs["email"] || ""

        if String.downcase(to_string(email)) == String.downcase(owner),
          do: :ok,
          else: {:error, :not_site_owner}

      _ ->
        :ok
    end
  end

  @doc """
  Fetches a user by their public `@handle` (case-insensitive), or `nil`.

  The leading `@`, if present, is stripped before lookup.
  """
  def get_user_by_handle(handle) when is_binary(handle) do
    normalized = handle |> String.trim() |> String.trim_leading("@") |> String.downcase()
    if normalized == "", do: nil, else: Repo.get_by(User, handle: normalized)
  end

  @doc """
  Resolves a free-text identifier to a user, or `nil`.

  A value containing `@` without a leading `@` is treated as an email; otherwise it is a
  public `@handle`. This is the single resolver used by both the access-grant path
  (`Pets.grant_access/3`) and the messaging path (`Goodmao2.Messaging`), so the
  handle/email heuristic lives in one place.
  """
  def resolve_user(identifier) when is_binary(identifier) do
    identifier = String.trim(identifier)

    cond do
      identifier == "" ->
        nil

      String.contains?(identifier, "@") and not String.starts_with?(identifier, "@") ->
        get_user_by_email(identifier)

      true ->
        get_user_by_handle(identifier)
    end
  end

  def resolve_user(_), do: nil

  @doc "Returns the ids of every user — the recipient set for an admin announcement fan-out."
  def all_user_ids do
    Repo.all(from u in User, select: u.id)
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for changing the user's editable profile.
  """
  def change_user_profile(user, attrs \\ %{}, opts \\ []) do
    User.profile_changeset(user, attrs, opts)
  end

  @doc """
  Updates the user's editable profile (display name and handle).
  """
  def update_user_profile(%User{} = user, attrs) do
    user
    |> User.profile_changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Persists the user's timeline page-size preference (roadmap §8). The size is whitelisted in
  `User.preferences_changeset/2`, so an out-of-range value returns `{:error, changeset}`.
  """
  def update_timeline_page_size(%User{} = user, size) do
    user
    |> User.preferences_changeset(%{"timeline_page_size" => size})
    |> Repo.update()
  end

  ## Veterinarian profiles

  @doc "Returns the user's `VetProfile`, or `nil`."
  def get_vet_profile(%User{id: user_id}), do: Repo.get_by(VetProfile, user_id: user_id)

  @doc "Changeset for the vet-credentials submission form."
  def change_vet_profile(%VetProfile{} = profile \\ %VetProfile{}, attrs \\ %{}),
    do: VetProfile.submit_changeset(profile, attrs)

  @doc """
  Submits (or re-submits) the user's veterinarian credentials for review.

  Any existing profile is updated in place; a re-submission returns it to `pending`.
  """
  def submit_vet_profile(%User{id: user_id} = user, attrs) do
    (get_vet_profile(user) || %VetProfile{user_id: user_id})
    |> VetProfile.submit_changeset(attrs)
    |> Repo.insert_or_update()
  end

  @doc "Returns `true` if the user holds a **verified** veterinarian profile."
  def verified_vet?(%User{} = user) do
    case get_vet_profile(user) do
      %VetProfile{verification_status: "verified"} -> true
      _ -> false
    end
  end

  def verified_vet?(_), do: false

  @doc "Lists vet profiles awaiting administrator review, oldest first, user preloaded."
  def list_pending_vet_profiles do
    Repo.all(
      from p in VetProfile,
        where: p.verification_status == "pending",
        order_by: [asc: p.inserted_at, asc: p.id],
        preload: [:user]
    )
  end

  @doc """
  Marks a vet profile verified. Requires the acting user to be the administrator, and the
  profile to be unchanged since it was reviewed (`{:error, :stale}` otherwise).
  """
  def verify_vet_profile(%User{is_admin: true} = admin, %VetProfile{} = profile),
    do: review_vet_profile(admin, profile, "verified")

  def verify_vet_profile(_user, _profile), do: {:error, :unauthorized}

  @doc """
  Marks a vet profile rejected. Requires the acting user to be the administrator, and the
  profile to be unchanged since it was reviewed (`{:error, :stale}` otherwise).
  """
  def reject_vet_profile(%User{is_admin: true} = admin, %VetProfile{} = profile),
    do: review_vet_profile(admin, profile, "rejected")

  def reject_vet_profile(_user, _profile), do: {:error, :unauthorized}

  # A verdict is about the credentials the administrator was shown. The applicant can re-submit
  # at any time — new details, back to `pending` — and a verdict written onto whatever the row
  # holds by then would verify credentials nobody reviewed. So lock the row and apply the verdict
  # only if it still matches the reviewed copy (a concurrent re-submission waits on the lock).
  @reviewed_vet_fields [
    :license_number,
    :licensing_body,
    :region,
    :clinic_name,
    :specialty,
    :verification_status
  ]

  defp review_vet_profile(%User{id: admin_id}, %VetProfile{} = reviewed, status) do
    Repo.transact(fn ->
      current = Repo.one(from p in VetProfile, where: p.id == ^reviewed.id, lock: "FOR UPDATE")

      if current &&
           Map.take(current, @reviewed_vet_fields) == Map.take(reviewed, @reviewed_vet_fields) do
        current |> VetProfile.review_changeset(status, admin_id) |> Repo.update()
      else
        {:error, :stale}
      end
    end)
  end

  ## Settings

  @doc """
  Checks whether the user is in sudo mode.

  The user is in sudo mode when the last authentication was done no further
  than 20 minutes ago. The limit can be given as second argument in minutes.
  """
  def sudo_mode?(user, minutes \\ -20)

  def sudo_mode?(%User{authenticated_at: ts}, minutes) when is_struct(ts, DateTime) do
    DateTime.after?(ts, DateTime.utc_now() |> DateTime.add(minutes, :minute))
  end

  def sudo_mode?(_user, _minutes), do: false

  @doc """
  Returns an `%Ecto.Changeset{}` for changing the user email.

  See `Goodmao2.Accounts.User.email_changeset/3` for a list of supported options.

  ## Examples

      iex> change_user_email(user)
      %Ecto.Changeset{data: %User{}}

  """
  def change_user_email(user, attrs \\ %{}, opts \\ []) do
    changeset = User.email_changeset(user, attrs, opts)

    case Keyword.fetch(opts, :current_password) do
      {:ok, current_password} -> User.validate_current_password(changeset, current_password)
      :error -> changeset
    end
  end

  @doc """
  Updates the user email using the given token.

  If the token matches, the user email is updated and the token is deleted.
  """
  def update_user_email(user, token) do
    old_email = user.email
    context = "change:#{old_email}"

    Repo.transact(fn ->
      with {:ok, query} <- UserToken.verify_change_email_token_query(token, context),
           %UserToken{sent_to: email} <- Repo.one(query),
           {:ok, user} <- Repo.update(User.email_changeset(user, %{email: email})),
           {_count, _result} <-
             Repo.delete_all(from(UserToken, where: [user_id: ^user.id, context: ^context])) do
        Logger.info("accounts.email_changed user_id=#{user.id}")
        # Told to the address it replaced: from now on, magic links go to the new one.
        notify_security_event(user, "email_changed", to: old_email)
        {:ok, user}
      else
        _ -> {:error, :transaction_aborted}
      end
    end)
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for changing the user password.

  See `Goodmao2.Accounts.User.password_changeset/3` for a list of supported options.

  ## Examples

      iex> change_user_password(user)
      %Ecto.Changeset{data: %User{}}

  """
  def change_user_password(user, attrs \\ %{}, opts \\ []) do
    changeset = User.password_changeset(user, attrs, opts)

    case Keyword.fetch(opts, :current_password) do
      {:ok, current_password} -> User.validate_current_password(changeset, current_password)
      :error -> changeset
    end
  end

  @doc """
  Updates the user password.

  Returns a tuple with the updated user, as well as a list of expired tokens.

  ## Examples

      iex> update_user_password(user, %{password: ...})
      {:ok, {%User{}, [...]}}

      iex> update_user_password(user, %{password: "too short"})
      {:error, %Ecto.Changeset{}}

  """
  def update_user_password(user, attrs) do
    user
    |> User.password_changeset(attrs)
    |> update_user_and_delete_all_tokens()
    |> tap(&log_password_change/1)
  end

  @doc """
  Updates the user password, gated by their current password.

  Verifies `current_password` before applying the change (defense in depth on top of
  sudo mode). A wrong current password invalidates the changeset, so no update runs and
  no tokens are rotated — it returns `{:error, %Ecto.Changeset{}}` with a
  `:current_password` error. On success, returns `{:ok, {user, expired_tokens}}` and all
  of the user's tokens are rotated, exactly like `update_user_password/2`.

  ## Examples

      iex> update_user_password(user, "current", %{password: "new valid password"})
      {:ok, {%User{}, [...]}}

      iex> update_user_password(user, "wrong", %{password: "new valid password"})
      {:error, %Ecto.Changeset{}}

  """
  def update_user_password(user, current_password, attrs) do
    user
    |> User.password_changeset(attrs)
    |> User.validate_current_password(current_password)
    |> update_user_and_delete_all_tokens()
    |> tap(&log_password_change/1)
  end

  defp log_password_change({:ok, {user, _tokens}}) do
    Logger.info("accounts.password_changed user_id=#{user.id}")
    notify_security_event(user, "password_changed")
  end

  defp log_password_change(_result), do: :ok

  ## Session

  @doc """
  Generates a session token.
  """
  def generate_user_session_token(user) do
    {token, user_token} = UserToken.build_session_token(user)
    Repo.insert!(user_token)
    token
  end

  @doc """
  Gets the user with the given signed token.

  If the token is valid `{user, token_inserted_at}` is returned, otherwise `nil` is returned.
  """
  def get_user_by_session_token(token) do
    {:ok, query} = UserToken.verify_session_token_query(token)
    Repo.one(query)
  end

  @doc """
  Gets the user with the given magic link token.
  """
  def get_user_by_magic_link_token(token) do
    with {:ok, query} <- UserToken.verify_magic_link_token_query(token),
         {user, _token} <- Repo.one(query) do
      user
    else
      _ -> nil
    end
  end

  @doc """
  Logs the user in by magic link.

  There are three cases to consider:

  1. The user has already confirmed their email. They are logged in
     and the magic link is expired.

  2. The user has not confirmed their email and no password is set.
     In this case, the user gets confirmed, logged in, and all tokens -
     including session ones - are expired. In theory, no other tokens
     exist but we delete all of them for best security practices.

  3. The user has not confirmed their email but a password is set.
     This cannot happen in the default implementation but may be the
     source of security pitfalls. See the "Mixing magic link and password registration" section of
     `mix help phx.gen.auth`.
  """
  def login_user_by_magic_link(token) when is_binary(token) do
    # A token that is not even base64url is as unknown as one that matches nothing: it must
    # take the same "invalid link" path (and its log line), not raise a 500.
    case UserToken.verify_magic_link_token_query(token) do
      {:ok, query} -> login_by_magic_link_query(query)
      :error -> {:error, :not_found}
    end
  end

  def login_user_by_magic_link(_token), do: {:error, :not_found}

  defp login_by_magic_link_query(query) do
    case Repo.one(query) do
      # Prevent session fixation attacks by disallowing magic links for unconfirmed users with password
      {%User{confirmed_at: nil, hashed_password: hash}, _token} when not is_nil(hash) ->
        raise """
        magic link log in is not allowed for unconfirmed users with a password set!

        This cannot happen with the default implementation, which indicates that you
        might have adapted the code to a different use case. Please make sure to read the
        "Mixing magic link and password registration" section of `mix help phx.gen.auth`.
        """

      {%User{confirmed_at: nil} = user, _token} ->
        user
        |> User.confirm_changeset()
        |> update_user_and_delete_all_tokens()

      {user, token} ->
        Repo.delete!(token)
        {:ok, {user, []}}

      nil ->
        {:error, :not_found}
    end
  end

  @doc ~S"""
  Delivers the update email instructions to the given user.

  ## Examples

      iex> deliver_user_update_email_instructions(user, current_email, &url(~p"/users/settings/confirm-email/#{&1}"))
      {:ok, %{to: ..., body: ...}}

  """
  def deliver_user_update_email_instructions(%User{} = user, current_email, update_email_url_fun)
      when is_function(update_email_url_fun, 1) do
    {encoded_token, user_token} = UserToken.build_email_token(user, "change:#{current_email}")

    Repo.insert!(user_token)
    UserNotifier.deliver_update_email_instructions(user, update_email_url_fun.(encoded_token))
  end

  @doc """
  Queues the confirm-new-address email for an email change (`Goodmao2.Accounts.EmailChangeWorker`).

  `new_email` is the validated target address (the caller has already applied
  `change_user_email/3` with the current password). The per-address
  `RegistrationRateLimiter` is charged for the *target* first, so an authenticated account
  cannot use its own settings page to flood an arbitrary inbox; over the cap the request is
  silently dropped — `:ok` either way, so the page says the same thing and the limiter adds no
  oracle. Web forms use this rather than `deliver_user_update_email_instructions/3`, which
  sends inline.
  """
  def request_email_change(%User{id: user_id, email: current_email}, new_email)
      when is_binary(new_email) do
    if Goodmao2.Accounts.RegistrationRateLimiter.check(new_email) == :ok do
      %{"user_id" => user_id, "current_email" => current_email, "new_email" => new_email}
      |> Goodmao2.Accounts.EmailChangeWorker.new()
      |> Oban.insert()
    end

    :ok
  end

  @doc """
  Queues a security notice to `user` that `event` just happened on their account
  (`Goodmao2.Accounts.SecurityNoticeWorker`): a password, email, or second-factor change.
  `to:` sends it elsewhere — an email change is told to the address it replaced.

  Best-effort: a failed enqueue is logged, never raised, so it cannot undo the change itself.
  """
  def notify_security_event(%User{id: user_id}, event, opts \\ []) when is_binary(event) do
    args =
      case Keyword.get(opts, :to) do
        nil -> %{"user_id" => user_id, "event" => event}
        to -> %{"user_id" => user_id, "event" => event, "to" => to}
      end

    case args |> Goodmao2.Accounts.SecurityNoticeWorker.new() |> Oban.insert() do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "accounts.security_notice_not_queued user_id=#{user_id} event=#{event} #{inspect(reason)}"
        )

        :ok
    end
  end

  @doc """
  Queues a magic-link login email for `user` (`Goodmao2.Accounts.LoginLinkWorker`).

  Web forms use this rather than `deliver_login_instructions/2` so no request waits on outbound
  mail — which would make a registered address measurably slower to answer than an unknown one.
  """
  def request_login_link(%User{id: user_id}) do
    %{"user_id" => user_id} |> Goodmao2.Accounts.LoginLinkWorker.new() |> Oban.insert()
  end

  @doc """
  The magic-link request a public form makes for a typed `email`, doing **the same work**
  whether or not the address has an account: the address's send limiter is charged and a job
  is queued either way. For an unknown address the job carries no user and sends nothing (and
  the address itself is never stored). Skipping both for an unknown address made a registered
  one measurably slower to answer — a timing membership oracle. Always `:ok`.

  An address longer than any account's can have — more bytes than `User.email_max_length/0`
  characters can take in UTF-8 — is dropped without either: it cannot match an account, so skipping the work reveals nothing, and an
  anonymous caller must not be able to make the limiter or a job hold megabytes of it.
  """
  def request_login_link_for_email(email, user \\ :lookup)

  def request_login_link_for_email(email, _user)
      when is_binary(email) and byte_size(email) > unquote(User.email_max_length() * 4),
      do: :ok

  def request_login_link_for_email(email, user) when is_binary(email) do
    user = if user == :lookup, do: get_user_by_email(email), else: user

    if Goodmao2.Accounts.RegistrationRateLimiter.check(email) == :ok do
      %{"user_id" => user && user.id} |> Goodmao2.Accounts.LoginLinkWorker.new() |> Oban.insert()
    end

    :ok
  end

  @doc """
  Delivers the magic link login instructions to the given user.
  """
  def deliver_login_instructions(%User{} = user, magic_link_url_fun)
      when is_function(magic_link_url_fun, 1) do
    {encoded_token, user_token} = UserToken.build_email_token(user, "login")
    Repo.insert!(user_token)
    UserNotifier.deliver_login_instructions(user, magic_link_url_fun.(encoded_token))
  end

  @doc """
  Deletes the signed token with the given context.
  """
  def delete_user_session_token(token) do
    Repo.delete_all(
      from(UserToken, where: [token: ^UserToken.hash_session_token(token), context: "session"])
    )

    :ok
  end

  @doc """
  Deletes auth tokens past their validity window; returns the count deleted.

  Tokens are only checked for expiry at read time, and are otherwise deleted only on
  a specific user action (logout, email/password change) — so expired rows accumulate.
  The `Goodmao2.Accounts.TokenJanitor` Oban cron calls this daily to sweep them.
  """
  def delete_expired_tokens do
    {count, _} = Repo.delete_all(UserToken.expired_tokens_query())
    count
  end

  ## Two-factor authentication (ADR-0013)
  #
  # The web layer calls these through `Accounts`; the logic lives in
  # `Accounts.TwoFactor` (TOTP + recovery codes) and `Accounts.WebAuthn` (FIDO2).

  alias Goodmao2.Accounts.{TwoFactor, WebAuthn}

  @doc "See `Goodmao2.Accounts.TwoFactor.login_next_step/1`."
  defdelegate login_next_step(user), to: TwoFactor

  @doc "See `Goodmao2.Accounts.TwoFactor.totp_enabled?/1`."
  defdelegate totp_enabled?(user), to: TwoFactor

  defdelegate generate_totp_secret(), to: TwoFactor
  defdelegate totp_uri(secret, account_name), to: TwoFactor
  defdelegate totp_qr_data_uri(uri), to: TwoFactor
  defdelegate valid_totp?(secret, code, opts \\ []), to: TwoFactor
  defdelegate consume_totp(user, secret, code), to: TwoFactor
  defdelegate enable_totp(user, secret), to: TwoFactor
  defdelegate decrypt_totp_secret(user), to: TwoFactor
  defdelegate disable_totp(user), to: TwoFactor
  defdelegate generate_recovery_codes(user), to: TwoFactor
  defdelegate recovery_codes_remaining(user), to: TwoFactor
  defdelegate verify_recovery_code(user, code), to: TwoFactor

  @doc "See `Goodmao2.Accounts.WebAuthn.webauthn_enabled?/1`."
  defdelegate webauthn_enabled?(user), to: WebAuthn

  defdelegate list_webauthn_credentials(user), to: WebAuthn, as: :list_credentials
  defdelegate webauthn_credential_count(user), to: WebAuthn, as: :credential_count
  defdelegate create_webauthn_credential(user, attrs), to: WebAuthn, as: :create_credential
  defdelegate delete_webauthn_credential(user, id), to: WebAuthn, as: :delete_credential
  defdelegate begin_webauthn_registration(user), to: WebAuthn, as: :begin_registration

  defdelegate finish_webauthn_registration(user, att_obj_b64, cdj_b64, challenge),
    to: WebAuthn,
    as: :finish_registration

  defdelegate begin_webauthn_authentication(user), to: WebAuthn, as: :begin_authentication

  defdelegate finish_webauthn_authentication(
                user,
                cid_b64,
                ad_b64,
                cdj_b64,
                sig_b64,
                challenge
              ),
              to: WebAuthn,
              as: :finish_authentication

  @doc """
  Whether `user` has any second factor enrolled now (TOTP or a security key), read fresh.
  """
  def second_factor_enabled?(%User{id: user_id}) do
    user = get_user!(user_id)
    totp_enabled?(user) or WebAuthn.webauthn_enabled?(user)
  end

  @doc """
  Ends every other session of `user`: deletes all of its session tokens except `keep_token`
  and returns the deleted ones, for `Goodmao2Web.UserAuth.disconnect_sessions/1`.

  Called when a first second factor is enrolled. The account's other sessions signed in without
  the factor the user has just required, and enrolling is what someone who suspects a stolen
  session does — so those sessions must sign in again, through the challenge. Unlike a
  password change, the emailed single-use tokens stay: they reach only the account's inbox.
  """
  def delete_other_session_tokens(%User{id: user_id}, keep_token) when is_binary(keep_token) do
    keep = UserToken.hash_session_token(keep_token)

    Repo.transact(fn ->
      tokens =
        Repo.all(
          from t in UserToken,
            where: t.user_id == ^user_id and t.context == "session" and t.token != ^keep
        )

      Repo.delete_all(from(t in UserToken, where: t.id in ^Enum.map(tokens, & &1.id)))
      {:ok, tokens}
    end)
  end

  @doc """
  Returns true if `user` may safely remove the given second factor.

  The admin (the sole global role) must always retain at least one second factor, so a
  removal that would leave an admin with zero factors is refused. `removing` is
  `:totp` or `:webauthn` — the factor about to be removed.
  """
  @spec can_remove_second_factor?(User.t(), :totp | :webauthn) :: boolean()
  def can_remove_second_factor?(%User{is_admin: false}, _removing), do: true

  def can_remove_second_factor?(%User{is_admin: true} = user, removing) do
    remaining =
      case removing do
        :totp -> WebAuthn.credential_count(user)
        :webauthn -> WebAuthn.credential_count(user) - 1 + totp_factor_count(user)
      end

    remaining > 0
  end

  defp totp_factor_count(user), do: if(totp_enabled?(user), do: 1, else: 0)

  @doc """
  Removes one of `user`'s second factors — `:totp`, or `{:webauthn, credential_id}` — unless
  that would leave the admin with none (`{:error, :last_factor}`).

  The check and the removal run in one transaction holding the user row `FOR UPDATE`, and the
  check reads the user fresh inside it. Checked apart (as `can_remove_second_factor?/2` alone
  would be), two removals from two tabs could each see the other factor still there, both
  succeed, and leave the admin with none — and the next login would then be a forced setup that
  whoever holds the password could complete first.
  """
  @spec remove_second_factor(User.t(), :totp | {:webauthn, integer() | String.t()}) ::
          {:ok, term()} | {:error, :last_factor | :not_found | Ecto.Changeset.t()}
  def remove_second_factor(%User{id: user_id}, factor) do
    Repo.transact(fn ->
      user = Repo.one!(from u in User, where: u.id == ^user_id, lock: "FOR UPDATE")

      if can_remove_second_factor?(user, factor_kind(factor)),
        do: do_remove_second_factor(user, factor),
        else: {:error, :last_factor}
    end)
  end

  defp factor_kind(:totp), do: :totp
  defp factor_kind({:webauthn, _id}), do: :webauthn

  defp do_remove_second_factor(user, :totp), do: TwoFactor.disable_totp(user)
  defp do_remove_second_factor(user, {:webauthn, id}), do: WebAuthn.delete_credential(user, id)

  ## Token helper

  defp update_user_and_delete_all_tokens(changeset) do
    Repo.transact(fn ->
      with {:ok, user} <- Repo.update(changeset) do
        tokens_to_expire = Repo.all_by(UserToken, user_id: user.id)

        Repo.delete_all(from(t in UserToken, where: t.id in ^Enum.map(tokens_to_expire, & &1.id)))

        {:ok, {user, tokens_to_expire}}
      end
    end)
  end
end
