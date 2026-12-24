defmodule Goodmao2.LogsTest do
  use Goodmao2.DataCase, async: true

  alias Goodmao2.Logs

  import Goodmao2.AccountsFixtures
  import Goodmao2.PetsFixtures

  setup do
    owner = user_fixture()
    pet = pet_fixture(owner)
    %{owner: owner, pet: pet}
  end

  describe "create_entry/3" do
    test "creates a typed entry and keeps the structured payload", %{owner: owner, pet: pet} do
      assert {:ok, entry} =
               Logs.create_entry(owner, pet, %{
                 "type" => "weight",
                 "data" => %{"weight_grams" => "4200"}
               })

      assert entry.type == "weight"
      assert entry.data["weight_grams"] == 4200
      assert entry.recorded_by_user_id == owner.id
    end

    test "rejects a payload missing a required structured field", %{owner: owner, pet: pet} do
      assert {:error, changeset} =
               Logs.create_entry(owner, pet, %{"type" => "weight", "data" => %{}})

      assert %{data: _} = errors_on(changeset)
    end

    test "rejects an invalid enum value", %{owner: owner, pet: pet} do
      assert {:error, changeset} =
               Logs.create_entry(owner, pet, %{"type" => "food", "data" => %{"amount" => "loads"}})

      assert %{data: _} = errors_on(changeset)
    end

    test "a text field given a list is refused, not joined past its cap", %{
      owner: owner,
      pet: pet
    } do
      long = List.duplicate(String.duplicate("A", 1_000), 100)

      assert {:error, changeset} =
               Logs.create_entry(owner, pet, %{
                 "type" => "food",
                 "data" => %{"amount" => "full", "food_type" => long}
               })

      assert %{data: _} = errors_on(changeset)

      # A number still becomes text, and a long string is still cut at the cap.
      assert {:ok, entry} =
               Logs.create_entry(owner, pet, %{
                 "type" => "food",
                 "data" => %{"amount" => "full", "food_type" => String.duplicate("B", 500)}
               })

      assert String.length(entry.data["food_type"]) == 200
    end

    test "rejects a future occurred_at", %{owner: owner, pet: pet} do
      future = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.truncate(:second)

      assert {:error, changeset} =
               Logs.create_entry(owner, pet, %{
                 "type" => "food",
                 "data" => %{"amount" => "full"},
                 "occurred_at" => future
               })

      assert %{occurred_at: _} = errors_on(changeset)
    end

    test "accepts an occurred_at within the 5-minute clock-skew tolerance", %{
      owner: owner,
      pet: pet
    } do
      just_ahead = DateTime.utc_now() |> DateTime.add(2, :minute) |> DateTime.truncate(:second)

      assert {:ok, _entry} =
               Logs.create_entry(owner, pet, %{
                 "type" => "food",
                 "data" => %{"amount" => "full"},
                 "occurred_at" => just_ahead
               })
    end

    test "a viewer cannot write", %{owner: owner, pet: pet} do
      viewer = user_fixture()
      grant_fixture(pet, owner, viewer, "viewer")

      assert Logs.create_entry(viewer, pet, %{"type" => "food", "data" => %{"amount" => "full"}}) ==
               {:error, :unauthorized}
    end

    test "only a vet may author a vet_note", %{owner: owner, pet: pet} do
      assert Logs.create_entry(owner, pet, %{
               "type" => "vet_note",
               "data" => %{"assessment" => "stable"}
             }) ==
               {:error, :unauthorized}

      vet = user_fixture()
      grant_fixture(pet, owner, vet, "vet")

      assert {:ok, _} =
               Logs.create_entry(vet, pet, %{
                 "type" => "vet_note",
                 "data" => %{"assessment" => "stable"}
               })
    end

    test "a caretaker may author a text-only life log", %{owner: owner, pet: pet} do
      assert {:ok, entry} =
               Logs.create_entry(owner, pet, %{"type" => "life", "note" => "Zoomies at dawn."})

      assert entry.type == "life"
      assert entry.note == "Zoomies at dawn."
    end

    test "a life log requires a caption (its content until media lands)", %{
      owner: owner,
      pet: pet
    } do
      assert {:error, changeset} = Logs.create_entry(owner, pet, %{"type" => "life"})
      assert %{note: ["can't be blank"]} = errors_on(changeset)
    end
  end

  describe "list_entries/2" do
    test "returns live entries newest first and hides soft-deleted ones", %{
      owner: owner,
      pet: pet
    } do
      earlier = DateTime.utc_now() |> DateTime.add(-1, :hour) |> DateTime.truncate(:second)

      _older =
        log_entry_fixture(owner, pet, %{
          "type" => "food",
          "data" => %{"amount" => "full"},
          "occurred_at" => earlier
        })

      newer =
        log_entry_fixture(owner, pet, %{"type" => "water", "data" => %{"amount" => "normal"}})

      assert hd(Logs.list_entries(owner, pet)).id == newer.id

      {:ok, _} = Logs.delete_entry(owner, pet, newer)
      refute newer.id in (Logs.list_entries(owner, pet) |> Enum.map(& &1.id))
    end

    test "filters by type", %{owner: owner, pet: pet} do
      log_entry_fixture(owner, pet, %{"type" => "food", "data" => %{"amount" => "full"}})
      log_entry_fixture(owner, pet, %{"type" => "water", "data" => %{"amount" => "normal"}})

      types = Logs.list_entries(owner, pet, type: "water") |> Enum.map(& &1.type) |> Enum.uniq()
      assert types == ["water"]
    end

    test "clamps an out-of-range :offset instead of letting Postgres raise", %{
      owner: owner,
      pet: pet
    } do
      log_entry_fixture(owner, pet, %{"type" => "food", "data" => %{"amount" => "full"}})

      assert Logs.list_entries(owner, pet, offset: 100_000_000_000_000_000_000) == []
      assert [_] = Logs.list_entries(owner, pet, offset: -5)
    end

    test "honors :limit and :offset for paging (roadmap §8)", %{owner: owner, pet: pet} do
      for i <- 0..4 do
        at = DateTime.utc_now() |> DateTime.add(-i, :hour) |> DateTime.truncate(:second)

        log_entry_fixture(owner, pet, %{
          "type" => "food",
          "data" => %{"amount" => "full"},
          "occurred_at" => at
        })
      end

      all = Logs.list_entries(owner, pet) |> Enum.map(& &1.id)
      page1 = Logs.list_entries(owner, pet, limit: 2, offset: 0) |> Enum.map(& &1.id)
      page2 = Logs.list_entries(owner, pet, limit: 2, offset: 2) |> Enum.map(& &1.id)

      assert page1 == Enum.take(all, 2)
      assert page2 == all |> Enum.drop(2) |> Enum.take(2)
      assert page1 -- page2 == page1
    end
  end

  describe "weight_series/3" do
    test "returns weight measurements oldest-first as at/grams", %{owner: owner, pet: pet} do
      earlier = DateTime.utc_now() |> DateTime.add(-2, :day) |> DateTime.truncate(:second)

      log_entry_fixture(owner, pet, %{
        "type" => "weight",
        "data" => %{"weight_grams" => 4200},
        "occurred_at" => earlier
      })

      log_entry_fixture(owner, pet, %{"type" => "weight", "data" => %{"weight_grams" => 4350}})

      # Non-weight entries are ignored.
      log_entry_fixture(owner, pet, %{"type" => "food", "data" => %{"amount" => "full"}})

      series = Logs.weight_series(owner, pet)
      assert Enum.map(series, & &1.grams) == [4200, 4350]
      assert DateTime.compare(hd(series).at, List.last(series).at) == :lt
    end

    test "past the limit, keeps the newest readings, not the oldest", %{owner: owner, pet: pet} do
      base = DateTime.utc_now() |> DateTime.add(-10, :day) |> DateTime.truncate(:second)

      for {grams, day} <- [{4000, 0}, {4100, 1}, {4200, 2}] do
        log_entry_fixture(owner, pet, %{
          "type" => "weight",
          "data" => %{"weight_grams" => grams},
          "occurred_at" => DateTime.add(base, day, :day)
        })
      end

      assert Enum.map(Logs.weight_series(owner, pet, limit: 2), & &1.grams) == [4100, 4200]
    end

    test "applies per-entry visibility (ADR-0004)", %{owner: owner, pet: pet} do
      viewer = user_fixture()
      grant_fixture(pet, owner, viewer, "viewer")

      {:ok, _private} =
        Logs.create_entry(owner, pet, %{
          "type" => "weight",
          "data" => %{"weight_grams" => 4200},
          "visibility" => "private"
        })

      assert Logs.weight_series(viewer, pet) == []
      assert [%{grams: 4200}] = Logs.weight_series(owner, pet)
    end

    test "is empty when history is hidden (ADR-0003)", %{owner: owner, pet: pet} do
      log_entry_fixture(owner, pet, %{"type" => "weight", "data" => %{"weight_grams" => 4200}})
      {:ok, hidden} = Goodmao2.Pets.set_history_hidden(owner, pet, true)
      assert Logs.weight_series(owner, hidden) == []
    end
  end

  describe "history_hidden (ADR-0003)" do
    setup %{owner: owner, pet: pet} do
      log_entry_fixture(owner, pet, %{"type" => "food", "data" => %{"amount" => "full"}})
      {:ok, hidden} = Goodmao2.Pets.set_history_hidden(owner, pet, true)
      %{hidden: hidden}
    end

    test "hides the timeline from every role, including the owner", %{
      owner: owner,
      hidden: hidden
    } do
      assert Logs.list_entries(owner, hidden) == []
    end

    test "refuses writes while hidden", %{owner: owner, hidden: hidden} do
      assert Logs.create_entry(owner, hidden, %{
               "type" => "water",
               "data" => %{"amount" => "normal"}
             }) ==
               {:error, :unauthorized}
    end

    test "reads return again once un-hidden", %{owner: owner, hidden: hidden} do
      {:ok, shown} = Goodmao2.Pets.set_history_hidden(owner, hidden, false)
      assert length(Logs.list_entries(owner, shown)) == 1
    end

    # A LiveView holds the `%Pet{}` it loaded at mount, so the struct a caller hands in can
    # predate the owner hiding the history. Trusting its flag would let every page that was
    # already open keep reading and writing a timeline the owner has since hidden.
    test "a pet struct loaded before the hide still reads and writes nothing", %{
      owner: owner,
      pet: stale
    } do
      refute stale.history_hidden
      entry = Goodmao2.Repo.one!(Goodmao2.Logs.LogEntry)

      assert Logs.list_entries(owner, stale) == []
      assert Logs.weight_series(owner, stale) == []
      assert Logs.shareable_entries(owner, stale) == []
      assert Logs.get_entry(owner, stale, entry.id) == nil
      assert Logs.list_revisions(owner, stale, entry) == []
      refute Logs.can_edit?(owner, stale, entry)

      assert Logs.create_entry(owner, stale, %{
               "type" => "water",
               "data" => %{"amount" => "normal"}
             }) ==
               {:error, :unauthorized}

      assert Logs.update_entry(owner, stale, entry, %{"note" => "x"}) == {:error, :unauthorized}
      assert Logs.delete_entry(owner, stale, entry) == {:error, :unauthorized}
    end
  end

  describe "per-entry visibility (ADR-0004)" do
    test "a private entry is hidden from other followers but visible to owner and recorder", %{
      owner: owner,
      pet: pet
    } do
      co = user_fixture()
      grant_fixture(pet, owner, co, "co_caretaker")

      # The co-caretaker records a private entry; only owners and the recorder see it.
      {:ok, private} =
        Logs.create_entry(co, pet, %{
          "type" => "food",
          "data" => %{"amount" => "full"},
          "visibility" => "private"
        })

      viewer = user_fixture()
      grant_fixture(pet, owner, viewer, "viewer")

      refute private.id in (Logs.list_entries(viewer, pet) |> Enum.map(& &1.id))
      assert Logs.get_entry(viewer, pet, private.id) == nil

      assert private.id in (Logs.list_entries(owner, pet) |> Enum.map(& &1.id))
      assert private.id in (Logs.list_entries(co, pet) |> Enum.map(& &1.id))
      assert Logs.get_entry(owner, pet, private.id).id == private.id
    end

    test "only an owner may change visibility", %{owner: owner, pet: pet} do
      co = user_fixture()
      grant_fixture(pet, owner, co, "co_caretaker")
      entry = log_entry_fixture(co, pet, %{"type" => "food", "data" => %{"amount" => "full"}})

      assert Logs.update_entry(co, pet, entry, %{"visibility" => "private"}) ==
               {:error, :unauthorized}

      assert {:ok, updated} = Logs.update_entry(owner, pet, entry, %{"visibility" => "private"})
      assert updated.visibility == "private"
    end
  end

  describe "edit/delete authorization (ADR-0009)" do
    test "a co-caretaker cannot edit or delete another caretaker's entry", %{
      owner: owner,
      pet: pet
    } do
      other = user_fixture()
      grant_fixture(pet, owner, other, "co_caretaker")
      # Recorded by the owner, not by `other`.
      entry = log_entry_fixture(owner, pet, %{"type" => "food", "data" => %{"amount" => "full"}})

      assert Logs.update_entry(other, pet, entry, %{"note" => "changed"}) ==
               {:error, :unauthorized}

      assert Logs.delete_entry(other, pet, entry) == {:error, :unauthorized}
    end

    test "a caretaker may edit and delete their own entry", %{owner: owner, pet: pet} do
      co = user_fixture()
      grant_fixture(pet, owner, co, "co_caretaker")
      entry = log_entry_fixture(co, pet, %{"type" => "food", "data" => %{"amount" => "full"}})

      assert {:ok, _} = Logs.update_entry(co, pet, entry, %{"note" => "mine"})
      assert {:ok, _} = Logs.delete_entry(co, pet, entry)
    end

    test "a caretaker demoted to viewer may no longer delete what they recorded", %{
      owner: owner,
      pet: pet
    } do
      co = user_fixture()
      grant_fixture(pet, owner, co, "co_caretaker")
      entry = log_entry_fixture(co, pet, %{"type" => "food", "data" => %{"amount" => "full"}})

      # Demoting is the deliberate way to withdraw write rights while keeping read access;
      # `recorded_by_user_id` still points at them, which must not substitute for capability.
      {:ok, _} =
        Goodmao2.Pets.grant_access(owner, pet, %{"identifier" => co.email, "role" => "viewer"})

      assert Logs.update_entry(co, pet, entry, %{"note" => "changed"}) == {:error, :unauthorized}
      assert Logs.delete_entry(co, pet, entry) == {:error, :unauthorized}
    end

    # Every entry-taking function receives the pet and the entry separately, so nothing but an
    # explicit check ties the two together: the owner short-circuit would otherwise extend an
    # owner's rights on their own pet to any entry they can get a struct for.
    test "an entry from another pet is refused, even to that pet's owner", %{
      owner: owner,
      pet: pet
    } do
      stranger = user_fixture()
      their_pet = pet_fixture(stranger)

      {:ok, entry} =
        Logs.create_entry(owner, pet, %{
          "type" => "food",
          "data" => %{"amount" => "full"},
          "visibility" => "public"
        })

      assert Logs.update_entry(stranger, their_pet, entry, %{"note" => "x"}) ==
               {:error, :unauthorized}

      assert Logs.delete_entry(stranger, their_pet, entry) == {:error, :unauthorized}

      assert Logs.set_share_expiry(stranger, their_pet, entry, nil) == {:error, :unauthorized}
      assert Logs.list_revisions(stranger, their_pet, entry) == []
      refute Logs.can_edit?(stranger, their_pet, entry)

      reloaded = Goodmao2.Repo.get!(Goodmao2.Logs.LogEntry, entry.id)
      assert is_nil(reloaded.deleted_at) and is_nil(reloaded.note)
    end

    test "an edit cannot move an entry onto another pet's timeline", %{owner: owner, pet: pet} do
      co = user_fixture()
      grant_fixture(pet, owner, co, "co_caretaker")
      entry = log_entry_fixture(co, pet)
      victim_pet = pet_fixture(user_fixture())

      assert {:ok, updated} =
               Logs.update_entry(co, pet, entry, %{"note" => "moved?", "pet_id" => victim_pet.id})

      assert updated.pet_id == pet.id
      assert Goodmao2.Repo.get!(Goodmao2.Logs.LogEntry, entry.id).pet_id == pet.id
    end

    test "an owner may delete any entry, including a vet's vet_note", %{owner: owner, pet: pet} do
      vet = user_fixture()
      grant_fixture(pet, owner, vet, "vet")

      note =
        log_entry_fixture(vet, pet, %{"type" => "vet_note", "data" => %{"assessment" => "ok"}})

      # The owner cannot *edit* a vet_note (vet-only to write), but may delete it.
      assert Logs.update_entry(owner, pet, note, %{"note" => "no"}) == {:error, :unauthorized}
      assert {:ok, _} = Logs.delete_entry(owner, pet, note)
    end
  end

  describe "edit revisions (ADR-0009)" do
    test "a real edit snapshots the prior state and increments edit_count", %{
      owner: owner,
      pet: pet
    } do
      entry =
        log_entry_fixture(owner, pet, %{
          "type" => "food",
          "data" => %{"amount" => "full"},
          "note" => "before"
        })

      assert {:ok, updated} = Logs.update_entry(owner, pet, entry, %{"note" => "after"})
      assert updated.edit_count == 1
      assert updated.note == "after"

      assert [rev] = Logs.list_revisions(owner, pet, updated)
      assert rev.snapshot["note"] == "before"
      assert rev.snapshot["type"] == "food"
      assert rev.edited_by_user_id == owner.id
    end

    test "a no-op edit records nothing", %{owner: owner, pet: pet} do
      entry =
        log_entry_fixture(owner, pet, %{
          "type" => "food",
          "data" => %{"amount" => "full"},
          "note" => "same"
        })

      assert {:ok, same} = Logs.update_entry(owner, pet, entry, %{"note" => "same"})
      assert same.edit_count == 0
      assert Logs.list_revisions(owner, pet, same) == []
    end

    test "the tenth edit is refused and leaves the entry at nine", %{owner: owner, pet: pet} do
      entry = log_entry_fixture(owner, pet, %{"type" => "food", "data" => %{"amount" => "full"}})

      entry =
        Enum.reduce(1..Logs.max_edits(), entry, fn i, acc ->
          {:ok, next} = Logs.update_entry(owner, pet, acc, %{"note" => "edit #{i}"})
          next
        end)

      assert entry.edit_count == Logs.max_edits()

      assert Logs.update_entry(owner, pet, entry, %{"note" => "one too many"}) ==
               {:error, :edit_limit}

      assert length(Logs.list_revisions(owner, pet, entry)) == Logs.max_edits()
    end

    test "the type is immutable on edit", %{owner: owner, pet: pet} do
      entry = log_entry_fixture(owner, pet, %{"type" => "food", "data" => %{"amount" => "full"}})

      assert {:ok, updated} =
               Logs.update_entry(owner, pet, entry, %{"type" => "water", "note" => "still food"})

      assert updated.type == "food"
    end

    test "history follows the entry's read authorization (ADR-0009)", %{owner: owner, pet: pet} do
      viewer = user_fixture()
      grant_fixture(pet, owner, viewer, "viewer")

      {:ok, private} =
        Logs.create_entry(owner, pet, %{
          "type" => "food",
          "data" => %{"amount" => "full"},
          "visibility" => "private"
        })

      {:ok, private} = Logs.update_entry(owner, pet, private, %{"note" => "edited"})

      # The owner sees the history; a viewer who can't see the private entry can't see it.
      assert [_rev] = Logs.list_revisions(owner, pet, private)
      assert Logs.list_revisions(viewer, pet, private) == []
    end
  end

  # An expired or revoked grant is refused by `Pets.effective_access/2`, which `Logs` trusts
  # transitively. These pin the denial at *this* boundary so a future read path that resolves
  # its own role — or forgets the expiry half of the check — fails here rather than silently
  # serving a pet's health history to someone whose access was deliberately withdrawn.
  describe "ineffective grants (expired / revoked)" do
    setup %{owner: owner, pet: pet} do
      log_entry_fixture(owner, pet, %{"type" => "weight", "data" => %{"weight_grams" => "4200"}})

      %{expired: user_fixture(), revoked: user_fixture()}
    end

    test "an expired grant reads nothing and cannot write", ctx do
      %{owner: owner, pet: pet, expired: user} = ctx
      expired_grant_fixture(pet, owner, user)

      assert Logs.list_entries(user, pet) == []
      assert Logs.weight_series(user, pet) == []

      assert Logs.create_entry(user, pet, %{"type" => "food", "data" => %{"amount" => "full"}}) ==
               {:error, :unauthorized}
    end

    test "a revoked grant reads nothing and cannot write", ctx do
      %{owner: owner, pet: pet, revoked: user} = ctx
      revoked_grant_fixture(pet, owner, user)

      assert Logs.list_entries(user, pet) == []
      assert Logs.weight_series(user, pet) == []

      assert Logs.create_entry(user, pet, %{"type" => "food", "data" => %{"amount" => "full"}}) ==
               {:error, :unauthorized}
    end

    test "a stranger handed the pet struct directly still reads nothing", ctx do
      %{pet: pet} = ctx
      stranger = user_fixture()

      # Not reachable through the web layer, which resolves pets via `Pets.fetch_pet/3`.
      # Asserted anyway because the moduledoc promises this context is safe on its own, and
      # visibility filtering alone would hand a stranger every `limited` and `public` entry.
      assert Logs.list_entries(stranger, pet) == []
      assert Logs.weight_series(stranger, pet) == []
      assert Logs.shareable_entries(stranger, pet) == []
    end

    test "an entry stays readable to a still-effective grant", ctx do
      %{owner: owner, pet: pet} = ctx
      current = user_fixture()
      grant_fixture(pet, owner, current, "viewer")

      # The control: the assertions above must fail because the grant lapsed, not because
      # the fixtures never granted anything readable in the first place.
      assert [_entry] = Logs.list_entries(current, pet)
    end
  end

  describe "pubsub" do
    test "broadcasts on create", %{owner: owner, pet: pet} do
      Logs.subscribe(pet)

      {:ok, entry} =
        Logs.create_entry(owner, pet, %{"type" => "food", "data" => %{"amount" => "full"}})

      assert_receive {:entry_created, %{id: id}}
      assert id == entry.id
    end
  end

  describe "per-entry share links (ADR-0004)" do
    defp public_entry(owner, pet) do
      {:ok, entry} =
        Logs.create_entry(owner, pet, %{
          "type" => "food",
          "data" => %{"amount" => "full"},
          "visibility" => "public"
        })

      entry
    end

    test "setting an entry public mints a token; narrowing clears it", %{owner: owner, pet: pet} do
      entry = public_entry(owner, pet)
      assert is_binary(Logs.share_token(entry)) and byte_size(Logs.share_token(entry)) > 20

      {:ok, narrowed} = Logs.update_entry(owner, pet, entry, %{"visibility" => "limited"})
      assert Logs.share_token(narrowed) == nil
      assert narrowed.share_expires_at == nil
    end

    test "the token is never stored in the clear (a database dump holds no working link)", %{
      owner: owner,
      pet: pet
    } do
      entry = public_entry(owner, pet)
      token = Logs.share_token(entry)

      %{columns: columns, rows: [row]} =
        Goodmao2.Repo.query!("SELECT * FROM log_entries WHERE id = $1", [entry.id])

      stored = Enum.zip(columns, row) |> Map.new()

      refute Enum.any?(row, &(is_binary(&1) and String.contains?(&1, token)))
      assert stored["share_token_hash"] == :crypto.hash(:sha256, token)
      assert is_binary(stored["share_token_encrypted"])

      # Re-read from the database, the owner still gets the same link back.
      fresh = Goodmao2.Repo.get!(Goodmao2.Logs.LogEntry, entry.id)
      assert fresh.share_token == nil
      assert Logs.share_token(fresh) == token
      assert %{id: id} = Logs.fetch_entry_by_share_token(token)
      assert id == entry.id
    end

    test "a non-owner cannot mint a public link", %{owner: owner, pet: pet} do
      writer = user_fixture()
      grant_fixture(pet, owner, writer, "co_caretaker")

      assert {:error, :unauthorized} =
               Logs.create_entry(writer, pet, %{
                 "type" => "food",
                 "data" => %{"amount" => "full"},
                 "visibility" => "public"
               })
    end

    test "fetch_entry_by_share_token returns only a live, public, unexpired entry", %{
      owner: owner,
      pet: pet
    } do
      entry = public_entry(owner, pet)

      assert %{id: id} = Logs.fetch_entry_by_share_token(Logs.share_token(entry))
      assert id == entry.id

      # Wrong / malformed tokens are existence-hidden.
      assert Logs.fetch_entry_by_share_token("nope") == nil
      assert Logs.fetch_entry_by_share_token(nil) == nil

      # Narrowing revokes the link.
      {:ok, _} = Logs.update_entry(owner, pet, entry, %{"visibility" => "limited"})
      assert Logs.fetch_entry_by_share_token(Logs.share_token(entry)) == nil
    end

    test "an expired link stops resolving", %{owner: owner, pet: pet} do
      entry = public_entry(owner, pet)
      future = DateTime.utc_now() |> DateTime.add(3600, :second)

      {:ok, entry} = Logs.set_share_expiry(owner, pet, entry, future)
      assert %{} = Logs.fetch_entry_by_share_token(Logs.share_token(entry))

      # Force the stored expiry into the past and confirm it no longer resolves.
      past = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)
      Ecto.Changeset.change(entry, share_expires_at: past) |> Goodmao2.Repo.update!()
      assert Logs.fetch_entry_by_share_token(Logs.share_token(entry)) == nil
    end

    test "hiding the pet's history kills a live link", %{owner: owner, pet: pet} do
      entry = public_entry(owner, pet)
      {:ok, _} = Goodmao2.Pets.set_history_hidden(owner, pet, true)
      assert Logs.fetch_entry_by_share_token(Logs.share_token(entry)) == nil
    end

    test "set_share_expiry: owner-only, future-only, and only on a shared entry", %{
      owner: owner,
      pet: pet
    } do
      entry = public_entry(owner, pet)
      past = DateTime.utc_now() |> DateTime.add(-60, :second)
      assert {:error, :expiry_in_past} = Logs.set_share_expiry(owner, pet, entry, past)

      viewer = user_fixture()
      grant_fixture(pet, owner, viewer, "viewer")
      future = DateTime.utc_now() |> DateTime.add(3600, :second)
      assert {:error, :unauthorized} = Logs.set_share_expiry(viewer, pet, entry, future)

      {:ok, limited} =
        Logs.create_entry(owner, pet, %{"type" => "food", "data" => %{"amount" => "full"}})

      assert {:error, :not_shared} = Logs.set_share_expiry(owner, pet, limited, future)
    end
  end

  describe "writes check the row as it is now, not the caller's struct" do
    setup %{owner: owner, pet: pet} do
      co = user_fixture()
      grant_fixture(pet, owner, co, "co_caretaker")

      {:ok, logged} =
        Logs.create_entry(co, pet, %{"type" => "food", "data" => %{"amount" => "full"}})

      # Only the owner may widen; the co-caretaker stays the recorder. This struct — public,
      # one edit — is the copy every test below treats as stale.
      {:ok, entry} = Logs.update_entry(owner, pet, logged, %{"visibility" => "public"})

      %{co: co, entry: entry}
    end

    test "a non-owner cannot keep a visibility the owner has since narrowed",
         %{owner: owner, pet: pet, co: co, entry: stale} do
      {:ok, _} = Logs.update_entry(owner, pet, stale, %{"visibility" => "limited"})

      # The co-caretaker's struct still says "public", so the old check saw no change.
      assert Logs.update_entry(co, pet, stale, %{"visibility" => "public", "note" => "x"}) ==
               {:error, :unauthorized}

      fresh = Goodmao2.Repo.get!(Goodmao2.Logs.LogEntry, stale.id)
      assert fresh.visibility == "limited"
      assert is_nil(Logs.share_token(fresh))
    end

    test "an entry deleted meanwhile can be neither edited nor deleted again",
         %{owner: owner, pet: pet, co: co, entry: stale} do
      {:ok, deleted} = Logs.delete_entry(owner, pet, stale)

      assert Logs.update_entry(co, pet, stale, %{"note" => "too late"}) ==
               {:error, :unauthorized}

      assert Logs.delete_entry(owner, pet, stale) == {:error, :unauthorized}
      # Not re-stamped: the first deletion's time stands.
      assert Goodmao2.Repo.get!(Goodmao2.Logs.LogEntry, stale.id).deleted_at == deleted.deleted_at
    end

    test "a share expiry is refused once the owner has narrowed the entry",
         %{owner: owner, pet: pet, entry: stale} do
      {:ok, _} = Logs.update_entry(owner, pet, stale, %{"visibility" => "limited"})
      tomorrow = DateTime.utc_now() |> DateTime.add(1, :day)

      assert Logs.set_share_expiry(owner, pet, stale, tomorrow) == {:error, :not_shared}
    end

    test "the edit cap counts edits made through other copies of the entry",
         %{owner: owner, pet: pet, entry: stale} do
      # The setup's widening was edit 1; spend the rest through the same stale struct.
      for i <- 2..Logs.max_edits() do
        {:ok, _} = Logs.update_entry(owner, pet, stale, %{"note" => "edit #{i}"})
      end

      # The struct still says edit_count 1.
      assert Logs.update_entry(owner, pet, stale, %{"note" => "one more"}) ==
               {:error, :edit_limit}
    end
  end

  describe "numeric payload bounds" do
    # A number too large for a float is valid JSON and valid `jsonb`, but raises when a page
    # divides it, which would leave the pet's page unopenable for every caretaker.
    test "an out-of-range number is refused for every numeric field" do
      owner = Goodmao2.AccountsFixtures.regular_user_fixture()
      pet = Goodmao2.PetsFixtures.pet_fixture(owner)

      for {type, field, base} <- [
            {"weight", "weight_grams", %{}},
            {"vomit", "count", %{}},
            {"energy", "level", %{}},
            {"symptom", "severity", %{"symptom" => "Sneezing"}},
            {"food", "portion_grams", %{"amount" => "full"}},
            {"water", "volume_ml", %{"amount" => "low"}}
          ],
          bad <- [String.duplicate("9", 400), "1e300", "-1", 1_000_001] do
        attrs = %{"type" => type, "data" => Map.put(base, field, bad)}

        assert {:error, %Ecto.Changeset{errors: errors}} =
                 Goodmao2.Logs.create_entry(owner, pet, attrs)

        assert {message, _} = errors[:data]
        assert message == "#{field} is out of range"
      end
    end

    test "ordinary values, including the bounds, are still accepted" do
      owner = Goodmao2.AccountsFixtures.regular_user_fixture()
      pet = Goodmao2.PetsFixtures.pet_fixture(owner)

      for grams <- ["0", "4200", "4200.5", 1_000_000] do
        assert {:ok, _} =
                 Goodmao2.Logs.create_entry(owner, pet, %{
                   "type" => "weight",
                   "data" => %{"weight_grams" => grams}
                 })
      end
    end
  end

  describe "list_revisions/3 with a stale entry" do
    setup do
      owner = Goodmao2.AccountsFixtures.regular_user_fixture()
      viewer = Goodmao2.AccountsFixtures.regular_user_fixture()
      pet = Goodmao2.PetsFixtures.pet_fixture(owner)
      Goodmao2.PetsFixtures.grant_fixture(pet, owner, viewer, "viewer")

      attrs = %{"type" => "water", "data" => %{"amount" => "low"}, "visibility" => "limited"}
      {:ok, entry} = Goodmao2.Logs.create_entry(owner, pet, attrs)
      {:ok, stale} = Goodmao2.Logs.update_entry(owner, pet, entry, %{"note" => "edited"})
      assert [_] = Goodmao2.Logs.list_revisions(viewer, pet, stale)

      %{owner: owner, viewer: viewer, pet: pet, stale: stale}
    end

    test "narrowed to private since: hidden from a viewer", ctx do
      {:ok, _} =
        Goodmao2.Logs.update_entry(ctx.owner, ctx.pet, ctx.stale, %{"visibility" => "private"})

      assert Goodmao2.Logs.list_revisions(ctx.viewer, ctx.pet, ctx.stale) == []
    end

    test "deleted since: hidden from everyone", ctx do
      {:ok, _} = Goodmao2.Logs.delete_entry(ctx.owner, ctx.pet, ctx.stale)
      assert Goodmao2.Logs.list_revisions(ctx.owner, ctx.pet, ctx.stale) == []
    end
  end
end
