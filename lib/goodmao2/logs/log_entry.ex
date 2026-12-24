defmodule Goodmao2.Logs.LogEntry do
  @moduledoc """
  A structured daily log entry — the clinical unit of the timeline.

  One table holds every entry; `type` is the discriminator and the strongly-typed
  structured payload lives in the `data` `jsonb` map. This keeps clinical queries
  first-class ("weight trend", "vomiting this week") while staying a single table,
  and lets species-specific extras ride along without a migration per species.

  Free-text `note` sits *alongside* the structured fields, never instead of them.
  Entries are soft-deleted via `deleted_at`.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @types ~w(food water bathroom vomit weight energy medication symptom vet_note life)
  @visibilities ~w(private limited public)

  # Types any caretaker can author from the pet page's QuickLog. A `life` entry's caption is
  # the base `note`; photos/videos attach as `media_assets` (ADR-0005).
  # `vet_note` is excluded here: it is vet-only, offered only through the role-gated path
  # in `quicklog_types/1`.
  @quicklog_types ~w(food water bathroom vomit weight energy medication symptom life)

  def types, do: @types
  def quicklog_types, do: @quicklog_types
  def visibilities, do: @visibilities

  @doc """
  QuickLog types offered to a caretaker in the given effective role.

  A `vet` additionally gets the vet-only `vet_note`; every other role gets the shared
  caretaker set. This only gates the *UI affordance* — `Logs.create_entry/3` independently
  re-checks that `vet_note` is authored by a vet (ADR-0009), so the two guards are defence
  in depth.
  """
  def quicklog_types("vet"), do: @quicklog_types ++ ["vet_note"]
  def quicklog_types(_role), do: @quicklog_types

  schema "log_entries" do
    field :recorded_by_user_id, :id
    field :type, :string
    field :occurred_at, :utc_datetime
    field :note, :string
    field :visibility, :string, default: "limited"
    field :data, :map, default: %{}
    field :deleted_at, :utc_datetime

    # Denormalized 0–9 count of real edits made to this entry (ADR-0009). Incremented by
    # the context on each snapshotted edit; not user-castable.
    field :edit_count, :integer, default: 0

    # Per-entry anonymous share link (ADR-0004), minted when an owner sets `visibility` to
    # `public` and cleared when narrowed; `share_expires_at` is an optional expiry. The token is
    # never stored in the clear: `share_token_hash` is what the anonymous read path looks up and
    # `share_token_encrypted` is decrypted only for the owner's copy button
    # (`Logs.ShareTokenVault`). `share_token` (virtual) carries a freshly minted token on the
    # struct the write returns. All managed by the context, never user-castable.
    field :share_token, :string, virtual: true, redact: true
    field :share_token_hash, :binary, redact: true
    field :share_token_encrypted, :binary, redact: true
    field :share_expires_at, :utc_datetime

    belongs_to :pet, Goodmao2.Pets.Pet
    has_many :revisions, Goodmao2.Logs.LogEntryRevision
    has_many :media_assets, Goodmao2.Media.MediaAsset

    timestamps(type: :utc_datetime)
  end

  @doc """
  Changeset for creating or editing a log entry.

  Validates the common fields, refuses a future `occurred_at`, and dispatches to
  a per-type payload validation so each subtype's structured fields are enforced.
  """
  def changeset(entry, attrs) do
    entry
    |> cast(attrs, [:pet_id, :type, :occurred_at, :note, :visibility, :data])
    |> put_default_occurred_at()
    |> validate_required([:pet_id, :type, :occurred_at])
    |> validate_inclusion(:type, @types)
    |> validate_inclusion(:visibility, @visibilities)
    |> validate_length(:note, max: 2000)
    |> validate_not_future(:occurred_at)
    |> validate_data()
    |> validate_life_note()
  end

  # A daily-life log carries no clinical fields — its content is the caption (the base
  # `note`), so a life entry without one would be empty. The note stays required even though
  # media can now attach, because purification is async: a media-only entry would render as
  # a blank row until the worker finished, and as a permanently blank row if it failed.
  # Media-only life logs are tracked in roadmap §3. (Other types may leave `note` blank
  # alongside their structured data.)
  defp validate_life_note(changeset) do
    if get_field(changeset, :type) == "life" do
      validate_required(changeset, [:note])
    else
      changeset
    end
  end

  defp put_default_occurred_at(changeset) do
    if get_field(changeset, :occurred_at) do
      changeset
    else
      put_change(changeset, :occurred_at, DateTime.utc_now() |> DateTime.truncate(:second))
    end
  end

  # Allow a small clock-skew grace so a client a few minutes ahead of the server isn't rejected.
  @future_skew_seconds 300

  defp validate_not_future(changeset, field) do
    case get_field(changeset, field) do
      %DateTime{} = dt ->
        cutoff = DateTime.add(DateTime.utc_now(), @future_skew_seconds, :second)

        if DateTime.after?(dt, cutoff),
          do: add_error(changeset, field, "cannot be in the future"),
          else: changeset

      _ ->
        changeset
    end
  end

  # --- Per-type structured payload validation -------------------------------
  #
  # Each spec is {required_enums, required_strings, optional}. Enum fields must be
  # one of the allowed values; required strings must be present; everything is
  # coerced through the sanitized data map so unknown keys are dropped.

  @specs %{
    "food" => %{
      enums: %{"amount" => ~w(full partial refused)},
      required: ["amount"],
      strings: ["food_type"],
      numbers: ["portion_grams"]
    },
    "water" => %{
      enums: %{"amount" => ~w(normal low high)},
      required: ["amount"],
      strings: [],
      numbers: ["volume_ml"]
    },
    "bathroom" => %{
      enums: %{"kind" => ~w(urine stool)},
      required: ["kind"],
      strings: ["consistency"],
      booleans: ["has_blood", "straining"]
    },
    "vomit" => %{
      required: ["count"],
      numbers: ["count"],
      strings: ["contents"]
    },
    "weight" => %{
      required: ["weight_grams"],
      numbers: ["weight_grams"]
    },
    "energy" => %{
      required: ["level"],
      numbers: ["level"],
      strings: ["mood"]
    },
    "medication" => %{
      required: ["medication_name", "dose"],
      strings: ["medication_name", "dose"]
    },
    "symptom" => %{
      required: ["symptom", "severity"],
      strings: ["symptom"],
      numbers: ["severity"]
    },
    "vet_note" => %{
      required: ["assessment"],
      strings: ["assessment", "recommendation"]
    },
    "life" => %{}
  }

  def spec(type), do: Map.get(@specs, type, %{})

  defp validate_data(changeset) do
    type = get_field(changeset, :type)
    data = get_field(changeset, :data) || %{}
    spec = Map.get(@specs, type)

    cond do
      changeset.errors[:type] != nil ->
        changeset

      is_nil(spec) ->
        changeset

      true ->
        {clean, errors} = sanitize(data, spec)

        changeset = put_change(changeset, :data, clean)

        Enum.reduce(errors, changeset, fn {key, msg}, cs ->
          # The field travels as metadata, so the message stays a fixed, translatable msgid
          # (`errors.pot`); the web layer labels it (`Helpers.changeset_error_message/1`).
          add_error(cs, :data, msg, field: key)
        end)
    end
  end

  # Every numeric field shares one range, far past any real reading (1 000 kg in grams). It is a
  # safety bound, not a clinical one: JSON and `jsonb` hold numbers no float can, and a stored one
  # raises wherever a page divides it — so one caretaker's entry would leave the pet's page
  # unopenable for all of them.
  @number_range 0..1_000_000

  defp sanitize(data, spec) do
    enums = Map.get(spec, :enums, %{})
    strings = Map.get(spec, :strings, [])
    numbers = Map.get(spec, :numbers, [])
    booleans = Map.get(spec, :booleans, [])
    required = Map.get(spec, :required, [])

    {clean, errors} =
      Enum.reduce(enums, {%{}, []}, fn {key, allowed}, {acc, errs} ->
        case blank_to_nil(data[key]) do
          nil ->
            {acc, errs}

          val ->
            if val in allowed,
              do: {Map.put(acc, key, val), errs},
              else: {acc, [{key, "is invalid"} | errs]}
        end
      end)

    {clean, errors} =
      Enum.reduce(strings, {clean, errors}, fn key, {acc, errs} ->
        case blank_to_nil(data[key]) do
          nil -> {acc, errs}
          val when is_binary(val) -> {Map.put(acc, key, String.slice(val, 0, 200)), errs}
          val when is_number(val) -> {Map.put(acc, key, to_string(val)), errs}
          # A list (`food_type[]=…`) or map is no text field's value: `to_string/1` would join
          # a list of any length past the 200-character cap above.
          _val -> {acc, [{key, "is invalid"} | errs]}
        end
      end)

    {clean, errors} =
      Enum.reduce(numbers, {clean, errors}, fn key, {acc, errs} ->
        case coerce_number(data[key]) do
          :blank ->
            {acc, errs}

          {:ok, num} when num < @number_range.first or num > @number_range.last ->
            {acc, [{key, "is out of range"} | errs]}

          {:ok, num} ->
            {Map.put(acc, key, num), errs}

          :error ->
            {acc, [{key, "must be a number"} | errs]}
        end
      end)

    {clean, errors} =
      Enum.reduce(booleans, {clean, errors}, fn key, {acc, errs} ->
        {Map.put(acc, key, truthy?(data[key])), errs}
      end)

    errors =
      Enum.reduce(required, errors, fn key, errs ->
        # A value refused above was given, so it is not also missing.
        refused? = List.keymember?(errs, key, 0)

        if Map.get(clean, key) in [nil, ""] and not refused?,
          do: [{key, "is required"} | errs],
          else: errs
      end)

    {clean, errors}
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(v), do: v

  defp coerce_number(nil), do: :blank
  defp coerce_number(""), do: :blank
  defp coerce_number(n) when is_number(n), do: {:ok, n}

  defp coerce_number(s) when is_binary(s) do
    case Integer.parse(s) do
      {int, ""} ->
        {:ok, int}

      _ ->
        case Float.parse(s) do
          {float, ""} -> {:ok, float}
          _ -> :error
        end
    end
  end

  defp coerce_number(_), do: :error

  defp truthy?(v), do: v in [true, "true", "on", "1", 1]
end
