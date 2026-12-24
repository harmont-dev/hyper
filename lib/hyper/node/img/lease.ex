defmodule Hyper.Node.Img.Lease do
  @moduledoc false

  use GenServer

  alias Hyper.Img.Db

  require Logger

  defmodule Opts do
    @moduledoc false
    @enforce_keys [:img_id, :vm_id, :ttl]
    defstruct [:img_id, :vm_id, :ttl]

    @type t :: %__MODULE__{
            img_id: Hyper.Img.id(),
            vm_id: Hyper.Vm.Id.t(),
            ttl: Unit.Time.t()
          }
  end

  @beats_per_ttl 3

  @spec start_link(Opts.t()) :: GenServer.on_start()
  def start_link(%Opts{} = opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(%Opts{} = opts) do
    Process.flag(:trap_exit, true)

    case bump(opts) do
      {:ok, _lease} ->
        schedule_beat(opts)
        {:ok, opts}

      {:error, %Ecto.Changeset{}} ->
        {:stop, :unknown_image}
    end
  end

  @impl true
  def handle_info(:beat, opts) do
    best_effort("renewing", opts, fn -> bump(opts) end)
    schedule_beat(opts)
    {:noreply, opts}
  end

  def handle_info(_msg, opts), do: {:noreply, opts}

  @impl true
  def terminate(_reason, opts) do
    best_effort("releasing", opts, fn -> Db.Lease.release(opts.vm_id) end)
  end

  @spec bump(Opts.t()) :: {:ok, Ecto.Schema.t()} | {:error, Ecto.Changeset.t()}
  defp bump(%Opts{img_id: img_id, vm_id: vm_id, ttl: ttl}), do: Db.Lease.bump(img_id, vm_id, ttl)

  @spec schedule_beat(Opts.t()) :: :ok
  defp schedule_beat(%Opts{ttl: ttl}) do
    _ = Process.send_after(self(), :beat, div(Unit.Time.as_ms(ttl), @beats_per_ttl))
    :ok
  end

  @spec best_effort(String.t(), Opts.t(), (-> :ok | {:ok, term()} | {:error, term()})) :: :ok
  defp best_effort(what, opts, fun) do
    case fun.() do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, reason} -> warn(what, opts, reason)
    end
  catch
    kind, reason -> warn(what, opts, {kind, reason})
  end

  @spec warn(String.t(), Opts.t(), term()) :: :ok
  defp warn(what, %Opts{img_id: img_id, vm_id: vm_id}, reason) do
    Logger.warning("img: #{what} #{vm_id}'s lease on #{img_id} failed: #{inspect(reason)}")
  end
end
