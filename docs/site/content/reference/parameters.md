---
title: Parameters catalog
section: reference
order: 2
slug: parameters
---
# Parameters catalog

Gosti is a toolkit whose value is its parameters. This page documents the
knobs consumers rely on as a stable, public contract: name, type, default,
effect, and security/performance implications. Three surfaces matter most:

- the runner-image recipe seams (`GOSTI_RUNNER_*` and friends) that shape the
  `gosti-linux-runner` Incus image, and
- the Gosti ephemeral Incus capability flags a trusted controller sends
  to a remote host, and
- the GARM Incus provider options (`incus*`) a fleet operator sets to grant
  per-job containers their capabilities.

Every value below was verified against source; nothing here is invented. If you
change a default, treat it as an API change — runner fleets downstream build policy against these values.


## 1. Runner-image recipe seams

Read by `guest-recipes/linux-x64-runner/build-runner-image.sh`. All are
environment variables. They are the reference example of a parameterized recipe;
the same conventions apply to the other recipes. Set them in the environment
before invoking the script.

### Image identity and base

| Variable | Type | Default | Effect |
| --- | --- | --- | --- |
| `GOSTI_INCUS_CMD` | command (space-split) | `incus` | The incus invocation the recipe shells to. Set to `sudo -n incus` when the session lacks `incus-admin` group access. |
| `GOSTI_RUNNER_ALIAS` | string | `gosti-linux-runner` | Output image alias. Point this at a SIDE alias (e.g. `gosti-linux-runner-nested`) for capability bakes so the live image is never overwritten. |
| `GOSTI_CLOUD_BASE` | string | `im2-debian-cloud` | Local Debian cloud base alias (must ship cloud-init). |
| `GOSTI_CLOUD_REMOTE` | string | `images:debian/12/cloud` | Remote image copied into `GOSTI_CLOUD_BASE` if the local alias is absent (needs host network). |
| `GOSTI_CLOUD_BRIDGE` | string | `incusbr0` | The incus bridge used to derive the build container's static egress IP. |
| `GOSTI_RUNNER_RECIPE_REVISION` | string | `linux-x64-runner-v1` | Stamped onto the published image as the `gosti.recipe_revision` property. A consumer rebuilds when its expected revision differs — the fleet-refresh lever. |

### GitHub Actions runner staging

| Variable | Type | Default | Effect |
| --- | --- | --- | --- |
| `GOSTI_RUNNER_VERSION` | string | `2.337.0` | actions/runner release version to stage, or `latest` to resolve the newest release at build time (not reproducible). GitHub stops dispatching jobs to deprecated runner releases, so keep the pin within one minor release of upstream latest. |
| `GOSTI_RUNNER_SHA256` | string | unchecked | Expected sha256 of the runner tarball; the build fails on a mismatch. |
| `GOSTI_RUNNER_STALENESS_CHECK` | bool | `1` | Warn when the pin is two or more minor releases behind upstream latest (best effort; `0` skips the lookup). |
| `GOSTI_RUNNER_TARBALL` | path | download to `/tmp` | Pre-downloaded runner tarball to use instead of downloading (useful offline). |
| `GOSTI_RUNNER_USER` | string | `runner` | Unprivileged runner user (created with passwordless sudo; the runner refuses to run as root). |
| `GOSTI_RUNNER_CACHE` | path | `/home/<user>/actions-runner` | In-image runner directory. Must match GARM's Linux install template's cached path, or the per-job bootstrap re-downloads the ~200 MB runner every job. |

### Nested Docker bake

