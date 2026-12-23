defmodule Hyper.Rpc do
  @moduledoc "Remote calls across the Hyper cluster."

  @type carrier :: [{String.t(), String.t()}]

  @type options :: [timeout: :erpc.timeout_time()]

  @doc """
  Runs `module.fun(args)` on `node`. Gracefully handles OTEL.

  A local call may run in the caller's process. The `:timeout` defaults to
  `:infinity`.
  """
  @spec call(node(), module(), atom(), [term()], options()) :: term()
  def call(node, module, fun, args, opts \\ []) do
    do_call(node, {module, fun, args}, opts, %{})
  end

  @doc """
  Runs the function in a fresh process on `node` and waits for the result.

  Same options as `call/5`.
  """
  @spec spawn_call(node(), module(), atom(), [term()], options()) :: term()
  def spawn_call(node, module, fun, args, opts \\ []) do
    do_call(node, {module, fun, args}, opts, %{always_spawn: true})
  end

  @spec attempt(node(), module(), atom(), [term()]) ::
          term() | {:error, {:lost_mid_call, term()}}
  def attempt(node, module, fun, args) do
    spawn_call(node, module, fun, args)
  catch
    :error, {:erpc, reason} -> {:error, {:lost_mid_call, reason}}
    :error, {:exception, reason, _stack} -> {:error, {:lost_mid_call, {:raised, reason}}}
    :exit, {:exception, reason} -> {:error, {:lost_mid_call, {:exited, reason}}}
    :exit, {:signal, reason} -> {:error, {:lost_mid_call, {:signalled, reason}}}
    :throw, reason -> {:error, {:lost_mid_call, {:thrown, reason}}}
  end

  @spec do_call(node(), {module(), atom(), [term()]}, options(), :erpc.call_options()) :: term()
  defp do_call(node, {module, fun, args}, opts, erpc_opts) do
    options = opts |> Keyword.validate!([:timeout]) |> Enum.into(erpc_opts)
    carrier = :otel_propagator_text_map.inject([])
    :erpc.call(node, __MODULE__, :run, [carrier, module, fun, args], options)
  end

  @doc false
  @spec run(carrier(), module(), atom(), [term()]) :: term()
  def run(carrier, module, fun, args) do
    token = :otel_propagator_text_map.extract(carrier)

    try do
      apply(module, fun, args)
    after
      :otel_ctx.detach(token)
    end
  end
end
