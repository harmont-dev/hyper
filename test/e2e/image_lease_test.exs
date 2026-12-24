defmodule Hyper.E2e.ImageLeaseTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import Hyper.E2e

  alias Hyper.Img.Db.{Lease, Repo}

  @moduletag :integration
  @moduletag timeout: :timer.minutes(5)

  @image System.get_env("HYPER_E2E_IMAGE", "public.ecr.aws/docker/library/alpine:3.19")

  test "an image cannot be deleted while a VM or its fork runs from it" do
    assert {:ok, img_id} = Hyper.Img.OciLoader.load(@image)
    assert {:ok, parent} = Hyper.create_vm(%Hyper.Vm.Spec{img_id: img_id, type: :micro})
    on_exit(fn -> Hyper.Node.stop_image_vm(parent) end)
    parent_id = Hyper.id(parent)

    assert Hyper.Img.delete(img_id) == {:error, :in_use}

    assert {:ok, child} = Hyper.Vm.fast_fork(parent)
    on_exit(fn -> Hyper.Node.stop_image_vm(child) end)
    child_id = Hyper.id(child)

    :ok = Hyper.Node.stop_image_vm(parent)
    assert poll_until(fn -> not leased?(parent_id) end, :timer.minutes(1))
    assert leased?(child_id)
    assert Hyper.Img.delete(img_id) == {:error, :in_use}
  end

  defp leased?(vm_id), do: Repo.exists?(from(l in Lease, where: l.vm_id == ^vm_id))
end
