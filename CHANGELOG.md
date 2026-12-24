# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.0]

Hey folks! This is a big release! Hyper has grown from a small orchestrator to
a full-blown orchestrator powering https://hypervm.sh/.

This release fixes many issues, but the biggest changes are:

  - **Networking has been fully redone**, now supporting IPv6 ingress. This
    means that VMs can now host IP servers.
  - **`Hyper.GuestService`** allows you to build host-side services that you
    can mount inside guest VMs.
  - New built-in kernels boot about 20% faster. `Hyper.await_boot` allows you
    to reach a booted VM well under 300ms.

Migrating to this release will be painful. I apologize. Do the following on
every host:

1. Turn on IP forwarding and remove the old firewall table:

   ```sh
   printf 'net.ipv4.ip_forward = 1\nnet.ipv6.conf.all.forwarding = 1\n' \
     | sudo tee /etc/sysctl.d/90-hyper.conf
   sudo sysctl -p /etc/sysctl.d/90-hyper.conf
   sudo nft delete table ip hyper
   ```

2. Edit `/etc/hyper/config.toml`, replacing `[network]` with `[net]`. Remove
   `clone_pool` and `suidhelper` if you set it (they are hard-coded now).

   ```toml
   [net]
   uplink = "<your-link>"
   ipv6_prefix = "<your-public-cidr>"
   ```

