defmodule Goodmao2Web.UserAuth do
  use Goodmao2Web, :verified_routes
  use Gettext, backend: Goodmao2Web.Gettext

  import Plug.Conn
  import Phoenix.Controller

  require Logger

  alias Goodmao2.Accounts
  alias Goodmao2.Accounts.{Scope, UserToken}

  # Make the remember me cookie valid for 14 days. This should match
  # the session validity setting in UserToken.
  @max_cookie_age_in_days 14
  @remember_me_cookie "_goodmao2_web_user_remember_me"
  # `secure`/`http_only` mirror the session cookie's own options (`Goodmao2Web.Endpoint`): this
  # token is a 14-day credential, so it must never ride a clear-text request either.
  @remember_me_options [
    sign: true,
    max_age: @max_cookie_age_in_days * 24 * 60 * 60,
    same_site: "Lax",
    secure: Mix.env() == :prod,
    http_only: true
  ]

  # How old the session token should be before a new one is issued. When a request is made
  # with a session token older than this value, then a new session token will be created
  # and the session and remember-me cookies (if set) will be updated with the new token.
  # Lowering this value will result in more tokens being created by active users. Increasing
  # it will result in less time before a session token expires for a user to get issued a new
  # token. This can be set to a value greater than `@max_cookie_age_in_days` to disable
  # the reissuing of tokens completely.
  @session_reissue_age_in_days 7

  @doc """
  Logs the user in.

  Redirects to the session's `:user_return_to` path
  or falls back to the `signed_in_path/1`.
  """
  def log_in_user(conn, user, params \\ %{}) do
    user_return_to = get_session(conn, :user_return_to)
    Logger.info("auth.session_issued user_id=#{user.id} client=#{client_ip(conn)}")

    conn
    |> create_or_extend_session(user, params)
    |> redirect(to: user_return_to || signed_in_path(conn))
  end

  # How long a password-verified but 2FA-pending session may sit before the user must
  # start the login over (seconds).
  @pending_2fa_ttl_seconds 600

  @doc """
  Completes primary authentication for `user`, then either logs them in or interposes the
  second-factor stage (ADR-0013).

  Called from `Goodmao2Web.UserSessionController` after a magic-link or password login
  verifies. It branches on `Accounts.login_next_step/1`:

    * `:authenticated` — no second factor; issue the session immediately.
    * `:challenge` — the user has a second factor; stash a pending marker (no session
      token yet) and redirect to the challenge.
    * `:setup_required` — the user (the admin) must enroll a factor first; redirect to setup.
  """
  def log_in_or_challenge(conn, user, params \\ %{}) do
    case Accounts.login_next_step(user) do
      :authenticated ->
        log_in_user(conn, user, params)

      :challenge ->
        conn
        |> put_pending_2fa(user, params)
        |> redirect(to: ~p"/users/two-factor")

      :setup_required ->
        # Stash a fresh TOTP secret for the forced-enrollment page to render as a QR.
        # It is set AFTER put_pending_2fa because that clears the session.
        #
        # `:pending_2fa_setup_allowed` marks this pending session as the *enrollment* flow.
        # Without it, a `:challenge` user — pending state, factor already enrolled — is
        # indistinguishable from a just-enrolled one, and could both re-enroll (overwriting
        # the real factor) and POST the enrollment tail to get a token without ever
        # presenting a factor.
        conn
        |> put_pending_2fa(user, params)
        |> put_session(:pending_2fa_setup_secret, Accounts.generate_totp_secret())
        |> put_session(:pending_2fa_setup_allowed, true)
        |> redirect(to: ~p"/users/two-factor/setup")
    end
  end

  @doc """
  Stores the password-verified-but-2FA-pending state in the session.

  Renews the session (fixation guard) and records the pending user id, a timestamp (for
  the TTL), and whether remember-me was requested — but issues **no** session token, so
  the account is not yet logged in. Any `:user_return_to` is preserved for the eventual
  `log_in_user`.
  """
  def put_pending_2fa(conn, user, params \\ %{}) do
    return_to = get_session(conn, :user_return_to)
    remember_me = params["remember_me"] == "true" || get_session(conn, :user_remember_me) == true

    conn
    |> renew_session(user)
    |> put_session(:pending_2fa_user_id, user.id)
    |> put_session(:pending_2fa_at, System.system_time(:second))
    |> put_session(:pending_2fa_remember_me, remember_me)
    |> maybe_put_return_to(return_to)
  end

  defp maybe_put_return_to(conn, nil), do: conn
  defp maybe_put_return_to(conn, return_to), do: put_session(conn, :user_return_to, return_to)

  @doc """
  Loads the pending-2FA user from the session, enforcing the TTL.

  Returns `{:ok, user}` when a non-expired pending marker is present and resolves to a
  user, `:error` otherwise. Used by the completion controller before verifying a factor.
  """
  def fetch_pending_2fa_user(conn) do
    with id when is_integer(id) <- get_session(conn, :pending_2fa_user_id),
         at when is_integer(at) <- get_session(conn, :pending_2fa_at),
         true <- System.system_time(:second) - at <= @pending_2fa_ttl_seconds,
         %Accounts.User{} = user <- Accounts.get_user(id) do
      {:ok, user}
    else
      _ -> :error
    end
  end

  @doc "Clears the pending-2FA markers from the session."
  def clear_pending_2fa(conn) do
    conn
    |> delete_session(:pending_2fa_user_id)
    |> delete_session(:pending_2fa_at)
    |> delete_session(:pending_2fa_remember_me)
    |> delete_session(:pending_2fa_attempts)
    |> delete_session(:pending_2fa_setup_secret)
    |> delete_session(:pending_2fa_setup_allowed)
  end

  @doc """
  Finalizes login after the second factor succeeds: clears the pending markers and issues
  the real session token via `log_in_user`, honouring the stashed remember-me and
  `:user_return_to`. This is the single point at which a 2FA-guarded account gets a token.
  """
  def complete_2fa_login(conn, user) do
    remember_me = get_session(conn, :pending_2fa_remember_me) == true
    params = if remember_me, do: %{"remember_me" => "true"}, else: %{}

    conn
    |> clear_pending_2fa()
    |> log_in_user(user, params)
  end

  @doc """
  The client address, for security event logs only.

  Behind the production nginx `remote_ip` is always the proxy, and nginx *sets* (never appends)
  `x-forwarded-for` to the peer address, so that header names the client there. Without the
  proxy the header is caller-supplied, which is why this must never feed an authorization or
  rate-limit decision. Anything that doesn't parse as an IP address is logged as `unparseable`,
  so a crafted header can't write its own fields into the log line.
  """
  def client_ip(conn) do
    case get_req_header(conn, "x-forwarded-for") do
      [forwarded | _] ->
        address = forwarded |> String.split(",") |> hd() |> String.trim()

        case :inet.parse_address(String.to_charlist(address)) do
          {:ok, ip} -> ip |> :inet.ntoa() |> to_string()
          {:error, _} -> "unparseable"
        end

      [] ->
        conn.remote_ip |> :inet.ntoa() |> to_string()
    end
  end

  @doc """
  Logs the user out.

  It clears all session data for safety. See renew_session. Also releases the Web Push
  subscription this session registered, if any: the endpoint belongs to the device, so leaving
  it live would send this user's pushes to whoever signs in there next.
  """
  def log_out_user(conn) do
    user_token = get_session(conn, :user_token)

    if user_token do
      Accounts.delete_user_session_token(user_token)

      Goodmao2.Notifications.release_push_subscriptions([
        UserToken.hash_session_token(user_token)
      ])
    end

    if live_socket_id = get_session(conn, :live_socket_id) do
      revoke_live_session(live_socket_id)
    end

    conn
    |> renew_session(nil)
    |> delete_resp_cookie(@remember_me_cookie, @remember_me_options)
    |> redirect(to: ~p"/")
  end

  @doc """
  Authenticates the user by looking into the session and remember me token.

  Will reissue the session token if it is older than the configured age.
  """
  def fetch_current_scope_for_user(conn, _opts) do
    with {token, conn} <- ensure_user_token(conn),
         {user, token_inserted_at} <- Accounts.get_user_by_session_token(token) do
      conn
      |> assign(:current_scope, Scope.for_user(user))
      |> refresh_live_socket_id(token)
      |> maybe_reissue_user_session_token(user, token_inserted_at)
    else
      nil -> assign(conn, :current_scope, Scope.for_user(nil))
    end
  end

  # A session cookie from before session tokens were hashed names its socket topic after the raw
  # token, which nothing broadcasts to any more.
  defp refresh_live_socket_id(conn, token) do
    topic = user_session_topic(UserToken.hash_session_token(token))

    if get_session(conn, :live_socket_id) in [nil, topic],
      do: conn,
      else: put_session(conn, :live_socket_id, topic)
  end

  defp ensure_user_token(conn) do
    if token = get_session(conn, :user_token) do
      {token, conn}
    else
      conn = fetch_cookies(conn, signed: [@remember_me_cookie])

      if token = conn.cookies[@remember_me_cookie] do
        {token, conn |> put_token_in_session(token) |> put_session(:user_remember_me, true)}
      else
        nil
      end
    end
  end

  # Reissue the session token if it is older than the configured reissue age.
  defp maybe_reissue_user_session_token(conn, user, token_inserted_at) do
    token_age = DateTime.diff(DateTime.utc_now(:second), token_inserted_at, :day)

    if token_age >= @session_reissue_age_in_days do
      create_or_extend_session(conn, user, %{})
    else
      conn
    end
  end

  # This function is the one responsible for creating session tokens
  # and storing them safely in the session and cookies. It may be called
  # either when logging in, during sudo mode, or to renew a session which
  # will soon expire.
  #
  # When the session is created, rather than extended, the renew_session
  # function will clear the session to avoid fixation attacks. See the
  # renew_session function to customize this behaviour.
  defp create_or_extend_session(conn, user, params) do
    token = Accounts.generate_user_session_token(user)
    remember_me = get_session(conn, :user_remember_me)

    # The device keeps its push subscription across the token change (scoped to this user, so a
    # different account signing in here never inherits one).
    if old_token = get_session(conn, :user_token) do
      Goodmao2.Notifications.rebind_push_subscriptions(user.id, old_token, token)
    end

    conn
    |> renew_session(user)
    |> put_token_in_session(token)
    |> maybe_write_remember_me_cookie(token, params, remember_me)
  end

  # Do not renew session if the user is already logged in
  # to prevent CSRF errors or data being lost in tabs that are still open
  defp renew_session(conn, user) when conn.assigns.current_scope.user.id == user.id do
    conn
  end

  # This function renews the session ID and erases the whole
  # session to avoid fixation attacks. If there is any data
  # in the session you may want to preserve after log in/log out,
  # you must explicitly fetch the session data before clearing
  # and then immediately set it after clearing, for example:
  #
  #     defp renew_session(conn, _user) do
  #       delete_csrf_token()
  #       preferred_locale = get_session(conn, :preferred_locale)
  #
  #       conn
  #       |> configure_session(renew: true)
  #       |> clear_session()
  #       |> put_session(:preferred_locale, preferred_locale)
  #     end
  #
  defp renew_session(conn, _user) do
    delete_csrf_token()

    conn
    |> configure_session(renew: true)
    |> clear_session()
  end

  defp maybe_write_remember_me_cookie(conn, token, %{"remember_me" => "true"}, _),
    do: write_remember_me_cookie(conn, token)

  defp maybe_write_remember_me_cookie(conn, token, _params, true),
    do: write_remember_me_cookie(conn, token)

  defp maybe_write_remember_me_cookie(conn, _token, _params, _), do: conn

  defp write_remember_me_cookie(conn, token) do
    conn
    |> put_session(:user_remember_me, true)
    |> put_resp_cookie(@remember_me_cookie, token, @remember_me_options)
  end

  defp put_token_in_session(conn, token) do
    conn
    |> put_session(:user_token, token)
    |> put_session(:live_socket_id, user_session_topic(UserToken.hash_session_token(token)))
  end

  @doc """
  Sends the open pages of the given (just-revoked) `UserToken` rows, which hold hashes, to the log-in page, then
  disconnects their sockets, and releases the Web Push subscriptions those sessions
  registered (a revoked device must stop receiving pushes too).

  See `revoke_live_session/1` for why it takes two steps.
  """
  def disconnect_sessions(tokens) do
    Goodmao2.Notifications.release_push_subscriptions(Enum.map(tokens, & &1.token))
    Enum.each(tokens, fn %{token: token} -> revoke_live_session(user_session_topic(token)) end)
  end

  # How long the `"disconnect"` broadcast waits behind the revocation message.
  @disconnect_grace_ms 1_000

  # A revoked session's open pages must leave at once. The `"disconnect"` broadcast alone no
  # longer does that: since Phoenix 1.8.16 (PR 6880) the socket closes with code 1000, which
  # LiveView's client answers with a reload after a 5–10 s random delay, leaving a dead page on
  # screen. So each LiveView of the session is told first, through `:require_authenticated`'s
  # revocation hook, and redirects its page to the log-in page itself. The `"disconnect"` then
  # follows as the backstop that closes the socket whatever the client does; it waits because,
  # sent together, it reaches the socket process before any LiveView's redirect can, and the
  # redirect would be lost with the closed socket.
  defp revoke_live_session(live_socket_id) do
    Phoenix.PubSub.broadcast(Goodmao2.PubSub, revocation_topic(live_socket_id), :session_revoked)

    {:ok, _} =
      :timer.apply_after(@disconnect_grace_ms, Goodmao2Web.Endpoint, :broadcast, [
        live_socket_id,
        "disconnect",
        %{}
      ])

    :ok
  end

  # Named after the hash: that is all a revocation has, and a topic is no place for a secret.
  defp user_session_topic(token_hash), do: "users_sessions:#{Base.url_encode64(token_hash)}"

  # Not the `live_socket_id` topic itself: the socket process is subscribed to that one.
  defp revocation_topic(live_socket_id), do: live_socket_id <> ":revoked"

  @doc """
  Handles mounting and authenticating the current_scope in LiveViews.

  ## `on_mount` arguments

    * `:mount_current_scope` - Assigns current_scope
      to socket assigns based on user_token, or nil if
      there's no user_token or no matching user.

    * `:require_authenticated` - Authenticates the user from the session,
      and assigns the current_scope to socket assigns based
      on user_token.
      Redirects to login page if there's no logged user. On a connected socket it also
      watches for the session's revocation and then redirects the page to the log-in page
      (see `disconnect_sessions/1`).

    * `{:require_sudo_mode, events}` - `:require_sudo_mode`, and the sudo window re-checked
      before each event named in `events` (or every event, given `:all`), which halts and sends
      the user to re-authenticate. A LiveView outlives the window it was opened in; gating the
      event here, rather than asserting inside the handler, also keeps a lapsed window from
      crashing the process, whose crash report would log the submitted form — passwords and
      all.

    * `:require_admin` - Requires the current user to be the global
      administrator (`is_admin`). Silently redirects non-admins home
      (IDOR-hidden), so it must run after `:require_authenticated`.

    * `:require_admin_sudo` - Requires a recent re-authentication (the sudo
      window) on the admin pages, at mount **and on every event**. Runs after
      `:require_admin`, so a non-admin is still sent home rather than told to
      re-authenticate.

  ## Examples

  Use the `on_mount` lifecycle macro in LiveViews to mount or authenticate
  the `current_scope`:

      defmodule Goodmao2Web.PageLive do
        use Goodmao2Web, :live_view

        on_mount {Goodmao2Web.UserAuth, :mount_current_scope}
        ...
      end

  Or use the `live_session` of your router to invoke the on_mount callback:

      live_session :authenticated, on_mount: [{Goodmao2Web.UserAuth, :require_authenticated}] do
        live "/profile", ProfileLive, :index
      end
  """
  def on_mount(:mount_current_scope, _params, session, socket) do
    {:cont, mount_current_scope(socket, session)}
  end

  def on_mount(:require_authenticated, _params, session, socket) do
    socket = mount_current_scope(socket, session)

    if socket.assigns.current_scope && socket.assigns.current_scope.user do
      {:cont, watch_revocation(socket, session)}
    else
      socket =
        socket
        |> Phoenix.LiveView.put_flash(:error, gettext("You must log in to access this page."))
        |> Phoenix.LiveView.redirect(to: ~p"/users/log-in")

      {:halt, socket}
    end
  end

  def on_mount(:require_sudo_mode, _params, session, socket) do
    socket = mount_current_scope(socket, session)

    if Accounts.sudo_mode?(socket.assigns.current_scope.user, -10) do
      {:cont, socket}
    else
      socket =
        socket
        |> Phoenix.LiveView.put_flash(
          :error,
          gettext("You must re-authenticate to access this page.")
        )
        |> Phoenix.LiveView.redirect(to: ~p"/users/log-in")

      {:halt, socket}
    end
  end

  def on_mount({:require_sudo_mode, events}, params, session, socket)
      when events == :all or is_list(events) do
    case on_mount(:require_sudo_mode, params, session, socket) do
      {:cont, socket} ->
        {:cont,
         Phoenix.LiveView.attach_hook(socket, :sudo_events, :handle_event, fn event, _p, s ->
           if (events == :all or event in events) and not sudo?(s, -20),
             do: {:halt, reauthenticate(s)},
             else: {:cont, s}
         end)}

      halted ->
        halted
    end
  end

  def on_mount(:require_admin, _params, session, socket) do
    socket = mount_current_scope(socket, session)
    user = socket.assigns.current_scope && socket.assigns.current_scope.user

    if user && user.is_admin do
      {:cont, socket}
    else
      # IDOR-hidden: never confirm the admin area exists to a non-admin — just send
      # them home, no "forbidden" flash (mirrors the pets not-found boundary).
      {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/")}
    end
  end

  # The admin is the one account whose second factor is mandatory, yet a stolen admin session
  # (a remember-me cookie lasts days) could otherwise rotate the VAPID keys, push an
  # announcement to every user, or verify a vet without ever facing that factor. So the admin
  # pages, like the account's own security settings, need a recent sign-in — and because an
  # admin page stays open, the window is re-checked on each event, not only at mount.
  def on_mount(:require_admin_sudo, _params, _session, socket) do
    # The same windows as the account security pages: 10 minutes to open the page, 20 for
    # an event on it, so a page opened near the limit is still usable for a while.
    if sudo?(socket, -10) do
      {:cont,
       Phoenix.LiveView.attach_hook(socket, :admin_sudo, :handle_event, fn _event, _params, s ->
         if sudo?(s, -20), do: {:cont, s}, else: {:halt, reauthenticate(s)}
       end)}
    else
      {:halt, reauthenticate(socket)}
    end
  end

  # `:require_pending_2fa` — for the second-factor challenge/setup LiveViews (ADR-0013).
  # The user has passed primary auth but holds NO session token yet; a non-expired
  # pending marker must be present. Assigns `@pending_2fa_user`.
  def on_mount(:require_pending_2fa, _params, session, socket) do
    with id when is_integer(id) <- session["pending_2fa_user_id"],
         at when is_integer(at) <- session["pending_2fa_at"],
         true <- System.system_time(:second) - at <= @pending_2fa_ttl_seconds,
         %Accounts.User{} = user <- Accounts.get_user(id) do
      {:cont, Phoenix.Component.assign(socket, :pending_2fa_user, user)}
    else
      _ ->
        socket =
          socket
          |> Phoenix.LiveView.put_flash(
            :error,
            gettext("Your login attempt expired. Please try again.")
          )
          |> Phoenix.LiveView.redirect(to: ~p"/users/log-in")

        {:halt, socket}
    end
  end

  defp sudo?(socket, minutes) do
    user = socket.assigns.current_scope && socket.assigns.current_scope.user
    user && Accounts.sudo_mode?(user, minutes)
  end

  defp reauthenticate(socket) do
    socket
    |> Phoenix.LiveView.put_flash(
      :error,
      gettext("You must re-authenticate to access this page.")
    )
    |> Phoenix.LiveView.redirect(to: ~p"/users/log-in")
  end

  # Leaves for the log-in page when this session is revoked (`revoke_live_session/1`). The
  # token is checked again rather than trusted from the message, so a page whose session is
  # still valid stays put and simply reconnects after the `"disconnect"`.
  defp watch_revocation(socket, %{"user_token" => token}) when is_binary(token) do
    if Phoenix.LiveView.connected?(socket) do
      topic = user_session_topic(UserToken.hash_session_token(token))
      Phoenix.PubSub.subscribe(Goodmao2.PubSub, revocation_topic(topic))

      Phoenix.LiveView.attach_hook(socket, :session_revocation, :handle_info, fn
        :session_revoked, socket -> {:halt, leave_if_revoked(socket, token)}
        _message, socket -> {:cont, socket}
      end)
    else
      socket
    end
  end

  defp watch_revocation(socket, _session), do: socket

  defp leave_if_revoked(socket, token) do
    if Accounts.get_user_by_session_token(token) do
      socket
    else
      socket
      |> Phoenix.LiveView.put_flash(
        :error,
        gettext("Your session has ended. Please log in again.")
      )
      |> Phoenix.LiveView.redirect(to: ~p"/users/log-in")
    end
  end

  defp mount_current_scope(socket, session) do
    Phoenix.Component.assign_new(socket, :current_scope, fn ->
      {user, _} =
        if user_token = session["user_token"] do
          Accounts.get_user_by_session_token(user_token)
        end || {nil, nil}

      Scope.for_user(user)
    end)
  end

  @doc "Returns the path to redirect to after log in."
  # the user was already logged in, redirect to settings
  def signed_in_path(%Plug.Conn{assigns: %{current_scope: %Scope{user: %Accounts.User{}}}}) do
    ~p"/users/settings"
  end

  def signed_in_path(_), do: ~p"/"

  @doc """
  Plug for routes that require the user to be authenticated.
  """
  def require_authenticated_user(conn, _opts) do
    if conn.assigns.current_scope && conn.assigns.current_scope.user do
      conn
    else
      conn
      |> put_flash(:error, gettext("You must log in to access this page."))
      |> maybe_store_return_to()
      |> redirect(to: ~p"/users/log-in")
      |> halt()
    end
  end

  defp maybe_store_return_to(%{method: "GET"} = conn) do
    put_session(conn, :user_return_to, current_path(conn))
  end

  defp maybe_store_return_to(conn), do: conn
end