| Variable | Type | Default | Effect |
| --- | --- | --- | --- |
| `GOSTI_RUNNER_DOCKER` | bool (`1` = on) | off | Bake docker/moby + fuse-overlayfs + a `docker.service`/`docker.socket` so an in-guest Docker daemon can run. Off ⇒ the live image is byte-unchanged. Pairs with the provider's `incusSecurityNesting = true` — the image ships the userspace, the provider grants the privilege. |
| `GOSTI_DOCKER_VERSION` | string | `27.5.1` | Docker static-binary bundle version. |
| `GOSTI_DOCKER_TARBALL` | path | download on host | Pre-downloaded docker static bundle (streamed in, not `incus file push`ed). |
| `GOSTI_DOCKER_STORAGE_DRIVER` | string | `fuse-overlayfs` | Docker storage driver written into `daemon.json`. An unprivileged nested container cannot use the kernel `overlay2` driver, so `fuse-overlayfs` is the safe default. |

Security/perf: nested Docker requires the container to run with
`security.nesting` plus the mknod/setxattr syscall intercepts (the provider's
`incusSecurityNesting`). The daemon runs unprivileged inside the ephemeral
one-job guest; the socket is group-owned `docker` so the runner reaches it
without sudo.

### Nested KVM bake

| Variable | Type | Default | Effect |
| --- | --- | --- | --- |
| `GOSTI_RUNNER_KVM` | bool (`1` = on) | off | Bake `qemu-system-x86` + a guest kernel so an in-guest `qemu-system-x86_64 -enable-kvm` boots a hardware-accelerated nested VM. Off ⇒ the live image is byte-unchanged. Pairs with the provider's `incusNestedKvm = true`. |

Security/perf: hardware acceleration requires the host to expose `/dev/kvm`
with nested virt enabled (`kvm_intel.nested=Y` / `kvm_amd.nested=Y`) and the
provider to attach `/dev/kvm` into the container. `GOSTI_RUNNER_DOCKER=1
GOSTI_RUNNER_KVM=1` bakes both into one image (the prod `incus-nested` class needs
both).

### `repro` CLI bake

| Variable | Type | Default | Effect |
| --- | --- | --- | --- |
| `GOSTI_RUNNER_REPRO` | bool (`0` = off) | off | Bake the pinned `repro` CLI onto PATH (as the portable self-extractor) and pre-warm its extraction at bake time so per-job first-run is fast (~4 s warm vs ~50 s cold). Set `1` only under the conditions below. |
| `GOSTI_REPRO_PIN` | git rev | `pins/reprobuild.json` at the metacraft-github-actions rev nixos-modules' `flake.lock` locks | reprobuild rev to build `repro-portable` from. Overrides the organisation pin (e.g. to test an unlanded rev). |
| `GOSTI_REPRO_BUNDLE` | path | nix-built on host | Pre-built `repro-portable` self-extractor to install, skipping the nix build. |
| `GOSTI_NIXOS_MODULES_LOCK` | path | `../../../nixos-modules/flake.lock` (relative to the script) | The `flake.lock` whose `metacraft-github-actions` node selects the pin set; `repro` is that set's `pins/reprobuild.json` rev, the one nixos-modules builds Reprobuild from, so the runner image and the nix fleet install byte-identical `repro`. Resolving it needs `nix` on the host. |

The bake is **off by default** because every `repro-portable` up to and including
the one reprobuild 0.2.18 shipped is broken on a host without `/nix`, in ways
`repro --version` and `repro hooks protocol` do not reveal: its `nix-user-chroot`
mirrored only a fixed list of host directories (no `/bin`, so every `/bin/sh`
that `repro` spawns fails with `ENOENT` and the managed git hooks break), started
`repro` in `/` instead of the caller's directory, and emptied `PATH`. Set
`GOSTI_RUNNER_REPRO=1` only with a bundle built from a reprobuild revision whose
`checks.x86_64-linux.repro-portable-host-root` passes:

```sh
nix build "github:metacraft-labs/reprobuild/<rev>#checks.x86_64-linux.repro-portable-host-root"
```

That check runs the bundle on a host root with no `/nix` and requires `/bin/sh`,
the caller's working directory, and a real `repro hooks ensure` + `git checkout`
round trip, with the stock bundle as its negative control. A revision that has no
such check does not carry the fix. The same applies to a `GOSTI_REPRO_BUNDLE`
supplied by path: build it from such a revision.