3. Make sure your kernel is safe against [known VM
   escapes](https://hypervm.hexdocs.pm/install.html#kernels). Hyper will try to
   test your kernel for security, but this is a version check, and your kernel
   may already be patched, so you might need to set, in
   `/etc/hyper/config.toml`:

   ```toml
   [security]
   allow_vulnerable_kernel = true
   ```

4. If using Hyper as a library, update the dependency to `{:hyper, "~> 0.2",
   hex: :hypervm}`, then:

   ```sh
   # Update your dependencies and recompile.
   mix deps.update hyper && mix compile
   # Update to the new version of firecracker.
   mix firecracker.install
   # Make sure your firecracker directories are owned by root.
   sudo chown root:root /opt/firecracker /opt/firecracker/{firecracker,jailer}
   # Make sure only root can write to your firecracker directories.
   sudo chmod 0755 /opt/firecracker /opt/firecracker/{firecracker,jailer}
   # Update the suidhelper.
   mix suidhelper.install --group hyper
   ```

5. Add new `udev` rules for Hyper:

   ```sh
   sudo install -o root -g root -m 0644 \
     deps/hyper/priv/udev/10-hyper.rules /etc/udev/rules.d/
   sudo udevadm control --reload
   ```

6. If you use LVM, [add the device filter for
   Hyper](https://hypervm.hexdocs.pm/install.html#lvm).

7. **Once per cluster**, run the migration:

   ```sh
   mix ecto.migrate -r Hyper.Img.Db.Repo
   ```

8. **Start the nodes and reload every image again.** Do not skip this step!
   `0.1` images are not compatible with Hyper `0.2`. They will boot, but without
   DNS, IPv6, or their full disk! Delete old images with `Hyper.Img.delete/1`.

9. If you are using gRPC, regenerate your clients from `hyper.grpc.v1`.

### Added

- `Hyper.GuestService`s allow you to build host-side services the guest can
   communicate with.
- `Hyper.await_boot/2` waits until a VM has booted.
- `Hyper.Img.delete/1` removes images with no VMs, along with unused layers.
- Networking has been completely re-implemented from the ground up, enabling
  IPV6 ingress. See more in updated docs.
- Per-VM firewalls, set with `firewall` in `Hyper.Vm.Spec` or
  `Hyper.set_vm_firewall/2`.
- gRPC: `ExecVm` and `SetVmFirewall` calls.

### Changed

- **Breaking:** images loaded by 0.1 must be loaded again.
- **Breaking:** gRPC was promoted `hyper.grpc.v0` -> `hyper.grpc.v1`.
  `google.protobuf.Empty` is replaced by dedicated `StopVmResponse` and
  `ListVmsRequest` messages; `InstanceType` and `Architecture` gained
  `*_UNSPECIFIED = 0` sentinels (existing values renumbered), and an unset
  value is now rejected with `INVALID_ARGUMENT`; `ListVms` is now paginated
  (`page_size` / `page_token` / `next_page_token`).
- **Breaking:** the image database has a new migration. Run
  `mix ecto.migrate -r Hyper.Img.Db.Repo`.
- **Breaking:** 0.1 and 0.2 nodes cannot share a cluster. Upgrade together.
- **Breaking:** `[network]` in `config.toml` is now `[net]`. It requires
  `ipv6_prefix`, and `clone_pool` is gone. Hosts need IPv6 forwarding on.
- **Breaking:** the setuid helper lives in
  `/usr/local/libexec/hyper/hyper-suidhelper` and only serves root and its own
  group. Reinstall it with `mix suidhelper.install --group <group>`.
- **Breaking:** hosts running udev need Hyper's rule,
  `priv/udev/10-hyper.rules`, in `/etc/udev/rules.d/`.
- **Breaking:** a node refuses to boot on a host kernel it cannot prove is fixed
  against known guest-to-host escapes. `allow_vulnerable_kernel` in `[security]`
  overrides this.
- **Breaking:** `config.toml` must be owned by `root:root`.
- **Breaking:** all directories parent to the Firecracker executable must be
  owned by root and writable only by root.
- `create_vm` refuses an image larger than the instance's disk with
  `{:error, {:image_exceeds_disk, size, type}}`.
- `disk_max` is allocated in full when a node first boots.
- `exec` returns at most 16 MiB of output.
- `debugfs` is a new dependency. `losetup` and `blockdev` are no longer used.
- Bundled Firecracker is now 1.19.0.

### Fixed

- `Hyper.Rpc.call/5` and `Hyper.Rpc.spawn_call/5` carry the caller's OTEL trace
  context across nodes.
- `Hyper.exec` and `Hyper.Node.FireVMM.Agent.exec` now emit OTEL spans.
- Files in an image keep their owner and group.
- A VM's root filesystem fills its instance's disk.
- A guest that uses all its RAM no longer gets killed.
- `exec` stops at its timeout, however slowly the guest replies.
- A VM refused for lack of capacity is no longer accidentally left running.
- A disconnected node booting a VM no longer starts a second VM with the same
  id.
- Rebooting a VM no longer restarts its usage meter.
- Nodes sharing a layer store no longer risk overwriting each other's images.
- A failed fork no longer deletes a layer another image could be using.
- A node no longer fails to start when gRPC `cred` is set.
- `create_vm` and `fork` return `{:error, {:placement_unknown, vm_id}}` when the
  VM may have booted on a node that was disconnected from the cluster.

### Security

- Guest disks are readable only by the node's user.
- udev and LVM no longer read guest disks.
- Loading an image can no longer overwrite files on the host.
- A compromised Firecracker can no longer redirect `exec` to another VM.
- `mix firecracker.install` no longer installs files planted in its prefix.
- Kernel images that other users can write are refused.
- A VM can have at most 4096 connections open at a time, nor open more than 500
  per second.
- Guest console output no longer reaches the node's logs.

## [0.1.0]

First public release: a distributed orchestrator for Firecracker microVMs on the
BEAM.

### Added
- Firecracker microVM lifecycle: create, stop, locate, and list VMs across a
  cluster, with automatic layer-affinity placement.
- Content-addressed OCI image loading into a shared media store + image database.
- Copy-on-write disk **forking** (`Hyper.Vm.fork/1` and the `ForkVm` gRPC RPC):
  colocated thin-snapshot forks with a cluster-wide delta-layer fallback.
- Per-VM egress networking: netns + TAP + nftables NAT.
- Granular per-VM compute metering (CPU-time, from the cgroup) for billing.
- Guest exec over vsock (`Hyper.exec/3`).
- gRPC interface (`hyper.grpc.v0`, UNSTABLE) — off by default, unauthenticated.
- Privileged Rust setuid helper for the host operations the BEAM cannot do safely.
- OpenTelemetry tracing across the subsystems.

[Unreleased]: https://github.com/hypervm-sh/hyper/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/hypervm-sh/hyper/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/hypervm-sh/hyper/releases/tag/v0.1.0
