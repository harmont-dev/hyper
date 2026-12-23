defmodule Hyper.E2e.PlacementUnknownTest do
  use ExUnit.Case, async: false

  alias Hyper.Grpc.V1.CreateVmRequest

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: :timer.minutes(10)

  @image System.get_env("HYPER_E2E_IMAGE", "public.ecr.aws/docker/library/alpine:3.19")

  test "every call that may have booted a VM names it when its outcome is lost" do
    assert {:ok, img_id} = Hyper.Img.OciLoader.load(@image)
    spec = %Hyper.Vm.Spec{img_id: img_id, type: :micro}

    assert {:ok, parent} = Hyper.create_vm(spec)
    on_exit(fn -> Hyper.Node.stop_image_vm(parent) end)

    request = %CreateVmRequest{
      img_id: img_id,
      instance_type: :INSTANCE_TYPE_MICRO,
      arch: :ARCHITECTURE_X86_64
    }

    crash_boots()

    for {name, place} <- [
          create_vm: fn -> Hyper.create_vm(spec) end,
          fast_fork: fn -> Hyper.Vm.fast_fork(parent) end,
          fork: fn -> Hyper.Vm.fork(parent) end
        ] do
      assert {:error, {:placement_unknown, vm_id}} = place.(), "#{name} lost the VM's id"
      assert is_binary(vm_id)
    end

    error = catch_error(Hyper.Grpc.Server.create_vm(request, nil))
    assert error.status == GRPC.Status.unavailable()
    assert error.message =~ ~r/v[a-z2-7]{16}/
  end

  defp crash_boots do
    users = Process.whereis(Hyper.Node.Users)
    Process.unregister(Hyper.Node.Users)
    on_exit(fn -> Process.register(users, Hyper.Node.Users) end)
  end
end