Note for out-of-tree consumers that enable the bake: the default
`GOSTI_NIXOS_MODULES_LOCK` path assumes the sibling-checkout workspace layout.
When the recipe is invoked from a context without that sibling (e.g. an isolated
Nix-store source), either set `GOSTI_NIXOS_MODULES_LOCK` to a real path or set
`GOSTI_REPRO_PIN` explicitly — otherwise the build aborts.

### Build-egress overrides (host-dependent)

Used only when `incusbr0` DHCP does not lease and the build container needs a
static egress IP for its apt steps. Auto-derived from the bridge; override only
on unusual host networking.

| Variable | Type | Default | Effect |
| --- | --- | --- | --- |
| `GOSTI_BUILD_EGRESS_IP` | IPv4 | host `.249` of the bridge /24 | Static build-container egress IP. |
| `GOSTI_BUILD_EGRESS_GW` | IPv4 | the `incusbr0` host address | Default route for the build container. |
| `GOSTI_BUILD_EGRESS_DNS` | IPv4 | `1.1.1.1` | Resolver written into the build container. |

The static address is torn down before publish, so the image carries no stray
address (the provider injects the real per-job IP via cloud-init).


## 2. Ephemeral Incus capability flags

These flags are parsed by Gosti itself and accepted only on
`run --ephemeral --backend incus`. A capability run is initialised stopped,
configured, and only then started. With both defaults off, Gosti retains
the prior `incus launch` argv exactly.

