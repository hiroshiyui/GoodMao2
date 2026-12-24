defmodule Goodmao2.Logs do
  @moduledoc """
  The Logs context: structured log entries and the pet timeline.

  Reads and writes re-check pet-level authorization at this boundary, so the
  context is safe on its own:

    * **Grant required.** Every read first asks `Pets.can?(pet, user, :read)`. Passing a
      `%Pet{}` obtained outside `Pets.fetch_pet/3` is therefore safe — a caller with no
      effective grant (a stranger, or someone whose grant expired or was revoked) reads
      nothing, rather than everything that isn't `private`.
    * **Hidden history.** When the pet's history is hidden, the whole timeline is
      existence-hidden — reads return empty/`nil` and writes are refused, for every
      role (the owner un-hides via the pet edit form, not a log action). The flag is read
      from the database (`Pets.history_hidden?/1`), never from the passed `%Pet{}`, which
      may be a LiveView assign that predates the hide. See `Goodmao2.Pets.Pet` and ADR-0003.
    * **Entry belongs to the pet.** Functions taking both a `%Pet{}` and a `%LogEntry{}`
      refuse an entry from any other pet, so a capability on one pet never reaches another's
      entries; an edit cannot re-parent an entry either.
    * **Per-entry visibility.** A `private` entry is visible only to effective
      **owners** and the entry's **recorder**; `limited`/`public` are visible to any
      effective grant. See ADR-0004.
    * **Edit/delete scope.** An **owner** may edit or delete any entry; anyone else needs
      write capability for the type (`vet_note` stays vet-only) **and** must be the entry's
      recorder. Recorder alone is not enough — a caretaker demoted to `viewer` keeps
      `recorded_by_user_id` on everything they logged. See ADR-0009.

  Soft-deleted entries (`deleted_at` set) are hidden from all reads.
  """
  import Ecto.Query, warn: false
  alias Ecto.Multi
  alias Goodmao2.Repo
  alias Goodmao2.Accounts.User
  alias Goodmao2.Pets
  alias Goodmao2.Pets.Pet
  alias Goodmao2.Logs.{LogEntry, LogEntryRevision, ShareTokenVault}

  @topic_prefix "pet_timeline:"

  # A log entry may be edited at most nine times ("a cat's nine lives"); the tenth is
  # refused. Denormalized on `log_entries.edit_count` for an O(1) cap check (ADR-0009).
  @max_edits 9

  @doc "The maximum number of edits a single log entry may accrue (ADR-0009)."
  def max_edits, do: @max_edits

  @doc "The PubSub topic carrying a pet's live timeline events."
  def topic(%Pet{id: id}), do: topic(id)
  def topic(pet_id), do: @topic_prefix <> to_string(pet_id)

  @doc "Subscribe the caller to a pet's live timeline events."
  def subscribe(pet_or_id), do: Phoenix.PubSub.subscribe(Goodmao2.PubSub, topic(pet_or_id))

  @doc """
  Lists the pet's log entries the caller may read, newest first.

  Filters soft-deleted entries, `private` entries the caller can't see (ADR-0004),
  and returns `[]` when the pet's history is hidden (ADR-0003).

  Options:

    * `:type` — restrict to a single log type (string), or `nil`/`"all"` for all
    * `:limit` — cap the number of rows (default 200)
    * `:offset` — rows to skip, for paging (default 0; clamped to a non-negative range, so a
      crafted page number returns `[]` rather than raising in Postgres)
    * `:from` / `:to` — inclusive `DateTime` bounds on `occurred_at` (either optional);
      used by the calendar view to fetch just the visible month's entries
  """
  def list_entries(%User{} = user, %Pet{} = pet, opts \\ []) do
    if unreadable?(pet, user) do
      []
    else
      role = Pets.effective_role(pet, user)
      limit = Keyword.get(opts, :limit, 200)
      offset = opts |> Keyword.get(:offset, 0) |> clamp_offset()

      query =
        from e in LogEntry,
          where: e.pet_id == ^pet.id and is_nil(e.deleted_at),
          order_by: [desc: e.occurred_at, desc: e.id],
          limit: ^limit,
          offset: ^offset

      query
      |> filter_by_type(Keyword.get(opts, :type))
      |> filter_by_range(Keyword.get(opts, :from), Keyword.get(opts, :to))
      |> filter_by_visibility(role, user.id)
      |> preload(media_assets: ^media_preload_query())
      |> Repo.all()
    end
  end

  # Postgres raises on a negative OFFSET or one past bigint, and paging offsets derive from
  # client-supplied page numbers. Clamp them far past any real timeline instead.
  @max_offset 10_000_000
  defp clamp_offset(offset) when is_integer(offset), do: offset |> max(0) |> min(@max_offset)

  # Non-deleted media of an entry, id-ordered, for rendering life-log photos/videos inline.
  defp media_preload_query do
    from m in Goodmao2.Media.MediaAsset, where: is_nil(m.deleted_at), order_by: m.id
  end

  @doc """
  The pet's weight measurements the caller may read, **oldest-first**, as
  `%{at: DateTime, grams: number}`.

  Powers the weight-trend chart. Applies the same hidden-history (ADR-0003) and per-entry
  visibility (ADR-0004) rules as `list_entries/3`; entries whose payload lacks a numeric
  `weight_grams` are skipped. `:limit` caps the number of points (default 200).
  """
  def weight_series(%User{} = user, %Pet{} = pet, opts \\ []) do
    if unreadable?(pet, user) do
      []
    else
      role = Pets.effective_role(pet, user)
      limit = Keyword.get(opts, :limit, 200)

      query =
        from e in LogEntry,
          where: e.pet_id == ^pet.id and e.type == "weight" and is_nil(e.deleted_at),
          # Newest `limit` readings, so a long history drops its oldest points rather than
          # today's; reversed below to the oldest-first order the chart expects.
          order_by: [desc: e.occurred_at, desc: e.id],
          limit: ^limit

      query
      |> filter_by_visibility(role, user.id)
      |> Repo.all()
      |> Enum.reverse()
      |> Enum.flat_map(fn entry ->
        case entry.data["weight_grams"] do
          grams when is_number(grams) -> [%{at: entry.occurred_at, grams: grams}]
          _ -> []
        end
      end)
    end
  end

  @doc """
  Lists the pet's **shareable** entries in a range, oldest-first — for report snapshots.

  Unlike `list_entries/3`, this **excludes every `private` entry regardless of the caller's
  role** (even an owner's own): a report may be handed to a vet or opened through an
  anonymous share link, so it must never freeze in an entry that ADR-0004 keeps private.
  Honors hidden-history (returns `[]`). Same `:type` / `:from` / `:to` / `:limit` options.
  """
  def shareable_entries(%User{} = user, %Pet{} = pet, opts \\ []) do
    if unreadable?(pet, user) do
      []
    else
      limit = Keyword.get(opts, :limit, 1000)
      offset = opts |> Keyword.get(:offset, 0) |> clamp_offset()

      query =
        from e in LogEntry,
          where: e.pet_id == ^pet.id and is_nil(e.deleted_at),
          where: e.visibility != "private",
          order_by: [asc: e.occurred_at, asc: e.id],
          limit: ^limit,
          offset: ^offset

      query
      |> filter_by_type(Keyword.get(opts, :type))
      |> filter_by_range(Keyword.get(opts, :from), Keyword.get(opts, :to))
      |> preload(media_assets: ^media_preload_query())
      |> Repo.all()
    end
  end

  defp filter_by_range(query, nil, nil), do: query

  defp filter_by_range(query, %DateTime{} = from, nil),
    do: from(e in query, where: e.occurred_at >= ^from)

  defp filter_by_range(query, nil, %DateTime{} = to),
    do: from(e in query, where: e.occurred_at <= ^to)

  defp filter_by_range(query, %DateTime{} = from, %DateTime{} = to),
    do: from(e in query, where: e.occurred_at >= ^from and e.occurred_at <= ^to)

  defp filter_by_type(query, type) when is_binary(type) and type != "all",
    do: from(e in query, where: e.type == ^type)

  defp filter_by_type(query, _type), do: query

  # The gate every read shares: hidden history existence-hides the whole timeline, and a
  # caller with no effective grant reads nothing at all.
  #
  # The `:read` half is not redundant with `filter_by_visibility/3`. That only strips
  # `private` entries, so a `nil` role — a stranger, or someone whose grant expired or was
  # revoked — would still receive every `limited` and `public` entry. Callers happen to
  # resolve their pet through `Pets.fetch_pet/3` first, which would refuse them, but a
  # context that promises to be "safe on its own" cannot rely on that: the next caller to
  # pass a `Repo.get(Pet, id)` result would leak a pet's health history.
  defp unreadable?(%Pet{} = pet, %User{} = user) do
    not Pets.can?(pet, user, :read) or Pets.history_hidden?(pet)
  end

  # Owners see every entry; everyone else is denied `private` entries they didn't record.
  # This narrows what a *reader* sees — `unreadable?/2` above decides whether they read at all.
  defp filter_by_visibility(query, "owner", _user_id), do: query

  defp filter_by_visibility(query, _role, user_id),
    do: from(e in query, where: e.visibility != "private" or e.recorded_by_user_id == ^user_id)

  @doc """
  Fetches a single live entry the caller may read, or `nil`.

  Returns `nil` for a soft-deleted entry, a `private` entry the caller can't see, or
  any entry when the pet's history is hidden.
  """
  def get_entry(%User{} = user, %Pet{} = pet, id) do
    # A malformed id identifies no entry, so it resolves to the same `nil` as a missing one
    # rather than crashing the caller with an Ecto cast error (see `Goodmao2.ID`).
    with false <- unreadable?(pet, user),
         {:ok, id} <- Goodmao2.ID.normalize(id) do
      role = Pets.effective_role(pet, user)

      entry =
        Repo.one(
          from e in LogEntry,
            where: e.id == ^id and e.pet_id == ^pet.id and is_nil(e.deleted_at),
            preload: [media_assets: ^media_preload_query()]
        )

      if entry && can_view_entry?(entry, user.id, role), do: entry, else: nil
    else
      _ -> nil
    end
  end

  @doc """
  Loads a live (non-deleted) entry by id with **no authorization**, or `nil`.

  Internal use only — the notification fan-out worker needs the raw entry (its
  `visibility` and `recorded_by_user_id`) to decide who may be notified. Not a
  caller-facing read; user-facing reads go through `get_entry/3`.
  """
  def get_entry_for_fanout(id) do
    Repo.one(from e in LogEntry, where: e.id == ^id and is_nil(e.deleted_at))
  end

  @doc """
  Returns `true` if a caller with `role` and `user_id` may read `entry`.

  Encodes the ADR-0004 rule: a `private` entry is visible only to owners and its
  recorder; all other scopes are visible to any effective grant. Exposed so the live
  timeline (`PetLive.Show`) can apply the same filter to PubSub-pushed entries.
  """
  def can_view_entry?(%LogEntry{visibility: "private"} = entry, user_id, role),
    do: role == "owner" or entry.recorded_by_user_id == user_id

  def can_view_entry?(%LogEntry{}, _user_id, _role), do: true

  @doc """
  Resolves a raw per-entry share token to its live, still-shareable entry, or `nil` (ADR-0004).

  This is the **sole anonymous read path** — it takes no user and never touches the grant-gated
  timeline. The only gates are the token itself and that the entry is still shareable:
  `visibility == "public"`, not soft-deleted, an absent-or-unexpired `share_expires_at`, and the
  pet's history not hidden (a hidden pet kills its live links). A bad, narrowed, expired, or
  history-hidden token all return `nil` — existence-hidden, exactly like the report token path.
  Preloads the pet and non-deleted media for the shared view.
  """
  def fetch_entry_by_share_token(token) when is_binary(token) and token != "" do
    now = DateTime.utc_now()

    query =
      from e in LogEntry,
        join: p in assoc(e, :pet),
        where: e.share_token_hash == ^ShareTokenVault.hash(token),
        where: e.visibility == "public" and is_nil(e.deleted_at),
        where: is_nil(e.share_expires_at) or e.share_expires_at > ^now,
        where: not p.history_hidden

    case Repo.one(query) do
      nil -> nil
      entry -> Repo.preload(entry, [:pet, media_assets: media_preload_query()])
    end
  end

  def fetch_entry_by_share_token(_), do: nil

  @doc "A blank changeset for the given log type."
  def change_entry(%LogEntry{} = entry \\ %LogEntry{}, attrs \\ %{}) do
    LogEntry.changeset(entry, attrs)
  end

  @doc """
  Creates a log entry for a pet on the caller's behalf.

  Requires the caller to hold `:write` on the pet (vet-note authoring additionally
  requires the vet role) and the pet's history not to be hidden. Broadcasts the new
  entry on the pet's timeline topic.
  """
  def create_entry(%User{} = user, %Pet{} = pet, attrs) do
    role = Pets.effective_role(pet, user)
    attrs = attrs |> stringify() |> Map.put("pet_id", pet.id)
    base = %LogEntry{recorded_by_user_id: user.id}

    with :ok <- ensure_visible(pet),
         :ok <- authorize_write(role, attrs["type"]),
         :ok <- authorize_public_creation(role, attrs) do
      result =
        base
        |> LogEntry.changeset(attrs)
        |> put_share_token()
        |> Repo.insert()

      case result do
        {:ok, entry} ->
          entry = Repo.preload(entry, media_assets: media_preload_query())
          broadcast(pet, {:entry_created, entry})
          Goodmao2.Notifications.enqueue_log_fanout(pet.id, entry.id)
          {:ok, entry}

        error ->
          error
      end
    end
  end

  @doc """
  Edits a live entry, recording an immutable revision of its prior state (ADR-0009).

  Requires write capability for the type, that the caller is the entry's recorder or
  an owner, and that the pet's history is not hidden. Only owners may change `visibility`;
  the `type` is immutable on edit.

  A **real** change snapshots the entry's prior state into `log_entry_revisions` and bumps
  `edit_count`, in one transaction. A **no-op** edit records nothing and returns `{:ok,
  entry}` unchanged. The **tenth** edit is refused with `{:error, :edit_limit}`. Broadcasts
  the updated entry.
  """
  def update_entry(%User{} = user, %Pet{} = pet, %LogEntry{} = entry, attrs) do
    role = Pets.effective_role(pet, user)
    # The type is immutable on edit — a food entry stays a food entry (ADR-0009) — and so is
    # the pet: `LogEntry.changeset/2` casts `pet_id` for creation, so an edit must not carry one.
    attrs = attrs |> stringify() |> Map.drop(["type", "pet_id"])

    with :ok <- ensure_entry_of(pet, entry),
         :ok <- ensure_visible(pet),
         {:ok, {:edited, updated}} <-
           with_locked_entry(entry, &edit_locked(&1, pet, user, role, attrs)) do
      broadcast(pet, {:entry_updated, updated})
      {:ok, updated}
    else
      {:ok, {:unchanged, current}} -> {:ok, current}
      {:error, _} = error -> error
    end
  end

  # Every check runs against the row as it is *now*, locked: the caller's struct may predate a
  # deletion, a visibility change by the owner, or a concurrent edit. Trusting it let an edit
  # land on a deleted entry, two edits both pass the edit cap, and a non-owner "keep" a
  # visibility the owner had since narrowed — re-widening it and minting a share link.
  defp edit_locked(entry, pet, user, role, attrs) do
    with :ok <- authorize_write(role, entry.type),
         :ok <- authorize_modify(role, user, entry),
         :ok <- authorize_visibility_change(role, entry, attrs) do
      changeset = entry |> LogEntry.changeset(attrs) |> put_share_token()

      cond do
        not changeset.valid? -> {:error, %{changeset | action: :update}}
        unchanged?(entry, changeset) -> {:ok, {:unchanged, with_media(entry)}}
        entry.edit_count >= @max_edits -> {:error, :edit_limit}
        true -> commit_edit(pet, user, entry, changeset)
      end
    end
  end

  # Runs `fun` on a fresh, row-locked, *live* copy of `entry` inside a transaction. A row that
  # has since been deleted is refused like any other write the caller may not make.
  defp with_locked_entry(%LogEntry{id: id}, fun) do
    Repo.transact(fn ->
      case Repo.one(
             from e in LogEntry, where: e.id == ^id and is_nil(e.deleted_at), lock: "FOR UPDATE"
           ) do
        nil -> {:error, :unauthorized}
        %LogEntry{} = fresh -> fun.(fresh)
      end
    end)
  end

  defp with_media(entry), do: Repo.preload(entry, media_assets: media_preload_query())

  # A real change is one that alters any snapshotted field; the re-sanitized `data` map can
  # differ by identity without differing by value, so compare applied snapshots, not `changes`.
  defp unchanged?(entry, changeset) do
    snapshot(Ecto.Changeset.apply_changes(changeset)) == snapshot(entry)
  end

  # The immutable point-in-time copy stored in a revision (and used for no-op detection).
  # Deliberately excludes the share token — a snapshot must never duplicate a secret.
  defp snapshot(%LogEntry{} = entry) do
    %{
      "type" => entry.type,
      "data" => entry.data || %{},
      "note" => entry.note,
      "occurred_at" => entry.occurred_at && DateTime.to_iso8601(entry.occurred_at),
      "visibility" => entry.visibility
    }
  end

  defp commit_edit(pet, user, entry, changeset) do
    revision = %LogEntryRevision{
      log_entry_id: entry.id,
      pet_id: pet.id,
      edited_by_user_id: user.id,
      snapshot: snapshot(entry)
    }

    changeset = Ecto.Changeset.put_change(changeset, :edit_count, entry.edit_count + 1)

    # Runs inside `with_locked_entry/2`'s transaction; the caller broadcasts after the commit,
    # so a subscriber re-reading the entry sees the edit rather than the row before it.
    Multi.new()
    |> Multi.insert(:revision, revision)
    |> Multi.update(:entry, changeset)
    |> Repo.transaction()
    |> case do
      {:ok, %{entry: updated}} ->
        {:ok, {:edited, with_media(updated)}}

      {:error, :entry, %Ecto.Changeset{} = changeset, _changes} ->
        {:error, changeset}

      # The `:revision` step can fail too (a constraint, a snapshot that won't serialize).
      # Matching only `:entry` turned that into a CaseClauseError — a 500 in place of a
      # recoverable error the caller already knows how to render.
      {:error, _step, reason, _changes} ->
        {:error, reason}
    end
  end

  @doc """
  Sets or clears a public entry's optional share-link expiry (ADR-0004).

  Owner-only, and only meaningful once the entry is `public` (i.e. it has a share token).
  `expires_at` must be in the future, or `nil` to clear the expiry (the link then lives as long
  as the entry stays public). Returns `{:ok, entry}` or `{:error, :unauthorized | :not_shared |
  :expiry_in_past}`. Broadcasts the updated entry.
  """
  def set_share_expiry(%User{} = user, %Pet{} = pet, %LogEntry{} = entry, expires_at) do
    role = Pets.effective_role(pet, user)

    with :ok <- ensure_entry_of(pet, entry),
         :ok <- ensure_visible(pet),
         :ok <- authorize_owner(role),
         :ok <- validate_future_or_nil(expires_at),
         # Shared-ness is read from the locked row: the struct may predate a narrowing.
         {:ok, updated} <-
           with_locked_entry(entry, fn fresh ->
             with :ok <- ensure_shared(fresh) do
               fresh
               |> Ecto.Changeset.change(
                 share_expires_at: expires_at && DateTime.truncate(expires_at, :second)
               )
               |> Repo.update()
             end
           end) do
      updated = with_media(updated)
      broadcast(pet, {:entry_updated, updated})
      {:ok, updated}
    end
  end

  @doc """
  Lists an entry's revision snapshots, **newest first**, if the caller may read the entry.

  History follows the entry (ADR-0009): the same read authorization as the entry itself —
  any effective grant, plus the private-entry rule and hidden-history existence-hiding.
  Returns `[]` when the caller can't read the entry — decided on the entry as it is now, since
  the caller's struct may predate a narrowing or a deletion.
  """
  def list_revisions(%User{} = user, %Pet{} = pet, %LogEntry{id: id}) do
    case get_entry(user, pet, id) do
      nil ->
        []

      %LogEntry{} ->
        Repo.all(
          from r in LogEntryRevision,
            where: r.log_entry_id == ^id,
            order_by: [desc: r.inserted_at, desc: r.id]
        )
    end
  end

  @doc """
  Returns `true` if the caller may edit `entry` — write capability for its type, recorder
  or owner, and the pet's history not hidden. Mirrors the `update_entry/4` gate so the UI
  can show/hide the edit affordance without attempting a write.
  """
  def can_edit?(%User{} = user, %Pet{} = pet, %LogEntry{} = entry) do
    role = Pets.effective_role(pet, user)

    with :ok <- ensure_entry_of(pet, entry),
         :ok <- ensure_visible(pet),
         :ok <- authorize_write(role, entry.type),
         :ok <- authorize_modify(role, user, entry) do
      true
    else
      _ -> false
    end
  end

  @doc """
  Soft-deletes an entry (stamps `deleted_at`).

  An owner may delete any entry; anyone else needs write capability for the entry's type
  *and* must be its recorder. Refused when the pet's history is hidden.
  """
  def delete_entry(%User{} = user, %Pet{} = pet, %LogEntry{} = entry) do
    role = Pets.effective_role(pet, user)

    with :ok <- ensure_entry_of(pet, entry),
         :ok <- ensure_visible(pet),
         # Checked against the locked live row, so an already-deleted entry is not stamped (and
         # broadcast) a second time, and the recorder/type come from the row, not the struct.
         {:ok, deleted} <-
           with_locked_entry(entry, fn fresh ->
             with :ok <- authorize_delete(role, user, fresh) do
               fresh
               |> Ecto.Changeset.change(
                 deleted_at: DateTime.utc_now() |> DateTime.truncate(:second)
               )
               |> Repo.update()
             end
           end) do
      broadcast(pet, {:entry_deleted, deleted})
      {:ok, deleted}
    end
  end

  # Hidden history existence-hides the whole timeline (reads *and* writes), for every role.
  # Read fresh: the passed struct may predate the owner hiding it.
  defp ensure_visible(%Pet{} = pet) do
    if Pets.history_hidden?(pet), do: {:error, :unauthorized}, else: :ok
  end

  # The pet authorizes the caller; this ties the entry to that same pet. Without it the owner
  # short-circuit in `authorize_modify/3` would extend to any entry a caller holds a struct for.
  defp ensure_entry_of(%Pet{id: pet_id}, %LogEntry{pet_id: pet_id}), do: :ok
  defp ensure_entry_of(_pet, _entry), do: {:error, :unauthorized}

  defp authorize_write(role, type) do
    cond do
      role not in ["owner", "co_caretaker", "vet"] -> {:error, :unauthorized}
      # Only vets may author authoritative vet notes.
      type == "vet_note" and role != "vet" -> {:error, :unauthorized}
      true -> :ok
    end
  end

  # Owners may modify any entry; any other effective grant only what it recorded.
  defp authorize_modify("owner", _user, _entry), do: :ok

  defp authorize_modify(role, %User{id: user_id}, %LogEntry{recorded_by_user_id: recorder})
       when not is_nil(role) and user_id == recorder,
       do: :ok

  defp authorize_modify(_role, _user, _entry), do: {:error, :unauthorized}

  # Deleting is a write, so it needs the same capability `update_entry/4` demands — being the
  # recorder is not enough. A `co_caretaker` demoted to `viewer` keeps `recorded_by_user_id`
  # on everything they logged, and without the capability check that stale attribution alone
  # would let them erase it. An owner short-circuits because `authorize_write/2` reserves
  # `vet_note` for vets, and an owner must still be able to delete one from their pet.
  defp authorize_delete("owner", _user, _entry), do: :ok

  defp authorize_delete(role, user, entry) do
    with :ok <- authorize_write(role, entry.type) do
      authorize_modify(role, user, entry)
    end
  end

  defp authorize_visibility_change(role, entry, attrs) do
    new_visibility = attrs["visibility"]

    if new_visibility && new_visibility != entry.visibility && role != "owner" do
      {:error, :unauthorized}
    else
      :ok
    end
  end

  defp authorize_owner("owner"), do: :ok
  defp authorize_owner(_role), do: {:error, :unauthorized}

  # A recorder may keep their own new entry `private`, but only an owner may create a `public`
  # one — publishing/minting a share link is an owner act (ADR-0004). Narrowing/changing an
  # existing entry's visibility stays owner-only via `authorize_visibility_change/3`.
  defp authorize_public_creation(role, attrs) do
    if attrs["visibility"] == "public" and role != "owner",
      do: {:error, :unauthorized},
      else: :ok
  end

  defp ensure_shared(%LogEntry{share_token_hash: nil}), do: {:error, :not_shared}
  defp ensure_shared(%LogEntry{}), do: :ok

  defp validate_future_or_nil(nil), do: :ok

  defp validate_future_or_nil(%DateTime{} = dt) do
    if DateTime.after?(dt, DateTime.utc_now()), do: :ok, else: {:error, :expiry_in_past}
  end

  @doc """
  Keeps the share token in lockstep with the entry's visibility (ADR-0004): a `public` entry
  gets an unguessable URL-safe token minted once (kept on later public re-saves); any narrower
  scope clears the token and its expiry. The token is never user-castable — only set here, so
  every entry-writing path (the timeline and the media log) funnels its changeset through this.
  """
  def put_share_token(changeset) do
    case Ecto.Changeset.get_field(changeset, :visibility) do
      "public" ->
        if changeset.data.share_token_hash,
          do: changeset,
          else: mint_share_token(changeset, generate_share_token())

      _narrower ->
        changeset
        |> Ecto.Changeset.put_change(:share_token, nil)
        |> Ecto.Changeset.put_change(:share_token_hash, nil)
        |> Ecto.Changeset.put_change(:share_token_encrypted, nil)
        |> Ecto.Changeset.put_change(:share_expires_at, nil)
    end
  end

  # Stored as its hash (the lookup) and encrypted (the owner's copy), never in the clear.
  defp mint_share_token(changeset, token) do
    changeset
    |> Ecto.Changeset.put_change(:share_token, token)
    |> Ecto.Changeset.put_change(:share_token_hash, ShareTokenVault.hash(token))
    |> Ecto.Changeset.put_change(:share_token_encrypted, ShareTokenVault.encrypt(token))
  end

  @doc """
  The raw share token of a `public` entry, for its owner's share URL, or `nil`.

  Decrypted from `share_token_encrypted` (a freshly minted token is already on the struct).
  `nil` too when it cannot be decrypted — `SECRET_KEY_BASE` was rotated — though the link
  itself still resolves, being looked up by hash. Callers gate this to the owner.
  """
  def share_token(%LogEntry{share_token: token}) when is_binary(token), do: token

  def share_token(%LogEntry{share_token_encrypted: blob}) when is_binary(blob) do
    case ShareTokenVault.decrypt(blob) do
      {:ok, token} -> token
      :error -> nil
    end
  end

  def share_token(%LogEntry{}), do: nil

  defp generate_share_token do
    Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  end

  defp broadcast(pet, message) do
    Phoenix.PubSub.broadcast(Goodmao2.PubSub, topic(pet), message)
  end

  # Accepts either string- or atom-keyed attrs from forms / callers.
  defp stringify(attrs) do
    Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
  end
end
