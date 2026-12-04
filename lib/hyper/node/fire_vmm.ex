defmodule Hyper.Node.FireVMM do
  @moduledoc """
  Supervises a single Firecracker microVM, split into four independent children
  so no lifecycle invariant rides on the ordering of a flat child list:

    1. `Hyper.Node.FireVMM.Core` - the daemon container + `:gen_statem`
       controller, coupled under `:one_for_all` (a controller crash also discards
       the daemon, so no VM is orphaned). All order-sensitivity is contained there.
    2. `Hyper.Node.FireVMM.Client` - the API client. It depends only on `vm_id`
       (it derives the socket itself) and on nothing else in the tree, so it is
       an independent peer: its crashes don't disturb the core, and a core
       restart doesn't cycle it.
    3. `Hyper.Node.FireVMM.Agent.Relay` - the host-side gRPC relay that bridges
       inbound Unix-socket connections to the in-guest agent over vsock. Restart
       is `:transient`: an abnormal crash (unexpected accept error) is restarted;
       a clean stop (`:shutdown` from the supervisor) is not.
    4. `Hyper.Node.FireVMM.Meter` - the per-VM compute meter, sampling the
       VM's cgroup `cpu.stat` into `Hyper.Metering.Usage` billing windows.
       Deliberately the last child: it stops first at teardown, capturing the
       final usage window before the daemon removes the cgroup.

  Strategy is `:one_for_one`: the four children are restarted independently.
  """

  use Supervisor

  alias Hyper.Node.FireVMM.Agent
  alias Hyper.Node.FireVMM.Agent.Relay
  alias Hyper.Node.FireVMM.Client
  alias Hyper.Node.FireVMM.Core
  alias Hyper.Node.FireVMM.GuestServices.Listener
  alias Hyper.Node.FireVMM.Jailer
  alias Hyper.Node.FireVMM.Meter
  alias Hyper.Node.FireVMM.Policy

  @doc "The scheduler period of each VM."
  @spec cpu_period() :: Unit.Time.t()
  def cpu_period, do: Unit.Time.ms(100)

  defmodule Opts do
    @moduledoc """
    Per-VM request: instance size + architecture, isolation ids, the kernel
    image, optional boot args, and the per-VM `Img.Mutable` layer the VM boots
    from. The root device is read from the mutable layer at configure time, so a
    VM can only be booted from a mutable layer - never a bare `Hyper.Img`.
    """

    defstruct [
      :vm_id,
      :uid,
      :gid,
      :net_id,
      :type,
      :arch,
      :img_id,
      :mutable,
      :kernel,
      :boot_args,
      :firewall,
      guest_services: []
    ]

    @type t :: %__MODULE__{
            vm_id: Hyper.Vm.Id.t(),
            uid: Hyper.Node.Users.id(),
            gid: Hyper.Node.Users.id(),
            net_id: Hyper.Node.Net.id(),
            type: Hyper.Vm.Instance.t(),
            arch: Hyper.Vm.Instance.arch(),
            img_id: Hyper.Img.id(),
            mutable: pid(),
            kernel: Path.t(),
            boot_args: String.t() | nil,
            firewall: Hyper.Vm.Firewall.t(),
            guest_services: [Hyper.GuestService.t()]
          }
  end

  @spec start_link(Opts.t()) :: Supervisor.on_start()
  def start_link(opts) do
    Supervisor.start_link(__MODULE__, opts)
  end

  @spec child_spec(Opts.t()) :: Supervisor.child_spec()
  def child_spec(opts) do
    # Keyed by VM id and :transient so a cleanly-stopped VM is not rebooted by
    # the node-level DynamicSupervisor.
    %{
      id: {__MODULE__, opts.vm_id},
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor,
      restart: :transient
    }
  end

  @impl true
  def init(opts) do
    # Self-register the cluster routing entry here rather than via a start name;
    # see `Hyper.Cluster.Routing.register_self/1`. A fresh random vm_id never
    # collides, so `:already_registered` only happens against a stale dead
    # incarnation - decline the start and let the supervisor retry clean.
    case Hyper.Cluster.Routing.register_self({opts.vm_id, :supervisor}) do
      :ok ->
        children =
          [
            # Client must be registered before Core: Core starts the State machine,
            # which calls Client.run while waiting for the daemon's API. Client
            # depends only on vm_id (an independent peer), so no reverse dependency.
            {Client, %Client.Opts{vm_id: opts.vm_id}},
            # Before Core: its Daemon launches under the current policy, and a
            # firecracker crash restarts Core without resetting what was set since.
            {Policy, opts}
          ] ++
            guest_services(opts) ++
            [
              {Core, opts},
              {Relay,
               %{
                 vm_id: opts.vm_id,
                 vsock_uds: Jailer.host_vsock(opts.vm_id),
                 listen_path: Agent.relay_socket_path(opts.vm_id)
               }},
              # Last on purpose: children stop in reverse start order, so the meter
              # stops first at teardown and flushes its final usage window while
              # Core's Daemon (and the cgroup it removes) is still alive.
              {Meter, %Meter.Opts{vm_id: opts.vm_id, cgroup_dir: Jailer.cgroup_dir(opts.vm_id)}}
            ]

        Supervisor.init(children, strategy: :one_for_one)

      {:error, _} ->
        :ignore
    end
  end

  @guest_header_timeout Unit.Time.s(5)

  @spec guest_services(Opts.t()) :: [{module(), Listener.Opts.t()}]
  defp guest_services(%Opts{guest_services: []}), do: []

  defp guest_services(%Opts{vm_id: vm_id, guest_services: services}) do
    opts = %Listener.Opts{
      vm_id: vm_id,
      services: services,
      header_timeout: @guest_header_timeout
    }

    [{Listener, opts}]
  end

  @doc "Test whether the system can run firecracker VMMs."
  @spec test_system() :: :ok | {:error, term()}
  def test_system do
    Jailer.test_system()
  end
end