| Flag | Type | Default | Effect + security posture |
| --- | --- | --- | --- |
| `--incus-security-nesting` | bool | `false` | Before first start, sets `security.nesting=true` plus the fixed mknod/setxattr syscall intercepts used by unprivileged nested Docker/Podman. |
| `--incus-nested-kvm` | bool | `false` | Implies nesting; before first start attaches exactly host `/dev/kvm` to guest `/dev/kvm` as a unix-char device with mode `0666`, then converges and verifies that exact guest mode and a real read/write open. The host path/type/mode are not caller-selectable. |
| `--incus-share-host-nix-store` | bool | `false` | Before first start, mounts host `/nix/store` read-only and the host nix-daemon socket directory into the container; after it, installs `/usr/local/bin/nix*` wrappers that run the host's Nix client (resolved from `/run/current-system/sw/bin/nix` into `/nix/store`) with `NIX_REMOTE=daemon`, and verifies one runs. The guest is an untrusted daemon client (`Trusted: 0`). The paths are not caller-selectable. A host whose Nix client does not resolve into `/nix/store` refuses the create before anything is made. |
| `--incus-reprobuild-store <dir>` | host path | empty | Before first start, mounts this existing host directory (the reprobuild BLAKE3 CAS) read-write. Content-addressed, so a guest cannot corrupt an existing entry. Through `gosti serve` it must be on the daemon's `--allow-incus-reprobuild-store` list (default `/var/lib/reprobuild/shared-store`). |
| `--incus-reprobuild-store-guest-path <dir>` | guest path | the host path | In-guest mount point for `--incus-reprobuild-store`. |
| `--incus-share-host-runquota` | bool | `false` | After first start, adds the `runquota` proxy device: it listens in the guest at `/run/runquota/runquotad.sock` and forwards to the host RunQuota daemon (`RUNQUOTA_SOCKET` of the gosti process, else `/run/runquota/runquotad.sock`), connecting as the gosti process's uid and the rendezvous group when that user holds it. The guest's builds lease from the host budget as that user. The uid is not caller-selectable, and the host socket is only ever the daemon's endpoint or one of its class sockets (`--incus-runquota-host-socket`). The create is refused when the host socket's directory is not owned by root, the RunQuota daemon's account or the gosti user, or is group- or world-writable; a host socket that does not exist yet is accepted with a warning. In the guest, the socket is root's (`0600`, in a `0700` directory), so only root can lease, unless the guest has both a `runquota` group and a `runquota` account: then the directory is `runquota:runquota` `0750` and the socket `runquota:runquota` `0660`, so every member of the group can (how a CI image lets its unprivileged job user lease). A guest with only one of the two fails the create. The create fails, and removes the container, if the guest socket does not appear. |
| `--incus-runquota-session <group>` | string | gosti's `RUNQUOTA_SESSION` | The RunQuota session group the guest's builds join, written to `environment.RUNQUOTA_SESSION` before first start (at most 128 bytes, no control characters); for a VM, the group its registration is held in. Requires `--incus-share-host-runquota` or `--incus-register-host-runquota`. |
| `--incus-runquota-host-socket <path>` | string | the daemon's endpoint | The host socket the guest's rendezvous forwards to: the endpoint (`RUNQUOTA_SOCKET`, else `/run/runquota/runquotad.sock`) or a class socket beside it, `class-<class>.sock` in the endpoint's directory (for example `/run/runquota/class-ci.sock`), checked verbatim, in a rendezvous directory only root, the RunQuota daemon's account or the gosti user owns and no one else can write, with no symlink at the path. On a class socket the guest's builds run in that class. Via `gosti serve` the class must be on the daemon's `--allow-runquota-class` list (default: none). The guest path is unchanged. Requires `--incus-share-host-runquota`. |
| `--incus-vm` | bool | `false` | Creates an Incus virtual machine (`incus init --vm`) instead of a container; the image must be a VM image. |
| `--incus-register-host-runquota` | bool | `false` | With `--incus-vm`: before first start, registers the VM's shape (`--cpus` vCPUs and `--memory-mb`, both required) with the host RunQuota daemon (`RUNQUOTA_SOCKET`, else the provisioned rendezvous) through `runquota vm hold` (`GOSTI_RUNQUOTA_CMD`, else `runquota` on `PATH`) and waits for the grant; after it, reports the VM's process and vsock CID, and the registration ends when the VM does (a restart in place, such as a guest reboot, is followed to the VM's new process). The host holds the VM's memory while it runs and counts its vCPUs at full shape unless the guest's RunQuota daemon links over vsock. |
| `--libvirt-register-host-runquota` | bool | `false` | With `run --ephemeral --backend libvirt`: the domain gets a virtio vsock device (libvirt assigns the CID), and before its first start its shape (`--cpus` vCPUs, `--memory-mb` plus the memory QEMU itself needs) is registered with the host RunQuota daemon (`RUNQUOTA_SOCKET`, else the provisioned rendezvous) through `runquota vm hold` (`GOSTI_RUNQUOTA_CMD`, else `runquota` on `PATH`); the create waits for the grant. After the start the QEMU process and the vsock CID are reported, and the registration ends when the VM does. The group is this process's `RUNQUOTA_SESSION`. Only on the local `qemu:///session`: a lease books this host's memory and CPUs, so a VM elsewhere is not registered here. The VM is charged, not held to the lease's limits (its QEMU runs in the session daemon's cgroup). Not admitted by `gosti serve`. |
| `--incus-profile <name>` | repeatable string | empty | Forwards existing administrator-created Incus profiles in the supplied order. Empty retains Incus's automatic `default` profile. An explicit list replaces it: include `--incus-profile default` first to retain its root disk and NIC before an overlay profile. |

