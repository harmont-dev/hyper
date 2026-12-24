defmodule Sys.Posix do
  @moduledoc "POSIX filesystem helpers."

  @group_or_other_write 0o022

  @doc "Check whether a file exists and is executable."
  @spec executable?(Path.t()) :: boolean()
  def executable?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  @doc """
  Test whether an existing file is a directory that the current user can write to, and if it
  doesn't exist, create it, including any parents.
  """
  @spec ensure_writable_dir(Path.t()) :: {:ok} | {:error, atom()}
  def ensure_writable_dir(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :directory, access: access}} when access in [:write, :read_write] ->
        {:ok}

      {:ok, %File.Stat{type: :directory}} ->
        {:error, :eacces}

      {:ok, %File.Stat{}} ->
        {:error, :enotdir}

      {:error, :enoent} ->
        case File.mkdir_p(path) do
          :ok -> {:ok}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec read_root_only(Path.t()) :: {:ok, binary()} | {:error, :untrusted | atom()}
  def read_root_only(path) do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        read_if_root_only(file)
      after
        :file.close(file)
      end
    else
      {:ok, %File.Stat{}} -> {:error, :untrusted}
      {:error, _} = err -> err
    end
  end

  @spec read_if_root_only(:file.fd()) :: {:ok, binary()} | {:error, :untrusted | atom()}
  defp read_if_root_only(file) do
    with {:ok, info} <- :file.read_file_info(file) do
      case File.Stat.from_record(info) do
        %File.Stat{type: :regular, uid: 0, gid: 0, mode: mode, size: size}
        when Bitwise.band(mode, @group_or_other_write) == 0 ->
          read_all(file, size)

        %File.Stat{} ->
          {:error, :untrusted}
      end
    end
  end

  @spec read_all(:file.fd(), non_neg_integer()) :: {:ok, binary()} | {:error, atom()}
  defp read_all(file, size) do
    case :file.read(file, size) do
      :eof -> {:ok, ""}
      result -> result
    end
  end
end
