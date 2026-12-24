defmodule Hyper.Node.Img.ThinPool do
  @moduledoc """
  The node's single dm-thin pool. On start it materialises two fully allocated
  backing files in `scratch_dir` (metadata + data, the data sized to
  `disk_max`), attaches them as writable loop devices, zeroes the metadata (so
  the kernel treats it as a fresh pool), and creates the `hyper-thinpool`
  device-mapper pool. A full pool fails writes at once rather than queueing
  them.

  `create_external/3` provisions a thin volume whose unwritten blocks read
  through to a read-only external origin (the composed image device) and whose
  writes land in the pool - the per-VM writable rootfs. Thin device ids are a
  bump pointer plus a freed-id stack, mirroring `Hyper.Node.Users`.
  """

  use GenServer

  alias Hyper.Cfg.Img, as: ImgConfig
  alias Hyper.SuidHelper
  alias Unit.Information

  use OpenTelemetryDecorator

  require Logger

  @pool_name "hyper-thinpool"
  @data_file "thinpool.data"
  @meta_file "thinpool.meta"

  defmodule State do
    @moduledoc false
    defstruct next: 0, freed: []
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @spec create_volume(String.t(), Path.t(), Information.t(), String.t() | nil) ::
          {:ok, %{dev: Path.t(), id: non_neg_integer()}} | {:error, term()}
  @decorate with_span("Hyper.Node.Img.ThinPool.create_volume", include: [:name, :parent])
  def create_volume(name, origin_dev, size, parent \\ nil) do
    serialized_on(parent, fn ->
      GenServer.call(
        __MODULE__,
        {:create_volume, name, origin_dev, size, parent},
        :timer.seconds(30)
      )
    end)
  end

  @spec fork_delta(String.t(), Path.t(), Path.t()) ::
          {:ok, %{scanned: non_neg_integer(), written: non_neg_integer()}} | {:error, term()}
  @decorate with_span("Hyper.Node.Img.ThinPool.fork_delta", include: [:parent, :cow])
  def fork_delta(parent, origin, cow) do
    scratch_id = GenServer.call(__MODULE__, :reserve_scratch)

    result =
      serialized_on(parent, fn ->
        SuidHelper.ForkDelta.run(@pool_name, parent, scratch_id, origin, cow)
      end)

    GenServer.call(__MODULE__, {:release_scratch, scratch_id, result})
    result
  end

  @spec serialized_on(String.t() | nil, (-> result)) :: result when result: term()
  defp serialized_on(nil, fun), do: fun.()

  defp serialized_on(parent, fun),
    do: :global.trans({{__MODULE__, parent}, self()}, fun, [node()])

  @doc "Remove thin volume `name` and free its thin device `id`."
  @spec destroy(String.t(), non_neg_integer()) :: :ok
  @decorate with_span("Hyper.Node.Img.ThinPool.destroy", include: [:name, :id])
  def destroy(name, id), do: GenServer.call(__MODULE__, {:destroy, name, id})

  @spec destroy_orphan(String.t()) :: :ok | {:error, SuidHelper.err()}
  def destroy_orphan(name), do: SuidHelper.Thin.destroy(@pool_name, name)

  @impl true
  @decorate with_span("Hyper.Node.Img.ThinPool.init")
  def init(_opts) do
    Process.flag(:trap_exit, true)
    data_size = ImgConfig.thin_pool_data_size(Hyper.Cfg.Budget.get().disk_max)

    with :ok <- Sys.Posix.mkdir_private(Hyper.Cfg.Dirs.scratch_dir()),
         {:ok, meta} <- ensure_backing(@meta_file, ImgConfig.thin_pool_meta_size(data_size)),
         {:ok, data} <- ensure_backing(@data_file, data_size),
         {:ok, _pool_dev, _meta_loop} <-
           SuidHelper.Thin.create_pool(@pool_name, meta, data, ImgConfig.thin_block_sectors(), 0) do
      {:ok, %State{}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:create_volume, name, origin_dev, size, parent}, _from, state) do
    {id, state} = id_alloc(state)

    case SuidHelper.Thin.create_volume(@pool_name, id, name, origin_dev, size, parent) do
      {:ok, dev} -> {:reply, {:ok, %{dev: dev, id: id}}, state}
      {:error, _} = err -> {:reply, err, retire(state, id, err)}
    end
  end

  @impl true
  def handle_call(:reserve_scratch, _from, state) do
    {id, state} = id_alloc(state)
    {:reply, id, state}
  end

  @impl true
  def handle_call({:release_scratch, id, {:ok, _}}, _from, state),
    do: {:reply, :ok, id_free(state, id)}

  def handle_call({:release_scratch, id, err}, _from, state),
    do: {:reply, :ok, retire(state, id, err)}

  @impl true
  def handle_call({:destroy, name, id}, _from, state) do
    case SuidHelper.Thin.destroy(@pool_name, name) do
      :ok -> {:reply, :ok, id_free(state, id)}
      {:error, _} = err -> {:reply, :ok, retire(state, id, err)}
    end
  end

  @impl true
  # Each privileged command runs through `System.cmd`, which links a transient
  # port to this process and returns only once that command has finished. Because
  # we trap exits (for `terminate/2` teardown), the now-defunct port's exit lands
  # here afterwards -- stale by construction, whatever its reason -- so ignore it.
  def handle_info({:EXIT, port, _reason}, state) when is_port(port), do: {:noreply, state}

  @impl true
  # No process is deliberately linked here beyond those transient command ports,
  # so a linked *process* EXIT is a genuine fault: propagate its reason (so
  # terminate/2 still runs teardown) rather than crash opaquely on an unmatched
  # message.
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  @impl true
  def terminate(_reason, _state) do
    _ = SuidHelper.Dmsetup.remove(@pool_name)
    :ok
  end

  @doc false
  @spec id_alloc(map()) :: {non_neg_integer(), map()}
  def id_alloc(%{freed: [id | rest]} = s), do: {id, %{s | freed: rest}}
  def id_alloc(%{next: n} = s), do: {n, %{s | next: n + 1}}

  @doc false
  @spec id_free(map(), non_neg_integer()) :: map()
  def id_free(%{freed: freed} = s, id), do: %{s | freed: [id | freed]}

  @spec retire(map(), non_neg_integer(), term()) :: map()
  defp retire(state, id, err) do
    Logger.warning("thin id #{id} may still be in #{@pool_name}; retiring it: #{inspect(err)}")
    state
  end

  # Create or resize `file` to `size` with every block allocated up front: a
  # sparse file lets the pool promise space its filesystem may not have.
  @spec ensure_backing(String.t(), Information.t()) :: {:ok, Path.t()} | {:error, term()}
  defp ensure_backing(file, size) do
    path = Path.join(Hyper.Cfg.Dirs.scratch_dir(), file)

    with :ok <- Sys.Posix.ensure_private_file(path),
         {:ok, io} <- File.open(path, [:write, :read]),
         :ok <- allocate(io, Information.as_bytes(size)) do
      {:ok, path}
    else
      {:error, reason} -> {:error, {:backing_file, file, reason}}
    end
  end

  @spec allocate(File.io_device(), non_neg_integer()) :: :ok | {:error, term()}
  defp allocate(io, bytes) do
    {:ok, _} = :file.position(io, bytes)
    :ok = :file.truncate(io)
    :file.allocate(io, 0, bytes)
  after
    File.close(io)
  end
end
