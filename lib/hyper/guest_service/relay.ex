defmodule Hyper.GuestService.Relay do
  @moduledoc false

  @behaviour Hyper.GuestService.Handler

  alias Hyper.GuestService.{Conn, Handler}

  @type target :: GenServer.server()
  @type state :: %{monitor: reference(), target: pid() | {atom(), node()}}

  @impl Handler
  @spec name() :: Hyper.GuestService.name()
  def name, do: "relay"

  @impl Handler
  @spec init(Conn.t(), target()) :: {:ok, state()} | {:close, :no_target}
  def init(conn, target) do
    case GenServer.whereis(target) do
      nil ->
        {:close, :no_target}

      resolved ->
        monitor = Process.monitor(resolved)
        send(resolved, {:guest_service_open, self(), conn})
        {:ok, %{monitor: monitor, target: resolved}}
    end
  end

  @impl Handler
  @spec handle_data(binary(), state()) :: {:continue, state()}
  def handle_data(data, state) do
    send(state.target, {:guest_service_data, self(), data})
    {:continue, state}
  end

  @impl Handler
  @spec handle_info(term(), state()) ::
          {:reply, iodata(), state()} | {:close, state()} | {:continue, state()}
  def handle_info({:guest_service_reply, data}, state), do: {:reply, data, state}
  def handle_info(:guest_service_close, state), do: {:close, state}

  def handle_info({:DOWN, monitor, :process, _target, _reason}, %{monitor: monitor} = state),
    do: {:close, state}

  def handle_info(_msg, state), do: {:continue, state}
end
