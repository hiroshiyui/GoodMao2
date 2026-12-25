defmodule Goodmao2.AnsiblePrivilegeTest do
  # A root task must not trust a path the service user, or another account on the shared host,
  # can swap: it would hand over or delete whatever a symlink there points at.
  use ExUnit.Case, async: true

  @roles Path.expand("../../ansible/roles", __DIR__)

  defp tasks(role) do
    [@roles, role, "tasks/main.yml"]
    |> Path.join()
    |> File.read!()
    |> String.split(~r/^- name: /m)
    |> tl()
  end

  test "root owns the directory the backups are in, and no task there follows a symlink" do
    assert [root, children] =
             Enum.filter(tasks("backup"), &(&1 =~ "state: directory" and &1 =~ "backup_path"))

    assert root =~ ~s(path: "{{ backup_path }}")
    assert root =~ "owner: root"
    refute children =~ ~s(- "{{ backup_path }}"\n)
    for task <- [root, children], do: assert(task =~ "follow: false")
  end

  test "nothing is downloaded to a shared temporary directory, or without a checksum" do
    for path <- Path.wildcard(@roles <> "/*/tasks/*.yml") do
      yaml = File.read!(path)
      refute yaml =~ ~r/^\s+(dest|src|path): "?\/(var\/)?tmp/m, path

      for task <- String.split(yaml, ~r/^- name: /m), task =~ "ansible.builtin.get_url:" do
        assert task =~ "checksum:", "#{path}: #{hd(String.split(task, "\n"))}"
      end
    end
  end

  test "the service user's own toolchain and build are deleted as that user" do
    removals = Enum.filter(tasks("elixir"), &(&1 =~ "ansible.builtin.file" and &1 =~ "absent"))
    assert length(removals) == 3
    for task <- removals, do: assert(task =~ ~s(become_user: "{{ goodmao_user }}"))
  end

  test "the app's database role cannot create databases" do
    assert File.read!(Path.join(@roles, "postgresql/tasks/main.yml")) =~
             "role_attr_flags: NOCREATEDB"
  end
end
