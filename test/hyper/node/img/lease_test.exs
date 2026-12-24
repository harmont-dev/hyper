defmodule Hyper.Node.Img.LeaseTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Hyper.Img
  alias Hyper.Img.Db
  alias Hyper.Img.Db.Repo
  alias Hyper.Node.Img.Lease

  @moduletag :external
  @moduletag :capture_log

  @ttl Unit.Time.s(1)
  @past_ttl_ms 2_500

  setup do
    path = Path.join(System.tmp_dir!(), "hyper-hold-#{System.unique_integer([:positive])}.img")
    File.write!(path, :crypto.strong_rand_bytes(4096))
    {:ok, img} = Img.create(path)
    %{img: img}
  end

  test "an image cannot be deleted for as long as the volume over it lives", %{img: img} do
    volume = start_volume(img, @ttl)

    Process.sleep(@past_ttl_ms)
    assert Img.delete(img) == {:error, :in_use}
    Process.exit(volume, :kill)
  end

  test "a killed volume gives its image up at once, not when the lease expires", %{img: img} do
    volume = start_volume(img, Unit.Time.s(60))
    assert Img.delete(img) == {:error, :in_use}

    Process.exit(volume, :kill)
    assert eventually(fn -> Img.delete(img) == :ok end)
  end

  test "a volume outlives a database that cannot renew its lease", %{img: img} do
    volume = start_volume(img, @ttl)

    Repo.query!("ALTER TABLE leases RENAME TO leases_away")
    on_exit(fn -> Repo.query("ALTER TABLE leases_away RENAME TO leases") end)
    Process.sleep(@past_ttl_ms)
    assert Process.alive?(volume)

    Repo.query!("ALTER TABLE leases_away RENAME TO leases")
    assert eventually(fn -> leased?(img) end)
    assert Img.delete(img) == {:error, :in_use}
    Process.exit(volume, :kill)
  end

  test "an image that is gone cannot be held", %{img: img} do
    :ok = Img.delete(img)
    Process.flag(:trap_exit, true)

    assert Lease.start_link(opts(img, @ttl)) == {:error, :unknown_image}
  end

  defp leased?(img) do
    now = DateTime.utc_now()
    Repo.exists?(from(l in Db.Lease, where: l.image_id == ^img and l.expires_at > ^now))
  end

  defp start_volume(img, ttl) do
    test = self()

    volume =
      spawn(fn ->
        {:ok, _lease} = Lease.start_link(opts(img, ttl))
        send(test, :leased)
        Process.sleep(:infinity)
      end)

    assert_receive :leased, 1_000
    volume
  end

  defp opts(img, ttl), do: %Lease.Opts{img_id: img, vm_id: Hyper.Vm.Id.generate(), ttl: ttl}

  defp eventually(check, attempts \\ 100)
  defp eventually(_check, 0), do: false

  defp eventually(check, attempts) do
    check.() ||
      (
        Process.sleep(20)
        eventually(check, attempts - 1)
      )
  end
end
