# Incus backend — implementation notes

Linux host, Linux **system container** guests via the `incus` CLI. This is
the container-based analog of the libvirt backend: ephemeral per-job
containers instead of per-job KVM VMs. Plain containers launch in well under a
second and need no `/dev/kvm`, so the per-job loop (fresh container → run
one job → destroy) is far cheaper than the VM path. An operator may explicitly
attach `/dev/kvm` when a job class needs nested virtualisation.

Source: `src/gosti/backends/incus.nim`.
Gate: `tests/e2e/t_gosti_incus_ephemeral_run.nim`.

## Host prerequisites — reproducible daemon init

The Incus daemon is initialized **declaratively** on the host via NixOS
(`virtualisation.incus`), in the host's NixOS configuration:

```nix
virtualisation.incus = {
  enable = true;
  preseed = {
    networks = [{
      name = "incusbr0";
      type = "bridge";
      config = { "ipv4.address" = "auto"; "ipv4.nat" = "true";
                 "ipv6.address" = "none"; };
    }];
    profiles = [{
      name = "default";
      devices = {
        eth0 = { name = "eth0"; network = "incusbr0"; type = "nic"; };
        root = { path = "/"; pool = "default"; type = "disk"; };
      };
    }];
    storage_pools = [{
      name = "default"; driver = "dir";
      config.source = "/var/lib/incus/storage-pools/default";
    }];
  };
};
```

This creates the `default` (dir) storage pool and the `incusbr0` NAT
network — the equivalent of `incus admin init --minimal`, but captured as
host state that rebuilds reproducibly. (On a non-NixOS host, run
`incus admin init --minimal` once instead.)

### Socket access

The daemon socket `/var/lib/incus/unix.socket` is group `incus-admin`. The
runner/service user must be in that group. On the host this is declared in
the same NixOS config:

```nix
users.users.<user>.extraGroups = [ ... "incus" "incus-admin" ];
```

If a login session pre-dates the group grant (or you are in a sandbox
without the group active), the CLI can be prefixed with `sudo`:

```sh
export GOSTI_INCUS_CMD="sudo -n incus"   # -n: fail fast, never block on a prompt
```

The `IncusBackend` reads `GOSTI_INCUS_CMD` (space-split) as the command
vector; production leaves it unset and uses a plain `incus` (group access).

### Base image (pinned locally)

```sh
incus image copy images:debian/12 local: --alias gosti-base
```

Debian 12 is used (not a minimal NixOS lxc image) because it ships a normal
FHS + `cloud-init`, so `incus exec -- true` and the cloud-init injection
seam both work out of the box. The alias defaults to `gosti-base`
(overridable via `GOSTI_INCUS_BASE` in the gate, or `--base-image` on the
CLI / `spec.baseImage` in code).

### Host round-trip gate (`t_incus_host_ready`)

```sh
incus launch gosti-base t-im0 && incus exec t-im0 -- true && incus delete -f t-im0
```

## CLI command map (one verb per VmBackend method)

| Method                   | incus command                                            |
|--------------------------|----------------------------------------------------------|
| `probeAvailability`      | `incus info`                                             |
| `provisionBaseline`      | `incus image list <alias>` (ensure present)              |
| `provisionEphemeralClone`| default: `incus launch <base> <name> [--ephemeral] [--profile p]`; operator capabilities: `incus init` → config/device → `incus start` |
| `startAndAwaitReady`     | poll `incus exec <name> -- true` until Running + exec-ready |
| `execInGuest`            | `incus exec <name> [--env K=V] [--user U] -- <cmd...>`   |
| `copyToGuest`            | `incus file push [-r] <host> <name><guest>`              |
| `copyFromGuest`          | `incus file pull -r <name><guest> <host>`                |
| `startContainer`         | `incus start <name>`                                      |
| `stopContainer`          | `incus stop --force <name>`                               |
| `stopAndCleanup(delete)` | `incus delete --force <name>`                            |
| `snapshot`               | `incus snapshot create <vm> <name>`                      |
| `restoreSnapshot`        | `incus snapshot restore <vm> <name>`                     |
| `listSnapshots`          | `incus snapshot list <vm> --format csv`                  |
| `removeSnapshot`         | `incus delete <vm>/<snap>`                               |

