# libvirt + QEMU/KVM backend (Linux host)

The libvirt backend lets a Linux host manage Windows or Linux guests
through the same `VmBackend` contract every other backend implements. Its
reference deployment is a single libvirt-managed Win11 24H2 Pro guest
running a self-hosted GitHub Actions runner (`windows-runner-001` in the
examples below).

The implementation lives at
[`src/gosti/backends/libvirt.nim`](../../src/gosti/backends/libvirt.nim);
the consumer-facing recipe at
[`guest-recipes/windows-x64-base/`](../../guest-recipes/windows-x64-base/).

## What the backend implements

| Surface | Status | Notes |
|---|---|---|
| `probeAvailability` | implemented | Returns true when `virsh --version` AND `virsh list` against `qemu:///system` both succeed. |
| `provisionBaseline` (ISO + autounattend) | implemented | Shells out to `virt-install` with q35/UEFI/SMM + virtio-blk + virtio-net + virtio-win driver injection. Idempotent when the domain already exists. |
| `provisionBaseline` (`.qcow2` import) | implemented | A `.qcow2` `sourceImage` is imported as a CoW overlay (`qemu-img create -b`) instead of running Windows Setup. Needs `virt-install` on `PATH`. |
| `revertToBaseline` | implemented (long-lived domain only) | Starts the named domain, polls `virsh domifaddr` for an IP, returns a `VmHandle`. Does NOT itself do per-gate snapshot revert; `restoreSnapshot` is the primitive for that. |
| `startAndAwaitReady` | implemented | Polls SSH `hostname` until the guest accepts logins. |
| `execInGuest` | implemented | SSH via Windows OpenSSH; argv quoted for cmd.exe; env propagated via `set KEY=VAL && ...`. |
| `copyToGuest` / `copyFromGuest` | implemented | scp with `sshpass -e` (password never on argv). |
| `bootFromMedia` (qcow2/ISO) | implemented | Transient `virt-install --import` (qcow2) or `--cdrom` (ISO); domain name must start with `repro-test-boot-libvirt-` for the safety sweep. |
| `stopAndCleanup` | implemented | ACPI `virsh shutdown` then fall back to `destroy`; optional `undefine --remove-all-storage`. Never raises (finally-safe). |
| `snapshot` / `snapshotRunning` / `restoreSnapshot` / `listSnapshots` / `removeSnapshot` | implemented | EXTERNAL `virsh snapshot-create-as` (`--live` + an external memspec for the hot form) and `snapshot-revert --running`. See [`per-backend-notes/libvirt-snapshot-benchmarks.md`](per-backend-notes/libvirt-snapshot-benchmarks.md) for why external rather than internal, and for what is measured vs not. |
| `captureSerial` / `expectLine` | implemented (Linux host) | Poll the file-backed serial log the domain is created with. Available for ephemeral clones and `bootFromMedia` guests, not for long-lived baseline domains. |
| `serialSend` | not implemented | Raises: a file-backed serial log cannot carry input. |
| `installArgvTraceShim` | not implemented | Raises `BackendUnavailableError`. |
| `exportBaseline` / `importBaseline` | not implemented | Raise `BackendUnavailableError`; this backend implements the in-place snapshot/restore surface only. |
| GPU / SR-IOV / USB passthrough | not implemented | No device-passthrough wiring exists in the backend. |

Every unimplemented method raises `BackendUnavailableError` with a
message naming what is missing, so callers discover the gap loudly
instead of seeing a silent no-op.

## The reference flow

The narrow, load-bearing use case is:

1. An operator runs `gosti provision` on a Linux host with KVM +
   libvirtd.
2. The harness invokes `virt-install` against the Win11 ISO + the
   autounattend ISO + the virtio-win driver ISO and waits for the
   guest to finish installing.
3. The autounattend's FirstLogonCommands install OpenSSH, the
   virtio-win guest tools, and stage + run the operator-supplied
   first-boot.ps1 (which installs the GitHub Actions runner agent,
   registers with the org, and starts the service).
4. The harness marks the domain `virsh autostart` so the runner
   survives a host reboot.
5. `gosti run --backend libvirt --baseline windows-runner-001 --
   <cmd>` against the running domain executes `<cmd>` over SSH and
   harvests output the same way every other backend does.

Steps 1-4 are what `LibvirtBackend.provisionBaseline` does; step 5
is `revertToBaseline + execInGuest + copyFromGuest`.

## Operator command examples

### Provision the windows-runner-001 baseline

