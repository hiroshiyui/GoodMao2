defmodule Goodmao2.PetsTest do
  use Goodmao2.DataCase, async: true

  alias Goodmao2.Pets
  alias Goodmao2.Pets.PetAccess

  import Goodmao2.AccountsFixtures
  import Goodmao2.PetsFixtures

  describe "create_pet/2" do
    test "creates the pet and an owner grant for the creator in one transaction" do
      owner = user_fixture()
      assert {:ok, pet} = Pets.create_pet(owner, valid_pet_attributes())
      assert pet.name == "Mittens"
      assert pet.created_by_user_id == owner.id
      assert Pets.effective_role(pet, owner) == "owner"
    end

    test "rejects invalid attributes" do
      owner = user_fixture()
      assert {:error, changeset} = Pets.create_pet(owner, %{"name" => ""})
      assert %{name: _} = errors_on(changeset)
    end

    test "accepts the broadened species set (roadmap §8)" do
      owner = user_fixture()

      for species <- ~w(rabbit bird hamster reptile fish) do
        assert {:ok, pet} =
                 Pets.create_pet(owner, valid_pet_attributes(%{"species" => species}))

        assert pet.species == species
      end

      assert {:error, changeset} =
               Pets.create_pet(owner, valid_pet_attributes(%{"species" => "dragon"}))

      assert %{species: _} = errors_on(changeset)
    end
  end

  describe "authorization" do
    setup do
      owner = user_fixture()
      pet = pet_fixture(owner)
      %{owner: owner, pet: pet}
    end

    test "owner has read/write/manage", %{owner: owner, pet: pet} do
      assert Pets.can?(pet, owner, :read)
      assert Pets.can?(pet, owner, :write)
      assert Pets.can?(pet, owner, :manage)
    end

    test "co_caretaker can read and write but not manage", %{owner: owner, pet: pet} do
      co = user_fixture()
      grant_fixture(pet, owner, co, "co_caretaker")
      assert Pets.can?(pet, co, :read)
      assert Pets.can?(pet, co, :write)
      refute Pets.can?(pet, co, :manage)
    end

    test "viewer can only read", %{owner: owner, pet: pet} do
      viewer = user_fixture()
      grant_fixture(pet, owner, viewer, "viewer")
      assert Pets.can?(pet, viewer, :read)
      refute Pets.can?(pet, viewer, :write)
      refute Pets.can?(pet, viewer, :manage)
    end

    test "a stranger has no access", %{pet: pet} do
      stranger = user_fixture()
      refute Pets.can?(pet, stranger, :read)
      assert Pets.effective_role(pet, stranger) == nil
    end

    test "a revoked grant confers no access", %{owner: owner, pet: pet} do
      co = user_fixture()
      access = grant_fixture(pet, owner, co, "co_caretaker")
      {:ok, _} = Pets.revoke_access(owner, pet, access)
      refute Pets.can?(pet, co, :read)
    end

    test "an expired grant confers no access", %{owner: owner, pet: pet} do
      vet = user_fixture()
      grant_fixture(pet, owner, vet, "vet")

      # Force the grant into the past.
      Repo.update_all(PetAccess,
        set: [
          expires_at: DateTime.utc_now() |> DateTime.add(-1, :hour) |> DateTime.truncate(:second)
        ]
      )

      refute Pets.can?(pet, vet, :read)
    end
  end

  describe "fetch_pet/3 (IDOR-hidden)" do
    test "returns not_found for a pet the user cannot access" do
      owner = user_fixture()
      pet = pet_fixture(owner)
      stranger = user_fixture()
      assert Pets.fetch_pet(stranger, pet.id) == {:error, :not_found}
    end

    test "enforces the required capability" do
      owner = user_fixture()
      pet = pet_fixture(owner)
      viewer = user_fixture()
      grant_fixture(pet, owner, viewer, "viewer")
      assert {:ok, _} = Pets.fetch_pet(viewer, pet.id, require: :read)
      assert Pets.fetch_pet(viewer, pet.id, require: :manage) == {:error, :not_found}
    end

    test "a malformed id is not-found rather than an Ecto cast crash" do
      user = user_fixture()

      # These arrive as route/socket params from crawlers, stale links, and probes; an
      # Ecto.Query.CastError here would 400 the page and file an error report.
      for id <- ["abc", "1abc", "", "0", "-1", "9999999999999999999999"] do
        assert Pets.fetch_pet(user, id) == {:error, :not_found}
      end
    end
  end

  describe "grant/revoke" do
    test "grant by @handle resolves the user" do
      owner = user_fixture()

      {:ok, grantee} =
        Goodmao2.Accounts.update_user_profile(user_fixture(), %{"handle" => "dr_lin"})

      verified_vet_profile_fixture(grantee)
      pet = pet_fixture(owner)

      assert {:ok, _} =
               Pets.grant_access(owner, pet, %{"identifier" => "@dr_lin", "role" => "vet"})

      assert Pets.effective_role(pet, grantee) == "vet"
    end

    test "grant with an unknown identifier returns grantee_not_found" do
      owner = user_fixture()
      pet = pet_fixture(owner)

      assert Pets.grant_access(owner, pet, %{
               "identifier" => "nobody@nowhere.test",
               "role" => "viewer"
             }) ==
               {:error, :grantee_not_found}
    end

    test "granting the vet role is refused unless the grantee has a verified profile" do
      owner = user_fixture()
      pet = pet_fixture(owner)
      grantee = user_fixture()

      # No profile at all.
      assert Pets.grant_access(owner, pet, %{"identifier" => grantee.email, "role" => "vet"}) ==
               {:error, :vet_not_verified}

      # A pending (unverified) profile is still not enough.
      vet_profile_fixture(grantee)

      assert Pets.grant_access(owner, pet, %{"identifier" => grantee.email, "role" => "vet"}) ==
               {:error, :vet_not_verified}

      refute Pets.effective_role(pet, grantee)
    end

    test "granting the vet role succeeds for a verified vet" do
      owner = user_fixture()
      pet = pet_fixture(owner)
      grantee = user_fixture()
      verified_vet_profile_fixture(grantee)

      assert {:ok, _} =
               Pets.grant_access(owner, pet, %{"identifier" => grantee.email, "role" => "vet"})

      assert Pets.effective_role(pet, grantee) == "vet"
    end

    test "promoting an existing grant to vet is gated too (re-grant path)" do
      owner = user_fixture()
      pet = pet_fixture(owner)
      grantee = user_fixture()
      grant_fixture(pet, owner, grantee, "viewer")

      # The re-grant (insert_or_update) path must also enforce verification.
      assert Pets.grant_access(owner, pet, %{"identifier" => grantee.email, "role" => "vet"}) ==
               {:error, :vet_not_verified}

      assert Pets.effective_role(pet, grantee) == "viewer"

      verified_vet_profile_fixture(grantee)

      assert {:ok, _} =
               Pets.grant_access(owner, pet, %{"identifier" => grantee.email, "role" => "vet"})

      assert Pets.effective_role(pet, grantee) == "vet"
    end

    test "a non-manager cannot grant access" do
      owner = user_fixture()
      pet = pet_fixture(owner)
      viewer = user_fixture()
      grant_fixture(pet, owner, viewer, "viewer")
      other = user_fixture()

      assert Pets.grant_access(viewer, pet, %{"identifier" => other.email, "role" => "viewer"}) ==
               {:error, :unauthorized}
    end

    test "a non-manager cannot revoke access" do
      owner = user_fixture()
      pet = pet_fixture(owner)
      co = user_fixture()
      co_access = grant_fixture(pet, owner, co, "co_caretaker")
      viewer = user_fixture()
      grant_fixture(pet, owner, viewer, "viewer")

      # Revoking is the mirror of granting: both are `:manage`. A co-caretaker holds
      # `:write`, which must not extend to removing other people's access.
      assert Pets.revoke_access(co, pet, co_access) == {:error, :unauthorized}
      assert Pets.revoke_access(viewer, pet, co_access) == {:error, :unauthorized}
      assert Pets.effective_role(pet, co) == "co_caretaker"
    end

    # The LiveView looks the grant up among the pet's own, but the context must not rely on
    # that: guard_last_owner/2 counts owners of the pet passed in, so a foreign grant would be
    # checked against the wrong pet — and an owner of one pet could strip another pet's owner.
    test "a grant belonging to another pet cannot be revoked through this one" do
      attacker = user_fixture()
      attacker_pet = pet_fixture(attacker)
      victim = user_fixture()
      victim_pet = pet_fixture(victim)
      [victim_owner_grant] = Pets.list_accesses(victim_pet)

      assert Pets.revoke_access(attacker, attacker_pet, victim_owner_grant) ==
               {:error, :not_found}

      assert Pets.effective_role(victim_pet, victim) == "owner"
    end

    test "an expired or revoked grant confers nothing and cannot be used to escalate" do
      owner = user_fixture()
      pet = pet_fixture(owner)
      expired = user_fixture()
      expired_grant_fixture(pet, owner, expired, "co_caretaker")
      revoked = user_fixture()
      revoked_grant_fixture(pet, owner, revoked, "co_caretaker")
      outsider = user_fixture()

      for user <- [expired, revoked] do
        assert Pets.effective_role(pet, user) == nil
        assert Pets.effective_access(pet, user) == nil
        refute Pets.can?(pet, user, :read)
        assert Pets.fetch_pet(user, pet.id) == {:error, :not_found}
        # The pet is gone from their list, not merely hidden on its page.
        assert Pets.list_pets(user) == []

        # And a lapsed grant is not a foothold for handing access to someone else.
        assert Pets.grant_access(user, pet, %{
                 "identifier" => outsider.email,
                 "role" => "viewer"
               }) == {:error, :unauthorized}
      end
    end

    test "revoking the last owner is refused" do
      owner = user_fixture()
      pet = pet_fixture(owner)
      access = Pets.effective_access(pet, owner)
      assert Pets.revoke_access(owner, pet, access) == {:error, :last_owner}
    end

    test "revoking an owner is allowed when another owner remains" do
      owner = user_fixture()
      pet = pet_fixture(owner)
      co_owner = user_fixture()
      grant_fixture(pet, owner, co_owner, "owner")

      access = Pets.effective_access(pet, owner)
      assert {:ok, _} = Pets.revoke_access(co_owner, pet, access)
    end

    test "a grant is revoked once: a second revoke is refused and notifies nobody" do
      owner = user_fixture()
      pet = pet_fixture(owner)
      grantee = user_fixture()
      access = grant_fixture(pet, owner, grantee, "co_caretaker")
      notified = fn -> length(Goodmao2.Notifications.list_notifications(grantee)) end
      before = notified.()

      assert {:ok, %PetAccess{status: "revoked"}} = Pets.revoke_access(owner, pet, access)
      assert notified.() == before + 1

      # The stale struct still says "active" — as a concurrent revoke's would.
      assert access.status == "active"
      assert Pets.revoke_access(owner, pet, access) == {:error, :already_revoked}
      assert notified.() == before + 1
      assert Repo.get!(PetAccess, access.id).status == "revoked"
    end

    test "a revoke guards the grant as it stands now, not as the caller listed it" do
      a = user_fixture()
      c = user_fixture()
      pet = pet_fixture(a)

      # The owner's grant list was read while C was a co-caretaker...
      listed = grant_fixture(pet, a, c, "co_caretaker")

      # ...then C became a permanent owner and A stepped down, leaving C the only owner.
      {:ok, _} = Pets.grant_access(a, pet, %{"identifier" => c.email, "role" => "owner"})
      {:ok, _} = Pets.revoke_access(c, pet, Pets.effective_access(pet, a))

      # Revoking C through the stale "co_caretaker" copy must still meet the last-owner rule.
      assert Pets.revoke_access(c, pet, listed) == {:error, :last_owner}
      assert Pets.effective_role(pet, c) == "owner"
    end

    test "the grant-update path cannot demote the last owner" do
      owner = user_fixture()
      pet = pet_fixture(owner)

      assert Pets.grant_access(owner, pet, %{"identifier" => owner.email, "role" => "viewer"}) ==
               {:error, :last_owner}

      # The owner grant is untouched.
      assert Pets.effective_role(pet, owner) == "owner"
    end

    test "the grant-update path cannot time-box the last owner" do
      owner = user_fixture()
      pet = pet_fixture(owner)
      future = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.truncate(:second)

      assert Pets.grant_access(owner, pet, %{
               "identifier" => owner.email,
               "role" => "owner",
               "expires_at" => future
             }) == {:error, :last_owner}
    end

    test "demoting an owner via the grant path is allowed when another owner remains" do
      owner = user_fixture()
      pet = pet_fixture(owner)
      co_owner = user_fixture()
      grant_fixture(pet, owner, co_owner, "owner")

      assert {:ok, _} =
               Pets.grant_access(owner, pet, %{"identifier" => owner.email, "role" => "viewer"})

      assert Pets.effective_role(pet, owner) == "viewer"
    end

    test "a time-boxed co-owner does not count as the owner left behind" do
      owner = user_fixture()
      pet = pet_fixture(owner)
      temp_owner = user_fixture()
      tomorrow = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.truncate(:second)

      assert {:ok, _} =
               Pets.grant_access(owner, pet, %{
                 "identifier" => temp_owner.email,
                 "role" => "owner",
                 "expires_at" => tomorrow
               })

      own_grant = Repo.get_by!(PetAccess, pet_id: pet.id, user_id: owner.id)

      # Each way the permanent owner could leave would orphan the pet once tomorrow passes.
      assert Pets.revoke_access(owner, pet, own_grant) == {:error, :last_owner}

      assert Pets.grant_access(owner, pet, %{"identifier" => owner.email, "role" => "viewer"}) ==
               {:error, :last_owner}

      assert Pets.grant_access(owner, pet, %{
               "identifier" => owner.email,
               "role" => "owner",
               "expires_at" => DateTime.add(tomorrow, 7, :day)
             }) == {:error, :last_owner}

      assert Pets.effective_role(pet, owner) == "owner"
    end
  end

  describe "a time-boxed granter cannot grant beyond their own term" do
    setup do
      owner = user_fixture()
      pet = pet_fixture(owner)
      temp_owner = user_fixture()
      term = DateTime.utc_now() |> DateTime.add(7, :day) |> DateTime.truncate(:second)

      {:ok, _} =
        Pets.grant_access(owner, pet, %{
          "identifier" => temp_owner.email,
          "role" => "owner",
          "expires_at" => term
        })

      %{owner: owner, pet: pet, temp_owner: temp_owner, term: term}
    end

    test "cannot make their own grant permanent, so cannot then remove the owner", ctx do
      %{owner: owner, pet: pet, temp_owner: temp_owner, term: term} = ctx

      assert Pets.grant_access(temp_owner, pet, %{
               "identifier" => temp_owner.email,
               "role" => "owner",
               "expires_at" => nil
             }) == {:error, :beyond_granter_term}

      assert Repo.get_by!(PetAccess, pet_id: pet.id, user_id: temp_owner.id).expires_at == term

      owners_grant = Repo.get_by!(PetAccess, pet_id: pet.id, user_id: owner.id)
      assert Pets.revoke_access(temp_owner, pet, owners_grant) == {:error, :last_owner}
    end

    test "cannot make another account a permanent owner, or extend past their term", ctx do
      %{pet: pet, temp_owner: temp_owner, term: term} = ctx
      accomplice = user_fixture()

      for expires_at <- [nil, DateTime.add(term, 1, :day)] do
        assert Pets.grant_access(temp_owner, pet, %{
                 "identifier" => accomplice.email,
                 "role" => "owner",
                 "expires_at" => expires_at
               }) == {:error, :beyond_granter_term}
      end

      refute Pets.effective_role(pet, accomplice)
    end

    test "can still share within their term", ctx do
      %{pet: pet, temp_owner: temp_owner, term: term} = ctx
      sitter = user_fixture()

      assert {:ok, access} =
               Pets.grant_access(temp_owner, pet, %{
                 "identifier" => sitter.email,
                 "role" => "co_caretaker",
                 "expires_at" => term
               })

      assert access.expires_at == term
    end

    test "a permanent owner is not bounded", ctx do
      %{owner: owner, pet: pet} = ctx
      helper = user_fixture()

      assert {:ok, %PetAccess{expires_at: nil}} =
               Pets.grant_access(owner, pet, %{"identifier" => helper.email, "role" => "viewer"})
    end
  end

  describe "a vet grant lapses with the vet's verification (ADR-0012)" do
    setup do
      owner = user_fixture()
      vet = user_fixture()
      pet = pet_fixture(owner)
      access = grant_fixture(pet, owner, vet, "vet")
      %{owner: owner, vet: vet, pet: pet, access: access}
    end

    test "a re-submitted (pending) profile confers nothing until re-verified", ctx do
      %{owner: owner, vet: vet, pet: pet} = ctx
      assert Pets.can?(pet, vet, :write)

      {:ok, pending} =
        Goodmao2.Accounts.submit_vet_profile(vet, valid_vet_profile_attributes())

      refute Pets.can?(pet, vet, :read)
      assert Pets.effective_role(pet, vet) == nil
      assert {:error, :not_found} = Pets.fetch_pet(vet, pet.id)
      assert Pets.list_pets(vet) == []
      refute Enum.any?(Pets.list_effective_accesses(pet), &(&1.user_id == vet.id))
      refute Goodmao2.Messaging.can_message?(vet, owner)

      assert {:error, :unauthorized} =
               Goodmao2.Logs.create_entry(vet, pet, %{
                 "type" => "vet_note",
                 "data" => %{"assessment" => "x"}
               })

      # The grant is dormant, not revoked: re-verification restores it without a re-grant.
      {:ok, _} = Goodmao2.Accounts.verify_vet_profile(admin_fixture(), pending)
      assert Pets.can?(pet, vet, :write)
      assert [%{id: id}] = Pets.list_pets(vet)
      assert id == pet.id
    end

    test "a rejected profile confers nothing", %{vet: vet, pet: pet} do
      profile = Goodmao2.Accounts.get_vet_profile(vet)
      {:ok, _} = Goodmao2.Accounts.reject_vet_profile(admin_fixture(), profile)

      refute Pets.can?(pet, vet, :read)
      assert {:error, :not_found} = Pets.fetch_pet(vet, pet.id)
    end

    test "other roles never depend on a vet profile", %{owner: owner, pet: pet} do
      co = user_fixture()
      grant_fixture(pet, owner, co, "co_caretaker")
      vet_profile_fixture(co)

      assert Pets.can?(pet, co, :write)
      assert Pets.can?(pet, owner, :manage)
    end
  end

  describe "grant attempt rate limit (email membership oracle)" do
    test "a granter's lookups are capped per hour, found or not" do
      owner = user_fixture()
      pet = pet_fixture(owner)
      limit = Application.fetch_env!(:goodmao2, Goodmao2.Pets)[:grant_attempts_per_hour]

      for _ <- 1..limit do
        assert {:error, :grantee_not_found} =
                 Pets.grant_access(owner, pet, %{
                   "identifier" => "nobody-#{System.unique_integer([:positive])}@example.com",
                   "role" => "viewer"
                 })
      end

      real = user_fixture()

      assert Pets.grant_access(owner, pet, %{"identifier" => real.email, "role" => "viewer"}) ==
               {:error, :rate_limited}
    end
  end

  describe "history_hidden (ADR-0003) and mass assignment" do
    test "the everyday edit form cannot hide the history or store a photo URL" do
      owner = user_fixture()
      pet = pet_fixture(owner)

      assert {:ok, updated} =
               Pets.update_pet(owner, pet, %{
                 "name" => "Still visible",
                 "history_hidden" => true,
                 "photo_url" => "javascript:alert(1)"
               })

      refute updated.history_hidden
      assert updated.photo_url == nil
      refute Pets.history_hidden?(pet)
    end

    test "set_history_hidden/3 is :manage-only and toggles the flag" do
      owner = user_fixture()
      pet = pet_fixture(owner)
      caretaker = user_fixture()
      grant_fixture(pet, owner, caretaker, "co_caretaker")

      assert Pets.set_history_hidden(caretaker, pet, true) == {:error, :unauthorized}
      refute Pets.history_hidden?(pet)

      assert {:ok, hidden} = Pets.set_history_hidden(owner, pet, true)
      assert Pets.history_hidden?(pet)
      assert {:ok, _} = Pets.set_history_hidden(owner, hidden, false)
      refute Pets.history_hidden?(pet)
    end
  end

  describe "list_pets/2 and lifecycle" do
    test "lists active pets and, separately, ended pets" do
      owner = user_fixture()
      active = pet_fixture(owner, %{"name" => "Alive"})
      ended = pet_fixture(owner, %{"name" => "Memorial"})
      {:ok, _} = Pets.update_pet_lifecycle(owner, ended, %{"lifecycle_status" => "passed_away"})

      active_ids = Pets.list_pets(owner) |> Enum.map(& &1.id)
      ended_ids = Pets.list_pets(owner, ended: true) |> Enum.map(& &1.id)

      assert active.id in active_ids
      refute ended.id in active_ids
      assert ended.id in ended_ids
    end

    test "ending care stamps ended_at and is reversible" do
      owner = user_fixture()
      pet = pet_fixture(owner)
      {:ok, ended} = Pets.update_pet_lifecycle(owner, pet, %{"lifecycle_status" => "rehomed"})
      assert ended.ended_at

      {:ok, revived} = Pets.update_pet_lifecycle(owner, ended, %{"lifecycle_status" => "active"})
      assert revived.ended_at == nil
    end

    test "ended_at allows a small clock skew but rejects a clearly-future date (roadmap §8)" do
      owner = user_fixture()
      pet = pet_fixture(owner)

      just_ahead = DateTime.utc_now() |> DateTime.add(2, :minute) |> DateTime.truncate(:second)

      assert {:ok, _} =
               Pets.update_pet_lifecycle(owner, pet, %{
                 "lifecycle_status" => "rehomed",
                 "ended_at" => just_ahead
               })

      far_future = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.truncate(:second)

      assert {:error, changeset} =
               Pets.update_pet_lifecycle(owner, pet, %{
                 "lifecycle_status" => "rehomed",
                 "ended_at" => far_future
               })

      assert %{ended_at: _} = errors_on(changeset)
    end
  end

  describe "grant list ordering" do
    test "grants of one role created in the same second come back in a stable order" do
      owner = user_fixture()
      pet = pet_fixture(owner)
      viewers = for _ <- 1..3, do: user_fixture()
      for v <- viewers, do: grant_fixture(pet, owner, v, "viewer")

      # Second-resolution timestamps tie; the id breaks it, so the list never reshuffles.
      Repo.update_all(from(a in PetAccess, where: a.pet_id == ^pet.id),
        set: [inserted_at: ~U[2026-11-03 00:00:00Z]]
      )

      ids = fn list -> list |> Enum.filter(&(&1.role == "viewer")) |> Enum.map(& &1.id) end

      assert ids.(Pets.list_accesses(pet)) == Enum.sort(ids.(Pets.list_accesses(pet)))
      assert ids.(Pets.list_effective_accesses(pet)) == Enum.sort(ids.(Pets.list_accesses(pet)))
    end
  end
end