The CLI exposes non-destructive existing-container operations as
`gosti instance {wait,exec,copy-to,copy-from,start,stop} --backend incus`.
They use these backend methods rather than shell-specific Incus command
composition in consumers.

## Ephemeral per-job lifecycle

`provisionEphemeralClone(EphemeralIncusSpec)` launches a FRESH container
from the base image. The returned `VmHandle` is tagged `ephemeral=true`;
`stopAndCleanup(deleteVm=true)` runs `incus delete --force`, which stops the
container and removes its per-container storage volume in one shot — no
residual container and no residual `container/<name>` volume on the pool.
The base image is never touched, so consecutive runs are independent (a
marker file written into run 1's guest is absent in run 2's fresh
container).

### cloud-init injection seam (for GARM JIT)

`EphemeralIncusSpec.userData` (or the CLI `--user-data <file>`) is injected
via `incus config set <name> cloud-init.user-data <...>` before the
container is considered ready. This is the GARM JIT bootstrap seam — the
Incus analog of the libvirt config-drive ISO, but simpler (a config key).
`spec.config` carries any additional raw `incus config set` keys.

### Operator-controlled nested capabilities

The stable CLI exposes two fixed booleans for an authenticated fleet controller:

- `--incus-security-nesting` sets `security.nesting=true` plus the mknod and
  setxattr syscall intercepts used by unprivileged nested Docker/Podman.
- `--incus-nested-kvm` implies `security.nesting=true`, attaches exactly one
  `kvm` unix-character device from host `/dev/kvm` to guest `/dev/kvm` with
  mode `0666`, verifies that exact mode, and opens the device read/write before
  returning the runner.

Both flags are accepted only by `run --ephemeral --backend incus`. Capability
runs use `incus init`, apply cloud-init/config and the fixed capability policy
while the container is stopped, then `incus start`; no guest process runs before
the policy is attached. If device attachment or access convergence fails, the
half-created container is force-deleted. With both flags absent, the original
`incus launch` command sequence is unchanged.

### Operator-controlled shared build stores (PM2 / PM3)

- `--incus-share-host-nix-store` attaches host `/nix/store` read-only
  (device `nixstore`) and `/nix/var/nix/daemon-socket` (device `nixdaemon`)
  before the first start. After the start, and before the runner bootstrap is
  delivered, it writes `/usr/local/bin/nix*` wrappers (`exec <host nix bin
  dir>/<tool>` with `NIX_REMOTE=daemon`) and runs `nix --version` through
  them. The host client is `/run/current-system/sw/bin/nix` resolved into
  `/nix/store`; a client that resolves elsewhere fails the create before
  anything is made. The wrapper set and body are the ones nixos-modules'
  local Incus provider writes (`shared_nix_client.sh`).
- `--incus-reprobuild-store <dir>` attaches that host directory read-write
  (device `reprostore`) at `--incus-reprobuild-store-guest-path` (default:
  the same path).

Both take the same stopped `init -> device -> start` path as the capability
flags above, and a failure in any step force-deletes the container.

### The host RunQuota daemon in the container

`--incus-share-host-runquota` (`EphemeralIncusSpec.shareHostRunQuota`) makes
the container's builds lease CPU and memory from the host's RunQuota daemon,
instead of running unbounded or under a daemon of their own. After the first
start (a guest init that mounts a fresh `/run` would otherwise hide the
listener) and before the create returns, gosti:

1. looks up the guest's `runquota` group and `runquota` account
   (`getent group runquota`, `getent passwd runquota`, run in the guest; in a
   guest with no `getent`, by reading `/etc/group` and `/etc/passwd`);
2. creates `/run/runquota` in the guest: root-owned, mode `0700` in a guest
   with neither; owned by the `runquota` account and group, mode `0750`, in
   a guest with both;
3. adds the `proxy` device `runquota`: `connect=unix:<host endpoint>`
   `listen=unix:/run/runquota/runquotad.sock` `bind=container`
   `uid=<owner> gid=<group> mode=<mode>` `security.uid=<gosti's euid>`
   `security.gid=<gid>`, where the guest socket is `uid=0 gid=0 mode=0600`
   in a guest with neither and the `runquota` account and group with
   `mode=0660` in a guest with both;
4. proves `/run/runquota/runquotad.sock` is a socket in the guest, and that
   it and the directory have the owners and modes of steps 2 and 3.

