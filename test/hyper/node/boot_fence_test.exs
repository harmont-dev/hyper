defmodule Hyper.Node.BootFenceTest do
  use ExUnit.Case, async: false

  alias Hyper.Cfg.{Budget, Toml}
  alias Hyper.Node.{Net, Users}
  alias Hyper.Node.Net.Ip.Host

  @moduletag :capture_log

  @mutable_sup Hyper.Node.Img.MutableSupervisor

  @host %Host{
    uplink: "if0",
    transit_prefix: {{10, 200, 0, 0}, 28},
    vm_prefix: {{0x2001, 0xDB8, 0, 0, 1, 0, 0, 0}, 80}
  }

  setup do
    original = Toml.reload()
    budget = :persistent_term.get(Budget, nil)

    on_exit(fn ->
      Toml.put_cache(original)
      if budget, do: :persistent_term.put(Budget, budget), else: :persistent_term.erase(Budget)
    end)

    Toml.put_cache(%{"jails" => %{"uid_gid_range" => [900_000, 900_003]}})
    {:ok, _} = Budget.load()
    start_supervised!(Hyper.Cluster.Budget)
    start_supervised!(Hyper.Node.Layer)
    start_supervised!({DynamicSupervisor, name: @mutable_sup})

    {:ok, {_, children}} = Hyper.Node.init(@host)
    start_supervised!(Enum.find(children, &(&1.id == :vms)))
    :ok
  end

  for pool <- [Users, Net] do
    test "a boot caught by a #{inspect(pool)} crash cannot free or keep an id of the new pools" do
      :ok = :sys.suspend(@mutable_sup)
      {boot, ref} = spawn_monitor(fn -> exit({:finished, start_vm()}) end)
      assert eventually(fn -> waiting?(@mutable_sup) end)

      restart(unquote(pool))
      {:ok, uid} = Users.claim()
      {:ok, net_id} = Net.claim()

      :ok = :sys.resume(@mutable_sup)
      assert_receive {:DOWN, ^ref, :process, ^boot, reason}, 1_000
      refute match?({:finished, _}, reason), "the boot outlived its pool: #{inspect(reason)}"

      assert Enum.sort([uid | claim_all(Users)]) == Enum.to_list(900_000..900_003)
      assert Enum.sort([net_id | claim_all(Net)]) == Enum.to_list(0..3)
    end
  end

  defp start_vm do
    spec = %Hyper.Vm.Spec{img_id: "img", type: :micro, arch: :x86_64}
    Hyper.Node.start_image_vm(Hyper.Vm.Id.generate(), spec)
  end

  defp claim_all(pool) do
    case pool.claim() do
      {:ok, id} -> [id | claim_all(pool)]
      {:error, :exhausted} -> []
    end
  end

  defp restart(pool) do
    last_child = Process.whereis(Hyper.Node.Budget.Supervisor)
    Process.exit(Process.whereis(pool), :kill)

    assert eventually(fn ->
             Process.whereis(Hyper.Node.Budget.Supervisor) not in [nil, last_child]
           end)
  end

  defp waiting?(name) do
    {:message_queue_len, waiting} = Process.info(Process.whereis(name), :message_queue_len)
    waiting > 0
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
