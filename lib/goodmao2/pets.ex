defmodule Goodmao2.Pets do
  @moduledoc """
  The Pets context: pets, their access grants, and resource-based authorization.

  Authorization is computed, never global: "can user X do Y to pet Z right now?"
  is derived from an *effective* `PetAccess` grant (active + unexpired). There is
  no administrator backdoor to pet data — the global admin role is orthogonal.

  Capability levels, by effective role:

    * `:read`   — owner, co_caretaker, viewer, vet
    * `:write`  — owner, co_caretaker, vet   (log authoring)
    * `:manage` — owner only                 (edit pet, lifecycle, grants)

  The `vet` role additionally requires the grantee to hold a **verified** `VetProfile`
  (`Accounts.verified_vet?/1`), checked on grant *and* re-grant in `grant_access/3`, and
  again on every use: a `vet` grant whose profile is no longer verified confers nothing
  (`PetAccess.effective/0`).

  """
  import Ecto.Query, warn: false
  alias Goodmao2.Repo
  alias Goodmao2.Accounts
  alias Goodmao2.Accounts.User
  alias Goodmao2.Pets.{Pet, PetAccess}

  ## Authorization

  @doc """
  Returns the caller's effective `PetAccess` for a pet, or `nil`.

  Effective = `status == "active"`, not expired, and — for `vet` — a verified profile
  (`PetAccess.effective/0`).
  """
  def effective_access(%Pet{id: pet_id}, %User{id: user_id}),
    do: effective_access(pet_id, user_id)

  def effective_access(pet_id, user_id) when is_integer(pet_id) or is_binary(pet_id) do
    Repo.one(
      from a in PetAccess.effective(),
        where: a.pet_id == ^pet_id and a.user_id == ^user_id
    )
  end

  @doc "Returns the caller's effective role string for a pet, or `nil`."
  def effective_role(pet, user) do
    case effective_access(pet, user) do
      %PetAccess{role: role} -> role
      nil -> nil
    end
  end

  @doc """
  Returns `true` if the user holds at least `level` capability on the pet.

  `level` is one of `:read`, `:write`, `:manage`.
  """
  def can?(pet, %User{} = user, level) do
    role_allows?(effective_role(pet, user), level)
  end

  def can?(_pet, nil, _level), do: false

  defp role_allows?(nil, _level), do: false
  defp role_allows?("owner", _level), do: true
  defp role_allows?("co_caretaker", level) when level in [:read, :write], do: true
  defp role_allows?("vet", level) when level in [:read, :write], do: true
  defp role_allows?("viewer", :read), do: true
  defp role_allows?(_role, _level), do: false

  ## Pets

  @doc """
  Lists pets the user has effective access to, newest first.

  Options:

    * `:ended` — when `true`, only pets whose lifecycle has ended; when `false`
      (default), only `active` pets.
  """
  def list_pets(%User{id: user_id}, opts \\ []) do
    ended? = Keyword.get(opts, :ended, false)

    base =
      from p in Pet,
        join: a in subquery(PetAccess.effective()),
        on: a.pet_id == p.id and a.user_id == ^user_id,
        order_by: [desc: p.inserted_at, desc: p.id]

    query =
      if ended? do
        from [p, _a] in base, where: p.lifecycle_status != "active"
      else
        from [p, _a] in base, where: p.lifecycle_status == "active"
      end

    Repo.all(query)
  end

  @doc """
  Fetches a pet the user may read, returning `{:ok, pet}` or `{:error, :not_found}`.

  A pet the caller cannot access is reported as not-found (IDOR-hidden), never as
  forbidden. When `require: :manage`/`:write` is given, the capability is checked too.
  """
  def fetch_pet(%User{} = user, id, opts \\ []) do
    required = Keyword.get(opts, :require, :read)

    with {:ok, id} <- Goodmao2.ID.normalize(id),
         %Pet{} = pet <- Repo.get(Pet, id),
         true <- can?(pet, user, required) do
      {:ok, pet}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc "Changeset for the pet edit form."
  def change_pet(%Pet{} = pet, attrs \\ %{}), do: Pet.changeset(pet, attrs)

  @doc "Changeset for the lifecycle (end-of-care) form."
  def change_pet_lifecycle(%Pet{} = pet, attrs \\ %{}), do: Pet.lifecycle_changeset(pet, attrs)

  @doc """
  Creates a pet and, in the same transaction, the creator's `owner` grant.
  """
  def create_pet(%User{id: user_id}, attrs) do
    changeset =
      %Pet{created_by_user_id: user_id}
      |> Pet.changeset(attrs)

    Repo.transact(fn ->
      with {:ok, pet} <- Repo.insert(changeset),
           {:ok, _access} <-
             %PetAccess{}
             |> PetAccess.changeset(%{
               pet_id: pet.id,
               user_id: user_id,
               role: "owner",
               granted_by_user_id: user_id
             })
             |> Repo.insert() do
        {:ok, pet}
      end
    end)
  end

  @doc "Updates a pet's descriptive attributes. Requires `:manage`."
  def update_pet(%User{} = user, %Pet{} = pet, attrs) do
    with :ok <- require(pet, user, :manage) do
      pet |> Pet.changeset(attrs) |> Repo.update()
    end
  end

  @doc "Transitions a pet's lifecycle (end-of-care). Requires `:manage`."
  def update_pet_lifecycle(%User{} = user, %Pet{} = pet, attrs) do
    with :ok <- require(pet, user, :manage) do
      pet |> Pet.lifecycle_changeset(attrs) |> Repo.update()
    end
  end

  @doc """
  Hides or shows a pet's history (ADR-0003). Requires `:manage`.

  Its own transition rather than a `Pet.changeset/2` field: the everyday edit form must not be
  able to carry a crafted `history_hidden` param that locks every grantee out of the timeline.
  """
  def set_history_hidden(%User{} = user, %Pet{} = pet, hidden?) when is_boolean(hidden?) do
    with :ok <- require(pet, user, :manage) do
      pet |> Pet.privacy_changeset(%{history_hidden: hidden?}) |> Repo.update()
    end
  end

  defp require(pet, user, level) do
    if can?(pet, user, level), do: :ok, else: {:error, :unauthorized}
  end

  @doc """
  Returns `true` if the pet's history is hidden (ADR-0003) **as it stands in the database now**.

  Callers usually hold a `%Pet{}` loaded when a LiveView mounted, and the owner may have hidden
  the history since — so the struct's own `history_hidden` is not an authorization input. A pet
  that no longer exists counts as hidden.
  """
  def history_hidden?(%Pet{id: pet_id}) do
    Repo.one(from p in Pet, where: p.id == ^pet_id, select: p.history_hidden) != false
  end

  ## Access grants

  @doc "Lists a pet's non-revoked access grants with the granted user preloaded."
  def list_accesses(%Pet{id: pet_id}) do
    Repo.all(
      from a in PetAccess,
        where: a.pet_id == ^pet_id and a.status == "active",
        order_by: [asc: a.role, asc: a.inserted_at, asc: a.id],
        preload: [:user]
    )
  end

  @doc """
  Lists a pet's **effective** grants (active *and* not expired) — the true current
  follower set, used by the notification fan-out. Unlike `list_accesses/1`, this applies
  the expiry filter.
  """
  def list_effective_accesses(%Pet{id: pet_id}) do
    Repo.all(
      from a in PetAccess.effective(),
        where: a.pet_id == ^pet_id,
        order_by: [asc: a.role, asc: a.inserted_at, asc: a.id]
    )
  end

  @doc "Changeset for the grant form (defaults to a fresh grant)."
  def change_access(access \\ %PetAccess{}, attrs \\ %{}), do: PetAccess.changeset(access, attrs)

  @doc """
  Grants (or re-grants) access to a pet, identifying the grantee by `@handle` or email.

  Requires the granter to hold `:manage`. A granter whose own grant expires cannot make one
  that outlasts it — permanent, or expiring later (`{:error, :beyond_granter_term}`), whoever
  the grantee, themselves included. Returns `{:error, :grantee_not_found}` if
  no user matches the identifier, and `{:error, :rate_limited}` once the granter has used
  their hourly attempts (`Goodmao2.Pets.GrantRateLimiter` — the lookup is an email
  membership oracle, so it is metered per granter, found or not).
  """
  def grant_access(%User{} = granter, %Pet{} = pet, %{"identifier" => identifier} = attrs) do
    with :ok <- require(pet, granter, :manage),
         :ok <- Goodmao2.Pets.GrantRateLimiter.check(granter.id),
         %User{} = grantee <- resolve_user(identifier),
         :ok <- require_verified_vet(attrs["role"], grantee) do
      # This path doubles as the grant-*update* path (insert_or_update), so it must
      # honor the >=1-owner invariant when demoting or time-boxing an existing owner.
      # Read the prior grant (outside the lock is fine — it only decides whether to
      # notify) so a pure no-op re-grant doesn't spam the grantee.
      prior = Repo.get_by(PetAccess, pet_id: pet.id, user_id: grantee.id)

      result =
        with_owner_lock(pet, fn ->
          existing = Repo.get_by(PetAccess, pet_id: pet.id, user_id: grantee.id)

          # Again under the lock: the check above ran before it, so an owner revoked meanwhile
          # (by a revoke this lock has just let commit) could otherwise still grant — even
          # re-activating their own revoked row.
          changeset =
            (existing || %PetAccess{})
            |> PetAccess.changeset(%{
              "pet_id" => pet.id,
              "user_id" => grantee.id,
              "role" => attrs["role"],
              "granted_by_user_id" => granter.id,
              "expires_at" => attrs["expires_at"],
              "status" => "active"
            })

          with :ok <- require(pet, granter, :manage),
               :ok <- guard_owner_retirement(pet, existing, attrs),
               :ok <- within_granter_term(pet, granter, changeset) do
            Repo.insert_or_update(changeset)
          end
        end)

      with {:ok, %PetAccess{} = access} <- result do
        maybe_notify_granted(prior, access, granter, pet)
      end

      result
    else
      nil -> {:error, :grantee_not_found}
      {:error, _} = err -> err
    end
  end

  @doc """
  Revokes an access grant. Requires `:manage` and a grant on this same pet (`{:error,
  :not_found}` otherwise), and refuses to remove the pet's last permanent (non-expiring) owner
  (`{:error, :last_owner}`) — a time-boxed co-owner does not count, since it lapses on its own.

  Revocation happens once: the `active → revoked` transition is a conditional update, so of two
  concurrent revokes (or a revoke of an already-revoked grant) only one succeeds and notifies;
  the other gets `{:error, :already_revoked}`.
  """
  def revoke_access(%User{} = revoker, %Pet{} = pet, %PetAccess{} = access) do
    # The grant must belong to this pet: `guard_last_owner/2` counts the owners of `pet`, so a
    # foreign grant would be checked against the wrong pet and could strip another pet's owner.
    with :ok <- require(pet, revoker, :manage),
         :ok <- ensure_grant_on_pet(access, pet) do
      # Guard and claim the grant as it stands under the lock, not the caller's copy: a grant
      # listed as a co-caretaker may have been promoted to the last permanent owner meanwhile
      # (the owner lock serializes that promotion with this revoke), and a check of the stale
      # role would skip the last-owner guard and leave the pet ownerless.
      result =
        with_owner_lock(pet, fn ->
          # `:manage` again under the lock, for the same reason as in `grant_access/3`: two
          # owners revoking each other at once both passed the check above before either
          # committed, and the one who lost the race must not still revoke the other.
          with :ok <- require(pet, revoker, :manage),
               %PetAccess{} = current <- lock_grant(access, pet),
               :ok <- guard_last_owner(pet, current) do
            claim_revocation(current)
          end
        end)

      with {:ok, %PetAccess{}} <- result do
        Goodmao2.Notifications.notify_access_revoked(access.user_id, revoker, pet)
      end

      result
    end
  end

  # Atomic claim, like a dose's `pending → given`: the owner lock only covers owner rows, so a
  # plain update would let two revokes of a non-owner grant both "succeed" and both notify.
  defp claim_revocation(%PetAccess{id: id} = access) do
    updated_at = now()

    case Repo.update_all(from(a in PetAccess, where: a.id == ^id and a.status == "active"),
           set: [status: "revoked", updated_at: updated_at]
         ) do
      {1, _} -> {:ok, %{access | status: "revoked", updated_at: updated_at}}
      {0, _} -> {:error, :already_revoked}
    end
  end

  defp lock_grant(%PetAccess{id: id}, %Pet{id: pet_id}) do
    Repo.one(from a in PetAccess, where: a.id == ^id and a.pet_id == ^pet_id, lock: "FOR UPDATE") ||
      {:error, :not_found}
  end

  defp ensure_grant_on_pet(%PetAccess{pet_id: pet_id}, %Pet{id: pet_id}), do: :ok
  defp ensure_grant_on_pet(_access, _pet), do: {:error, :not_found}

  # Serializes owner-invariant checks for a pet: two concurrent revokes/demotes can
  # otherwise each see the other as still-effective and both commit into an ownerless
  # state (write skew). Locking the pet's owner rows makes them take turns.
  defp with_owner_lock(%Pet{id: pet_id}, fun) do
    Repo.transact(fn ->
      Repo.all(
        from a in PetAccess,
          where: a.pet_id == ^pet_id and a.role == "owner",
          lock: "FOR UPDATE"
      )

      fun.()
    end)
  end

  # A grant update that demotes an existing effective owner or gives it an expiry must
  # leave another effective owner behind.
  defp guard_owner_retirement(pet, %PetAccess{role: "owner", status: "active"} = existing, attrs) do
    demoting? = attrs["role"] != "owner"
    time_boxing? = not is_nil(attrs["expires_at"])

    if demoting? or time_boxing?, do: guard_last_owner(pet, existing), else: :ok
  end

  defp guard_owner_retirement(_pet, _existing, _attrs), do: :ok

  # A granter whose own access expires cannot hand out access that outlasts it — not a
  # permanent grant, and no later expiry. Without this a time-boxed owner could re-grant
  # *themselves* permanently (and then remove the owner who time-boxed them), or make a second
  # account of theirs a permanent owner: the time box would bound nothing. Runs under the
  # owner lock, on the granter's grant as it stands now.
  defp within_granter_term(_pet, _granter, %Ecto.Changeset{valid?: false}), do: :ok

  defp within_granter_term(%Pet{id: pet_id}, %User{id: granter_id}, changeset) do
    term =
      Repo.one(
        from a in PetAccess.effective(),
          where: a.pet_id == ^pet_id and a.user_id == ^granter_id,
          select: a.expires_at
      )

    granted = Ecto.Changeset.get_field(changeset, :expires_at)

    cond do
      is_nil(term) -> :ok
      is_nil(granted) -> {:error, :beyond_granter_term}
      DateTime.after?(granted, term) -> {:error, :beyond_granter_term}
      true -> :ok
    end
  end

  # Only a *permanent* owner counts as the one left behind. A time-boxed owner is effective
  # today but lapses on its own, so counting it would let the sole permanent owner leave and
  # the pet become ownerless — unmanageable by anyone — the day that grant expires.
  defp guard_last_owner(pet, %PetAccess{role: "owner"} = access) do
    other_owners =
      Repo.aggregate(
        from(a in PetAccess,
          where: a.pet_id == ^pet.id and a.role == "owner" and a.status == "active",
          where: a.id != ^access.id,
          where: is_nil(a.expires_at)
        ),
        :count
      )

    if other_owners >= 1, do: :ok, else: {:error, :last_owner}
  end

  defp guard_last_owner(_pet, _access), do: :ok

  # The `vet` role is only granted to a user with a *verified* VetProfile. This sits on the
  # shared grant/re-grant path, so promoting an existing grant to `vet` is gated too.
  defp require_verified_vet("vet", grantee) do
    if Accounts.verified_vet?(grantee), do: :ok, else: {:error, :vet_not_verified}
  end

  defp require_verified_vet(_role, _grantee), do: :ok

  # Notify the grantee only when access meaningfully changed: a brand-new grant, a
  # re-activation of a revoked/expired one, or a role change. A pure no-op re-grant (same
  # active role, only expiry touched) doesn't notify.
  defp maybe_notify_granted(prior, %PetAccess{} = access, %User{} = granter, %Pet{} = pet) do
    changed? =
      is_nil(prior) or prior.status != "active" or prior.role != access.role

    if changed? do
      Goodmao2.Notifications.notify_access_granted(access.user_id, granter, pet, access.role)
    end

    :ok
  end

  defp resolve_user(identifier), do: Accounts.resolve_user(identifier)

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
