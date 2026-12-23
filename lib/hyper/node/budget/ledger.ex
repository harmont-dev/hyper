defmodule Hyper.Node.Budget.Ledger do
  @moduledoc "Owns the table of budget reservations, so they outlive a `Hyper.Node.Budget.Hard` crash."

  use GenServer

  alias Hyper.Vm.Instance.Spec

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @spec record(pid(), Spec.t()) :: :ok
  def record(owner, %Spec{} = spec) do
    true = :ets.insert(__MODULE__, {owner, spec})
    :ok
  end

  @spec forget(pid()) :: :ok
  def forget(owner) do
    true = :ets.delete(__MODULE__, owner)
    :ok
  end

  @spec entries() :: [{pid(), Spec.t()}]
  def entries, do: :ets.tab2list(__MODULE__)

  @impl true
  def init(_opts) do
    _ = :ets.new(__MODULE__, [:named_table, :public, :duplicate_bag])
    {:ok, nil}
  end
end
