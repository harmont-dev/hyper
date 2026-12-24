defmodule Hyper.Node.Udev do
  @moduledoc false

  @rule_file "10-hyper.rules"
  @rule_source "priv/udev/#{@rule_file}"
  @external_resource @rule_source
  @rule File.read!(@rule_source)

  @control "run/udev/control"
  @rule_dirs ~w(
    etc/udev/rules.d
    run/udev/rules.d
    usr/local/lib/udev/rules.d
    usr/lib/udev/rules.d
    lib/udev/rules.d
  )

  @type refusal :: {:udev_rule_missing | :udev_rule_differs, Path.t()}

  @spec test_system(Path.t()) :: :ok | {:error, refusal()}
  def test_system(root \\ "/") do
    if File.exists?(Path.join(root, @control)), do: check_rule(root), else: :ok
  end

  @spec check_rule(Path.t()) :: :ok | {:error, refusal()}
  defp check_rule(root) do
    [preferred | _] = candidates = Enum.map(@rule_dirs, &Path.join([root, &1, @rule_file]))

    case Enum.find(candidates, &File.exists?/1) do
      nil ->
        {:error, {:udev_rule_missing, preferred}}

      path ->
        if File.read(path) == {:ok, @rule}, do: :ok, else: {:error, {:udev_rule_differs, path}}
    end
  end
end