The host endpoint is `RUNQUOTA_SOCKET` of the gosti process when set, else
`/run/runquota/runquotad.sock`. A proxy device rather than a bind mount,
because a provisioned rendezvous is `0750 runquota:runquota` and the guest's
host-mapped uids are in no host group, so a mounted socket is one they cannot
connect to. The device's forwarder runs on the host with exactly
`security.uid`/`security.gid` and no supplementary groups: the uid is gosti's
own (not caller-selectable), and the gid is the rendezvous directory's group
when gosti's user is a member of it, else gosti's gid. So the forwarder reaches
the daemon exactly when gosti's user could, and the daemon attributes every
build in the container to that user.

`--incus-runquota-session <group>` (`runquotaSession`) names the RunQuota
session group the container's builds join; empty takes gosti's own
`RUNQUOTA_SESSION`. It is written to `environment.RUNQUOTA_SESSION` before the
first start, so it reaches the guest's init and every `incus exec`, but not a
systemd service in the guest, which must set it itself. The group is only
ranked within its owner's share, so naming one grants nothing.

`--incus-runquota-host-socket <path>` (`runquotaHostSocket`) names the host
socket the device connects to instead of the endpoint: the endpoint itself or
a class socket beside it (`class-<class>.sock` in the endpoint's directory,
such as `/run/runquota/class-ci.sock`), checked verbatim. On a class socket
RunQuota puts every session in that class, so a container's builds run in
the host's reservation for it with no configuration in the guest, whose
socket stays `/run/runquota/runquotad.sock`. The forwarder holds one gid,
the rendezvous directory's group, so the class socket must admit gosti's uid
with that gid: owned by gosti's user, or in the rendezvous group with mode
`0660`, or `0666`. A class socket whose group is another group refuses the
forwarder even when gosti's user is a member of that group.

The create refuses the host socket, whether named with this option or the
endpoint by default, when its directory could hold an entry somebody else put
there: a directory that is a
symlink, is not owned by root, the RunQuota daemon's account or gosti's
user, or is group- or world-writable; and a symlink or any non-socket at
the socket's path (RunQuota's own rendezvous trust rule). A socket that does
not exist yet is accepted, since its daemon may start later, but the create
prints a warning naming it: until then builds in the container run unleased.
Required settings, the session group among them, reach incus as
`incus config set -- <name> <key>=<value>`, so a value that starts with `-`
or contains `=` is still read as the value.

Who may connect inside the guest follows the rule a RunQuota client applies
to the rendezvous before it connects, which depends on the guest's accounts:

- **Neither a `runquota` group nor a `runquota` account** (the default for a
  stock image): the client expects an owner-only rendezvous, so the
  directory is root's `0700` and the socket root's `0600`. Only guest root
  can lease.
- **Both**: the client expects the shared rendezvous, a directory of exactly
  `0750` in group `runquota`, owned by the `runquota` account. gosti creates
  it so, with the socket `runquota:runquota` `0660`, and every member of the
  group can lease. This is how a CI image lets its unprivileged job user
  (`runner`) lease: it carries a `runquota` system group with that user in
  it and a `runquota` system account (no home, no login shell), as the
  `linux-x64-runner` and `linux-nixos-runner` recipes in `guest-recipes/`
  do. The ids are looked up in each guest, so the image and the host need
  not agree on them.
- **Only one of the two**: the create fails. With the group but no account,
  each client expects the directory to be owned by itself, so root and
  `runner` would each refuse what the other accepts; with the account but no
  group, every client expects an owner-only directory that only the account
  could enter.

A lookup whose answer cannot be read (`getent` failing other than with "no
such entry", an account file that cannot be read, a malformed or duplicated
entry, an id that is not a plain decimal) also fails the create, rather than
being taken for "absent". A guest with no `getent` at all is not such a
case: its account files are read instead, so a minimal image keeps working.
Either way the host side is the same: every connection, whoever made it in
the guest, reaches the host daemon as the forwarder, the container's owner.

After the device is added, gosti reads the directory's and the socket's
owner, group and mode back from the guest (`stat`) and fails the create,
naming the expected and the actual values, if either differs from the
layout it created.

Two limits of the lookup:

