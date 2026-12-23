defmodule Hyper.VmLostForkTest do
  use ExUnit.Case, async: false

  alias Hyper.Cluster.Routing
  alias Hyper.Node.FireVMM.Opts

  @moduletag :capture_log

  setup do
    unless Process.whereis(Routing) do
      _ = Application.ensure_all_started(:horde)
      _ = Application.ensure_all_started(:grpc)
      start_supervised!(Routing)
    end

    parent_id = Hyper.Vm.Id.generate()
    :ok = Routing.register_self({parent_id, :supervisor})

    start_supervised!(
      {Task,
       fn ->
         :ok = Routing.register_self({parent_id, :state})
         crash_the_forking_node(parent_id)
       end}
    )

    await(fn -> Hyper.id(self()) == parent_id end)
    await(fn -> Horde.Registry.lookup(Routing.name(), {parent_id, :state}) != [] end)

    %{parent_id: parent_id}
  end

  test "a fork whose node crashes mid-call names the child it may have booted",
       %{parent_id: parent_id} do
    forks = [
      fast_fork: fn -> Hyper.Vm.fast_fork(self()) end,
      fork: fn -> Hyper.Vm.fork(self()) end,
      fork_vm: fn -> Hyper.fork_vm(parent_id) end
    ]

    child_ids =
      for {name, fork} <- forks do
        assert {:error, {:placement_unknown, child_id}} = fork.(), "#{name} lost the child's id"
        assert is_binary(child_id)
        child_id
      end

    assert Enum.uniq([parent_id | child_ids]) == [parent_id | child_ids]
  end

  test "ForkVm answers UNAVAILABLE naming the child", %{parent_id: parent_id} do
    request = %Hyper.Grpc.V1.ForkVmRequest{vm_id: parent_id}
    error = catch_error(Hyper.Grpc.Server.fork_vm(request, nil))

    assert error.status == GRPC.Status.unavailable()
    assert [child_id] = Regex.run(~r/v[a-z2-7]{16}/, error.message)
    assert child_id != parent_id
  end

  defp crash_the_forking_node(parent_id) do
    receive do
      {:"$gen_call", from, :describe} ->
        :gen_statem.reply(from, %Opts{vm_id: parent_id, type: :no_such_type})
        crash_the_forking_node(parent_id)
    end
  end

  defp await(ready?, tries \\ 200) do
    cond do
      ready?.() -> :ok
      tries == 0 -> flunk("routing entry never materialised")
      true -> Process.sleep(5) && await(ready?, tries - 1)
    end
  end
end
