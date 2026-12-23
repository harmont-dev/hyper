defmodule Hyper.Vm do
  @moduledoc "A microVM handle (its controller pid) and cluster-wide fork operations."

  use OpenTelemetryDecorator

  require Logger

  @type t :: pid()

  @typedoc """
  What a VM boots from: explicit, already-jail-visible artifact paths for a cold
  boot (kernel + root drive). `boot_args` defaults to a standard serial-console
  cmdline when omitted.
  """
  @type source :: %{
          required(:kernel_image_path) => Path.t(),
          required(:root_drive_path) => Path.t(),
          required(:vm_id) => Hyper.Vm.Id.t(),
          required(:net) => Hyper.Node.Net.Ip.Lease.t(),
          optional(:boot_args) => String.t()
        }

  @doc """
  Attempt to create a fast fork of this VM.

  A fast fork is guaranteed to co-locate on the same `Hyper.Node`. If the node does not have
  sufficient runtime resources (out-of-memory, out-of-cpu), then this function will gracefully
  error.

  If you want to, instead, have logic which falls back to a slow fork, ie. one which snapshots
  the state of the VM, transferring it to another node, and then spawning the VM there, then you
  should see `Hyper.Vm.fork/1`.

  If contact with the node is lost mid-fork, the child may still have booted.
  `{:error, {:placement_unknown, child_id}}` gives the caller its id for
  `Hyper.whereis/1` or `Hyper.stop_vm/1`. Retrying could start a second child.
  """
  @spec fast_fork(t()) :: {:ok, t()} | {:error, term()}
  def fast_fork(vm) when is_pid(vm) do
    with {:ok, {_child_id, child}} <- place_fast_fork(vm), do: {:ok, child}
  end

  @spec place_fast_fork(t()) :: {:ok, {Hyper.Vm.Id.t(), t()}} | {:error, term()}
  @decorate with_span("Hyper.Vm.fast_fork")
  defp place_fast_fork(vm) do
    case Hyper.id(vm) do
      nil -> {:error, :not_found}
      vm_id -> fork_on_owner(node(vm), vm_id, Hyper.Vm.Id.generate())
    end
  end

  @spec fork_on_owner(node(), Hyper.Vm.Id.t(), Hyper.Vm.Id.t()) ::
          {:ok, {Hyper.Vm.Id.t(), t()}} | {:error, term()}
  defp fork_on_owner(node, vm_id, child_id) do
    case Hyper.Rpc.attempt(node, Hyper.Node, :fork_vm_local, [vm_id, child_id]) do
      {:ok, child} ->
        {:ok, {child_id, child}}

      {:error, {:lost_mid_call, reason}} ->
        Logger.error("fork: lost #{inspect(node)} while forking #{vm_id}: #{inspect(reason)}")
        {:error, {:placement_unknown, child_id}}

      {:error, _} = err ->
        err
    end
  end

  @capacity_errors [
    :no_capacity,
    :exhausted,
    :cpu_saturated,
    :disk_bw_saturated,
    :net_bw_saturated,
    :mem_exhausted,
    :disk_exhausted
  ]

  @doc """
  Fork this VM, colocating on its own node when it fits (`fast_fork/1`). When
  the local node refuses admission, the parent's disk state is published as a
  new immutable delta layer and the child is scheduled cluster-wide, preferring
  nodes that already hold the image's layers. Never refuses for lack of *local*
  resources; can still error on faults (unknown VM, unreachable node, storage
  errors) or a cluster-wide `:no_capacity` or `:exhausted`.

  Returns `{:error, {:placement_unknown, child_id}}` when the child may have
  booted regardless, as in `fast_fork/1`.
  """
  @spec fork(t()) :: {:ok, t()} | {:error, term()}
  def fork(vm) when is_pid(vm) do
    with {:ok, {_child_id, child}} <- place_fork(vm), do: {:ok, child}
  end

  @doc false
  @spec place_fork(t()) :: {:ok, {Hyper.Vm.Id.t(), t()}} | {:error, term()}
  @decorate with_span("Hyper.Vm.fork", include: [:vm])
  def place_fork(vm) when is_pid(vm) do
    case place_fast_fork(vm) do
      {:ok, placed} ->
        {:ok, placed}

      {:error, reason} ->
        if capacity_error?(reason), do: slow_fork(vm), else: {:error, reason}
    end
  end

  @doc false
  # Which fast_fork refusals mean "no room on the parent's node" — the errors
  # try_run/Budget.admit emits, plus the scheduler's aggregate — as opposed to
  # faults that re-placement cannot fix.
  @spec capacity_error?(term()) :: boolean()
  def capacity_error?(reason), do: reason in @capacity_errors

  @spec slow_fork(t()) :: {:ok, {Hyper.Vm.Id.t(), t()}} | {:error, term()}
  defp slow_fork(vm) do
    case Hyper.id(vm) do
      nil ->
        {:error, :not_found}

      vm_id ->
        with {:ok,
              %{
                img_id: img_id,
                type: type,
                arch: arch,
                boot_args: boot_args,
                firewall: firewall,
                guest_services: guest_services
              }} <-
               publish_on_owner(node(vm), vm_id) do
          Hyper.place_vm(%Hyper.Vm.Spec{
            img_id: img_id,
            type: type,
            arch: arch,
            boot_args: boot_args,
            firewall: firewall,
            guest_services: guest_services
          })
        end
    end
  end

  # Publication diff-copies the divergence on the owner node; no local timeout —
  # :erpc's default (infinity) is correct for a transfer proportional to writes.
  @spec publish_on_owner(node(), Hyper.Vm.Id.t()) :: {:ok, map()} | {:error, term()}
  defp publish_on_owner(node, vm_id) do
    Hyper.Rpc.call(node, Hyper.Node, :publish_fork_image, [vm_id])
  catch
    :error, {:erpc, _} -> {:error, :node_unreachable}
  end
end