- glibc's `getent` also exits 2 ("no such entry") when a directory service
  backend such as LDAP or sssd cannot be reached. A guest whose `runquota`
  group and account exist only in a directory service can therefore be
  read as having neither and get the root-only layout, which its clients
  refuse once the service answers. Keep both in the image's local files, as
  the runner recipes do.
- A guest's `RUNQUOTA_ENDPOINT_GROUP` and `RUNQUOTA_ENDPOINT_OWNER_UID`,
  which change the group and owner its clients expect, are not consulted:
  gosti always lays out the default `runquota` group and account.

A guest that already serves `/run/runquota/runquotad.sock` fails the create,
and any failed step force-deletes the container. `gosti serve` admits
`--incus-share-host-runquota`, `--incus-runquota-session` and
`--incus-runquota-host-socket` (see the serve notes for the rules it
applies, including the `--allow-runquota-class` list a class socket must be
on), but not the VM flags below.

### A VM registered with the host RunQuota daemon

`--incus-vm` (`EphemeralIncusSpec.virtualMachine`) creates an Incus virtual
machine (`incus init --vm`) instead of a container. A VM is not a process
tree on the host: its memory is the host's from the moment it boots, and its
vCPUs compete with the host's builds. `--incus-register-host-runquota`
(`registerWithHostRunQuota`, VM only) holds the VM's shape on the host's
RunQuota daemon for the VM's whole life, through a holder process,
`runquota vm hold` (`runquotaCommand`, else `GOSTI_RUNQUOTA_CMD`, else
`runquota` on `PATH`; the daemon is `RUNQUOTA_SOCKET` of the gosti process
when set, else the provisioned rendezvous):

1. before the first start, the holder registers the shape -- `limits.cpu`
   vCPUs and `limits.memory`, both required (`--cpus`, `--memory-mb`) -- in
   the session group `--incus-runquota-session` names (default: gosti's own
   `RUNQUOTA_SESSION`), and the create waits until the host grants it
   (`runquotaWaitSec`, default 600 s); a refusal or a timeout removes the
   instance before it ever ran;
