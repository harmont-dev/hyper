defmodule Hyper.Node.Budget.Hard do
  @moduledoc """
  Tracks memory and disk reservations for this node's VMs. `Hyper.Node`
  starts `Hard` before the VM supervisor under `:rest_for_one` so that no VM
  can outlive the loss of its reservation.

  "Hard" means the limits are inviolable: a reservation that would push the
  running total past the node's configured `mem_max`/`disk_max`
  (`Hyper.Cfg.Budget`) is refused outright. Callers reserve through
  `with_budget/2`, which holds the budget for the duration of the callback and
  releases it afterwards.
  """

  use GenServer
  use Unit.Operators
  use OpenTelemetryDecorator

  alias Hyper.Cfg.Budget, as: Config
  alias Hyper.Node.Budget.Ledger
  alias Hyper.Vm.Instance
  alias Hyper.Vm.Instance.Spec

  defmodule State do
    @moduledoc false

    @type t :: %__MODULE__{
            mem_allocated: Unit.Information.t(),
            disk_allocated: Unit.Information.t(),
            reservations: %{reference() => Hyper.Vm.Instance.Spec.t()}
          }

    defstruct [:mem_allocated, :disk_allocated, reservations: %{}]

    use Unit.Operators

    @spec zero() :: t()
    def zero do
      %__MODULE__{
        mem_allocated: Unit.Information.zero(),
        disk_allocated: Unit.Information.zero()
      }
    end

    @doc "Add `spec`'s reservation to the running total."
    @spec bump(t(), Instance.Spec.t()) :: t()
    def bump(s, spec) do
      %{
        s
        | mem_allocated: s.mem_allocated + Spec.host_mem(spec),
          disk_allocated: s.disk_allocated + spec.disk
      }
    end

    @doc "Release `spec`'s reservation from the running total."
    @spec cut(t(), Instance.Spec.t()) :: t()
    def cut(s, spec) do
      %{
        s
        | mem_allocated: s.mem_allocated - Spec.host_mem(spec),
          disk_allocated: s.disk_allocated - spec.disk
      }
    end

    @doc "Record that monitor `ref` owns `spec`'s reservation."
    @spec track(t(), reference(), Hyper.Vm.Instance.Spec.t()) :: t()
    def track(s, ref, spec), do: %{s | reservations: Map.put(s.reservations, ref, spec)}

    @doc "Drop monitor `ref`, returning the spec it owned (or nil) and the new state."
    @spec untrack(t(), reference()) :: {Hyper.Vm.Instance.Spec.t() | nil, t()}
    def untrack(s, ref) do
      {spec, rest} = Map.pop(s.reservations, ref)
      {spec, %{s | reservations: rest}}
    end
  end

  # Client API

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Can this node run the given vm spec? `:ok` if yes, `{:error, reason}` otherwise."
  @spec can_run(Instance.Spec.t()) :: :ok | {:error, term()}
  @decorate with_span("Hyper.Node.Budget.Hard.can_run", include: [:vm_spec])
  def can_run(vm_spec) do
    GenServer.call(__MODULE__, {:can_run, vm_spec})
  end

  @doc """
  Reserve `spec`'s budget for the lifetime of `owner`.

  Atomic: refuses (`{:error, reason}`) if `spec` does not fit remaining headroom.
  On success the reservation releases automatically when `owner` dies.
  """
  @spec reserve(Instance.Spec.t(), pid()) :: :ok | {:error, term()}
  @decorate with_span("Hyper.Node.Budget.Hard.reserve", include: [:spec])
  def reserve(spec, owner), do: GenServer.call(__MODULE__, {:reserve, spec, owner})

  @doc "Configured caps minus what is currently reserved."
  @spec headroom() :: %{mem: Unit.Information.t(), disk: Unit.Information.t()}
  @decorate with_span("Hyper.Node.Budget.Hard.headroom")
  def headroom, do: GenServer.call(__MODULE__, :headroom)

  # Server callbacks

  @impl true
  def init(_opts) do
    {:ok, Enum.reduce(Ledger.entries(), State.zero(), &hold/2)}
  end

  @impl true
  def handle_call({:can_run, spec}, _from, state) do
    {:reply, fits(state, spec), state}
  end

  @impl true
  def handle_call({:reserve, spec, owner}, _from, state) do
    case fits(state, spec) do
      :ok ->
        :ok = Ledger.record(owner, spec)
        state = hold({owner, spec}, state)
        republish()
        {:reply, :ok, state}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  @impl true
  def handle_call(:headroom, _from, state) do
    config = Config.get()

    headroom = %{
      mem: config.mem_max - state.mem_allocated,
      disk: config.disk_max - state.disk_allocated
    }

    {:reply, headroom, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, owner, _reason}, state) do
    :ok = Ledger.forget(owner)

    case State.untrack(state, ref) do
      {nil, state} ->
        {:noreply, state}

      {spec, state} ->
        republish()
        {:noreply, State.cut(state, spec)}
    end
  end

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  @spec hold({pid(), Instance.Spec.t()}, State.t()) :: State.t()
  defp hold({owner, spec}, state) do
    ref = Process.monitor(owner)
    state |> State.bump(spec) |> State.track(ref, spec)
  end

  # Re-publish this node's NodeState after any reservation change. Guarded so
  # Hard runs standalone when no advertiser is present.
  @spec republish() :: :ok
  defp republish do
    case Process.whereis(Hyper.Node.Budget.Advertiser) do
      nil -> :ok
      _pid -> Hyper.Node.Budget.Advertiser.publish()
    end
  end

  # Whether reserving `spec` keeps both totals within the node's configured caps.
  @spec fits(State.t(), Instance.Spec.t()) :: :ok | {:error, term()}
  defp fits(state, spec) do
    config = Config.get()

    cond do
      state.mem_allocated + Spec.host_mem(spec) > config.mem_max -> {:error, :mem_exhausted}
      state.disk_allocated + spec.disk > config.disk_max -> {:error, :disk_exhausted}
      true -> :ok
    end
  end
end
