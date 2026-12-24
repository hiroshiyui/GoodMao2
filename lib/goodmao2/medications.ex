defmodule Goodmao2.Medications do
  @moduledoc """
  The Medications context: recurring medication **schedules**, their durable **dose** slots, and
  the "did anyone give the pill?" coordination (ADR-0019).

  Authorization is resource-based, delegated to `Pets` (ADR-0014): reading a pet's schedules/doses
  needs `:read`; creating/editing a schedule and marking a dose given/skipped need `:write` (owner,
  co-caretaker, vet); deleting a schedule needs `:manage` (owner). Inaccessible pets are
  existence-hidden.

  **Hidden history (ADR-0003) hides medications too.** Schedules and the given/skipped record are
  part of a pet's history, so while it is hidden every read comes back empty, every write is
  refused (for every role, as in `Goodmao2.Logs`), and no `medication_due` reminder is sent. The
  flag is read fresh (`Pets.history_hidden?/1`), never from the passed `%Pet{}`. Likewise a pet
  whose care has ended (`lifecycle_status` not `"active"`) keeps its schedules but gets no new
  dose slots and no reminders from the cron sweeps.

  Dose slots are **materialized** from each schedule in the schedule's own timezone (see
  `Goodmao2.Timezone`), so any caretaker can see whether a specific slot is handled and reminders
  fire at the right local instant. Marking a dose given reuses the `medication` `log_entry`
  (`Goodmao2.Logs`) — no parallel history.
  """
  import Ecto.Query, warn: false

  require Logger

  alias Goodmao2.Repo
  alias Goodmao2.Pets
  alias Goodmao2.Pets.Pet
  alias Goodmao2.Logs
  alias Goodmao2.Accounts.User
  alias Goodmao2.Medications.{Schedule, Dose}

  # How far ahead dose slots are pre-created. The cron sweep runs often enough to keep this
  # window filled as time rolls forward.
  @horizon_hours 48

  # A pending dose is marked `missed` once it is this many hours past due with no action.
  @missed_grace_hours 2

  # Live schedules one pet may hold, paused ones included. Every one of them is swept, and its
  # doses paged to each caretaker, so the total needs a bound as well as each schedule.
  @max_schedules 50

  ## Schedules

  @doc "The most live schedules one pet may hold."
  def max_schedules, do: @max_schedules

  @doc "Lists a pet's live schedules (newest first). Requires `:read`; `[]` if not permitted."
  def list_schedules(%User{} = user, %Pet{} = pet) do
    if readable?(pet, user) do
      Repo.all(
        from s in Schedule,
          where: s.pet_id == ^pet.id and is_nil(s.deleted_at),
          order_by: [desc: s.active, desc: s.inserted_at, desc: s.id]
      )
    else
      []
    end
  end

  @doc """
  Fetches one live schedule the user may read, or `nil` (existence-hidden) when it is absent or
  the caller lacks `:read` on the pet.
  """
  def get_schedule(%User{} = user, %Pet{} = pet, id) do
    with {:ok, id} <- Goodmao2.ID.normalize(id),
         true <- readable?(pet, user) do
      Repo.one(
        from s in Schedule,
          where: s.id == ^id and s.pet_id == ^pet.id and is_nil(s.deleted_at)
      )
    else
      _ -> nil
    end
  end

  @doc "Changeset for the schedule form."
  def change_schedule(%Schedule{} = schedule, attrs \\ %{}),
    do: Schedule.changeset(schedule, attrs)

  ## Doses (coordination reads)

  @doc """
  Lists a pet's dose slots around now — recent (default 24h back, for overdue/just-done) through
  the materialization horizon — with the parent schedule preloaded, oldest-due first. Requires
  `:read`; `[]` otherwise. Doses of soft-deleted schedules are excluded.
  """
  def upcoming_doses(%User{} = user, %Pet{} = pet, opts \\ []) do
    if readable?(pet, user) do
      from_dt = Keyword.get(opts, :from, DateTime.add(now(), -24, :hour))
      to_dt = Keyword.get(opts, :to, DateTime.add(now(), @horizon_hours, :hour))

      Repo.all(
        from d in Dose,
          join: s in Schedule,
          on: s.id == d.schedule_id,
          where: d.pet_id == ^pet.id and is_nil(s.deleted_at),
          where: d.due_at >= ^from_dt and d.due_at <= ^to_dt,
          order_by: [asc: d.due_at, asc: d.id],
          preload: [schedule: s]
      )
    else
      []
    end
  end

  @doc """
  Creates a schedule for a pet and materializes its upcoming dose slots. Requires `:write`.
  `{:error, :schedule_limit}` once the pet holds `max_schedules/0` live ones.
  """
  def create_schedule(%User{} = user, %Pet{} = pet, attrs) do
    with :ok <- authorize(pet, user, :write) do
      attrs = Map.put(string_keys(attrs), "pet_id", pet.id)

      changeset =
        %Schedule{created_by_user_id: user.id}
        |> Schedule.changeset(attrs)

      Repo.transact(fn ->
        with :ok <- check_schedule_limit(pet),
             {:ok, schedule} <- Repo.insert(changeset) do
          materialize_doses(schedule)
          {:ok, schedule}
        end
      end)
    end
  end

  # Counted under the pet's row lock, so parallel creates cannot all pass at "limit - 1".
  defp check_schedule_limit(%Pet{id: pet_id}) do
    Repo.one(from p in Pet, where: p.id == ^pet_id, select: p.id, lock: "FOR UPDATE")

    live =
      Repo.aggregate(
        from(s in Schedule, where: s.pet_id == ^pet_id and is_nil(s.deleted_at)),
        :count
      )

    if live < @max_schedules, do: :ok, else: {:error, :schedule_limit}
  end

  @doc """
  Updates a schedule. Requires `:write`. When the timing (times/interval/dates/zone/active)
  changes, future `pending` doses are regenerated from the new plan.
  """
  def update_schedule(%User{} = user, %Pet{} = pet, %Schedule{} = schedule, attrs) do
    # `Schedule.changeset/2` casts `pet_id` for creation; an update must never re-parent.
    attrs = attrs |> string_keys() |> Map.delete("pet_id")

    with :ok <- ensure_schedule_belongs(schedule, pet),
         :ok <- authorize(pet, user, :write) do
      with_live_schedule(schedule, fn current ->
        with {:ok, updated} <- current |> Schedule.changeset(attrs) |> Repo.update() do
          if timing_changed?(current, updated) do
            drop_future_pending_doses(updated)
            materialize_doses(updated)
          end

          {:ok, updated}
        end
      end)
    end
  end

  @doc """
  Pauses or resumes a schedule (`active`). Requires `:write`. Pausing drops future pending doses;
  resuming re-materializes them.
  """
  def set_active(%User{} = user, %Pet{} = pet, %Schedule{} = schedule, active?)
      when is_boolean(active?) do
    with :ok <- ensure_schedule_belongs(schedule, pet),
         :ok <- authorize(pet, user, :write) do
      with_live_schedule(schedule, fn current ->
        with {:ok, updated} <-
               current |> Schedule.changeset(%{"active" => active?}) |> Repo.update() do
          if active?, do: materialize_doses(updated), else: drop_future_pending_doses(updated)
          {:ok, updated}
        end
      end)
    end
  end

  @doc """
  Soft-deletes a schedule and cancels its future pending doses. Requires `:manage` (owner).
  """
  def delete_schedule(%User{} = user, %Pet{} = pet, %Schedule{} = schedule) do
    with :ok <- ensure_schedule_belongs(schedule, pet),
         :ok <- authorize(pet, user, :manage) do
      with_live_schedule(schedule, fn current ->
        # Every pending slot goes, not only future ones: a dose already due would otherwise
        # stay givable (and age into `missed`) for a schedule nobody can see any more.
        drop_all_pending_doses(current)

        current
        |> Ecto.Changeset.change(deleted_at: now())
        |> Repo.update()
      end)
    end
  end

  # Runs `fun` on a fresh, row-locked copy of a *live* schedule, inside a transaction. The
  # caller's struct may predate a deletion: resuming a deleted schedule through it used to
  # materialize fresh dose slots for a schedule nobody can see. A deleted one is `:not_found`.
  defp with_live_schedule(%Schedule{id: id}, fun) do
    Repo.transact(fn ->
      case Repo.one(
             from s in Schedule, where: s.id == ^id and is_nil(s.deleted_at), lock: "FOR UPDATE"
           ) do
        nil -> {:error, :not_found}
        %Schedule{} = current -> fun.(current)
      end
    end)
  end

  ## Cron sweep (called by Medications.ReminderWorker)

  @write_roles ~w(owner co_caretaker vet)

  @doc """
  Materializes upcoming dose slots for every live, active schedule of a pet still in care.
  Returns `:ok`. A pet whose care has ended (passed away, rehomed, lost) gets no new slots.

  Each schedule stands alone: one that raises is logged and skipped. This sweep runs ahead of the
  reminders in the same job, so letting it raise would silence them for every pet on the site.
  """
  def materialize_due_doses do
    Repo.all(
      from s in Schedule,
        join: p in Pet,
        on: p.id == s.pet_id,
        where: s.active == true and is_nil(s.deleted_at),
        where: p.lifecycle_status == "active"
    )
    |> Enum.each(&materialize_or_skip/1)

    :ok
  end

  defp materialize_or_skip(%Schedule{} = schedule) do
    materialize_doses(schedule)
  rescue
    # Only the exception's name: its message may quote the schedule's (health) data.
    error ->
      Logger.error(
        "medications.materialize_failed schedule_id=#{schedule.id} error=#{inspect(error.__struct__)}"
      )
  end

  @doc """
  Sends a `medication_due` reminder (bell + Web Push) for every pending, unreminded dose that is
  now due on a pet still in care, then stamps `reminded_at` so it nudges once. Recipients are the pet's effective
  caretakers who can write (owner / co-caretaker / vet). Returns `{:ok, sent}` (dose count).
  """
  def dispatch_due_reminders do
    due =
      Repo.all(
        from d in Dose,
          join: s in Schedule,
          on: s.id == d.schedule_id,
          join: p in Pet,
          on: p.id == d.pet_id,
          where: s.active == true and is_nil(s.deleted_at),
          # Left unclaimed, so un-hiding within the grace window still reminds.
          where: not p.history_hidden,
          # End-of-care is not a deletion, so the schedules survive it — but nobody should be
          # paged to dose a pet that has died or been rehomed.
          where: p.lifecycle_status == "active",
          where: d.status == "pending" and is_nil(d.reminded_at) and d.due_at <= ^now(),
          preload: [schedule: s]
      )

    {:ok, Enum.count(due, &(remind_one(&1) == :ok))}
  end

  defp remind_one(%Dose{} = dose) do
    # Claim the slot *before* fanning out, not after. The cron fires every 15 minutes, so a
    # sweep that overruns its interval — or an Oban retry after this job died partway down
    # the list — would otherwise re-read the same still-unstamped row and send every
    # caretaker a second bell and phone push for one pill. This conditional update is the
    # lock: whichever runner flips `reminded_at` first gets the 1, the loser gets 0 and
    # stays silent.
    {claimed, _} =
      Repo.update_all(
        from(d in Dose, where: d.id == ^dose.id and is_nil(d.reminded_at)),
        set: [reminded_at: now()]
      )

    with 1 <- claimed,
         %Pet{} = pet <- Repo.get(Pet, dose.pet_id) do
      schedule = dose.schedule

      payload = %{
        "pet_id" => pet.id,
        "pet_name" => pet.name,
        "schedule_id" => schedule.id,
        "dose_id" => dose.id,
        "medication_name" => schedule.medication_name,
        "dose" => schedule.dose,
        "due_at" => DateTime.to_iso8601(dose.due_at)
      }

      pet
      |> Pets.list_effective_accesses()
      |> Enum.filter(&(&1.role in @write_roles))
      |> Enum.map(& &1.user_id)
      |> Enum.uniq()
      |> Enum.each(&Goodmao2.Notifications.create(&1, "medication_due", payload))

      :ok
    else
      # Claimed by a concurrent sweep, or the pet is gone — either way, nothing to send.
      _ -> :skip
    end
  end

  ## Claiming a dose

  @doc """
  Marks a pending dose **given** by `user`: reuses the `medication` `log_entry` for the timeline
  and stamps the dose. Requires `:write`.

  The claim is TOCTOU-safe — an atomic `pending → given` transition means two caretakers racing to
  record the same dose can't both succeed; the loser gets `{:error, :already_recorded}`. The log
  entry and the dose stamp commit together (or not at all).
  """
  def mark_dose_given(%User{} = user, %Pet{} = pet, %Dose{} = dose, attrs \\ %{}) do
    with :ok <- authorize(pet, user, :write),
         :ok <- ensure_dose_belongs(dose, pet) do
      schedule = Repo.get(Schedule, dose.schedule_id)
      given_at = now()

      Repo.transact(fn ->
        # Atomic claim: only a still-pending dose of a live schedule can be given.
        with :ok <- claim_dose(dose, status: "given", updated_at: given_at) do
          log_attrs = %{
            "type" => "medication",
            "data" => %{"medication_name" => schedule.medication_name, "dose" => schedule.dose},
            "occurred_at" => given_at,
            "note" => attrs["note"] || attrs[:note]
          }

          with {:ok, entry} <- Logs.create_entry(user, pet, log_attrs) do
            Repo.update_all(
              from(d in Dose, where: d.id == ^dose.id),
              set: [
                given_at: given_at,
                recorded_by_user_id: user.id,
                log_entry_id: entry.id,
                updated_at: given_at
              ]
            )

            {:ok, Repo.get(Dose, dose.id)}
          end
        end
      end)
      |> tap_broadcast(pet)
    end
  end

  @doc """
  Marks a pending dose **skipped** (e.g. a vet said hold it). Requires `:write`. No log entry is
  created. Same atomic claim as `mark_dose_given/4`.
  """
  def mark_dose_skipped(%User{} = user, %Pet{} = pet, %Dose{} = dose) do
    with :ok <- authorize(pet, user, :write),
         :ok <- ensure_dose_belongs(dose, pet) do
      with :ok <-
             claim_dose(dose, status: "skipped", recorded_by_user_id: user.id, updated_at: now()) do
        {:ok, Repo.get(Dose, dose.id)} |> tap_broadcast(pet)
      end
    end
  end

  @doc """
  Marks every pending dose that is past its grace window **missed**. Called by the reminder cron;
  returns `{:ok, count}`.
  """
  def mark_missed_doses do
    threshold = DateTime.add(now(), -@missed_grace_hours, :hour)

    {count, _} =
      Repo.update_all(
        from(d in Dose, where: d.status == "pending" and d.due_at < ^threshold),
        set: [status: "missed", updated_at: now()]
      )

    {:ok, count}
  end

  # Broadcast a dose change on the pet's timeline topic so a live checklist refreshes.
  defp tap_broadcast({:ok, %Dose{} = dose} = result, %Pet{} = pet) do
    Phoenix.PubSub.broadcast(Goodmao2.PubSub, Logs.topic(pet), {:dose_updated, dose})
    result
  end

  defp tap_broadcast(result, _pet), do: result

  ## Materialization

  @doc """
  Idempotently generates the schedule's upcoming dose slots within the rolling horizon.

  Each `times_of_day` entry is a wall-clock time in the schedule's `timezone`; it is converted to
  a UTC instant (DST-safe via `Goodmao2.Timezone`). Only future slots (`due_at >= now`) inside the
  horizon are created, and the unique `(schedule_id, due_at)` index makes re-runs a no-op. Paused
  or deleted schedules generate nothing, and neither does any schedule of a pet whose care has
  ended — checked here, fresh, so creating, editing or resuming a schedule cannot bring an
  ended pet's slots back either.
  """
  def materialize_doses(%Schedule{active: true, deleted_at: nil} = schedule) do
    if pet_in_care?(schedule.pet_id), do: insert_dose_slots(schedule), else: :ok
  end

  def materialize_doses(%Schedule{}), do: :ok

  defp pet_in_care?(pet_id) do
    Repo.exists?(from p in Pet, where: p.id == ^pet_id and p.lifecycle_status == "active")
  end

  defp insert_dose_slots(%Schedule{} = schedule) do
    from = now()
    to = DateTime.add(from, @horizon_hours, :hour)
    stamp = from

    rows =
      schedule
      |> slot_instants(from, to)
      |> Enum.map(fn due_at ->
        %{
          schedule_id: schedule.id,
          pet_id: schedule.pet_id,
          due_at: due_at,
          status: "pending",
          inserted_at: stamp,
          updated_at: stamp
        }
      end)

    Repo.insert_all(Dose, rows, on_conflict: :nothing)
    :ok
  end

  # The UTC instants of every dose slot in [from, to], honoring interval_days / start / end and
  # computing each wall-clock time in the schedule's own zone.
  defp slot_instants(%Schedule{} = schedule, %DateTime{} = from, %DateTime{} = to) do
    tz = schedule.timezone
    from_date = from |> Goodmao2.Timezone.to_local(tz) |> DateTime.to_date()
    to_date = to |> Goodmao2.Timezone.to_local(tz) |> DateTime.to_date()

    for date <- Date.range(from_date, to_date),
        scheduled_day?(schedule, date),
        time <- schedule.times_of_day,
        {:ok, due_at} <- [local_slot_to_utc(date, time, tz)],
        DateTime.compare(due_at, from) != :lt,
        DateTime.compare(due_at, to) != :gt,
        do: due_at
  end

  # A date is a dosing day when it is on/after start, on/before end, and an interval_days multiple.
  defp scheduled_day?(%Schedule{} = s, %Date{} = date) do
    offset = Date.diff(date, s.start_date)

    offset >= 0 and
      (is_nil(s.end_date) or Date.compare(date, s.end_date) != :gt) and
      rem(offset, s.interval_days) == 0
  end

  defp local_slot_to_utc(date, time, tz) do
    Goodmao2.Timezone.local_naive_to_utc(NaiveDateTime.new!(date, time), tz)
  end

  defp drop_all_pending_doses(%Schedule{id: id}) do
    Repo.delete_all(from d in Dose, where: d.schedule_id == ^id and d.status == "pending")
    :ok
  end

  # The atomic `pending → given/skipped` claim, which also requires the dose's schedule to be
  # live: a page loaded before the schedule was deleted still lists the dose, and claiming it
  # would record a medication for a schedule nobody can see. `delete_schedule/3` drops pending
  # doses under the schedule's row lock, so the two cannot interleave into a claimed orphan.
  defp claim_dose(%Dose{id: id}, set) do
    claimable =
      from d in Dose,
        as: :dose,
        where: d.id == ^id and d.status == "pending",
        where:
          exists(
            from s in Schedule,
              where: s.id == parent_as(:dose).schedule_id and is_nil(s.deleted_at),
              select: 1
          )

    case Repo.update_all(claimable, set: set) do
      {1, _} -> :ok
      {0, _} -> if live_schedule?(id), do: {:error, :already_recorded}, else: {:error, :not_found}
    end
  end

  defp live_schedule?(dose_id) do
    Repo.exists?(
      from d in Dose,
        join: s in Schedule,
        on: s.id == d.schedule_id,
        where: d.id == ^dose_id and is_nil(s.deleted_at)
    )
  end

  defp drop_future_pending_doses(%Schedule{id: id}) do
    Repo.delete_all(
      from d in Dose,
        where: d.schedule_id == ^id and d.status == "pending" and d.due_at > ^now()
    )

    :ok
  end

  # Timing fields whose change invalidates the materialized future slots.
  defp timing_changed?(%Schedule{} = a, %Schedule{} = b) do
    Map.take(a, [:times_of_day, :interval_days, :start_date, :end_date, :timezone, :active]) !=
      Map.take(b, [:times_of_day, :interval_days, :start_date, :end_date, :timezone, :active])
  end

  ## Helpers

  defp authorize(pet, user, level) do
    if Pets.can?(pet, user, level) and not Pets.history_hidden?(pet),
      do: :ok,
      else: {:error, :unauthorized}
  end

  defp readable?(pet, user), do: Pets.can?(pet, user, :read) and not Pets.history_hidden?(pet)

  # Defense-in-depth: the dose must actually belong to the authorized pet. Today every caller
  # loads doses already scoped to the pet, but a future caller trusting a client-supplied dose
  # id must not be able to stamp a foreign pet's dose (existence-hidden, never "forbidden").
  defp ensure_dose_belongs(%Dose{pet_id: pet_id}, %Pet{id: pet_id}), do: :ok
  defp ensure_dose_belongs(_dose, _pet), do: {:error, :not_found}

  # The same binding for schedules: `:write` on one pet must not reach another pet's schedule.
  defp ensure_schedule_belongs(%Schedule{pet_id: pet_id}, %Pet{id: pet_id}), do: :ok
  defp ensure_schedule_belongs(_schedule, _pet), do: {:error, :not_found}

  # Accept both string- and atom-keyed attrs from callers/tests.
  defp string_keys(attrs) do
    Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
