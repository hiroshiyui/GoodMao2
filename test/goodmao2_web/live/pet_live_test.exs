defmodule Goodmao2Web.PetLiveTest do
  use Goodmao2Web.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Goodmao2.AccountsFixtures
  import Goodmao2.PetsFixtures

  setup :register_and_log_in_user

  describe "Index" do
    test "shows the empty state then a created pet", %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/pets")
      refute has_element?(lv, ".pet-card-name")

      pet_fixture(user, %{"name" => "Sesame"})

      {:ok, lv, _html} = live(conn, ~p"/pets")
      assert has_element?(lv, ".pet-card-name", "Sesame")
    end

    test "the active list keeps past pets on their own quiet surface", %{conn: conn, user: user} do
      active = pet_fixture(user, %{"name" => "Active One"})
      ended = pet_fixture(user, %{"name" => "Memorial One"})

      {:ok, _} =
        Goodmao2.Pets.update_pet_lifecycle(user, ended, %{"lifecycle_status" => "passed_away"})

      {:ok, lv, _html} = live(conn, ~p"/pets")
      assert has_element?(lv, ".pet-card-name", active.name)
      refute has_element?(lv, ".pet-card-name", ended.name)
      # Past pets are not surfaced beside the living — no filter tab on the active list.
      refute has_element?(lv, "#pets-filter")

      {:ok, past_lv, _html} = live(conn, ~p"/pets/past")
      assert has_element?(past_lv, ".pet-card-name", ended.name)
      refute has_element?(past_lv, ".pet-card-name", active.name)
      assert has_element?(past_lv, "#past-pets-back")
    end

    test "the past-pets surface is reached by a subtle link from settings", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/users/settings")
      assert lv |> element("#past-pets-link a") |> render() =~ ~p"/pets/past"
    end
  end

  describe "Form" do
    test "creates a pet and redirects to its page", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/pets/new")

      assert {:ok, _show, html} =
               lv
               |> form("#pet-form",
                 pet: %{name: "Biscuit", species: "cat", sex: "male", weight_unit: "grams"}
               )
               |> render_submit()
               |> follow_redirect(conn)

      assert html =~ "Biscuit"
    end
  end

  describe "Show + QuickLog" do
    test "logs an entry that appears on the timeline", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

      refute has_element?(lv, ".timeline-entry-type")

      lv
      |> form("#quicklog-form", log: %{amount: "full", food_type: "Tuna"})
      |> render_submit()

      assert has_element?(lv, ".timeline-entry-type", "Food")
    end

    test "the QuickLog disclosures preserve their open state across patches", %{
      conn: conn,
      user: user
    } do
      # <details> `open` is DOM-only state the server never renders, so a phx-change
      # patch would otherwise snap the panel shut mid-entry -- taking focus, and any
      # in-flight IME composition, with it. The DisclosureState hook re-applies it.
      pet = pet_fixture(user)
      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

      assert has_element?(lv, "details#quicklog-more-options[phx-hook='DisclosureState']")
    end

    test "the layout dropdowns preserve state but still close on navigation", %{
      conn: conn,
      user: user
    } do
      # Same bug class as the QuickLog panel: the live unread badges render *inside*
      # #nav-menu, so a PubSub badge update would otherwise close an open mobile menu.
      # These opt into data-close-on-navigate so tapping one of their own links still
      # dismisses them instead of leaving the menu open over the new page.
      pet = pet_fixture(user)
      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

      for id <- ~w(nav-menu locale-switcher) do
        assert has_element?(
                 lv,
                 "details##{id}[phx-hook='DisclosureState'][data-close-on-navigate]"
               )
      end
    end

    test "a submitted occurred_at is interpreted in the user's timezone (ADR-0018)", %{
      conn: conn,
      user: user
    } do
      # The user reads/enters times in Taipei (UTC+8, no DST).
      {:ok, _} = Goodmao2.Accounts.update_user_profile(user, %{"timezone" => "Asia/Taipei"})
      pet = pet_fixture(user)
      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

      lv
      |> form("#quicklog-form",
        log: %{amount: "full", food_type: "Tuna", occurred_at: "2026-07-21T08:30"}
      )
      |> render_submit()

      # 08:30 in Taipei is stored as 00:30 UTC...
      [entry] = Goodmao2.Logs.list_entries(user, pet)
      assert entry.occurred_at == ~U[2026-07-21 00:30:00Z]

      # ...and renders back as the local 08:30 for this viewer.
      assert has_element?(lv, ".timeline-entry-time", "2026-07-21 08:30")
    end

    test "a one-tap button logs a common value immediately", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

      # Food is the default type; one tap on "Refused" logs it with no further input.
      assert has_element?(lv, "#quicktap-food-refused")
      lv |> element("#quicktap-food-refused") |> render_click()

      assert has_element?(lv, ".timeline-entry-type", "Food")
      assert has_element?(lv, ".timeline-entry-summary", "Refused food")
    end

    test "a type needing input shows the manual form with no one-tap buttons", %{
      conn: conn,
      user: user
    } do
      pet = pet_fixture(user)
      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

      lv |> element("#quicklog-type-weight") |> render_click()

      refute has_element?(lv, "#quicktap-buttons")
      assert has_element?(lv, "#quicklog-form")
    end

    test "logs a text-only daily-life note", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

      lv |> element("#quicklog-type-life") |> render_click()

      lv
      |> form("#quicklog-form", log: %{note: "Chased the laser pointer for ten minutes."})
      |> render_submit()

      assert has_element?(lv, ".timeline-entry-type", "Daily life")
      assert has_element?(lv, ".timeline-entry-note", "Chased the laser pointer")
    end

    test "a daily-life note requires a caption", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

      lv |> element("#quicklog-type-life") |> render_click()

      html =
        lv
        |> form("#quicklog-form", log: %{note: ""})
        |> render_submit()

      # The message is translated through the "errors" domain and the field humanized, so
      # this reads "Note can't be blank" rather than the raw schema atom.
      assert html =~ "Note can&#39;t be blank"
      refute has_element?(lv, ".timeline-entry-type")
    end

    test "a viewer sees the timeline but no QuickLog", %{conn: conn, user: user} do
      owner = user_fixture()
      pet = pet_fixture(owner)
      log_entry_fixture(owner, pet, %{"type" => "food", "data" => %{"amount" => "full"}})
      grant_fixture(pet, owner, user, "viewer")

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      assert has_element?(lv, ".timeline-entry-type", "Food")
      refute has_element?(lv, "#quicklog-section")
    end

    test "a vet is offered the vet-note chip and can leave a note", %{conn: conn, user: user} do
      owner = user_fixture()
      pet = pet_fixture(owner)
      grant_fixture(pet, owner, user, "vet")

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

      # The vet-only chip is offered alongside the shared caretaker types.
      assert has_element?(lv, "#quicklog-type-vet_note")
      lv |> element("#quicklog-type-vet_note") |> render_click()

      lv
      |> form("#quicklog-form",
        log: %{assessment: "Possible early cystitis.", recommendation: "Recheck in 3 days."}
      )
      |> render_submit()

      assert has_element?(lv, ".timeline-entry-type", "Vet note")
    end

    test "a co-caretaker is not offered the vet-note chip", %{conn: conn, user: user} do
      owner = user_fixture()
      pet = pet_fixture(owner)
      grant_fixture(pet, owner, user, "co_caretaker")

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

      # QuickLog is available (co-caretakers can write) but without the vet-only chip.
      assert has_element?(lv, "#quicklog-type-food")
      refute has_element?(lv, "#quicklog-type-vet_note")

      # A crafted event can't drop the form into the vet-only state either.
      lv |> render_hook("select_type", %{"type" => "vet_note"})
      refute has_element?(lv, "#quicklog-form textarea[name='log[assessment]']")
    end

    test "the owner is not offered the vet-note chip", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      refute has_element?(lv, "#quicklog-type-vet_note")
    end

    test "a private entry is hidden from a viewer on the timeline", %{conn: conn, user: user} do
      owner = user_fixture()
      pet = pet_fixture(owner)

      {:ok, _private} =
        Goodmao2.Logs.create_entry(owner, pet, %{
          "type" => "food",
          "data" => %{"amount" => "full"},
          "visibility" => "private"
        })

      grant_fixture(pet, owner, user, "viewer")

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      refute has_element?(lv, ".timeline-entry-type")
    end

    test "the visibility picker explains what each scope means", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      {:ok, _lv, html} = live(conn, ~p"/pets/#{pet.id}")

      # Bare enum labels do not say who can read the entry, and getting this wrong is a
      # privacy leak, not a cosmetic slip. A native <option> renders one line of plain text,
      # so the meaning has to travel inside the label itself.
      assert html =~ "Private — Only you and whoever recorded it"
      assert html =~ "Limited — Everyone you share this pet with"
      assert html =~ "Public — Anyone with the link you create"

      # The current choice is restated below the field and tied to it for screen readers.
      assert html =~ ~s(class="visibility-hint)
      assert html =~ "aria-describedby"
    end

    test "a non-owner is offered no visibility picker at all", %{conn: conn, user: user} do
      owner = user_fixture()
      pet = pet_fixture(owner)
      grant_fixture(pet, owner, user, "co_caretaker")

      {:ok, _lv, html} = live(conn, ~p"/pets/#{pet.id}")

      # Only owners may set visibility (ADR-0004); the explanation must not leak the control.
      refute html =~ "visibility-hint"
      refute html =~ "Only you and whoever recorded it"
    end

    test "a non-limited entry's badge explains itself on the timeline", %{conn: conn, user: user} do
      pet = pet_fixture(user)

      {:ok, _entry} =
        Goodmao2.Logs.create_entry(user, pet, %{
          "type" => "food",
          "data" => %{"amount" => "full"},
          "visibility" => "private"
        })

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      badge = element(lv, ".timeline-entry-visibility") |> render()

      # A one-word badge is not self-explanatory: hover gets the title, and a screen reader
      # (which never sees a title attribute) gets the same sentence spelled out.
      assert badge =~ ~s(title="Only you and whoever recorded it")
      assert badge =~ "sr-only"
    end

    test "an urgent entry carries a clinical-flag chip on the timeline", %{conn: conn, user: user} do
      pet = pet_fixture(user)

      log_entry_fixture(user, pet, %{
        "type" => "bathroom",
        "data" => %{"kind" => "urine", "straining" => true}
      })

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

      # The chip carries the concern in text, not colour alone.
      assert has_element?(lv, ".timeline-entry .clinical-flag", "Straining")
    end

    test "a benign entry carries no clinical-flag chip", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      log_entry_fixture(user, pet, %{"type" => "food", "data" => %{"amount" => "full"}})

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

      assert has_element?(lv, ".timeline-entry-type", "Food")
      refute has_element?(lv, ".timeline-entry .clinical-flag")
    end

    test "weight is entered and displayed in the pet's unit, stored as grams (roadmap §8)", %{
      conn: conn,
      user: user
    } do
      pet = pet_fixture(user, %{"weight_unit" => "pounds"})
      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

      lv |> element("#quicklog-type-weight") |> render_click()
      # The field is labelled in the pet's unit...
      assert has_element?(lv, "#quicklog-form label", "Weight (pounds)")

      lv |> form("#quicklog-form", log: %{weight: "10"}) |> render_submit()

      # ...stored canonically as grams (10 lb ≈ 4536 g)...
      [entry] = Goodmao2.Logs.list_entries(user, pet)
      assert entry.data["weight_grams"] == 4536
      # ...and rendered back in pounds.
      assert has_element?(lv, ".timeline-entry-summary", "10.00 lb")
    end

    test "the weight-trend chart appears once there are two or more measurements", %{
      conn: conn,
      user: user
    } do
      pet = pet_fixture(user, %{"weight_unit" => "kilograms"})
      earlier = DateTime.utc_now() |> DateTime.add(-2, :day) |> DateTime.truncate(:second)

      log_entry_fixture(user, pet, %{
        "type" => "weight",
        "data" => %{"weight_grams" => 4200},
        "occurred_at" => earlier
      })

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      # One measurement is not yet a trend.
      refute has_element?(lv, "#weight-trend")

      log_entry_fixture(user, pet, %{"type" => "weight", "data" => %{"weight_grams" => 4350}})

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      assert has_element?(lv, "#weight-trend")
      assert has_element?(lv, "#weight-latest", "4.35 kg")
      # The gain is stated in text (with a sign), not colour alone.
      assert has_element?(lv, "#weight-change", "+0.15 kg")
    end

    test "hidden history shows a notice instead of the timeline and QuickLog", %{
      conn: conn,
      user: user
    } do
      pet = pet_fixture(user)
      log_entry_fixture(user, pet, %{"type" => "food", "data" => %{"amount" => "full"}})
      {:ok, _} = Goodmao2.Pets.set_history_hidden(user, pet, true)

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      assert has_element?(lv, "#history-hidden-notice")
      refute has_element?(lv, "#quicklog-section")
      refute has_element?(lv, "#timeline-section")
    end
  end

  describe "Show timeline calendar view" do
    test "toggles between the list and the calendar", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

      # List is the default.
      assert has_element?(lv, "#timeline")
      refute has_element?(lv, "#timeline-calendar")

      lv |> element("#view-calendar") |> render_click()
      assert has_element?(lv, "#timeline-calendar")
      refute has_element?(lv, "#timeline")

      lv |> element("#view-list") |> render_click()
      assert has_element?(lv, "#timeline")
      refute has_element?(lv, "#timeline-calendar")
    end

    test "says so when the month holds more entries than the grid counts", %{
      conn: conn,
      user: user
    } do
      pet = pet_fixture(user)
      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      lv |> element("#view-calendar") |> render_click()
      refute has_element?(lv, "#cal-truncated")

      at = DateTime.utc_now() |> DateTime.truncate(:second)

      rows =
        for _ <- 1..3001 do
          %{
            pet_id: pet.id,
            recorded_by_user_id: user.id,
            type: "water",
            data: %{},
            visibility: "limited",
            occurred_at: at,
            inserted_at: at,
            updated_at: at
          }
        end

      Goodmao2.Repo.insert_all(Goodmao2.Logs.LogEntry, rows)

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      lv |> element("#view-calendar") |> render_click()
      assert has_element?(lv, "#cal-truncated")
    end

    test "a day with entries is selectable and drills into that day", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      log_entry_fixture(user, pet, %{"type" => "food", "data" => %{"amount" => "full"}})
      today = Date.utc_today() |> Date.to_iso8601()

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      lv |> element("#view-calendar") |> render_click()

      assert has_element?(lv, "#cal-day-#{today}")
      refute has_element?(lv, "#cal-day-detail")

      lv |> element("#cal-day-#{today}") |> render_click()
      assert has_element?(lv, "#cal-day-detail")
      assert has_element?(lv, "#cal-day-detail .timeline-entry-type", "Food")

      lv |> element("#cal-day-clear") |> render_click()
      refute has_element?(lv, "#cal-day-detail")
    end

    test "a day cell buckets an entry by the viewer's local day (ADR-0018)", %{
      conn: conn,
      user: user
    } do
      # Kiritimati is UTC+14, so a 20:00 UTC instant is 10:00 the *next* local day.
      {:ok, _} =
        Goodmao2.Accounts.update_user_profile(user, %{"timezone" => "Pacific/Kiritimati"})

      pet = pet_fixture(user)

      # A guaranteed-past instant at 20:00 UTC on the previous UTC day.
      occurred = DateTime.new!(Date.add(Date.utc_today(), -1), ~T[20:00:00], "Etc/UTC")

      log_entry_fixture(user, pet, %{
        "type" => "food",
        "data" => %{"amount" => "full"},
        "occurred_at" => occurred
      })

      utc_day = DateTime.to_date(occurred)
      local_day = occurred |> DateTime.shift_zone!("Pacific/Kiritimati") |> DateTime.to_date()
      assert local_day == Date.add(utc_day, 1)

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      lv |> element("#view-calendar") |> render_click()

      # The entry sits under its LOCAL day (a different date than the UTC day): only a cell with
      # entries gets a `cal-day-*` id/button, so the UTC-day cell has none while the local-day
      # cell drills into the entry.
      refute has_element?(lv, "#cal-day-#{Date.to_iso8601(utc_day)}")
      lv |> element("#cal-day-#{Date.to_iso8601(local_day)}") |> render_click()
      assert has_element?(lv, "#cal-day-detail .timeline-entry-type", "Food")
    end

    test "an urgent clinical day is flagged in its cell", %{conn: conn, user: user} do
      pet = pet_fixture(user)

      log_entry_fixture(user, pet, %{
        "type" => "bathroom",
        "data" => %{"kind" => "urine", "straining" => true}
      })

      today = Date.utc_today() |> Date.to_iso8601()

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      lv |> element("#view-calendar") |> render_click()

      # The urgency rides in the accessible name, not colour alone.
      assert has_element?(lv, "#cal-day-#{today}[aria-label*='urgent']")
    end

    test "month navigation moves off the current month", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      log_entry_fixture(user, pet, %{"type" => "food", "data" => %{"amount" => "full"}})
      today = Date.utc_today() |> Date.to_iso8601()

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      lv |> element("#view-calendar") |> render_click()
      assert has_element?(lv, "#cal-day-#{today}")

      # The previous month's grid doesn't contain today, so the day cell disappears.
      lv |> element("#cal-prev") |> render_click()
      refute has_element?(lv, "#cal-day-#{today}")
    end
  end

  describe "Show timeline pagination" do
    # Seed `n` food entries whose notes are "entry-0" (newest) .. "entry-(n-1)" (oldest), spaced
    # a minute apart so the desc timeline order is deterministic.
    defp seed_timeline(user, pet, n) do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      for i <- 0..(n - 1) do
        log_entry_fixture(user, pet, %{
          "type" => "food",
          "data" => %{"amount" => "full"},
          "note" => "entry-#{i}",
          "occurred_at" => DateTime.add(now, -i * 60, :second)
        })
      end
    end

    test "defaults to 25 per page with a Next control and disabled Prev", %{
      conn: conn,
      user: user
    } do
      pet = pet_fixture(user)
      seed_timeline(user, pet, 30)

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

      # Newest 25 shown; the 26th-newest (entry-25) is on the next page.
      assert has_element?(lv, ".timeline-entry-note", "entry-0")
      assert has_element?(lv, ".timeline-entry-note", "entry-24")
      refute has_element?(lv, ".timeline-entry-note", "entry-25")

      assert has_element?(lv, "#timeline-page-prev[disabled]")
      refute has_element?(lv, "#timeline-page-next[disabled]")
      assert has_element?(lv, "#timeline-page-status", "Page 1")
    end

    test "Next pages to the older slice and disables further paging", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      seed_timeline(user, pet, 30)

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      lv |> element("#timeline-page-next") |> render_click()

      # Paging asks the client to scroll the timeline section back into view.
      assert_push_event(lv, "scroll-to-timeline", %{})

      # Page 2 holds the oldest 5 only.
      assert has_element?(lv, ".timeline-entry-note", "entry-25")
      assert has_element?(lv, ".timeline-entry-note", "entry-29")
      refute has_element?(lv, ".timeline-entry-note", "entry-0")

      assert has_element?(lv, "#timeline-page-status", "Page 2")
      refute has_element?(lv, "#timeline-page-prev[disabled]")
      assert has_element?(lv, "#timeline-page-next[disabled]")
    end

    test "a page number too large for an OFFSET is capped, not a crash", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      seed_timeline(user, pet, 30)

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

      # A crafted event, past what (page - 1) * size can hold in a Postgres bigint.
      render_click(lv, "timeline_page", %{"page" => "99999999999999999999"})

      assert Process.alive?(lv.pid)
      assert has_element?(lv, "#timeline-page-status", "Page 100000")
    end

    test "raising the per-page size shows more and hides the pager", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      seed_timeline(user, pet, 30)

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      # At 25/page the pager is present; bumping to 100 fits all 30 and removes it.
      assert has_element?(lv, "#timeline-pager")

      lv |> form("#timeline-page-size") |> render_change(%{"size" => "100"})

      assert has_element?(lv, ".timeline-entry-note", "entry-0")
      assert has_element?(lv, ".timeline-entry-note", "entry-29")
      refute has_element?(lv, "#timeline-pager")
    end

    test "no pager when entries fit one page", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      seed_timeline(user, pet, 3)

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      refute has_element?(lv, "#timeline-pager")
    end

    test "the chosen per-page size persists across visits", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      seed_timeline(user, pet, 30)

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      lv |> form("#timeline-page-size") |> render_change(%{"size" => "100"})

      # Saved to the user's preference...
      assert Goodmao2.Accounts.get_user!(user.id).timeline_page_size == 100

      # ...so a fresh visit already shows all 30 with no pager.
      {:ok, lv2, _html} = live(conn, ~p"/pets/#{pet.id}")
      assert has_element?(lv2, ".timeline-entry-note", "entry-29")
      refute has_element?(lv2, "#timeline-pager")
    end
  end

  describe "Log entry page — edit + history (ADR-0009)" do
    test "the timeline links each entry to its detail page", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      entry = log_entry_fixture(user, pet, %{"type" => "food", "data" => %{"amount" => "full"}})

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      assert has_element?(lv, "#entry-detail-#{entry.id}")

      # Every row's icon buttons name *their* entry, so a list of them reads as distinct
      # controls rather than one "Remove entry" repeated (WCAG 2.4.6).
      assert has_element?(lv, ~s|#entry-detail-#{entry.id}[aria-label^="Edit Food entry from"]|)
      assert has_element?(lv, ~s|#delete-entry-#{entry.id}[aria-label^="Remove Food entry from"]|)
    end

    test "editing an entry records a revision shown in the history", %{conn: conn, user: user} do
      pet = pet_fixture(user)

      entry =
        log_entry_fixture(user, pet, %{
          "type" => "food",
          "data" => %{"amount" => "full"},
          "note" => "before"
        })

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}/logs/#{entry.id}")
      assert has_element?(lv, "#log-edit-form")
      assert has_element?(lv, "#log-history-empty")

      lv |> form("#log-edit-form", log: %{amount: "full", note: "after"}) |> render_submit()

      assert has_element?(lv, "#log-edit-count", "1")
      assert has_element?(lv, ".log-revision-note", "before")
    end

    test "the history names another editor without exposing their email", %{
      conn: conn,
      user: user
    } do
      owner = user_fixture()
      pet = pet_fixture(owner)
      entry = log_entry_fixture(owner, pet, %{"note" => "before"})
      {:ok, _} = Goodmao2.Logs.update_entry(owner, pet, entry, %{"note" => "after"})
      grant_fixture(pet, owner, user, "viewer")

      {:ok, lv, html} = live(conn, ~p"/pets/#{pet.id}/logs/#{entry.id}")

      assert has_element?(lv, ".log-revision-editor", "A GoodMao user")
      refute html =~ owner.email
    end

    test "an edited entry is marked on the timeline", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      entry = log_entry_fixture(user, pet, %{"type" => "food", "data" => %{"amount" => "full"}})
      {:ok, _} = Goodmao2.Logs.update_entry(user, pet, entry, %{"note" => "changed"})

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      assert has_element?(lv, ".timeline-entry-edited", "edited")
    end

    test "a viewer sees the history but no edit form", %{conn: conn, user: user} do
      owner = user_fixture()
      pet = pet_fixture(owner)
      entry = log_entry_fixture(owner, pet, %{"type" => "food", "data" => %{"amount" => "full"}})
      {:ok, _} = Goodmao2.Logs.update_entry(owner, pet, entry, %{"note" => "changed"})
      grant_fixture(pet, owner, user, "viewer")

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}/logs/#{entry.id}")
      assert has_element?(lv, "#log-history")
      refute has_element?(lv, "#log-edit-form")
    end

    test "at the nine-edit cap the form is replaced by a notice", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      entry = log_entry_fixture(user, pet, %{"type" => "food", "data" => %{"amount" => "full"}})

      entry =
        Enum.reduce(1..Goodmao2.Logs.max_edits(), entry, fn i, acc ->
          {:ok, next} = Goodmao2.Logs.update_entry(user, pet, acc, %{"note" => "edit #{i}"})
          next
        end)

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}/logs/#{entry.id}")
      refute has_element?(lv, "#log-edit-form")
      assert has_element?(lv, "#log-edit-limit-notice")
    end

    test "another user's entry is reported as not found", %{conn: conn} do
      other = user_fixture()
      pet = pet_fixture(other)
      entry = log_entry_fixture(other, pet, %{"type" => "food", "data" => %{"amount" => "full"}})

      assert {:error, {:live_redirect, %{to: to}}} =
               live(conn, ~p"/pets/#{pet.id}/logs/#{entry.id}")

      assert to == "/pets/#{pet.id}"
    end
  end

  describe "uploads are refused before staging (audit 2026-11-15)" do
    defp png_bytes do
      src = Path.join(System.tmp_dir!(), "gm_pre_#{System.unique_integer([:positive])}.png")

      {_, 0} =
        System.cmd(
          "ffmpeg",
          ~w(-hide_banner -v error -f lavfi -i color=c=red:s=16x16 -frames:v 1 -y) ++ [src]
        )

      content = File.read!(src)
      File.rm(src)
      content
    end

    # Reports every `Media.Storage.stage/1` call the LiveView process makes, so a test can tell
    # "refused before staging" from "staged, then discarded" (which look alike afterwards).
    defp trace_staging(lv) do
      :erlang.trace_pattern({Goodmao2.Media.Storage, :stage, 1}, true, [])
      :erlang.trace(lv.pid, true, [:call])
      on_exit(fn -> :erlang.trace_pattern({Goodmao2.Media.Storage, :stage, 1}, false, []) end)
    end

    # Puts `user` at the hourly upload cap without a million GenServer calls.
    defp at_upload_cap(user) do
      limit = Application.fetch_env!(:goodmao2, Goodmao2.Media)[:rate_limit_per_hour]
      now = System.system_time(:second)
      :ets.insert(:media_upload_rate, {user.id, List.duplicate(now, limit)})
      on_exit(fn -> :ets.delete(:media_upload_rate, user.id) end)
    end

    test "a viewer is given no upload channel at all", %{conn: conn, user: user} do
      owner = user_fixture()
      pet = pet_fixture(owner)
      grant_fixture(pet, owner, user, "viewer")

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      state = :sys.get_state(lv.pid)
      uploads = state.socket.assigns[:uploads] || %{}

      refute Map.has_key?(uploads, :media)
      refute Map.has_key?(uploads, :avatar)
    end

    test "a co-caretaker gets a media channel but no pet-avatar one", %{conn: conn, user: user} do
      owner = user_fixture()
      pet = pet_fixture(owner)
      grant_fixture(pet, owner, user, "co_caretaker")

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      uploads = :sys.get_state(lv.pid).socket.assigns.uploads

      assert Map.has_key?(uploads, :media)
      refute Map.has_key?(uploads, :avatar)
    end

    test "an account at its upload cap is turned away and its files discarded", %{
      conn: conn,
      user: user
    } do
      pet = pet_fixture(user)
      at_upload_cap(user)

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      lv |> element("#quicklog-type-life") |> render_click()

      photo =
        file_input(lv, "#quicklog-form", :media, [
          %{name: "cat.png", content: png_bytes(), type: "image/png"}
        ])

      render_upload(photo, "cat.png")
      trace_staging(lv)
      html = lv |> form("#quicklog-form", log: %{note: "Nap"}) |> render_submit()

      refute_receive {:trace, _, :call, {Goodmao2.Media.Storage, :stage, _}}, 200
      assert html =~ "uploaded a lot recently"
      assert :sys.get_state(lv.pid).socket.assigns.uploads.media.entries == []
      refute has_element?(lv, ".timeline-entry-type", "Daily life")
    end

    test "access lost after the page opened refuses the upload before staging", %{
      conn: conn,
      user: user
    } do
      owner = user_fixture()
      pet = pet_fixture(owner)
      access = grant_fixture(pet, owner, user, "co_caretaker")
      {:ok, entry} = Goodmao2.Media.create_life_log(user, pet, %{"note" => "walkies"}, [])

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}/logs/#{entry.id}")

      photo =
        file_input(lv, "#log-media-form", :media, [
          %{name: "cat.png", content: png_bytes(), type: "image/png"}
        ])

      render_upload(photo, "cat.png")
      {:ok, _} = Goodmao2.Pets.revoke_access(owner, pet, access)

      trace_staging(lv)
      html = lv |> form("#log-media-form") |> render_submit()

      refute_receive {:trace, _, :call, {Goodmao2.Media.Storage, :stage, _}}, 200
      assert html =~ "Couldn&#39;t add those files"
      assert :sys.get_state(lv.pid).socket.assigns.uploads.media.entries == []
    end
  end

  describe "LifeLog media (ADR-0005)" do
    test "uploads a purified photo with a daily-life note", %{conn: conn, user: user} do
      pet = pet_fixture(user)

      src = Path.join(System.tmp_dir!(), "gm_up_#{System.unique_integer([:positive])}.png")

      {_, 0} =
        System.cmd(
          "ffmpeg",
          ~w(-hide_banner -v error -f lavfi -i color=c=green:s=16x16 -frames:v 1 -y) ++ [src]
        )

      content = File.read!(src)
      File.rm(src)

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      lv |> element("#quicklog-type-life") |> render_click()

      photo =
        file_input(lv, "#quicklog-form", :media, [
          %{name: "cat.png", content: content, type: "image/png"}
        ])

      html = render_upload(photo, "cat.png")

      # Each selected file gets its own labelled description field, keyed by the upload ref.
      [_, ref] = Regex.run(~r/name="media_captions\[([^\]]+)\]"/, html)
      assert has_element?(lv, "label[for='upload-caption-#{ref}']", "Description of cat.png")

      lv
      |> form("#quicklog-form",
        log: %{note: "Nap in the sun"},
        media_captions: %{ref => "  A tabby asleep on the windowsill  "}
      )
      |> render_submit()

      # The entry appears immediately; the photo is purified off the request path (ADR-0005),
      # so it isn't attached until the PurifyWorker runs.
      assert has_element?(lv, ".timeline-entry-type", "Daily life")
      refute has_element?(lv, ".timeline-media img")

      # Running the worker attaches the media and broadcasts, so it appears live.
      Oban.drain_queue(queue: :media)
      Oban.drain_queue(queue: :default)
      assert render(lv) =~ "timeline-media"
      # The uploader's description (trimmed) is the photo's alt text.
      assert has_element?(lv, ".timeline-media img[alt='A tabby asleep on the windowsill']")
    end

    test "adds media to an existing entry from its page, then removes it", %{
      conn: conn,
      user: user
    } do
      pet = pet_fixture(user)
      {:ok, entry} = Goodmao2.Media.create_life_log(user, pet, %{"note" => "walkies"}, [])

      src = Path.join(System.tmp_dir!(), "gm_add_#{System.unique_integer([:positive])}.png")

      {_, 0} =
        System.cmd(
          "ffmpeg",
          ~w(-hide_banner -v error -f lavfi -i color=c=blue:s=16x16 -frames:v 1 -y) ++ [src]
        )

      content = File.read!(src)
      File.rm(src)

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}/logs/#{entry.id}")
      assert has_element?(lv, "#log-media-section")
      assert has_element?(lv, "#log-media-form")

      photo =
        file_input(lv, "#log-media-form", :media, [
          %{name: "later.png", content: content, type: "image/png"}
        ])

      html = render_upload(photo, "later.png")
      [_, ref] = Regex.run(~r/name="media_captions\[([^\]]+)\]"/, html)

      lv
      |> form("#log-media-form", media_captions: %{ref => "Muddy paws after the walk"})
      |> render_change()

      lv
      |> form("#log-media-form", media_captions: %{ref => "Muddy paws after the walk"})
      |> render_submit()

      # The purify worker attaches the asset and re-broadcasts; the page updates live.
      Oban.drain_queue(queue: :media)
      Oban.drain_queue(queue: :default)

      asset = Goodmao2.Repo.get_by!(Goodmao2.Media.MediaAsset, log_entry_id: entry.id)

      assert asset.caption == "Muddy paws after the walk"
      assert has_element?(lv, "#log-media-item-#{asset.id} img[alt='Muddy paws after the walk']")

      # Its description can be changed later — without spending one of the entry's edits.
      lv
      |> form("#log-media-caption-form-#{asset.id}", caption: "Muddy paws, then a bath")
      |> render_submit()

      assert Goodmao2.Repo.reload(asset).caption == "Muddy paws, then a bath"
      assert has_element?(lv, "#log-media-item-#{asset.id} img[alt='Muddy paws, then a bath']")
      assert Goodmao2.Repo.reload(entry).edit_count == 0

      # An over-long description is refused on the field, marked invalid.
      lv
      |> form("#log-media-caption-form-#{asset.id}", caption: String.duplicate("x", 256))
      |> render_submit()

      assert has_element?(lv, "#log-media-caption-#{asset.id}[aria-invalid='true']")
      assert has_element?(lv, "#log-media-caption-error-#{asset.id}")
      assert Goodmao2.Repo.reload(asset).caption == "Muddy paws, then a bath"

      # Removing it soft-deletes the asset and clears it from the page.
      lv |> element("#log-media-remove-#{asset.id}") |> render_click()
      refute has_element?(lv, "#log-media-item-#{asset.id}")
      assert Goodmao2.Repo.reload(asset).deleted_at
    end

    test "a viewer sees the media but no management section", %{conn: conn, user: user} do
      owner = user_fixture()
      pet = pet_fixture(owner)
      {:ok, entry} = Goodmao2.Media.create_life_log(owner, pet, %{"note" => "hi"}, [])
      grant_fixture(pet, owner, user, "viewer")

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}/logs/#{entry.id}")
      refute has_element?(lv, "#log-media-section")
    end
  end

  describe "Pet profile photo (ADR-0020)" do
    test "a manager uploads a pet avatar; it appears round-masked once processed", %{
      conn: conn,
      user: user
    } do
      pet = pet_fixture(user)

      src = Path.join(System.tmp_dir!(), "gm_petav_#{System.unique_integer([:positive])}.png")

      # A 40x20 source so a crop is observable in the stored object's dimensions.
      {_, 0} =
        System.cmd(
          "ffmpeg",
          ~w(-hide_banner -v error -f lavfi -i color=c=orange:s=40x20 -frames:v 1 -y) ++ [src]
        )

      content = File.read!(src)
      File.rm(src)

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

      # The avatar (fallback initials) and its manage-only trigger render; the uploader popover
      # is hidden until the avatar is clicked.
      assert has_element?(lv, "#avatar-pet-#{pet.id}")
      assert has_element?(lv, "#pet-avatar-trigger")
      refute has_element?(lv, "#pet-avatar-form")

      # Clicking the avatar opens the uploader popover (with its crop selector).
      lv |> element("#pet-avatar-trigger") |> render_click()
      assert has_element?(lv, "#pet-avatar-form")
      assert has_element?(lv, "#pet-avatar-cropper")
      # The crop box and preview are built by the hook from these localized attributes; its
      # keyboard instructions and position readout exist server-side for it to point at.
      assert has_element?(lv, "#pet-avatar-cropper[data-preview-alt][data-crop-roledescription]")
      assert has_element?(lv, "#pet-avatar-cropper-hint")
      assert has_element?(lv, "#pet-avatar-cropper-status[role='status']")

      photo =
        file_input(lv, "#pet-avatar-form", :avatar, [
          %{name: "rex.png", content: content, type: "image/png"}
        ])

      render_upload(photo, "rex.png")

      # The popover survives the file-selection re-render (it did not snap shut).
      assert has_element?(lv, "#pet-avatar-form")

      # Submit with the crop the JS hook would have filled: the left square (20x20).
      lv
      |> form("#pet-avatar-form")
      |> render_submit(%{"crop" => %{"x" => "0.0", "y" => "0.0", "w" => "0.5", "h" => "1.0"}})

      Oban.drain_queue(queue: :media)
      Oban.drain_queue(queue: :default)
      assert has_element?(lv, "#avatar-pet-#{pet.id} img")
      assert Goodmao2.Media.Avatars.get_avatar("pet", pet.id).status == "ready"
      # The popover closed after a successful upload.
      refute has_element?(lv, "#pet-avatar-form")

      # The server cropped to the selected square.
      path = Goodmao2.Media.Storage.avatar_object_path("pet-#{pet.id}")

      {dims, 0} =
        System.cmd(
          "ffprobe",
          ~w(-v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0) ++ [path]
        )

      assert String.trim(dims) == "20,20"
    end

    test "an upload over the hourly cap is refused with a flash", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      exhaust_media_upload_budget(user)

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      lv |> element("#pet-avatar-trigger") |> render_click()

      photo =
        file_input(lv, "#pet-avatar-form", :avatar, [
          %{name: "rex.png", content: "not purified", type: "image/png"}
        ])

      render_upload(photo, "rex.png")

      assert lv |> form("#pet-avatar-form") |> render_submit() =~
               "uploaded a lot recently"

      assert Goodmao2.Media.Avatars.get_avatar("pet", pet.id) == nil
    end

    test "a viewer sees no upload trigger", %{conn: conn, user: user} do
      owner = user_fixture()
      pet = pet_fixture(owner)
      grant_fixture(pet, owner, user, "viewer")

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      refute has_element?(lv, "#pet-avatar-trigger")
      refute has_element?(lv, "#pet-avatar-form")
    end
  end

  describe "authorization" do
    test "accessing another user's pet is reported as not found", %{conn: conn} do
      other = user_fixture()
      pet = pet_fixture(other)

      assert {:error, {:live_redirect, %{to: "/pets"}}} = live(conn, ~p"/pets/#{pet.id}")
    end

    test "a viewer cannot open the sharing page", %{conn: conn, user: user} do
      owner = user_fixture()
      pet = pet_fixture(owner)
      grant_fixture(pet, owner, user, "viewer")

      assert {:error, {:live_redirect, %{to: "/pets"}}} = live(conn, ~p"/pets/#{pet.id}/access")
    end

    # Revoking a grant disconnects nothing, so a pet page opened while the grant was live keeps
    # its PubSub subscription. Each pushed entry must be re-authorized against the grant as it
    # stands now — otherwise an ex-caretaker's forgotten tab (or a vet's, after the time box
    # ends) keeps streaming the pet's new health entries indefinitely.
    test "a revoked viewer's open page stops receiving new entries", %{conn: conn, user: user} do
      owner = user_fixture()
      pet = pet_fixture(owner)
      access = grant_fixture(pet, owner, user, "co_caretaker")

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      {:ok, _} = Goodmao2.Pets.revoke_access(owner, pet, access)

      entry = log_entry_fixture(owner, pet, %{"note" => "after revoke"})

      render(lv)
      refute has_element?(lv, "#entries-#{entry.id}")
      refute render(lv) =~ "after revoke"
    end

    test "an expired grant's open page stops receiving new entries", %{conn: conn, user: user} do
      owner = user_fixture()
      pet = pet_fixture(owner)
      access = grant_fixture(pet, owner, user, "vet")

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

      past = DateTime.utc_now() |> DateTime.add(-1, :hour) |> DateTime.truncate(:second)
      access |> Ecto.Changeset.change(expires_at: past) |> Goodmao2.Repo.update!()

      entry = log_entry_fixture(owner, pet, %{"note" => "after expiry"})

      render(lv)
      refute has_element?(lv, "#entries-#{entry.id}")
      refute render(lv) =~ "after expiry"
    end

    test "a demoted owner's open page stops receiving others' private entries", %{
      conn: conn,
      user: user
    } do
      owner = user_fixture()
      pet = pet_fixture(owner)
      grant_fixture(pet, owner, user, "owner")

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      grant_fixture(pet, owner, user, "viewer")

      entry =
        log_entry_fixture(owner, pet, %{"note" => "owners only", "visibility" => "private"})

      render(lv)
      refute has_element?(lv, "#entries-#{entry.id}")
      refute render(lv) =~ "owners only"
    end

    test "an edit pushed to a revoked viewer's open page is not rendered", %{
      conn: conn,
      user: user
    } do
      owner = user_fixture()
      pet = pet_fixture(owner)
      entry = log_entry_fixture(owner, pet)
      access = grant_fixture(pet, owner, user, "viewer")

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")
      assert has_element?(lv, "#entries-#{entry.id}")
      {:ok, _} = Goodmao2.Pets.revoke_access(owner, pet, access)

      {:ok, _} = Goodmao2.Logs.update_entry(owner, pet, entry, %{"note" => "edited after revoke"})

      refute render(lv) =~ "edited after revoke"
    end
  end

  describe "Sharing" do
    test "a granted expiry is interpreted in the granter's timezone and stored UTC (ADR-0018)", %{
      conn: conn,
      user: user
    } do
      # The granter reads/enters times in Taipei (UTC+8, no DST).
      {:ok, _} = Goodmao2.Accounts.update_user_profile(user, %{"timezone" => "Asia/Taipei"})
      pet = pet_fixture(user)
      grantee = user_fixture()

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}/access")

      # A future date keeps the grant effective regardless of when the suite runs.
      future_date = Date.add(Date.utc_today(), 30)

      lv
      |> form("#grant-form",
        grant: %{
          "identifier" => grantee.email,
          "role" => "co_caretaker",
          "expires_at" => "#{Date.to_iso8601(future_date)}T18:00"
        }
      )
      |> render_submit()

      access = Goodmao2.Pets.effective_access(pet, grantee)
      # 18:00 in Taipei (UTC+8) is stored as 10:00 UTC on the same date.
      assert access.expires_at == DateTime.new!(future_date, ~T[10:00:00], "Etc/UTC")
    end

    test "a time-boxed owner is told why a permanent grant is refused", %{conn: conn, user: user} do
      owner = user_fixture()
      pet = pet_fixture(owner)
      term = DateTime.utc_now() |> DateTime.add(7, :day) |> DateTime.truncate(:second)

      {:ok, _} =
        Goodmao2.Pets.grant_access(owner, pet, %{
          "identifier" => user.email,
          "role" => "owner",
          "expires_at" => term
        })

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}/access")

      html =
        lv
        |> form("#grant-form",
          grant: %{"identifier" => user.email, "role" => "owner", "expires_at" => ""}
        )
        |> render_submit()

      assert html =~ "any access you give must end by then too"
      # The date itself, in the viewer's zone, so they need not look it up.
      assert html =~ Goodmao2Web.Helpers.format_datetime(term)
      assert Goodmao2.Pets.effective_access(pet, user).expires_at == term
    end
  end

  describe "Log entry share links (ADR-0004)" do
    defp public_log(owner, pet) do
      {:ok, entry} =
        Goodmao2.Logs.create_entry(owner, pet, %{
          "type" => "food",
          "data" => %{"amount" => "full"},
          "visibility" => "public"
        })

      entry
    end

    test "an owner sees the share link for a public entry", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      entry = public_log(user, pet)

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}/logs/#{entry.id}")
      assert has_element?(lv, "#log-share-section")
      assert lv |> element("#log-share-url") |> render() =~ entry.share_token
    end

    test "setting an entry public reveals the share link", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      entry = log_entry_fixture(user, pet, %{"type" => "food", "data" => %{"amount" => "full"}})

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}/logs/#{entry.id}")
      refute has_element?(lv, "#log-share-section")

      lv |> form("#log-edit-form", log: %{visibility: "public"}) |> render_submit()
      assert has_element?(lv, "#log-share-section")
    end

    test "a non-owner never sees the share link", %{conn: conn, user: user} do
      owner = user_fixture()
      pet = pet_fixture(owner)
      entry = public_log(owner, pet)
      grant_fixture(pet, owner, user, "viewer")

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}/logs/#{entry.id}")
      assert has_element?(lv, ".log-entry-summary")
      refute has_element?(lv, "#log-share-section")
    end

    test "a co-owner demoted while the page is open loses the share link on the next update",
         %{conn: conn, user: user} do
      owner = user_fixture()
      pet = pet_fixture(owner)
      entry = public_log(owner, pet)
      grant_fixture(pet, owner, user, "owner")

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}/logs/#{entry.id}")
      assert has_element?(lv, "#log-share-section")

      {:ok, _} =
        Goodmao2.Pets.grant_access(owner, pet, %{"identifier" => user.email, "role" => "viewer"})

      {:ok, _} = Goodmao2.Logs.update_entry(owner, pet, entry, %{"note" => "re-shared"})

      assert has_element?(lv, ".log-entry-summary")
      refute has_element?(lv, "#log-share-section")
    end

    test "leaves the page once an update makes the entry unreadable", %{conn: conn, user: user} do
      owner = user_fixture()
      pet = pet_fixture(owner)
      entry = public_log(owner, pet)
      access = grant_fixture(pet, owner, user, "viewer")

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}/logs/#{entry.id}")
      {:ok, _} = Goodmao2.Pets.revoke_access(owner, pet, access)
      {:ok, _} = Goodmao2.Logs.update_entry(owner, pet, entry, %{"note" => "after revoke"})

      assert_redirect(lv, ~p"/pets/#{pet.id}")
    end

    test "an owner can set and clear the link expiry", %{conn: conn, user: user} do
      pet = pet_fixture(user)
      entry = public_log(user, pet)

      {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}/logs/#{entry.id}")
      assert has_element?(lv, "#log-share-expiry-status", "No expiry")

      lv
      |> form("#log-share-expiry-form", %{expires_at: "2099-01-01T00:00"})
      |> render_submit()

      assert has_element?(lv, "#log-share-expiry-status", "Expires")
      assert has_element?(lv, "#log-share-expiry-clear")

      lv |> element("#log-share-expiry-clear") |> render_click()
      assert has_element?(lv, "#log-share-expiry-status", "No expiry")
    end
  end
end
