defmodule Hyper.Img.CreateDerivedTest do
  use ExUnit.Case, async: false

  alias Hyper.Cfg.Dirs
  alias Hyper.Img
  alias Hyper.Img.Db.{Blob, Image, Repo}
  alias Unit.Information

  @lock_timeout_ms Unit.Time.as_ms(Unit.Time.s(5))
  @poll_ms Unit.Time.as_ms(Unit.Time.ms(10))

  defp consumable!(bytes) do
    path =
      Path.join(System.tmp_dir!(), "hyper-derived-#{System.unique_integer([:positive])}.img")

    File.write!(path, bytes)
    path
  end

  defp blob_id(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  # Opt-in: needs Postgres and a writable layer store. mix test --include external
  @tag :external
  test "create_derived records parent chain + delta, idempotently" do
    {:ok, base_id} = Img.create(consumable!(:crypto.strong_rand_bytes(4096)), label: "base")
    delta_bytes = :crypto.strong_rand_bytes(2048)

    {:ok, img_id} =
      Img.create_derived(base_id, consumable!(delta_bytes), Information.gib(2), label: "delta")

    assert [%Blob{id: ^base_id, kind: :base}, %Blob{kind: :delta} = delta] =
             Image.resolve_chain(img_id)

    for id <- [base_id, delta.id] do
      layer = Path.join(Dirs.layer_dir(), "layer_#{id}.img")
      assert Bitwise.band(File.stat!(layer).mode, 0o7777) == 0o600
    end

    assert Image.device_size(base_id) == {:ok, Information.bytes(4096)}
    assert Image.device_size(img_id) == {:ok, Information.gib(2)}

    # Same bytes over the same parent: the same derived image, no duplicates.
    assert {:ok, ^img_id} =
             Img.create_derived(base_id, consumable!(delta_bytes), Information.gib(2),
               label: "delta"
             )

    # The same delta captured on a bigger volume is another image over the same blob.
    assert {:ok, bigger} =
             Img.create_derived(base_id, consumable!(delta_bytes), Information.gib(4))

    assert bigger != img_id
    assert Image.device_size(bigger) == {:ok, Information.gib(4)}
    assert Enum.map(Image.resolve_chain(bigger), & &1.id) == [base_id, delta.id]

    # An unknown parent is refused, never silently recorded.
    assert {:error, {:unknown_parent_image, _}} =
             Img.create_derived("no-such-image", consumable!(<<1>>), Information.gib(2))
  end

  @tag :external
  test "deleting the parent waits for a fork to commit its layer references" do
    size = Information.gib(2)
    {:ok, base} = Img.create(consumable!(layer_bytes()))
    inherited = layer_bytes()
    {:ok, parent} = Img.create_derived(base, consumable!(inherited), size)
    :ok = Img.delete(base)
    delta = layer_bytes()

    {:ok, {child, delete}} =
      Repo.transaction(fn ->
        {:ok, child} = Img.create_derived(parent, consumable!(delta), size)
        delete = blocked_by_transaction(fn -> Img.delete(parent) end)

        # Waiting only at drop_blob/1 would already have lost the parent image.
        assert Repo.get(Image, parent)
        {child, delete}
      end)

    assert :ok = Task.await(delete)
    refute Repo.get(Image, parent)
    ids = Enum.map(Image.resolve_chain(child), & &1.id)
    assert ids == [base, blob_id(inherited), blob_id(delta)]
    for id <- ids, do: assert(File.exists?(Path.join(Dirs.layer_dir(), "layer_#{id}.img")))
    assert :ok = Img.delete(child)
  end

  @tag :external
  test "a fork waiting on a deleted parent fails even if another image keeps its blobs" do
    {:ok, parent} = Img.create(consumable!(layer_bytes()))
    size = Information.gib(2)
    {:ok, sibling} = Img.create_derived(parent, consumable!(layer_bytes()), size)
    delta = layer_bytes()

    {:ok, fork} =
      Repo.transaction(fn ->
        :ok = Img.delete(parent)
        blocked_by_transaction(fn -> Img.create_derived(parent, consumable!(delta), size) end)
      end)

    assert {:error, {:unknown_parent_image, ^parent}} = Task.await(fork)
    refute Repo.get(Image, Img.derived_image_id(parent, blob_id(delta), size))
    refute Repo.get(Blob, blob_id(delta))
    assert :ok = Img.delete(sibling)
  end

  defp layer_bytes, do: :crypto.strong_rand_bytes(Information.as_bytes(Information.kib(2)))

  # Keep the first transaction open until PostgreSQL confirms the other
  # connection is waiting on it, regardless of scheduler timing.
  defp blocked_by_transaction(fun) do
    owner = self()

    task =
      Task.async(fn ->
        Repo.checkout(fn ->
          %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
          send(owner, {:backend, pid})
          fun.()
        end)
      end)

    assert_receive {:backend, pid}, @lock_timeout_ms
    sql = "SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))"

    assert Enum.any?(1..div(@lock_timeout_ms, @poll_ms), fn _ ->
             assert is_nil(Task.yield(task, @poll_ms))
             Repo.query!(sql, [pid]).rows == [[true]]
           end)

    task
  end

  @tag :external
  test "a derived image smaller than its parent is refused and nothing of it is recorded" do
    {:ok, base_id} = Img.create(consumable!(:crypto.strong_rand_bytes(4096)))

    {:ok, parent} =
      Img.create_derived(
        base_id,
        consumable!(:crypto.strong_rand_bytes(2048)),
        Information.gib(4)
      )

    delta_bytes = :crypto.strong_rand_bytes(2048)
    delta_path = consumable!(delta_bytes)

    assert Img.create_derived(parent, delta_path, Information.gib(2)) ==
             {:error, {:smaller_than_parent, Information.gib(2), Information.gib(4)}}

    refute File.exists?(delta_path)
    assert Repo.get(Blob, blob_id(delta_bytes)) == nil

    assert Repo.get(Image, Img.derived_image_id(parent, blob_id(delta_bytes), Information.gib(2))) ==
             nil
  end

  @tag :external
  test "create_vm refuses an image bigger than the instance disk before placing it" do
    {:ok, base_id} = Img.create(consumable!(:crypto.strong_rand_bytes(4096)))
    size = Information.gib(5)

    {:ok, img_id} =
      Img.create_derived(base_id, consumable!(:crypto.strong_rand_bytes(2048)), size)

    too_small =
      Enum.filter(Hyper.Vm.Instance.types(), fn type ->
        Information.as_bytes(Hyper.Vm.Instance.spec(type).disk) < Information.as_bytes(size)
      end)

    assert too_small != []

    for type <- too_small do
      assert Hyper.create_vm(%Hyper.Vm.Spec{img_id: img_id, type: type}) ==
               {:error, {:image_exceeds_disk, size, type}}
    end
  end

  @tag :external
  test "failed publication cannot unlink a delta backing another image" do
    size = Information.gib(2)
    {:ok, first} = Img.create(consumable!(:crypto.strong_rand_bytes(4096)))
    {:ok, second} = Img.create(consumable!(:crypto.strong_rand_bytes(4096)))
    bytes = :crypto.strong_rand_bytes(2048)
    {:ok, image} = Img.create_derived(first, consumable!(bytes), size)
    path = Path.join(Dirs.layer_dir(), "layer_#{blob_id(bytes)}.img")

    # Recreate the state at rollback without relying on scheduler timing:
    # the failing writer creates the file, but another image references it.
    File.rm!(path)

    assert {:error, {:record_failed, :image, _}} =
             Img.create_derived(second, consumable!(bytes), size, label: :invalid)

    assert File.read(path) == {:ok, bytes}
    assert Enum.map(Image.resolve_chain(image), & &1.id) == [first, blob_id(bytes)]
  end
end