```bash
# On any host with libvirtd + KVM:
gosti provision \
    --backend libvirt \
    --recipe windows-x64-base \
    --name windows-runner-001 \
    --vcpu 4 --memory-gb 8 --disk-gb 80 \
    --network-bridge virbr0 \
    --first-boot-script ./bootstrap-windows-runner-001.ps1
```

Wall-clock: 25-50 minutes on first run (mostly Win11 Setup).

Before it launches `virt-install`, `provisionBaseline` validates that the
Windows install ISO carries a UEFI (EFI) El Torito boot record
(`LibvirtBackend.validateWindowsIsoBootable`, via `xorriso`). A BIOS-only
ISO can't boot the UEFI q35 domain — OVMF drops to the UEFI shell and
`--wait` would stall ~90 minutes — so the CLI fails fast with guidance to
supply a UEFI-bootable Win11 ISO. This protects the one-command flow above
even when the operator skipped the recipe's `fetch-iso.sh` prep (which runs
the identical check). Missing `xorriso` ⇒ the check is skipped with a
warning, never a hard failure.

When the host's storage lives outside the default libvirt image pool
(`/var/lib/libvirt/images`) — e.g. a large ZFS pool mounted at
`/storage` — add `--image-pool-dir /storage/libvirt`; the domain's
qcow2 then lands at `/storage/libvirt/<name>.qcow2` instead. Omit it to
keep the default byte-for-byte. This threads through
`BaselineSpec.imagePoolDir` into `LibvirtBackend.imagePoolDir` and is
honoured by both the ISO-install and the `.qcow2`-import provision
paths.

The flags `--recipe`, `--name`, `--vcpu`, `--memory-gb`,
`--network-bridge`, and `--first-boot-script` are the canonical
libvirt surface — `parseCliOpts` resolves them at parse time
(see `src/gosti/cli.nim`) and threads them through into
`BaselineSpec.recipeDir / firstBootScript / networkBridge`. The
`LibvirtBackend.provisionBaseline` method then invokes the recipe's
`build-autounattend-iso.sh --first-boot-script <path>` before
`virt-install`, so a single invocation produces the per-VM
autounattend ISO and starts the install in one step.

Flag aliases: `--vcpu` ≡ `--cpus`, `--memory-gb` ≡ `--memory-mb` (× 1024),
`--name` ≡ `--baseline` (must agree if both are passed).

### Run a one-shot command in the guest

```bash
gosti run \
    --backend libvirt \
    --baseline windows-runner-001 \
    --output-dir /tmp/gosti-run-$(date +%s) \
    -- powershell.exe -NoProfile -Command "Get-Service actions.runner.*"
```

### Probe what's available on this host

```bash
gosti probe
# Expected on a libvirt host:
#   {"id":"libvirt","available":true,"host":"linux", ...}
```

### Manual virsh — same operations as the harness

```bash
virsh --connect qemu:///system list --all
virsh --connect qemu:///system domifaddr windows-runner-001
virsh --connect qemu:///system shutdown windows-runner-001
```

## Known issues and rough edges

1. **`virsh domifaddr` against the DHCP lease table can race with the
   guest's first DHCP lease renewal.** The harness retries for
   `sshReadyTimeoutSec` (default 300s) which is plenty for a normal
   boot, but if the lease times out exactly during the poll window
   you'll see a transient "no IP" error. Re-running the gate is
   safe.
2. **The virtio-win driver path baked into autounattend.xml assumes
   the operator did not reorder the sata CD attach order.** The
   recipe attaches Win11 ISO -> virtio-win.iso -> autounattend.iso,
   which gives `D:` to virtio-win under WindowsPE. Changing the
   bus/order in `buildVirtInstallArgs` requires updating
   `<DriverPaths>` in `autounattend.xml` to match.
3. **No serial capture on long-lived baseline domains.** Operators
   debugging a stuck install must use `virt-viewer` / VNC on
   `127.0.0.1:5900` (or whatever `--graphics vnc,listen=...` opened).
4. **`installArgvTraceShim` raises immediately**, so argv-trace gates
   cannot run against the libvirt backend; use `HyperVBackend` on a
   Windows host for those.

## Related files

- [`src/gosti/backends/libvirt.nim`](../../src/gosti/backends/libvirt.nim) — the backend implementation.
- [`tests/integration/t_libvirt_backend.nim`](../../tests/integration/t_libvirt_backend.nim) — no-live-virsh smoke test.
- [`guest-recipes/windows-x64-base/`](../../guest-recipes/windows-x64-base/) — the autounattend + helper scripts that produce the Win11 x64 baseline.

## Registering a VM with the host RunQuota daemon

`EphemeralCloneSpec.registerWithHostRunQuota` (CLI:
`--libvirt-register-host-runquota`) accounts a libvirt VM on the host's
RunQuota daemon for its whole life, as an Incus VM is (see
`src/gosti/runquota_vm.nim`):

