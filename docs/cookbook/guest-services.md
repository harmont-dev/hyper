# Guest Services

Hyper allows you to integrate guest services into your VMs. Guest services are
applications you write on the host-side, which get exposed to guest VMs.

> #### Caution {: .error}
>
> You must be very careful writing guest services, since they can run code on
> the host node.

> #### gRPC {: .info}
>
> The gRPC interface does not support guest services, at this moment.

Think of guest services as little servers, injected from the hypervisor to the
guest, that the guest can query at any point.

Guest services communicate between the hypervisor and the guest over an
[`AF_VSOCK`](https://man7.org/linux/man-pages/man7/vsock.7.html) vsock, passed
through to the VM. This is a req-rep mechanism.

Guest services are mounted on CID 2, port 1100.

## Protocol

Each request over the transport socket must contain the name of the service
"my-guest-service\0", followed by a null character (up to 256 characters,
including NUL). From then, any arbitrary binary data can be passed in the
request. There are no further constraints in the protocol.

### Limits

| Limit                                | Value                                                     | `Hyper.GuestService` field |
| ------------------------------------ | --------------------------------------------------------- | -------------------------- |
| Service name                         | 1–255 bytes of `a-z`, `0-9`, `_`, `-`; no `hyper-` prefix | `name`                     |
| Open connections, per service per VM | `16`                                                      | `max_connections`          |
| Idle time, per connection            | `5min`                                                    | `idle_timeout`             |
| Open connections, per VM             | `64`                                                      | -                          |
| New connections, per VM              | `32` per second                                           | -                          |
| Time to send the service name        | `5s`                                                      | -                          |
| Time blocked sending a reply         | `30s`                                                     | -                          |
| Handler memory, per connection       | `64MiB`                                                   | -                          |

## Usage

To implement your own guest service, implement the `Hyper.GuestService.Handler`
behaviour. A minimum implementation is:

```elixir
defmodule Echo do
  @behaviour Hyper.GuestService.Handler

  def name, do: "echo"
  def init(conn, _arg), do: {:ok, conn}
  def handle_data(data, conn), do: {:reply, data, conn}
end
```

When booting your VM, provide the `guest_services` argument to
`Hyper.create_vm/1`:

```elixir
{:ok, vm} = Hyper.create_vm(%Hyper.Vm.Spec{
  img_id: img_id,
  type: :micro,
  guest_services: [%Hyper.GuestService{handler: {Echo, nil}}],
})
```

For more details on what the `guest_services` argument accepts, see
`Hyper.GuestService`.

You can run the following example Python code in the guest to communicate to
your Echo service:

```python
import socket
s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
# Guest services are always bound on CID 2, port 1100.
s.connect((2, 1100))
s.sendall(b"echo\0hello world")
print(s.recv(4096))
```

Please see the docs of `Hyper.GuestService.Handler` for more info on the
overridable callbacks.

### Full Example

```elixir
defmodule Echo do
  @behaviour Hyper.GuestService.Handler
  def name, do: "echo"
  def init(conn, _arg), do: {:ok, conn}
  def handle_data(data, conn), do: {:reply, data, conn}
end

client = ~S"""
import socket
s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
s.connect((2, 1100))
s.sendall(b"echo\0hello world")
print(s.recv(4096))
"""

{:ok, img_id} = Hyper.Img.OciLoader.load("docker.io/library/python:3.12-alpine")

{:ok, vm} =
  Hyper.create_vm(%Hyper.Vm.Spec{
    img_id: img_id,
    type: :micro,
    guest_services: [%Hyper.GuestService{handler: {Echo, nil}}]
  })

# Poll until the machine boots up
booted? = fn -> match?({:ok, _}, Hyper.exec(vm, ["/bin/true"])) end
Stream.interval(500) |> Enum.find(fn _ -> booted?.() end)

{:ok, %{stdout: "b'hello world'\n"}} =
  Hyper.exec(vm, ["/usr/local/bin/python3", "-c", client])

:ok = Hyper.stop_vm(Hyper.id(vm))
```
