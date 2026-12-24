defmodule Hyper.E2e.OrphanVolumeTest do
  use ExUnit.Case, async: false

  import Hyper.E2e

  alias Hyper.Node.{Img, Reaper}
  alias Hyper.Node.Img.Mutable

  @moduletag :integration
  @moduletag :capture_log
  @moduletag timeout: :timer.minutes(5)

  @image System.get_env("HYPER_E2E_IMAGE", "public.ecr.aws/docker/library/alpine:3.19")

  test "reaping a volume whose owner was killed returns its blocks to the pool" do
    assert {:ok, img_id} = Hyper.Img.OciLoader.load(@image)
    vm_id = Hyper.Vm.Id.generate()
    volume = Mutable.dm_name(vm_id)

    assert {:ok, owner} =
             Img.create_mutable(img_id, vm_id, Hyper.Vm.Instance.spec(:micro).disk)

    empty = used_blocks()
    write(Mutable.blk_path(owner))
    assert used_blocks() > empty

    ref = Process.monitor(owner)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^owner, :killed}
    assert MapSet.member?(dm_devices(), volume)

    assert Reaper.reap(vm_id) == :ok

    refute MapSet.member?(dm_devices(), volume)
    assert used_blocks() <= empty
  end

  defp write(dev) do
    args = ["dd", "if=/dev/urandom", "of=#{dev}", "bs=1M", "count=64", "oflag=direct"]
    assert {_, 0} = System.cmd("sudo", args, stderr_to_stdout: true)
  end

  defp used_blocks do
    {status, 0} = System.cmd("sudo", ["dmsetup", "status", "hyper-thinpool"])
    [_, _, "thin-pool", _transaction, _metadata, data | _] = String.split(status)
    [used, _total] = String.split(data, "/")
    String.to_integer(used)
  end
end
