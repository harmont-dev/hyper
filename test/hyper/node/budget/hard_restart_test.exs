defmodule Hyper.Node.Budget.HardRestartTest do
  use ExUnit.Case, async: false

  alias Hyper.Cfg.{Budget, Toml}
  alias Hyper.Node.Budget.Hard
  alias Hyper.Node.Net.Ip.Host
  alias Hyper.Node.VMSupervisor

  @host %Host{
    uplink: "if0",
    transit_prefix: {{10, 200, 0, 0}, 26},
    vm_prefix: {{0x2001, 0xDB8, 0, 0, 1, 0, 0, 0}, 80}
  }

  setup do
    original = Toml.reload()
    budget = :persistent_term.get(Budget, nil)

    on_exit(fn ->
      Toml.put_cache(original)
      if budget, do: :persistent_term.put(Budget, budget), else: :persistent_term.erase(Budget)
    end)

    Toml.put_cache(%{"jails" => %{"uid_gid_range" => [900_000, 900_010]}})
    {:ok, _} = Budget.load()
    start_supervised!(Hyper.Cluster.Budget)
    start_supervised!(Hyper.Node.Layer)
    :ok
  end

  test "losing the hard budget shuts down the VMs whose reservations were lost" do
    {:ok, {_, children}} = Hyper.Node.init(@host)
    group = start_supervised!(Enum.find(children, &(&1.id == :vms)))
    hard = Process.whereis(Hard)
    before = Hard.headroom()

    {:ok, vm} =
      DynamicSupervisor.start_child(VMSupervisor, {Task, fn -> Process.sleep(:infinity) end})

    ref = Process.monitor(vm)
    assert :ok = Hard.reserve(Hyper.Vm.Instance.spec(:micro), vm)
    refute Hard.headroom() == before

    Process.exit(hard, :kill)

    assert_receive {:DOWN, ^ref, :process, ^vm, :shutdown}, 1_000

    assert {Hard, replacement, :worker, _} =
             List.keyfind(Supervisor.which_children(group), Hard, 0)

    assert is_pid(replacement) and replacement != hard
    assert Hard.headroom() == before
  end
end
