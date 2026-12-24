defmodule Hyper.E2e.UntrustedConfigTest do
  use ExUnit.Case, async: false

  @moduletag :integration

  @config "/etc/hyper/config.toml"

  setup do
    {:ok, %File.Stat{uid: uid, gid: gid, mode: mode}} = File.stat(@config)

    on_exit(fn ->
      sudo(["chown", "#{uid}:#{gid}", @config])
      sudo(["chmod", Integer.to_string(Bitwise.band(mode, 0o7777), 8), @config])
    end)
  end

  test "a node refuses a config the helper would refuse, instead of using it or the defaults" do
    assert {_, 0} = load_config()

    rows = [
      {"group-writable", "0:0", "0664"},
      {"world-writable", "0:0", "0646"},
      {"owned by another user", "65534:0", "0644"},
      {"owned by another group", "0:65534", "0644"},
      {"unreadable to the node", "0:0", "0600"}
    ]

    for {name, owner, mode} <- rows do
      sudo(["chown", owner, @config])
      sudo(["chmod", mode, @config])
      {output, status} = load_config()

      assert status != 0, "#{name}: loaded"
      assert output =~ @config, "#{name}: #{output}"
    end
  end

  defp load_config do
    paths = Enum.flat_map([:hyper, :toml], &["-pa", Application.app_dir(&1, "ebin")])
    args = paths ++ ["-e", ~s|Hyper.Cfg.Toml.fetch("work_dir")|]
    System.cmd("elixir", args, stderr_to_stdout: true)
  end

  defp sudo(args) do
    assert {_, 0} = System.cmd("sudo", args, stderr_to_stdout: true)
  end
end
