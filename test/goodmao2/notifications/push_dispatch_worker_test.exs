defmodule Goodmao2.Notifications.PushDispatchWorkerTest do
  use Goodmao2.DataCase, async: true
  use Oban.Testing, repo: Goodmao2.Repo

  import Goodmao2.AccountsFixtures
  import Goodmao2.PetsFixtures

  alias Goodmao2.Notifications
  alias Goodmao2.Notifications.PushDispatchWorker
  alias Goodmao2.Notifications.PushSubscription
  alias Goodmao2.Notifications.WebPush
  alias Goodmao2.Notifications.WebPush.SafeClient
  alias Goodmao2.Settings

  defp configure_vapid do
    {public_key, encrypted_private} = WebPush.generate_keypair()
    {:ok, _} = Settings.put("vapid_public_key", public_key)
    {:ok, _} = Settings.put("vapid_private_key_encrypted", Base.encode64(encrypted_private))
  end

  defp insert_subscription(user, opts \\ []) do
    {p256dh, _} = :crypto.generate_key(:ecdh, :prime256v1)

    {:ok, subscription} =
      %PushSubscription{}
      |> PushSubscription.changeset(%{
        endpoint: "https://push.example.com/#{System.unique_integer([:positive])}",
        p256dh: p256dh,
        auth: :crypto.strong_rand_bytes(16),
        user_id: user.id
      })
      |> Repo.insert()

    case opts[:deleted_at] do
      nil -> subscription
      at -> subscription |> Ecto.Changeset.change(deleted_at: at) |> Repo.update!()
    end
  end

  defp announce(user),
    do: Notifications.create(user.id, "announcement", %{"title" => "t", "body" => "b"})

  describe "create/3 enqueue gating" do
    test "does NOT enqueue a push when VAPID is unconfigured" do
      user = user_fixture()
      {:ok, _} = announce(user)
      refute_enqueued(worker: PushDispatchWorker)
    end

    test "enqueues a push dispatch when VAPID is configured" do
      configure_vapid()
      user = user_fixture()
      {:ok, notification} = announce(user)
      assert_enqueued(worker: PushDispatchWorker, args: %{"notification_id" => notification.id})
    end
  end

  describe "perform/1" do
    setup do
      configure_vapid()
      :ok
    end

    test "sends one push per live subscription and skips soft-deleted ones" do
      test_pid = self()

      Req.Test.stub(SafeClient, fn conn ->
        send(test_pid, :push_sent)
        Plug.Conn.send_resp(conn, 201, "")
      end)

      user = user_fixture()
      _live = insert_subscription(user)
      _stale = insert_subscription(user, deleted_at: ~U[2020-01-01 00:00:00Z])
      {:ok, notification} = announce(user)

      assert :ok = perform_job(PushDispatchWorker, %{"notification_id" => notification.id})

      assert_received :push_sent
      refute_received :push_sent
    end

    test "is a no-op when the user has no subscriptions" do
      user = user_fixture()
      {:ok, notification} = announce(user)
      assert :ok = perform_job(PushDispatchWorker, %{"notification_id" => notification.id})
    end
  end

  describe "one account cannot stall push for everyone (audit 2026-11-15)" do
    test "push jobs run on their own queue, not the one carrying reminders and login mail" do
      configure_vapid()
      user = user_fixture()
      {:ok, _} = announce(user)

      assert_enqueued(worker: PushDispatchWorker, queue: :push)
      refute_enqueued(worker: PushDispatchWorker, queue: :default)
    end

    test "registering past the cap retires the least-recently refreshed subscription" do
      user = user_fixture()
      cap = Notifications.max_push_subscriptions()

      [first | _] =
        for _ <- 1..(cap + 1) do
          {p256dh, _} = :crypto.generate_key(:ecdh, :prime256v1)

          {:ok, sub} =
            Notifications.upsert_push_subscription(
              user,
              %{
                endpoint: "https://push.example.com/#{System.unique_integer([:positive])}",
                p256dh: p256dh,
                auth: :crypto.strong_rand_bytes(16)
              },
              "session-token"
            )

          sub
        end

      live =
        Repo.all(
          from s in PushSubscription, where: s.user_id == ^user.id and is_nil(s.deleted_at)
        )

      assert length(live) == cap
      assert Repo.get(PushSubscription, first.id).deleted_at
    end

    test "a subscription whose key cannot be used does not stop the others" do
      configure_vapid()
      user = user_fixture()

      # 65 bytes, so it passes storage validation, but not a point on P-256.
      {:ok, _bad} =
        %PushSubscription{}
        |> PushSubscription.changeset(%{
          endpoint: "https://push.example.com/bad-#{System.unique_integer([:positive])}",
          p256dh: <<4>> <> :binary.copy(<<0xFF>>, 64),
          auth: :crypto.strong_rand_bytes(16),
          user_id: user.id
        })
        |> Repo.insert()

      good = insert_subscription(user)
      test_pid = self()

      Req.Test.stub(SafeClient, fn conn ->
        send(test_pid, {:pushed, conn.request_path})
        Plug.Conn.send_resp(conn, 201, "")
      end)

      assert :ok = Notifications.push_to_user(user.id, %{"title" => "t"})

      good_path = URI.parse(good.endpoint).path
      assert_received {:pushed, ^good_path}
    end
  end

  describe "perform/1 re-checks access at send time" do
    setup do
      configure_vapid()
      test_pid = self()

      Req.Test.stub(SafeClient, fn conn ->
        send(test_pid, :push_sent)
        Plug.Conn.send_resp(conn, 201, "")
      end)

      owner = user_fixture()
      pet = pet_fixture(owner)
      member = user_fixture()
      access = grant_fixture(pet, owner, member, "co_caretaker")
      insert_subscription(member)
      entry = log_entry_fixture(owner, pet, %{"type" => "food", "data" => %{"amount" => "full"}})

      {:ok, log_added} =
        Notifications.create(member.id, "log_added", %{
          "pet_id" => pet.id,
          "pet_name" => pet.name,
          "entry_id" => entry.id,
          "log_type" => entry.type
        })

      %{owner: owner, pet: pet, member: member, access: access, entry: entry, bell: log_added}
    end

    defp dispatch(bell), do: perform_job(PushDispatchWorker, %{"notification_id" => bell.id})

    test "still pushes while the recipient can see the entry", %{bell: bell} do
      assert :ok = dispatch(bell)
      assert_received :push_sent
    end

    test "a recipient whose access was revoked since gets no push", ctx do
      {:ok, _} = Goodmao2.Pets.revoke_access(ctx.owner, ctx.pet, ctx.access)
      assert :ok = dispatch(ctx.bell)
      refute_received :push_sent
    end

    test "nor once the entry is deleted, or the history hidden", ctx do
      {:ok, _} = Goodmao2.Logs.delete_entry(ctx.owner, ctx.pet, ctx.entry)
      assert :ok = dispatch(ctx.bell)
      refute_received :push_sent

      entry =
        log_entry_fixture(ctx.owner, ctx.pet, %{
          "type" => "food",
          "data" => %{"amount" => "partial"}
        })

      {:ok, bell} =
        Notifications.create(ctx.member.id, "log_added", %{
          "pet_id" => ctx.pet.id,
          "pet_name" => ctx.pet.name,
          "entry_id" => entry.id,
          "log_type" => entry.type
        })

      {:ok, _} = Goodmao2.Pets.set_history_hidden(ctx.owner, ctx.pet, true)
      assert :ok = dispatch(bell)
      refute_received :push_sent
    end

    test "a medication reminder needs write access now, not a demotion to viewer", ctx do
      {:ok, bell} =
        Notifications.create(ctx.member.id, "medication_due", %{
          "pet_id" => ctx.pet.id,
          "pet_name" => ctx.pet.name,
          "medication_name" => "Drops",
          "dose" => "1 drop",
          "schedule_id" => 1,
          "dose_id" => 1,
          "due_at" => DateTime.to_iso8601(DateTime.utc_now())
        })

      {:ok, _} =
        Goodmao2.Pets.grant_access(ctx.owner, ctx.pet, %{
          "identifier" => ctx.member.email,
          "role" => "viewer"
        })

      assert :ok = dispatch(bell)
      refute_received :push_sent
    end

    test "the notice that access was revoked is still pushed", ctx do
      {:ok, _} = Goodmao2.Pets.revoke_access(ctx.owner, ctx.pet, ctx.access)

      bell =
        Repo.get_by!(Goodmao2.Notifications.Notification,
          user_id: ctx.member.id,
          type: "access_revoked"
        )

      assert :ok = dispatch(bell)
      assert_received :push_sent
    end
  end
end
