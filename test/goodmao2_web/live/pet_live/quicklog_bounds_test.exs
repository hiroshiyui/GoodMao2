defmodule Goodmao2Web.PetLive.QuicklogBoundsTest do
  @moduledoc """
  A caretaker's crafted number must not leave a pet's page unopenable for everyone else.
  """
  use Goodmao2Web.ConnCase, async: true

  import Goodmao2.PetsFixtures
  import Phoenix.LiveViewTest

  setup :register_and_log_in_user

  setup %{user: user} do
    %{pet: pet_fixture(user, %{"weight_unit" => "kilograms"})}
  end

  test "an oversized quick-tap weight is refused and the page still opens", %{
    conn: conn,
    pet: pet
  } do
    {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

    render_click(lv, "quicktap", %{
      "type" => "weight",
      "weight_grams" => String.duplicate("9", 400)
    })

    assert Goodmao2.Repo.aggregate(Goodmao2.Logs.LogEntry, :count) == 0
    assert {:ok, _lv, _html} = live(conn, ~p"/pets/#{pet.id}")
  end

  test "a weight too large to convert to grams is refused, not a crash", %{conn: conn, pet: pet} do
    {:ok, lv, _html} = live(conn, ~p"/pets/#{pet.id}")

    html = render_click(lv, "quicktap", %{"type" => "weight", "weight" => "1e308"})

    assert html =~ "weight_grams is out of range"
    assert Goodmao2.Repo.aggregate(Goodmao2.Logs.LogEntry, :count) == 0
  end
end
