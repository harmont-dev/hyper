# Installation

This document walks through a full installation of Hyper on a node. For the
fastest dev/eval path, see the [quickstart](quickstart.md), which automates
this guide via `setup.sh`.

## Configuration

Before you can use `Hyper`, you must do a large amount of configuration. The
following guide must be applied on all nodes you run `Hyper` on.

Before proceeding, ensure you meet all of these hard requirements:

| Requirement | Test |
|-------------|------|
| [KVM](https://linux-kvm.org/page/Main_Page) available | `stat /dev/kvm` returns zero. |
| You have root access through `sudo`. | - |
| Your machine has cgroups V2 | `stat -fc %T /sys/fs/cgroup` returns zero. |

### OS Packages

<!-- tabs-open -->

### Ubuntu

You can install the required packages by running:

```sh
sudo apt update && sudo apt install -y \
  coreutils \
  e2fsprogs \
  libc-bin \
  linux-modules-extra-$(uname -r) \
  lvm2 \
  nftables \
  skopeo \
  thin-provisioning-tools \
  util-linux
```

### Rocky

You can install the required packages by running:

```sh
sudo dnf install -y \
  coreutils \
  device-mapper-persistent-data \
  e2fsprogs \
  glibc-common \
  kernel-modules-extra-$(uname -r) \
  lvm2 \
  nftables \
  skopeo \
  util-linux
```

> #### Untested {: .warning}
>
> Rocky has not been tested, but should work.

> #### `thin_dump` {: .info}
>
> `thin-provisioning-tools` (`device-mapper-persistent-data` on Rocky) provides
> `thin_dump`, which fork publish requires to read a thin snapshot's
> provisioned ranges straight from the pool's metadata. Without it,
> `Hyper.Vm.fork/1`'s cross-node path fails; same-node `fast_fork/1` is
> unaffected.

<!-- tabs-close -->

### Build Toolchain

Hyper compiles two Rust components as part of `mix compile` – the setuid
helper and the in-guest agent – and generates its Firecracker/gRPC bindings
from the shipped specs. Every machine that **compiles** Hyper (including as a
Mix dependency) therefore needs, besides Elixir `~> 1.20` on OTP 28+:

```sh
# Rust via rustup (the helper pins its toolchain via rust-toolchain.toml,
# which rustup auto-installs on first build), plus the static musl target
# for the guest agent:
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
rustup target add "$(uname -m)-unknown-linux-musl"

# protoc + the protoc-gen-elixir plugin, for the generated gRPC bindings:
sudo apt install -y protobuf-compiler   # dnf install protobuf-compiler
mix escript.install hex protobuf 0.17.0
```

`~/.mix/escripts` does not need to be on your `PATH` – the build finds
`protoc-gen-elixir` there itself.

### Device Mapper Config

Hyper relies on `dm-snapshot` and `dm-thin` to build COW filesystems. Load the
modules and confirm the targets are present:

```sh
sudo modprobe -a dm_snapshot dm_thin_pool loop
sudo dmsetup targets # must list snapshot, thin, and thin-pool
```

> #### Persistent Config {: .warning}
>
> Loading modules via `modprobe` is ephemeral and will be reset on next boot.
> To make your config persistent:
>
> ```sh
> printf 'dm_snapshot\ndm_thin_pool\nloop\n' \
>     | sudo tee /etc/modules-load.d/hyper.conf
> ```

### PostgreSQL

Hyper needs a **PostgreSQL** server reachable from every node – it is the image
database and the only stateful external dependency.

For local development the quickest path is Docker. The connection details below
match the defaults in `config/config.exs` (`Hyper.Img.Db.Repo`):

```sh
docker run -d --name hyper-pg \
  -e POSTGRES_USER=postgres \
  -e POSTGRES_PASSWORD=postgres \
  -e POSTGRES_DB=hyper_dev \
  -p 5432:5432 \
  postgres:16
```

> #### Persistence {: .warning}
>
> Note that the example container should not be used in production – it will
> be deleted on boot.
>
> We highly suggest you get a managed PostgresSQL instance. The following
> commonly used options are available:
>
>   - [AWS RDS](https://aws.amazon.com/rds/postgresql/) if you're in the AWS
>     ecosystem.
>   - [GCP CloudSQL](https://cloud.google.com/sql) if you're in the GCP
>     ecosystem.
>
> The author uses GCP.

### Configuration

It is mandatory that you create an `/etc/hyper/config.toml` file on every node.
A reasonable starting point is:

```toml
# The working directory for hyper. Hyper will create a directory tree in this
# directory and running images, sockets and scratch space will be created in
# this directory. We **strongly** encourage this be mounted on an NVMe drive.
work_dir = "/srv/hyper"

# Paths to every external binary hyper uses. All paths must be absolute.
#
# The privileged binaries the setuid helper runs (firecracker, jailer,
# dmsetup) must be root-owned and not group/world writable -- the
# helper refuses them otherwise. The node-run tools (skopeo, umoci, mke2fs,
# debugfs) have no such requirement.
[tools]
# **required**. basename **must** be 'firecracker'.
firecracker = "/opt/firecracker/firecracker"

# **required**. basename **must** be 'jailer'.
jailer = "/opt/firecracker/jailer"

# optional -- privileged tools, default to /usr/sbin/<name>.
# dmsetup  = "/usr/sbin/dmsetup"
# nft      = "/usr/sbin/nft"

# optional -- node-run tools. skopeo/mke2fs/debugfs default to the name on
# PATH; omit umoci to let hyper download and cache a pinned release.
# skopeo     = "skopeo"
# mke2fs     = "mke2fs"
# debugfs    = "debugfs"
# umoci      = "/usr/bin/umoci"
# suidhelper = "/usr/local/libexec/hyper/hyper-suidhelper"

[jails]
# The valid range of user/group IDs in which new VMs will be spawned. Hyper
# will create new VM jails for each VM within the given range.
uid_gid_range = [900000, 999999]
# optional
cgroup = "hyper"

[net]
# **required**. The interface VM traffic leaves the host through.
uplink = "eth0"
# **required**. The IPv6 prefix on-link at `uplink`, /64 or shorter; see
# "VM networking" below for finding it.
ipv6_prefix = "2001:db8::/64"
```

> #### Security {: .error}
>
> This file **must** be owned by `root`, not group and not world writable.
> `Hyper` will refuse to boot otherwise.

For more details on configuring and tuning Hyper, we suggest you see the
[configuration guide](config.md).

### VM networking

Every VM gets outbound IPv4 through NAT and a globally routable IPv6 address;
see the [networking cookbook](networking.md) for the design. The host needs:

- `nftables` (the `nft` binary), which the helper drives for both NATs;
- IPv6 enabled (`net.ipv6.conf.default.disable_ipv6 = 0`), since every VM link
  carries IPv6 link-local addresses;
- IPv4 and IPv6 forwarding on;
- a `[net]` table naming the uplink interface and its routed IPv6 prefix, of
  which Hyper uses `<prefix>:1::/80`.

Turn forwarding on, and keep it on across reboots:

```sh
printf 'net.ipv4.ip_forward = 1\nnet.ipv6.conf.all.forwarding = 1\n' \
  | sudo tee /etc/sysctl.d/90-hyper.conf
sudo sysctl -p /etc/sysctl.d/90-hyper.conf
```

The helper refuses to start with either off. It turns on proxy NDP on the uplink
itself.

#### Finding the uplink and its prefix

The uplink is the interface on the host's default route:

```sh
ip -o route show default | awk '{print $5; exit}'
```

Proxy NDP only answers for addresses inside the prefix that is on-link at the
uplink, so `ipv6_prefix` is that prefix. List the uplink's global addresses:

```sh
ip -6 addr show dev eth0 scope global
```

Pick the stable address: skip any marked `temporary` or `deprecated`, and any
unique local address (`fc00::/7`, usually `fd..`). Its network is the prefix:
`2001:db8::5/64` means `ipv6_prefix = "2001:db8::/64"`.

Set it by hand instead when:

- the uplink carries several prefixes; pick the one your provider routes to
  this host;
- the address is a `/128` (some providers hand one out over DHCPv6), so the
  on-link prefix is not visible on the host; take it from your provider;
- the host's own address falls inside `<prefix>:1::/80`, where VMs live; give
  the host a different address first.

> #### Router advertisements {: .warning}
>
> With IPv6 forwarding on, the kernel ignores router advertisements on
> interfaces whose `accept_ra` is `1`. If the uplink takes its IPv6 default
> route from router advertisements, set
> `net.ipv6.conf.<uplink>.accept_ra = 2` or the host loses that route.

> #### Other firewalls {: .warning}
>
> The helper firewalls VMs in its own `inet hyper` table. nftables only passes a
> packet that every table on its hook accepts, so another firewall whose
> forward policy is drop (ufw's default, or Docker's) also drops VM traffic.
> Allow forwarding to and from `vm-veth-*` there, or turn its forward policy to
> accept.

### Cgroups

Hyper uses cgroups to impose limits on each VM. Each VM has its own cgroup,
which is spawned ephemerally, for the lifetime of the VM. These cgroups are all
managed by a parent cgroup which you must create. You can name this cgroup
whatever you like, as long as it matches the `jails.cgroup` value in the
`/etc/hyper/config.toml`:

```sh
sudo mkdir -p /sys/fs/cgroup/hyper
```

You must allow permissions on `cpu` and `memory` control on the subtree:

```sh
echo '+cpu +memory' | sudo tee /sys/fs/cgroup/hyper/cgroup.subtree_control
```

> #### Security {: .error}
>
> Note that Hyper does not manage the `cgroup` with its user – it rather
> delegates to `hyper-suidhelper`, which is why `/sys/fs/cgroup/hyper` should
> be `root:root` owned.

> #### Persistence {: .warning}
>
> The configuration, as given, will not survive reboots. To persist it, you can
> use `systemd-tmpfiles`:
>
> ```sh
> echo 'd /sys/fs/cgroup/hyper 0755 root root -' \
>   | sudo tee /etc/tmpfiles.d/hyper-cgroup.conf
> ```

### User Configuration

Hyper must **not** run as `root`, and you must not run it as your login user
either. Instead, give it a dedicated, unprivileged system user. The BEAM runs
as this user; every operation that genuinely needs root is routed through the
setuid helper (see [SUID Helper](#suid-helper)), so the node itself never holds
privilege.

Create the user – system account, no login shell:

```sh
sudo useradd --system --shell /usr/sbin/nologin --home-dir /srv/hyper hyper
```

Start Hyper as this user (for example `sudo -u hyper ...`, or `User=hyper` in a
systemd unit). The rest of this section covers the few permissions it needs --
and the ones it deliberately does **not**.

#### Working directory

The node builds its entire on-disk tree (`jails`, `socks`, `scratch`, `layers`,
`redist`) under `work_dir` (from `/etc/hyper/config.toml`, default `/srv/hyper`)
**as this user**. It must therefore own that directory. Boot validation
(`Hyper.Node.Layer.Repo.test_system/0`) refuses to start unless the `layers`
subdirectory already exists – the node only creates it lazily on first image
load, so pre-create it now:

```sh
sudo install -d -o hyper -g hyper -m 0700 /srv/hyper /srv/hyper/layers
```

## Installation

### Hyper Itself

Hyper is a library-first orchestrator: add it to your own Mix project and its
supervision tree boots with your application, turning the node into a VM
runner.

```elixir
def deps do
  [
    {:hyper, "~> 0.1", hex: :hypervm}
  ]
end
```

Then `mix deps.get && mix compile`. Alternatively, work from a source
checkout of the [repository](https://github.com/hypervm-sh/hyper) – every
step below is identical.

### Firecracker

Hyper drives [Firecracker](https://firecracker-microvm.github.io/) and its
jailer, pinned to a known-good version. Download, verify, and install both
with:

```sh
mix firecracker.install            # installs to /opt/firecracker
```

The task installs the binaries under their bare basenames (`firecracker`,
`jailer` – the setuid helper rejects version-stamped names), marks them
executable, and prints the `[tools]` snippet for `/etc/hyper/config.toml`.
After installing, make both binaries **and their directory** root-owned and
not group- or world-writable (the task prints the exact commands); the helper
refuses them otherwise:

```sh
sudo chown root:root /opt/firecracker /opt/firecracker/firecracker /opt/firecracker/jailer
sudo chmod 0755      /opt/firecracker /opt/firecracker/firecracker /opt/firecracker/jailer
```

Every parent directory (`/opt` included) must be root-owned and not group- or
world-writable too.

Hosts installed before 0.2 left `/opt/firecracker` owned by the node user;
every VM launch there fails until the directory is chowned as above.

### SUID Helper

Hyper does not run as `root`. Running Hyper as root is considered unsafe and an
anti-pattern. Unfortunately, Hyper needs root for certain classes of system
operations. This is achieved through a side-car binary called
`hyper-suidhelper`, which you must install setuid-root.

> #### Build identity {: .warning}
>
> At boot, Hyper checks that the installed helper is **the exact binary your
> build produced**: `mix compile` stamps the helper with a BLAKE3 checksum and
> bakes that identity into the release, and a deployed helper whose version or
> checksum differs is refused. A binary from another machine or build will not
> pass – always install the helper from the same tree you compiled.

Run it as the `hyper` user to build and install it:

```sh
mix suidhelper.install --group hyper
```

The helper runs privileged operations only for root and for members of the
group it is installed with, so that group must contain the node's account and
no one else. `useradd --system hyper` above creates such a `hyper` group; the
task requires `--group` and refuses a group shared with other accounts. If `sudo` needs a password, the task builds and stamps the
binary, then prints the exact privileged commands for you to run yourself:

```sh
sudo install -d -o root -g hyper -m 0750 /usr/local/libexec/hyper
sudo install -o root -g hyper -m 4750 \
  path/to/built/hyper-suidhelper \
  /usr/local/libexec/hyper/hyper-suidhelper
```

### Udev

If you have `udev` (you probably do), make sure you install Hyper's udev rule:

```sh
sudo install -o root -g root -m 0644 deps/hypervm/priv/udev/10-hyper.rules /etc/udev/rules.d/
sudo udevadm control --reload
```

Hyper will fail to boot if this is not set.

### LVM

If you have LVM on your host, make sure you filter out Hyper devices, by adding
something like:

```text
devices {
    global_filter = [ "r|^/dev/mapper/hyper-|" ]
}
```

Hyper will fail to boot if this is not set.

### Database Migrations

With PostgreSQL reachable (see above) and your database credentials configured
(see the [configuration guide](config.md)), create and migrate the image
database – once per cluster, from any node:

```sh
mix ecto.create -r Hyper.Img.Db.Repo
mix ecto.migrate -r Hyper.Img.Db.Repo
```

### Kernels

Hyper relies on your host kernel, as well as each guest's kernel. The latter is
built-in to Hyper and automatically shipped, but you are responsible for
ensuring the former is safe and secure.

#### Host Security

**You are responsible for running hosts with safe kernels.** That being said,
Hyper will refuse to boot on kernels exposed to some known guest-to-host
escapes:

| Advisory | Reachable via | Mitigation on a distro kernel |
|----------|---------------|-------------------------------|
| [Januscape (CVE-2026-53359)](https://www.cve.org/CVERecord?id=CVE-2026-53359) | x86 KVM nested virtualization | disable nesting (below) |
| [Zapscape (CVE-2026-64561)](https://www.cve.org/CVERecord?id=CVE-2026-64561) | x86 KVM nested virtualization | disable nesting (below) |
| [PwnEscape (CVE-2026-99999)](https://www.cve.org/CVERecord?id=CVE-2026-99999) | every VM's virtio-net NIC | none |

> ##### Disabling Nesting
>
> You can disable nesting on a kernel:
>
> ```sh
> printf 'options kvm_intel nested=0\noptions kvm_amd nested=0\n' \
>     | sudo tee /etc/modprobe.d/hyper-kvm.conf
>
> # Reload the vendor module (fails while any VM is running).
> for m in kvm_intel kvm_amd; do
>   [ -e /sys/module/$m ] && sudo modprobe -r $m && sudo modprobe $m
> done
>
> cat /sys/module/kvm_*/parameters/nested # must print N (Intel) or 0 (AMD)
> ```

Hyper may not be able to prove that your kernel is secure. You may need to
[override the kernel check](./config.md#security-configuration).

## Booting

Start your application as the `hyper` user – Hyper's supervision tree boots
with it and the node becomes a VM runner. From a source checkout, an
interactive session is the quickest smoke test:

```sh
sudo -u hyper iex -S mix
```

At boot Hyper validates the node: config file ownership, the setuid helper's
build identity, and the device-mapper targets. A misconfigured node refuses to
start with a specific error rather than limping along. Once up, load an image
and boot a VM – see the [intro](intro.md#usage) for the walkthrough.

For production, run it under a supervisor of your choice (e.g. a systemd unit
with `User=hyper`). Nodes that join the BEAM cluster become additional VM
runners automatically.

### Clustering with distributed Erlang

Hyper clusters via [distributed
Erlang](https://www.erlang.org/doc/system/distributed.html). To get started
clustering Hyper:

1. Generate a random
   [cookie](https://www.erlang.org/doc/system/distributed.html#security) **once
   per cluster**. For example, you can run:

   ```sh
   sudo -Hu hyper sh -C -c '
     umask 377
     openssl rand -hex 32 > "$HOME/.erlang.cookie"
   '
   ```

   **Keep this cookie secret and hidden.** An attacker with the cookie can read
   all VM state.

2. **Ideally** (although optionally), you have a private network between your
   clustered machines. If that is the case:

     - Limit [`epmd`](https://www.erlang.org/docs/22/man/epmd.html) via the
       `ERL_EPMD_ADDRESS` environment variable to operate exclusively on this
        private network.

     - Additionally, harden Erlang via
       `--erl '-kernel inet_dist_use_interface {your-ip}'` and
       `--erl '-kernel inet_dist_listen_min 9100 inet_dist_listen_max 9109'`.

     - Use a firewall to ban TCP ports 4369 and 9100-9109 on the main,
       non-management network.

   Having a private management network is a good idea.

3. **Ideally** use [TLS
   distribution](https://www.erlang.org/doc/apps/ssl/ssl_distribution.html) on
   every peer. By default, Erlang distribution is unencrypted. Issue each node
   its own cert and private key, using a CA dedicated to the cluster.
   Enable TLS by passing
   `--erl '-proto_dist inet_tls -ssl_dist_optfile /etc/hyper/ssl_dist.conf'`

Assuming your private management IP addr is, an example invocation would be:

```bash
sudo -Hu hyper env ERL_EPMD_ADDRESS=10.20.0.11 \
    iex --name hyper@10.20.0.11 \
    --erl '-kernel inet_dist_use_interface {10,20,0,11}' \
    --erl '-kernel inet_dist_listen_min 9100 inet_dist_listen_max 9109' \
    --erl '-proto_dist inet_tls -ssl_dist_optfile /etc/hyper/ssl_dist.conf' \
    -S mix
```
