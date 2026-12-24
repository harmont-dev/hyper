defmodule Hyper.GuestService.Handler do
  @moduledoc """
  Behaviour for implementing `Hyper.GuestService`s.
  """

  @type action :: {:continue, term()} | {:reply, iodata(), term()} | {:close, term()}

  @doc """
  The name of this guest service.

  This is an address the VM can reach your service at, if the service is injected into the VM.
  """
  @callback name() :: Hyper.GuestService.name()

  @doc "Initialize the guest service. Called per VM."
  @callback init(Hyper.GuestService.Conn.t(), arg :: term()) ::
              {:ok, state :: term()} | {:close, reason :: term()}

  @doc """
  Handle a request (partial or complete) called by the VM.

  Returning `{:continue, term()}` allows you to fetch more data from the client.
  """
  @callback handle_data(binary(), state :: term()) :: action()

  @doc """
  Handle a message sent by another process, rather than by the guest.

  Use this to push data to the guest without it asking first. Each connection is its own process,
  so `self()` in `c:init/2` is the pid to send to:

      def init(conn, _arg) do
        Process.send_after(self(), :tick, 1_000)
        {:ok, conn}
      end

      def handle_info(:tick, conn), do: {:reply, "tick", conn}

  Returns the same actions as `c:handle_data/2`. If you don't implement this, messages are dropped.
  """
  @callback handle_info(term(), state :: term()) :: action()

  @doc "Called when the handler is torn down."
  @callback terminate(reason :: term(), state :: term()) :: term()

  @optional_callbacks handle_info: 2, terminate: 2
end
