defmodule Hyper.Node.Budget.HardRestartTest do
  use ExUnit.Case, async: false

  alias Hyper.Cfg.{Budget, Toml}
  alias Hyper.Node.Budget.{Hard, Ledger}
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

    {:ok, {_, children}} = Hyper.Node.init(@host)
    group = start_supervised!(Enum.find(children, &(&1.id == :vms)))
    idle = Hard.headroom()

    {:ok, vm} =
      DynamicSupervisor.start_child(VMSupervisor, %{
        id: :vm,
        start: {Task, :start_link, [fn -> Process.sleep(:infinity) end]},
        restart: :temporary
      })

    :ok = Hard.reserve(Hyper.Vm.Instance.spec(:micro), vm)
    reserved = Hard.headroom()
    refute reserved == idle

    %{group: group, vm: vm, idle: idle, reserved: reserved}
  end

  test "a VM and its reservation both survive a hard budget crash", ctx do
    hard = Process.whereis(Hard)
    kill(hard)

    assert eventually(fn -> Process.whereis(Hard) not in [nil, hard] end)
    assert Process.alive?(ctx.vm)
    assert Hard.headroom() == ctx.reserved

    kill(ctx.vm)
    assert eventually(fn -> Hard.headroom() == ctx.idle end)
    assert Ledger.entries() == []
  end

  test "a VM that dies while the hard budget is down holds nothing once it returns", ctx do
    :ok = Supervisor.terminate_child(ctx.group, Hard)
    kill(ctx.vm)
    {:ok, _} = Supervisor.restart_child(ctx.group, Hard)

    assert eventually(fn -> Hard.headroom() == ctx.idle end)
    assert Ledger.entries() == []
  end

  test "losing the ledger shuts down the VMs whose reservations were lost", ctx do
    ref = Process.monitor(ctx.vm)
    kill(Process.whereis(Ledger))

    assert_receive {:DOWN, ^ref, :process, _, :shutdown}, 1_000
    assert eventually(fn -> Process.whereis(Hard) != nil end)
    assert Hard.headroom() == ctx.idle
  end

  defp kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000
  end

  defp eventually(check, attempts \\ 100)
  defp eventually(_check, 0), do: false

  defp eventually(check, attempts) do
    check.() ||
      (
        Process.sleep(10)
        eventually(check, attempts - 1)
      )
  end
end
