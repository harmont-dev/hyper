defmodule Hyper.Node.WorkDir do
  @moduledoc false

  alias Hyper.Cfg.Dirs

  @spec secure :: :ok | {:error, {:work_dir, Path.t(), File.posix()}}
  def secure do
    with :ok <- create(Dirs.work_dir()),
         :ok <- restrict(Dirs.work_dir()) do
      restrict(Dirs.layer_dir())
    end
  end

  @spec create(Path.t()) :: :ok | {:error, {:work_dir, Path.t(), File.posix()}}
  defp create(dir), do: dir |> Sys.Posix.mkdir_private() |> blame(dir)

  @spec restrict(Path.t()) :: :ok | {:error, {:work_dir, Path.t(), File.posix()}}
  defp restrict(dir), do: dir |> File.chmod(Sys.Posix.private_dir_mode()) |> blame(dir)

  @spec blame(:ok | {:error, File.posix()}, Path.t()) ::
          :ok | {:error, {:work_dir, Path.t(), File.posix()}}
  defp blame(:ok, _dir), do: :ok
  defp blame({:error, reason}, dir), do: {:error, {:work_dir, dir, reason}}
end