- Only on the local `qemu:///session` (or `qemu+unix:///session`). A RunQuota
  lease books memory and CPUs on THIS host, so a VM on another host (a remote
  connection) must not be charged here; `qemu:///system`, the default, is
  refused too. The refusal comes before anything is defined.
- The domain gets a virtio vsock device. Its CID is `vsockCid`, or one libvirt
  assigns when that is 0 (a guest RunQuota daemon links from it). A CID that
  another VM of the host holds makes the kernel refuse the start.
- After `virsh define` and before the first `virsh start`, a holder
  (`runquota vm hold`) registers the shape and the create waits for the grant:
  `cpus` vCPUs, and `memoryMB` plus `LibvirtQemuOverheadMiB`, the memory QEMU
  itself holds beyond the guest's RAM. A refusal starts nothing and undefines
  the domain.
- After the start, the provider reads the QEMU pid from libvirt's pid file
  (`qemuPidFile`: `$XDG_RUNTIME_DIR/libvirt/qemu/run/<name>.pid`) and the CID
  from the live XML, and hands both to the holder, which then waits on that
  process. The pid is checked first (`qemuProcessProblem`): the process runs,
  its command name is a QEMU's, and it started no earlier than the start was
  asked for, so a stale pid file, or a pid the kernel has given to another
  process, fails the start instead of being registered.
- The holder's restart probe (`LibvirtVmProcessProbeScript`) prints the QEMU
  pid while the domain runs, `0` while it is defined but stopped, and nothing
  once it is undefined. The holder also asks it when the provider ends before
  reporting the VM (its stdin closes early): a VM that already runs stays
  counted until it is gone.
- Teardown (`cleanupAcquiredDomain`) reaps the holder AFTER the undefine: while
  the domain is defined the probe says it may start again, and the holder
  keeps the registration through its restart grace. A holder that fails or
  does not exit in time is reported on stderr, never signalled by the
  teardown. A domain the
  teardown KEEPS (stopped, not removed) is not reaped: its holder follows a
  restart in place, or releases when its grace ends. A failed start ends a
  holder that never saw the VM's process, which releases: its stdin is
  closed, and it is sent SIGTERM if it has not ended 10 s later. ONLY once
  the cleanup removed the domain: after a refused cleanup the VM may still
  run, so the holder is left to its probe, which holds the VM while it
  runs, and the VM's later deletion reaps it.
- The restart probe answers the QEMU pid while the domain has a QEMU
  process (running, paused, shutting down or suspended to memory), and
  fails, so the holder asks again, when it cannot read the pid file then.

What the registration does NOT do: the VM is CHARGED, but not HELD to the
lease's limits. QEMU is started by the user's session daemon (`virtqemud`) and
runs in that daemon's cgroup, not in a cgroup of the lease: the host's
accounting books the VM's memory and CPUs, but nothing caps what its QEMU
uses beyond them. Moving QEMU into a lease's cgroup would move a process that
libvirt owns; it is not done.

### QEMU's own memory

A registered VM is charged its RAM plus `LibvirtQemuOverheadMiB` (128 MiB),
the memory its QEMU process holds beyond the RAM.

- MEASURED (`LibvirtQemuOverheadMeasuredMiB`, 58 MiB): QEMU's peak resident
  set (VmHWM) minus the guest's RAM, with the RAM allocated at the start
  (`<memoryBacking><allocation mode='immediate'/>`). 58 MiB at 512 MiB of
  RAM, 55 MiB at 1024 MiB: it does not grow with the RAM. One guest shape:
  2 vCPUs, a virtio vsock device, a qcow2 overlay, user-mode networking.
  The end-to-end test fails when a measurement exceeds the charge.
- THE GUEST BOOTED NO OS. So no device did any I/O: the block layer's qcow2
  caches and bounce buffers, and the network's and the vsock device's
  queues, stayed unused. A running guest makes QEMU hold more.
- THE MARGIN: the measured 58 MiB rounded up to 64, plus 64 MiB for that
  unseen I/O. The second 64 MiB is chosen, not measured. Other devices,
  more vCPUs, more disks, or a guest that does heavy I/O can need more. Measure again
  with a booted guest before relying on it for such shapes.

`gosti serve` does not admit the flag: the holder is a process on the daemon
host. The end-to-end test `tests/e2e/t_libvirt_vm_runquota_register.nim` runs
only against `qemu:///session`, with the session daemon started OUTSIDE the
test's cgroup (the test fails if it runs inside), and prints where the daemon
and each QEMU run.
