defmodule Hyper.Img.OciLoader do
  @moduledoc """
  Builds an ext4 rootfs from an OCI image and hands it to `Hyper.Img.create/2`.

  `load/1` takes a registry reference (e.g. `"docker.io/library/alpine:3.19"`)
  and:

    1. **pulls** it with `skopeo`, selecting the manifest entry matching this node's
       architecture, into a local OCI layout.
    2. **flattens** it with `umoci unpack`, which applies OCI whiteouts/opaque dirs correctly,
       yielding a merged rootfs directory.
    3. **builds** an ext4 image of that rootfs with `mke2fs -d`, then restores
       the image's file owners and modes with `debugfs` (a rootless unpack
       records them in an mtree rather than on disk).
    4. hands the ext4 file to `Hyper.Img.create/2`, which content-addresses it,
       publishes it into the media store, and records it as a base image --
       returning the `img_id`.

  This module owns only the OCI-to-ext4 conversion; ingesting a prepared image
  file into the store and database is `Hyper.Img`'s job.
  """

  use Unit.Operators

  import Bitwise

  alias Hyper.Img.OciLoader.{Debugfs, Mtree, Rootfs, Umoci}
  alias Hyper.Node.FireVMM.GuestAgent
  alias Unit.Information

  require Logger

  @block_size Information.kib(4)
  @group_bytes Information.mib(128)
  @inode_size 256
  @bytes_per_inode Information.kib(16)
  @journal Information.mib(64)

  @doc "Load `ref` into the store and DB. See the module doc. Label defaults to `ref`."
  @spec load(String.t()) :: {:ok, Hyper.Img.id()} | {:error, term()}
  def load(ref), do: load(ref, [])

  @doc """
  Load `ref`. `opts[:label]` sets the human-readable `images.label` (defaults to
  `ref`).

  Returns `{:error, {:missing_tools, names}}` when the node lacks a required
  external tool (`skopeo`/`umoci`/`mke2fs`/`debugfs`); the check runs up front so the load
  fails fast before the multi-minute pull.
  """
  @spec load(String.t(), keyword()) :: {:ok, Hyper.Img.id()} | {:error, term()}
  def load(ref, opts) when is_binary(ref) and is_list(opts) do
    Logger.info("oci: loading image #{ref}")

    case do_load(ref, opts) do
      {:ok, id} = ok ->
        Logger.info("oci: loaded #{ref} as image #{id}")
        ok

      {:error, reason} = err ->
        Logger.warning("oci: failed to load #{ref}: #{inspect(reason)}")
        err
    end
  end

  @spec do_load(String.t(), keyword()) :: {:ok, Hyper.Img.id()} | {:error, term()}
  defp do_load(ref, opts) do
    label = Keyword.get(opts, :label, ref)

    with {:ok, source} <- source(ref),
         :ok <- Umoci.ensure_installed(),
         :ok <- test_system(),
         {:ok, arch} <- Sys.Arch.current() do
      Sys.Tmp.with_tempdir("hyper-oci", fn tmp ->
        with {:ok, rootfs} <- pull_and_unpack(source, Sys.Arch.goarch(arch), tmp),
             {:ok, owners} <- Mtree.read_owners(Path.dirname(rootfs)),
             {:ok, entries} <- Rootfs.unlock(rootfs),
             {:ok, script} <- Debugfs.script(Rootfs.fixups(entries, owners)),
             script_path = Path.join(tmp, "ext4-ownership"),
             :ok <- File.write(script_path, script),
             :ok <- stage_agent(rootfs, arch),
             {:ok, {content, files}} <- dir_usage(rootfs) do
          publish_ext4(rootfs, ext4_params(content, files), script_path, label)
        end
      end)
    end
  end

  @doc """
  Verify the external tools the loader needs (`skopeo`, `umoci`, `mke2fs`,
  `debugfs`) are resolvable on this host. Returns `{:error, {:missing_tools, names}}` listing
  any that are absent.
  """
  @spec test_system() :: :ok | {:error, term()}
  def test_system do
    with {:ok, _arch} <- Sys.Arch.current() do
      tools = [
        {"skopeo", Hyper.Cfg.Tools.skopeo()},
        {"umoci", Umoci.bin()},
        {"mke2fs", Hyper.Cfg.Tools.mke2fs()},
        {"debugfs", Hyper.Cfg.Tools.debugfs()}
      ]

      missing = for {name, path} <- tools, System.find_executable(path) == nil, do: name

      if missing == [], do: :ok, else: {:error, {:missing_tools, missing}}
    end
  end

  # Validate `ref` and return the `skopeo` source `"docker://" <> ref`. A ref must
  # be non-empty and contain no whitespace (refs never do; rejecting whitespace
  # also closes the door on accidental arg-splitting surprises).
  @doc false
  @spec source(String.t()) :: {:ok, String.t()} | {:error, :invalid_ref}
  def source(ref) when is_binary(ref) do
    if ref != "" and not String.match?(ref, ~r/\s/),
      do: {:ok, "docker://" <> ref},
      else: {:error, :invalid_ref}
  end

  @doc false
  @spec stage_agent(Path.t(), Sys.Arch.t()) :: :ok | {:error, term()}
  def stage_agent(rootfs, arch), do: stage_agent_from(rootfs, GuestAgent.path(arch))

  @doc false
  @spec stage_agent_from(Path.t(), Path.t()) :: :ok | {:error, term()}
  def stage_agent_from(rootfs, agent_bin) do
    dest = Path.join(rootfs, "hyper-init")

    with_owner_write(rootfs, fn ->
      with :ok <- unlink_staging_target(dest), do: install(agent_bin, rootfs, dest)
    end)
  end

  @spec with_owner_write(Path.t(), (-> result)) :: result | {:error, term()} when result: term()
  defp with_owner_write(dir, fun) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory, mode: mode}} when band(mode, 0o200) != 0 ->
        fun.()

      {:ok, %File.Stat{type: :directory, mode: mode}} ->
        with :ok <- File.chmod(dir, band(mode, 0o7777) ||| 0o200) do
          result = fun.()
          with :ok <- File.chmod(dir, band(mode, 0o7777)), do: result
        end

      {:ok, _} ->
        {:error, :enotdir}

      {:error, _} = err ->
        err
    end
  end

  # The agent is written and chmodded inside a directory this call just made,
  # so no image-controlled name is ever resolved; rename(2) then replaces
  # whatever sits at `dest` without following it.
  @spec install(Path.t(), Path.t(), Path.t()) :: :ok | {:error, term()}
  defp install(agent_bin, rootfs, dest) do
    private = Path.join(rootfs, ".hyper-init-#{System.unique_integer([:positive])}")

    with :ok <- File.mkdir(private) do
      staged = Path.join(private, "hyper-init")

      try do
        with :ok <- copy_exclusive(agent_bin, staged),
             :ok <- File.chmod(staged, 0o755),
             do: File.rename(staged, dest)
      after
        File.rm_rf(private)
      end
    end
  end

  @spec unlink_staging_target(Path.t()) :: :ok | {:error, term()}
  defp unlink_staging_target(dest) do
    case File.lstat(dest) do
      {:ok, %File.Stat{type: :directory}} -> {:error, {:bad_image, :hyper_init_is_a_directory}}
      {:ok, _} -> File.rm(dest)
      {:error, :enoent} -> :ok
      {:error, _} = err -> err
    end
  end

  @spec copy_exclusive(Path.t(), Path.t()) :: :ok | {:error, term()}
  defp copy_exclusive(src, dest) do
    with {:ok, opened} <-
           File.open(src, [:read, :binary, :raw], fn from ->
             File.open(dest, [:write, :exclusive, :binary, :raw], &:file.copy(from, &1))
           end),
         {:ok, copied} <- opened,
         {:ok, _bytes} <- copied,
         do: :ok
  end

  # `du` apparent bytes undercount ext4 block usage and the default inode ratio
  # starves file-dense trees, so the size carries the inode table plus slack and
  # the inode count is the file count with headroom. Online growth copies the
  # inodes per group, so every 128 MiB group also gets one per 16 KiB, the
  # density the grown disk inherits. mke2fs refuses a journal over half the free
  # blocks, so the size holds two journals beside the content.
  @doc false
  @spec ext4_params(Information.t(), non_neg_integer()) :: {Information.t(), pos_integer()}
  def ext4_params(content, files) do
    file_inodes = files + div(files, 10) + 256

    content_bytes = Information.as_bytes(content)
    journal = Information.as_bytes(@journal)

    data =
      max(content_bytes + div(content_bytes, 4), journal) + journal +
        Information.as_bytes(Information.mib(16))

    fit(data, file_inodes, 1)
  end

  @spec fit(non_neg_integer(), pos_integer(), pos_integer()) :: {Information.t(), pos_integer()}
  defp fit(data, file_inodes, groups) do
    group = Information.as_bytes(@group_bytes)
    inodes = max(file_inodes, groups * div(group, Information.as_bytes(@bytes_per_inode)))
    size = ceil_mib(Information.bytes(data + inodes * @inode_size))

    case div(Information.as_bytes(size) + group - 1, group) do
      ^groups -> {size, inodes}
      more -> fit(data, file_inodes, more)
    end
  end

  @spec ceil_mib(Information.t()) :: Information.t()
  defp ceil_mib(size) do
    mib = Information.as_bytes(Information.mib(1))
    Information.mib(div(Information.as_bytes(size) + mib - 1, mib))
  end

  # `skopeo copy` into a local OCI layout, then `umoci unpack` into a bundle.
  # Returns the path to the flattened rootfs directory.
  @spec pull_and_unpack(String.t(), String.t(), Path.t()) ::
          {:ok, Path.t()} | {:error, term()}
  defp pull_and_unpack(source, goarch, tmp) do
    Logger.debug("oci: pulling and flattening #{source}")
    oci = Path.join(tmp, "oci")
    bundle = Path.join(tmp, "bundle")

    skopeo =
      cmd(Hyper.Cfg.Tools.skopeo(), [
        "copy",
        "--override-os",
        "linux",
        "--override-arch",
        goarch,
        source,
        "oci:#{oci}:img"
      ])

    umoci = cmd(Umoci.bin(), ["unpack", "--rootless", "--image", "#{oci}:img", bundle])

    with :ok <- tag(skopeo, :skopeo),
         :ok <- tag(umoci, :umoci) do
      {:ok, Path.join(bundle, "rootfs")}
    end
  end

  # Block-aware actual usage (`du -sB1`) and the file count (`du -s --inodes`).
  @spec dir_usage(Path.t()) :: {:ok, {Information.t(), non_neg_integer()}} | {:error, term()}
  defp dir_usage(rootfs) do
    with {:ok, bytes} <- du(rootfs, ["-sB1"]),
         {:ok, files} <- du(rootfs, ["-s", "--inodes"]) do
      {:ok, {Information.bytes(bytes), files}}
    end
  end

  @spec du(Path.t(), [String.t()]) :: {:ok, non_neg_integer()} | {:error, term()}
  defp du(rootfs, flags) do
    case System.cmd("du", flags ++ [rootfs], stderr_to_stdout: true) do
      {out, 0} ->
        case Integer.parse(out) do
          {n, _rest} -> {:ok, n}
          :error -> {:error, {:du_unparsable, out}}
        end

      {out, status} ->
        {:error, {:du_failed, status, out}}
    end
  end

  # Reserve a unique inode in the shared store before mke2fs -F can write
  # it. A VM-local counter can collide with a simultaneous load on another node.
  @spec publish_ext4(Path.t(), {Information.t(), pos_integer()}, Path.t(), String.t()) ::
          {:ok, Hyper.Img.id()} | {:error, term()}
  defp publish_ext4(rootfs, params, ownership_script, label) do
    dir = Hyper.Cfg.Dirs.layer_dir()
    :ok = Sys.Posix.mkdir_private(dir)

    Sys.Tmp.with_tmpfile(dir, ".incoming", fn staged ->
      with :ok <- build_ext4(rootfs, params, staged),
           :ok <- Debugfs.apply_script(staged, ownership_script) do
        Hyper.Img.create(staged, label: label)
      end
    end)
  end

  @spec build_ext4(Path.t(), {Information.t(), pos_integer()}, Path.t()) :: :ok | {:error, term()}
  defp build_ext4(rootfs, {size, inodes}, staged) do
    Logger.debug("oci: building #{Information.as_mib(size)} MiB ext4 rootfs (#{inodes} inodes)")

    args =
      ["-t", "ext4", "-F", "-q", "-b", to_string(Information.as_bytes(@block_size))] ++
        ["-I", to_string(@inode_size), "-N", to_string(inodes)] ++
        ["-J", "size=#{Information.as_mib(@journal)}"] ++
        ["-E", "resize=#{max_online_resize_blocks()},lazy_itable_init=0,lazy_journal_init=1"] ++
        ["-d", rootfs, staged, "#{Information.as_mib(size)}M"]

    tag(cmd(Hyper.Cfg.Tools.mke2fs(), args), :mke2fs)
  end

  @spec max_online_resize_blocks() :: pos_integer()
  defp max_online_resize_blocks do
    Hyper.Vm.Instance.types()
    |> Enum.map(&Information.as_bytes(Hyper.Vm.Instance.spec(&1).disk))
    |> Enum.max()
    |> div(Information.as_bytes(@block_size))
  end

  # Run `bin` with `args`, no shell (System.cmd takes an arg list), merging
  # stderr so failures carry diagnostics. Returns `{output, exit_status}`.
  @spec cmd(Path.t(), [String.t()]) :: {String.t(), non_neg_integer()}
  defp cmd(bin, args), do: System.cmd(bin, args, stderr_to_stdout: true)

  # Tag a command result: `:ok` on exit 0, else `{:error, {<tool>_failed, status, output}}`.
  @spec tag({String.t(), non_neg_integer()}, atom()) :: :ok | {:error, term()}
  defp tag({_out, 0}, _tool), do: :ok
  defp tag({out, status}, tool), do: {:error, {:"#{tool}_failed", status, out}}
end
