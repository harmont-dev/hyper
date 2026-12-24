defmodule Hyper.Node.UdevTest do
  use ExUnit.Case, async: true

  alias Hyper.Node.Udev

  @rule File.read!("priv/udev/10-hyper.rules")
  @control "run/udev/control"
  @etc "etc/udev/rules.d/10-hyper.rules"
  @usr "usr/lib/udev/rules.d/10-hyper.rules"

  test "a node boots only on the rule this build ships, wherever udev would load it from" do
    rows = [
      {"no udev", %{}, :ok},
      {"installed by hand", %{@control => "", @etc => @rule}, :ok},
      {"installed by a package", %{@control => "", @usr => @rule}, :ok},
      {"never installed", %{@control => ""}, {:udev_rule_missing, @etc}},
      {"left by an older build", %{@control => "", @etc => "# old"}, {:udev_rule_differs, @etc}},
      {"masked by /etc", %{@control => "", @etc => "", @usr => @rule}, {:udev_rule_differs, @etc}}
    ]

    for {name, files, expected} <- rows do
      root = Path.join(System.tmp_dir!(), "hyper-udev-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)

      for {path, content} <- files do
        File.mkdir_p!(Path.dirname(Path.join(root, path)))
        File.write!(Path.join(root, path), content)
      end

      expected =
        with {reason, path} <- expected, do: {:error, {reason, Path.join(root, path)}}

      assert {name, Udev.test_system(root)} == {name, expected}
    end
  end
end
