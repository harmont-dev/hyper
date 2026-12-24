defmodule Hyper.Node.WorkDirTest do
  use ExUnit.Case, async: false

  alias Hyper.Cfg.Dirs
  alias Hyper.Node.WorkDir

  setup do
    original = Hyper.Cfg.Toml.reload()
    tmp = Path.join(System.tmp_dir!(), "hyper-work-dir-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)

    on_exit(fn ->
      Hyper.Cfg.Toml.put_cache(original)
      File.rm_rf!(tmp)
    end)

    {:ok, tmp: tmp, toml: original}
  end

  defp configure(toml, work_dir, store) do
    Hyper.Cfg.Toml.put_cache(
      Map.merge(toml, %{"work_dir" => work_dir, "img" => %{"store" => store}})
    )
  end

  defp mkdir_open!(path) do
    File.mkdir_p!(path)
    File.chmod!(path, 0o775)
  end

  defp mode(path), do: Bitwise.band(File.lstat!(path).mode, 0o7777)

  test "an open install is closed to other users, wherever the layer store is", ctx do
    work_dir = Path.join(ctx.tmp, "work")

    for store <- [Path.join(work_dir, "layers"), Path.join(ctx.tmp, "elsewhere")] do
      configure(ctx.toml, work_dir, store)
      Enum.each([work_dir, store], &mkdir_open!/1)
      layer = Path.join(store, "layer_abc.img")
      File.write!(layer, "guest data")

      assert WorkDir.secure() == :ok

      assert {mode(Dirs.work_dir()), mode(Dirs.layer_dir())} == {0o700, 0o700}, store
      assert File.read!(layer) == "guest data"
    end
  end

  test "a missing work_dir is created private, a missing layer store refuses boot", ctx do
    work_dir = Path.join(ctx.tmp, "work")
    store = Path.join(ctx.tmp, "unmounted")
    configure(ctx.toml, work_dir, store)

    assert WorkDir.secure() == {:error, {:work_dir, store, :enoent}}
    assert mode(work_dir) == 0o700
    refute File.exists?(store)
  end

  test "a work_dir that is not a directory refuses boot and is left alone", ctx do
    work_dir = Path.join(ctx.tmp, "work")
    File.write!(work_dir, "")
    File.chmod!(work_dir, 0o644)
    configure(ctx.toml, work_dir, ctx.tmp)

    assert WorkDir.secure() == {:error, {:work_dir, work_dir, :eexist}}
    assert mode(work_dir) == 0o644
  end
end
