defmodule Hyper.Node.Budget.Supervisor do
  @moduledoc """
  Per-node resource monitors and cluster advertisement.

    * `Sys.Mon` - real-time soft-metric monitors (CPU/disk/net) backing
      `Hyper.Node.Budget.Soft`.
    * `Hyper.Node.Budget.Advertiser` - publishes `NodeState` into
      `Hyper.Cluster.Budget` on start, on each allocation, and on a periodic
      heartbeat.

  These children restart independently. The parent starts this supervisor
  after `Hyper.Node.Budget.Hard` because the advertiser reads hard headroom
  during startup.
  """

  use Supervisor

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    children = [Sys.Mon, Hyper.Node.Budget.Advertiser]
    Supervisor.init(children, strategy: :one_for_one)
  end
end