2. after the start, gosti reads the VM's QEMU process (`incus query
   /1.0/instances/<name>/state`) and its vsock CID (`volatile.vsock_id`,
   assigned at start) and hands both to the holder, which reports them to the
   daemon;
3. the holder then waits on the VM process and releases the registration
   when it exits; teardown (deleting or stopping the VM) is what ends it, and
   gosti reaps the holder.

The host daemon holds the VM's memory for as long as the registration lives
and counts its vCPUs at their full count, unless a RunQuota daemon in the
guest links to the host daemon over vsock (`runquotad --link-host
vsock:PORT` in the guest, `--vm-link-vsock-port PORT` on the host): then the
VM is charged what the guest's own leases hold, so host builds use the vCPUs
an idle VM leaves free and give them back when the guest gets busy. Setting
up the guest daemon is the guest image's job. If the holder dies, the daemon
keeps the reservation exactly as long as the VM process lives; nothing stops
the VM. An Incus VM restarted in place (a guest reboot, `incus restart`)
runs on in a new QEMU process: gosti gives the holder a probe (`incus list
^<name>$ -c sp`), and when the watched process exits the holder asks it,
for up to 120 s, for the VM's next process, reports that one to the daemon
and keeps holding; it releases once the VM no longer exists or the grace
runs out (so a VM stopped and kept is held for 120 s more). A holder that
was lost does not follow a restart: the daemon then releases the
registration when the first process exits. The flags are not on the
`gosti serve` exec policy.

These are **controller/operator privileges**, not workflow inputs. A local CLI
caller already has access to the Incus administrative socket. A remote caller
must possess the `gosti serve` bearer token and reach its overlay-only
endpoint; that token already authorizes the full worker CLI, so it must be held
only by the fleet controller/operator and never exposed to a guest, workflow,
or user-data template. The capability flags and `--incus-share-host-nix-store`
do not accept a host path, device type, mode, or arbitrary Incus key; the one
host path, `--incus-reprobuild-store`, must be on the serve daemon's
`--allow-incus-reprobuild-store` list when it arrives over `gosti serve`. `user-data` remains guest content and cannot select
host privileges.

## Linux runner image + cloud-init JIT injection

The Linux/container analog of the Windows golden. It consists of:

- **Runner image `gosti-linux-runner`** — built by
  `guest-recipes/linux-x64-runner/build-runner-image.sh`. A Debian *cloud*
  container image (`im2-debian-cloud` = `images:debian/12/cloud`, which
  ships cloud-init) with the GitHub Actions runner staged under
  `/opt/actions-runner`, an unprivileged `runner` user (passwordless sudo;
  the runner refuses to run as root), and the .NET runtime deps
  (`libicu72/libssl3/zlib1g/libkrb5-3` — already in the cloud base, so no
  apt is needed). Build (idempotent; a per-alias `gosti-bld-<alias>` throwaway
  container + the `gosti-linux-runner` alias only — override the build container
  with `GOSTI_BUILD_CONTAINER`):

  ```sh
  export GOSTI_INCUS_CMD="sudo -n incus"
  guest-recipes/linux-x64-runner/build-runner-image.sh
  ```

  The runner tarball is downloaded **on the host** and `incus file push`ed
  in — see the networking caveat below.

- **Cloud-init JIT injection** — the gate injects a GARM-derived Linux
  bootstrap (`tests/e2e/linux-jit/user_data.sh.tmpl`, derived from
  garm-provider-common's `CloudConfigTemplate` UseJITConfig path) as
  `cloud-init.user-data` through the seam above. On first boot
  cloud-init runs it autonomously: it pulls the JIT config from the mock
  GARM metadata endpoint (JWT-authorized; no-JWT → 401) and launches the
  runner via `run.sh --jitconfig <blob>`.

- **Mock GARM metadata + Actions endpoint** —
  `tests/e2e/linux-jit/mock_garm.py`, stdlib-only (HS256 verified with
  `hmac`, RSA/JIT material pre-generated on the host by `gen_jitconfig.py`
  and served static) so it runs inside a plain cloud container. It serves
  the JWT-authorized `/credentials/*` + `/system/*` routes and a minimal
  Azure-DevOps Actions surface (connectiondata with the DistributedTask
  location GUIDs, oauth/token, session-create, message long-poll).

- **Gate `t_incus_linux_jit_boot`** (`tests/e2e/`, driver
  `tests/e2e/linux-jit/run-linux-jit-gate.sh`) — launches a container from
  `gosti-linux-runner` with the injected bootstrap and asserts: cloud-init
  ran it autonomously; the JIT pull was JWT-authorized (no-JWT → 401);
  `run.sh --jitconfig` launched `Runner.Listener`, which connected to the
  mock, **POSTed a real runner session (SESSION-CREATED)** and reached
  **"Listening for Jobs"**; then both containers tear down with no residue.
  Uses only `im2-*` names.

  ```sh
  export GOSTI_INCUS_CMD="sudo -n incus"
  nim r --hints:off tests/e2e/t_incus_linux_jit_boot.nim
  ```

### Networking caveat (this host)

On `solunska-server` the host firewall (`nixos-fw`, default-drop input)
does **not** trust `incusbr0`, and Docker's `FORWARD` policy is DROP. So a
container has **no external egress** and **cannot reach a service bound on
the host** (and DHCPv4 does not lease — only IPv6 SLAAC comes up). Two
consequences the runner-image tooling works around:

- **Image build** downloads the runner tarball on the host and pushes it in
  (no in-guest `curl`/`apt`).
- **The gate** runs the mock in a **sibling container** (`im2-mock`) — two
  containers on `incusbr0` talk L2, bypassing the host firewall — and gives
  both containers a **static IPv4** via injected `cloud-init.network-config`
  (the runner) / `incus exec ip addr add` (the mock). In a normal host with
  a trusted bridge + working DHCP the mock could run on the host and DHCP
  would suffice; the static-IP + sibling-container shape is purely to
  sidestep this host's firewall.

## Gotchas

- `incus exec -- true` can fail transiently for a second or two after
  `incus launch` while the container init comes up; `startAndAwaitReady`
  polls for it. A raw NixOS lxc image may lack `true` on the default exec
  PATH — Debian does not have this problem.
- `incus list` lists ALL containers on the host. The gate asserts only on
  its OWN job names (`gosti-incus-*`) and never touches unrelated production
  containers (e.g. `k3s-*`, `nomad-*`).
- `incus file push`/`pull` as root make host-side files root-owned; that is
  expected when the backend runs under `sudo incus`.
