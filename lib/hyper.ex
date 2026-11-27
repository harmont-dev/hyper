defmodule Hyper do
  @moduledoc """
  `Hyper` is a distrubuted elixir virtual machine orchestrator.
  """

  use OpenTelemetryDecorator

  defmodule Layer do
    @moduledoc "A content-addressed image layer."
    @type id :: String.t()
  end

  @doc """
  Create a new virtual machine from an image.

  Placement: scheduled onto the most available node (`Hyper.Cluster.Scheduler`),
  preferring nodes that already have the image's layers resident. On the chosen
  node a per-VM writable rootfs is built over the image and the guest is booted.

  If the node stops answering during placement, the VM may still have booted.
  `{:error, {:placement_unknown, vm_id}}` gives the caller its id for
  `whereis/1` or `stop_vm/1`. Retrying creation could start a second VM.
  """
  @spec create_vm(Hyper.Vm.Spec.t()) :: {:ok, Hyper.Vm.t()} | {:error, term()}
  def create_vm(%Hyper.Vm.Spec{} = spec) do
    with {:ok, {_vm_id, pid}} <- place_vm(spec), do: {:ok, pid}
  end

  @doc false
  @spec place_vm(Hyper.Vm.Spec.t()) :: {:ok, {Hyper.Vm.Id.t(), Hyper.Vm.t()}} | {:error, term()}
  def place_vm(%Hyper.Vm.Spec{} = spec) do
    with {:ok, arch} <- resolve_arch(spec.arch),
         {:ok, guest_services} <- Hyper.GuestService.resolve_all(spec.guest_services),
         :ok <- fits_disk(spec.img_id, spec.type) do
      vm_id = Hyper.Vm.Id.generate()
      spec = %{spec | arch: arch, guest_services: guest_services}
      instance_spec = Hyper.Vm.Instance.spec(spec.type)

      start_fun = fn -> Hyper.Node.start_image_vm(vm_id, spec) end
      stop_fun = fn pid -> Hyper.Node.stop_image_vm(pid) end

      # Rank candidates by how many of the image's layer bytes they already
      # have mounted; a fork's freshly published delta is resident nowhere yet,
      # so its parent's base layers dominate the score — which is the point.
      layers = Hyper.Img.Db.Image.chain_sizes(spec.img_id)

      case Hyper.Cluster.Scheduler.run(instance_spec, layers, start_fun, stop_fun) do
        {:ok, {_node, pid}} -> {:ok, {vm_id, pid}}
        {:error, :node_unreachable} -> {:error, {:placement_unknown, vm_id}}
        {:error, _} = err -> err
      end
    end
  end

  @spec fits_disk(Hyper.Img.id(), Hyper.Vm.Instance.t()) ::
          :ok
          | {:error, :unknown_image}
          | {:error, {:image_exceeds_disk, Unit.Information.t(), Hyper.Vm.Instance.t()}}
  defp fits_disk(img_id, type) do
    disk = Hyper.Vm.Instance.spec(type).disk

    with {:ok, size} <- Hyper.Img.Db.Image.device_size(img_id) do
      if Unit.Information.as_bytes(size) <= Unit.Information.as_bytes(disk),
        do: :ok,
        else: {:error, {:image_exceeds_disk, size, type}}
    end
  end

  @spec resolve_arch(Hyper.Vm.Instance.arch() | nil) ::
          {:ok, Hyper.Vm.Instance.arch()} | {:error, term()}
  defp resolve_arch(nil), do: Sys.Arch.current()
  defp resolve_arch(arch), do: {:ok, arch}

  @doc """
  Run `argv` inside VM `vm` — a pid (from `create_vm/1`) or a `Hyper.Vm.Id.t()`
  binary — and return its captured output.

  Cluster-routed: a pid resolves to its owning node directly (`node(pid)`); a
  vm_id resolves via the routing registry (`whereis/1`). The command runs on
  whichever node hosts the VM, via that node's `Hyper.Node.exec/3`.

  Returns `{:ok, %{stdout: binary(), stderr: binary(), exit_code: integer()}}`, or
  `{:error, reason}` — `:agent_unavailable` if the relay/agent is not yet
  reachable, `:timeout` if the call did not finish within `:timeout`,
  `:not_found` if the VM cannot be resolved (unknown vm_id, or a pid whose
  id/owning node is gone), `:node_unreachable` if the owning node cannot be
  reached over the cluster.
  `opts`: `:env` (map `%{String.t() => String.t()}`), `:cwd` (string), `:timeout`
  (ms, deadline for the whole call, also sent to the guest; default 30 000).

  `argv` is executed directly, not through a shell. Use an **absolute** `argv`
  head (`["/bin/echo", "hi"]`): the guest runs as PID 1 with a near-empty
  environment, and a non-empty `:env` *replaces* it entirely, so a bare command
  name has no `PATH` to resolve against and returns exit code 127.
  """
  @spec exec(Hyper.Vm.t() | Hyper.Vm.Id.t(), [String.t()], keyword()) ::
          {:ok, %{stdout: binary(), stderr: binary(), exit_code: integer()}}
          | {:error, term()}
  def exec(vm, argv, opts \\ [])

  def exec(vm, argv, opts) when is_pid(vm) and is_list(argv) do
    case id(vm) do
      nil -> {:error, :not_found}
      vm_id -> route(node(vm), vm_id, argv, opts)
    end
  end

  def exec(vm_id, argv, opts) when is_binary(vm_id) and is_list(argv) do
    case whereis(vm_id) do
      nil -> {:error, :not_found}
      node -> route(node, vm_id, argv, opts)
    end
  end

  # Run the node-local exec on the VM's owning node. A pid already carries its
  # node; a vm_id was resolved through the routing registry. Transport failures
  # (owning node down/partitioned) become `:node_unreachable` rather than a raise
  # in the caller — the VM is unusable from here either way.
  @spec route(node(), Hyper.Vm.Id.t(), [String.t()], keyword()) ::
          {:ok, %{stdout: binary(), stderr: binary(), exit_code: integer()}}
          | {:error, term()}
  @decorate with_span("Hyper.exec", include: [:node, :vm_id])
  defp route(node, vm_id, argv, opts) do
    Hyper.Rpc.call(node, Hyper.Node, :exec, [vm_id, argv, opts])
  catch
    :error, {:erpc, _} -> {:error, :node_unreachable}
  end

  @doc """
  Wait for `vm` -- a pid (from `create_vm/1`) or a `Hyper.Vm.Id.t()` binary -- to
  boot, so that it can take an `exec/3`.

  `create_vm/1` returns while the guest is still booting. A VM that crashes boots
  again, and has to be awaited again.

  `{:error, :timeout}` if the VM is not up within `timeout`, `{:error, :not_found}`
  if it is not running, `{:error, :node_unreachable}` if its node cannot be reached.
  """
  @spec await_boot(Hyper.Vm.t() | Hyper.Vm.Id.t(), Unit.Time.t()) ::
          :ok | {:error, :timeout | :not_found | :node_unreachable}
  def await_boot(vm, timeout \\ Unit.Time.s(30))

  def await_boot(vm, timeout) when is_pid(vm) do
    case id(vm) do
      nil -> {:error, :not_found}
      vm_id -> await_boot_on(node(vm), vm_id, timeout)
    end
  end

  def await_boot(vm_id, timeout) when is_binary(vm_id) do
    case whereis(vm_id) do
      nil -> {:error, :not_found}
      node -> await_boot_on(node, vm_id, timeout)
    end
  end

  @spec await_boot_on(node(), Hyper.Vm.Id.t(), Unit.Time.t()) ::
          :ok | {:error, :timeout | :node_unreachable}
  @decorate with_span("Hyper.await_boot", include: [:node, :vm_id])
  defp await_boot_on(node, vm_id, timeout) do
    Hyper.Rpc.call(node, Hyper.Node, :await_boot, [vm_id, timeout])
  catch
    :error, {:erpc, _} -> {:error, :node_unreachable}
  end

  @doc """
  Total CPU time `vm` has **actually executed**, metered from its cgroup: the
  sum of its flushed usage windows (`Hyper.Metering.Usage`) plus the owning
  node's not-yet-flushed remainder. An idle VM accrues (almost) nothing — this
  measures compute performed, not compute allocated, and is the billing
  counter.

  Works for live and stopped VMs alike; a stopped VM reports its recorded
  lifetime total. Returns `{:error, :not_found}` only when `vm` is entirely
  unknown: not running anywhere and never metered. If the owning node is
  unreachable, the flushed total alone is returned — an under-count of at most
  one flush window (~60s), consistent with metering's crash guarantee.
  """
  @spec usage(Hyper.Vm.t() | Hyper.Vm.Id.t()) :: {:ok, Unit.Time.t()} | {:error, :not_found}
  def usage(vm) when is_pid(vm) do
    case id(vm) do
      nil -> {:error, :not_found}
      vm_id -> usage(vm_id)
    end
  end

  def usage(vm_id) when is_binary(vm_id) do
    case {Hyper.Metering.Usage.total(vm_id), whereis(vm_id)} do
      {nil, nil} ->
        {:error, :not_found}

      {flushed, node} ->
        {:ok, sum_time(flushed || Unit.Time.zero(), unflushed_on(node, vm_id))}
    end
  end

  @spec unflushed_on(node() | nil, Hyper.Vm.Id.t()) :: Unit.Time.t()
  defp unflushed_on(nil, _vm_id), do: Unit.Time.zero()

  defp unflushed_on(node, vm_id) do
    Hyper.Rpc.call(node, Hyper.Node, :unflushed_usage, [vm_id])
  catch
    :error, {:erpc, _} -> Unit.Time.zero()
  end

  # Not `use Unit.Operators`: that would shadow Kernel.+/- for this whole
  # public-API module for one addition.
  @spec sum_time(Unit.Time.t(), Unit.Time.t()) :: Unit.Time.t()
  defp sum_time(a, b), do: Unit.Time.ns(Unit.Time.as_ns(a) + Unit.Time.as_ns(b))

  @doc """
  The globally routable IPv6 address of `vm` -- a pid (from `create_vm/1`) or a
  `Hyper.Vm.Id.t()` binary -- where the ports its firewall opens accept
  connections.

  Resolved on the VM's owning node, which leased the address: a pid carries its
  node, a vm_id goes through the routing registry. `{:error, :not_found}` if the
  VM is not running, `{:error, :node_unreachable}` if its node cannot be reached.
  """
  @spec address(Hyper.Vm.t() | Hyper.Vm.Id.t()) ::
          {:ok, :inet.ip6_address()} | {:error, :not_found | :node_unreachable}
  def address(vm) when is_pid(vm) do
    case id(vm) do
      nil -> {:error, :not_found}
      vm_id -> address_on(node(vm), vm_id)
    end
  end

  def address(vm_id) when is_binary(vm_id) do
    case whereis(vm_id) do
      nil -> {:error, :not_found}
      node -> address_on(node, vm_id)
    end
  end

  @spec address_on(node(), Hyper.Vm.Id.t()) ::
          {:ok, :inet.ip6_address()} | {:error, :not_found | :node_unreachable}
  defp address_on(node, vm_id) do
    Hyper.Rpc.call(node, Hyper.Node, :address, [vm_id])
  catch
    :error, {:erpc, _} -> {:error, :node_unreachable}
  end

  @doc "Cluster-wide: which node currently runs `vm_id`? `nil` if unknown."
  @spec whereis(Hyper.Vm.Id.t()) :: node() | nil
  def whereis(vm_id), do: Hyper.Cluster.Routing.whereis(vm_id)

  @doc """
  Stop and tear down `vm_id`, wherever it runs in the cluster.

  Resolves the VM's supervisor through the routing registry and terminates it
  on its owning node (`Hyper.Node.stop_image_vm/1`), which unwinds the whole
  per-VM tree: guest killed, writable volume reclaimed, routing entry removed.
  Registry removal propagates via CRDT, so `whereis/1` may briefly still
  resolve a just-stopped VM on other nodes.

  Returns `{:error, :not_found}` when no such VM is registered anywhere, and
  `{:error, :machine_unreachable}` when the owning node cannot be reached.
  """
  @spec stop_vm(Hyper.Vm.Id.t()) :: :ok | {:error, :not_found | :machine_unreachable}
  def stop_vm(vm_id) when is_binary(vm_id) do
    case Hyper.Cluster.Routing.supervisor_of(vm_id) do
      nil -> {:error, :not_found}
      pid -> Hyper.Rpc.call(node(pid), Hyper.Node, :stop_image_vm, [pid])
    end
  catch
    :error, {:erpc, _} -> {:error, :machine_unreachable}
  end

  @doc """
  Replace the port policy of `vm_id`, wherever it runs in the cluster. Forks
  taken afterwards inherit the new policy.

  Returns `{:error, :not_found}` when no such VM is registered anywhere, and
  `{:error, :machine_unreachable}` when the owning node cannot be reached.
  """
  @spec set_vm_firewall(Hyper.Vm.Id.t(), Hyper.Vm.Firewall.t()) ::
          :ok | {:error, :not_found | :machine_unreachable | term()}
  def set_vm_firewall(vm_id, %Hyper.Vm.Firewall{} = firewall) when is_binary(vm_id) do
    case Hyper.Cluster.Routing.supervisor_of(vm_id) do
      nil -> {:error, :not_found}
      pid -> Hyper.Rpc.call(node(pid), Hyper.Node.FireVMM.State, :set_firewall, [vm_id, firewall])
    end
  catch
    :error, {:erpc, _} -> {:error, :machine_unreachable}
    :exit, _ -> {:error, :not_found}
  end

  @doc """
  Fork the running VM `vm_id`: boot a child from a copy-on-write clone of its
  disk, colocated when the parent's node has room and re-placed cluster-wide
  otherwise. Returns the child VM, or `{:error, {:placement_unknown, child_id}}`
  when it may have booted regardless. See `Hyper.Vm.fork/1` for the semantics.
  """
  @spec fork_vm(Hyper.Vm.Id.t()) :: {:ok, Hyper.Vm.t()} | {:error, term()}
  def fork_vm(vm_id) when is_binary(vm_id) do
    with {:ok, {_child_id, child}} <- place_fork(vm_id), do: {:ok, child}
  end

  @doc false
  @spec place_fork(Hyper.Vm.Id.t()) ::
          {:ok, {Hyper.Vm.Id.t(), Hyper.Vm.t()}} | {:error, term()}
  def place_fork(vm_id) when is_binary(vm_id) do
    case Hyper.Cluster.Routing.supervisor_of(vm_id) do
      nil -> {:error, :not_found}
      pid -> Hyper.Vm.place_fork(pid)
    end
  end

  @doc """
  The vm id for a VM handle -- the pid returned by `create_vm/1`. Resolves on the
  pid's owning node, so a VM just placed on a remote node is found immediately
  rather than waiting for the routing CRDT to propagate. `nil` if unknown.

  Returns `nil` (rather than crashing the caller) if the owning node is
  unreachable -- e.g. it died with a VM just placed on it. In that case the VM
  died with its host, so "unknown" is the truthful answer. Only `:erpc`'s own
  transport failures are swallowed; a genuine fault in the lookup still raises.
  """
  @spec id(Hyper.Vm.t()) :: Hyper.Vm.Id.t() | nil
  def id(pid) when is_pid(pid) do
    Hyper.Rpc.call(node(pid), Hyper.Cluster.Routing, :id_for, [pid])
  catch
    :error, {:erpc, _} -> nil
  end
end
