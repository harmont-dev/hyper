defmodule Hyper.Node.FireVMM.AwaitBootTest do
  @moduledoc """
  `Hyper.Node.await_boot/2` against a fake firecracker vsock that refuses every
  `CONNECT` until the guest "boots", as firecracker does while nothing in the
  guest listens:

  - it answers `:ok` once the agent comes up, not when its timeout runs out, and
    the VM then takes a command through a real `Relay`;
  - a VM that is not up in time is `{:error, :timeout}`, no earlier than the
    timeout and not much later, whether firecracker refuses the `CONNECT` or
    never answers it.

  `async: false`: `Hyper.Cfg.Toml.put_cache/1` is process-global.
  """
  use ExUnit.Case, async: false

  alias Hyper.Agent.V1.{ExecResponse, HealthResponse}
  alias Hyper.Node.FireVMM.Agent
  alias Hyper.Node.FireVMM.Agent.Relay
  alias Hyper.Node.FireVMM.Jailer
  alias Unit.Time

  @vm_id "vawaitboot"
  @up_at {__MODULE__, :up_at}

  defmodule Guest do
    @moduledoc false
    use GRPC.Server, service: Hyper.Agent.V1.GuestAgent.Service

    def exec(%{argv: ["/bin/echo" | rest]}, _stream),
      do: %ExecResponse{exit_code: 0, stdout: Enum.join(rest, " ")}

    def health(_req, _stream), do: %HealthResponse{ok: true}
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:grpc)
    {:ok, _} = Application.ensure_all_started(:cowboy)
    original = Hyper.Cfg.Toml.reload()
    tmp = Path.join(System.tmp_dir!(), "await-boot-#{System.unique_integer([:positive])}")
    :ok = Hyper.Cfg.Toml.put_cache(Map.put(original, "work_dir", tmp))
    File.mkdir_p!(Hyper.Cfg.Dirs.socket_dir())

    guest_path = Path.join(Hyper.Cfg.Dirs.socket_dir(), "guest-#{@vm_id}.sock")
    vsock_path = Jailer.host_vsock(@vm_id)
    {:ok, _pid, _port} = GRPC.Server.start(Guest, 0, adapter_opts: [ip: {:local, guest_path}])

    {:ok, fc} = :socket.open(:local, :stream)
    :ok = :socket.bind(fc, %{family: :local, path: vsock_path})
    :ok = :socket.listen(fc, 64)
    firecracker = spawn(fn -> fake_firecracker(fc, guest_path) end)

    {:ok, relay} =
      Relay.start_link(%{
        vm_id: @vm_id,
        vsock_uds: vsock_path,
        listen_path: Agent.relay_socket_path(@vm_id)
      })

    true = Process.unlink(relay)

    on_exit(fn ->
      GenServer.stop(relay)
      Process.exit(firecracker, :kill)
      GRPC.Server.stop(Guest)
      :persistent_term.erase(@up_at)
      Hyper.Cfg.Toml.put_cache(original)
      File.rm_rf(tmp)
    end)

    :ok
  end

  test "a booting VM is :ok once its agent comes up, and then takes a command" do
    up_at = boot_in(150)

    assert :ok = Hyper.Node.await_boot(@vm_id, Time.s(5))

    answered = System.monotonic_time(:millisecond)
    assert answered >= up_at
    assert answered - up_at < 100

    assert {:ok, %{stdout: "up"}} = Hyper.Node.exec(@vm_id, ["/bin/echo", "up"], timeout: 5_000)
  end

  test "a VM that is not up in time is :timeout, whether refused or left hanging" do
    for {label, boot} <- [
          {"refused", fn -> boot_in(10_000) end},
          {"never answered", fn -> :persistent_term.put(@up_at, :never_answers) end}
        ] do
      _ = boot.()
      {us, result} = :timer.tc(fn -> Hyper.Node.await_boot(@vm_id, Time.ms(200)) end)

      assert {label, result} == {label, {:error, :timeout}}
      assert div(us, 1_000) in 200..1_000, "#{label}: took #{div(us, 1_000)}ms"
    end
  end

  # The fake guest's agent starts listening `ms` from now; returns that instant.
  defp boot_in(ms) do
    up_at = System.monotonic_time(:millisecond) + ms
    :persistent_term.put(@up_at, up_at)
    up_at
  end

  defp fake_firecracker(listen, guest_path) do
    with {:ok, vsock} <- :socket.accept(listen) do
      _ = spawn(fn -> connect(vsock, guest_path) end)
      fake_firecracker(listen, guest_path)
    end
  end

  defp connect(vsock, guest_path) do
    {:ok, "CONNECT " <> _} = :socket.recv(vsock)

    case :persistent_term.get(@up_at) do
      :never_answers -> :socket.recv(vsock)
      up_at -> answer(vsock, guest_path, System.monotonic_time(:millisecond) >= up_at)
    end
  end

  defp answer(vsock, guest_path, true), do: splice(vsock, guest_path)
  defp answer(vsock, _guest_path, false), do: :socket.close(vsock)

  defp splice(vsock, guest_path) do
    :ok = :socket.send(vsock, "OK 5\n")
    {:ok, guest} = :socket.open(:local, :stream)
    :ok = :socket.connect(guest, %{family: :local, path: guest_path})
    _ = spawn(fn -> pipe(guest, vsock) end)
    pipe(vsock, guest)
  end

  defp pipe(from, to) do
    with {:ok, data} <- :socket.recv(from),
         :ok <- :socket.send(to, data) do
      pipe(from, to)
    else
      _ ->
        :socket.close(from)
        :socket.close(to)
    end
  end
end
