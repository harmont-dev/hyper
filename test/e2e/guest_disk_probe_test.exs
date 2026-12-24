defmodule Hyper.E2e.GuestDiskProbeTest do
  use ExUnit.Case, async: false

  import Hyper.E2e

  @moduletag :integration
  @moduletag timeout: :timer.minutes(10)

  @image System.get_env("HYPER_E2E_IMAGE", "public.ecr.aws/docker/library/alpine:3.19")

  test "neither udev nor LVM reads the disks of a running VM" do
    assert {:ok, img_id} = Hyper.Img.OciLoader.load(@image)
    assert {:ok, vm} = Hyper.create_vm(%Hyper.Vm.Spec{img_id: img_id, type: :micro})
    on_exit(fn -> Hyper.Node.stop_image_vm(vm) end)
    assert {:ok, %{exit_code: 0}} = await_exec(vm, ["/bin/sync"])

    mapped = for "hyper-" <> _ = name <- dm_devices(), do: "/dev/mapper/#{name}"
    loops = loops_under(Hyper.Cfg.Dirs.work_dir())
    assert Enum.any?(mapped, &String.starts_with?(&1, "/dev/mapper/hyper-rw-"))
    assert loops != []

    for device <- mapped ++ loops do
      sudo!(["udevadm", "trigger", "--action=change", "--settle", "--name-match=#{device}"])
      properties = sudo!(["udevadm", "info", "--query=property", "--name=#{device}"])

      assert properties =~ "UDISKS_IGNORE=1", "#{device} is not covered by the udev rule"
      refute properties =~ "ID_FS_", "udev read a filesystem signature from #{device}"
    end

    seen_by_lvm = sudo!(["pvs", "--all", "--noheadings", "--options", "pv_name"])
    refute seen_by_lvm =~ "/dev/mapper/hyper-"
  end

  defp loops_under(dir) do
    for line <-
          String.split(sudo!(["losetup", "--list", "--noheadings", "-O", "NAME,BACK-FILE"]), "\n"),
        [loop, backing] <- [String.split(line)],
        String.starts_with?(backing, dir),
        do: loop
  end

  defp sudo!(argv) do
    {out, 0} = System.cmd("sudo", argv)
    out
  end
end