Profiles are applied at instance creation, before the first guest process.
Their ordering and default behavior follow [Incus's profile contract](https://linuxcontainers.org/incus/docs/main/profiles/).
This option selects existing host policy; it creates no profile or mount and
must never be derived from guest user-data or workflow input. A profile failure
cleans up the half-created instance rather than returning a degraded runner.

The caller is part of the trusted host control plane. Locally it already needs
the Incus administrative socket; remotely it must possess the overlay-only
`gosti serve` bearer token. Serve admits only the argv its clients send, and
only the `--incus-profile` names on the daemon's `--allow-incus-profile` list
(default: `default`).
Never expose that token to guests or workflows, and never derive these flags
from user-data. Device attachment/access failure deletes the half-created
ephemeral container rather than returning a degraded runner.

## 3. GARM Incus provider options

These options shape the per-job Incus container that the GARM Gosti
provider launches. They are the run-time complement to the recipe seams above:
the recipe bakes a capability into the image, the provider grants the matching
privilege to the container.

:::note
Where these are defined. These options are the NixOS `services.garm`
provider surface, defined in the shared `metacraft-labs/devops-modules` GARM
module (`modules/garm/default.nix`), and set by the deployment that runs the
runner pools. They are documented here because they
are the run-time half of Gosti's runner-image feature contract — the two
only work as a pair. Set them in the consumer's NixOS config, not in
Gosti. All are ignored by non-incus providers.
:::

### Capability options (the recipe pairings)

| Option | Type | Default | Effect + security posture |
| --- | --- | --- | --- |
| `incusSecurityNesting` | bool | `false` | Enables `security.nesting = true` + `security.syscalls.intercept.mknod` + `.setxattr` on each container before start, so an in-guest Docker/Podman daemon can run on the fuse-overlayfs driver. Requires the image to ship Docker (`GOSTI_RUNNER_DOCKER=1`). The daemon is unprivileged; the intercepts are what let an unprivileged nested container build overlay image layers. |
| `incusNestedKvm` | bool | `false` | Exposes host `/dev/kvm` into the container (`incus config device add <c> kvm unix-char source=/dev/kvm mode=0666`) and ensures `security.nesting=true`, so an in-guest `qemu-system-* -enable-kvm` gets hardware-accelerated nested virt. Requires the host to expose `/dev/kvm` with nested virt enabled and the image to ship qemu/kvm (`GOSTI_RUNNER_KVM=1`). The permissive device mode is confined to the dedicated ephemeral one-job guest. |
| `incusGpuPassthrough` | bool | `false` | Attaches an NVIDIA GPU to each container (`incus config device add <c> gpu gpu` + `nvidia.runtime=true`). Requires `hardware.nvidia-container-toolkit.enable = true` on the host. Backs a GPU runner class. |

### Shared-store options

A provider with `backend = "remote"` and `remote.targetBackend = "incus"` sets
the same three as `remote.incusShareHostNixStore`, `remote.incusReprobuildStore`
and `remote.incusReprobuildStoreGuestPath`. It forwards them to the serving
host's `gosti run --ephemeral --backend incus` as
`--incus-share-host-nix-store`, `--incus-reprobuild-store` and
`--incus-reprobuild-store-guest-path` (section 2), so the host paths are that
host's, not the controller's.

| Option | Type | Default | Effect + security posture |
| --- | --- | --- | --- |
| `incusShareHostNixStore` | bool | `false` | Mounts the host `/nix/store` read-only into each container plus the nix-daemon socket dir, so guest builds go through the host daemon (`NIX_REMOTE=daemon`) — a build-once/cache-hit-everywhere farm. Safe by design: incus's idmap makes the guest an untrusted nix client (`Trusted: 0`), so it can add content-addressed paths but cannot set substituters/trusted-keys or import unsigned NARs as trusted, and cannot poison the cache (a malicious path content-addresses to a different hash). Residual risk is disk-DoS, contained by ephemeral one-job guests + store quotas. |
| `incusReprobuildStore` | path (host) | `""` | HOST path of the reprobuild BLAKE3 content-addressed store, mounted read-write into each container. Writes are self-verifying (a tampered blob hashes to a different digest, so an existing entry cannot be corrupted); a job resolves prebuilt artifacts locally with no HTTP round-trip. Empty ⇒ no share. |
| `incusReprobuildStoreGuestPath` | path (guest) | `""` | In-guest mount point for `incusReprobuildStore`. Empty ⇒ mirrors the host path. Only consulted when `incusReprobuildStore` is set. |

### Networking options

`incusbr0` DHCP does not lease on the reference host, so the provider injects a
static IPv4 per container via cloud-init. These options describe that pool.

| Option | Type | Default | Effect |
| --- | --- | --- | --- |
| `incusPath` | path | `${pkgs.incus}/bin/incus` | Path to the `incus` client the provider shells to. |
| `incusBridge` | string | `incusbr0` | Managed bridge the containers attach to; also the interface trusted for the GARM callback/metadata port when `openIncusBridgeFirewall` is set. |
| `incusIPv4CIDR` | string `a.b.c.d/nn` | `""` | Bridge subnet. Required when backend = incus. |
| `incusIPv4Gateway` | string (IPv4) | `""` | Default route for containers (the bridge host IP) and the host IP the guest reaches GARM's metadata/callback on. Required when backend = incus. |
| `incusIPv4RangeStart` | string (IPv4) | `""` → provider uses `.200` | Lower bound (inclusive) of the static-IPv4 pool. |
| `incusIPv4RangeEnd` | string (IPv4) | `""` → provider uses `.250` | Upper bound (inclusive) of the static-IPv4 pool. |
| `incusNameservers` | list of string | `["1.1.1.1" "8.8.8.8"]` | Resolvers written into each container's netplan. |

Related provider options that are not incus-specific but commonly set alongside:
`sourceImage` (the golden alias per pool), `guestMetadataURL` / `guestCallbackURL`
(provider-local overrides of the GARM URLs rendered into guest bootstrap), and,
for the libvirt backend, `libvirtURI`, `network`, and `poolDir`.


## 4. Other backend / recipe environment variables

Several backends read `GOSTI_*` variables for tool paths, credentials, timeouts,
and image locations. These are operator escape hatches — the constructor
defaults are the supported values (documented in [Driving a VM from code](/guides/driving-a-vm)
and each backend source under `src/gosti/backends/`). Notable ones:

- Incus backend: `GOSTI_INCUS_CMD` (invocation vector).
- Recipe resolution: `GOSTI_RECIPES_DIR` (override where `--recipe <id>` resolves).
- Tart: `GOSTI_TART_CMD` (also honored by `prune`), plus `GOSTI_UTM_SSH_USER` /
  `GOSTI_UTM_SSH_PASSWORD` on the UTM path.
- qemu-windows-arm: a large tunable surface —
  `GOSTI_QEMU_WINDOWS_ARM_{QEMU_CMD,QEMU_IMG_CMD,SSH_CMD,SCP_CMD,SSHPASS_CMD,SWTPM_CMD,SSH_USER,SSH_PORT,SSH_PASSWORD,SSH_TIMEOUT,BOOT_TIMEOUT,PROBE_TIMEOUT,DISK_MODE,EPHEMERAL_PREFIX}`,
  and the firmware pair `GOSTI_QEMU_EFI_CODE` / `GOSTI_QEMU_EFI_VARS`.
- Windows golden recipes: `GOSTI_WIN11_X64_ISO`, `GOSTI_WIN11_ARM_ISO`,
  `GOSTI_OVMF_CODE` / `GOSTI_OVMF_VARS`, `GOSTI_GUEST_PASSWORD`,
  `GOSTI_SYSPREP_TIMEOUT` / `GOSTI_SYSPREP_DRY_RUN`, `GOSTI_DISM_TIMEOUT`, and the
  ARM OpenSSH/virtio fetch overrides (`GOSTI_OPENSSH_ARM64_*`,
  `GOSTI_VIRTIO_NETKVM_ARM64_*`).

Only the `GOSTI_RUNNER_*` recipe seams and the `incus*` provider options in
sections 1–3 are treated as the primary stable consumer contract; the rest are
escape hatches whose supported form is the backend constructor default.
