---
title: CLI reference
section: reference
order: 1
slug: cli-reference
---
# CLI reference

The `gosti` binary is built by `just build` to `build/bin/gosti` and
installed by the Nix package to `$out/bin/gosti`. Run `gosti --help`
for the built-in usage text. This page documents every subcommand and flag as
verified against `src/gosti/cli.nim`.

```
gosti <subcommand> [flags] [-- <command args>]
```

Process exit codes double as the verdict for `run`: `0` PASS, `1` FAIL, `2`
ERROR / usage error, `130` INCOMPLETE (interrupted).

## Subcommands

| Subcommand | Purpose |
| --- | --- |
| `provision` | Ensure a baseline image exists (idempotent). |
| `boot` | Boot ISO/QCOW2/VHDX media in a transient VM. |
| `install` | Install ISO media into a caller-owned disk and preserve it after a verified shutdown. |
| `run` | One-shot revert + exec + harvest + cleanup (the gate runner). |
| `run --ephemeral` | libvirt/incus: launch one per-job clone, probe, destroy (no residue). |
| `ephemeral-destroy` | libvirt/incus: reclaim an instance left by `run --ephemeral --keep`. |
| `ephemeral-list` | List the per-job instances `run --ephemeral --keep` left on `--backend`, as one JSON line. |
| `ephemeral-label` | Record `--label k=v` attribution for a kept instance; removed by `ephemeral-destroy`. |
| `instance start\|ssh\|exec\|status\|logs\|stop\|destroy\|screenshot NAME --state-dir ROOT` | [Durable installed Linux/libvirt VM lifecycle](/guides/durable-media). |
| `instance wait\|exec\|copy-to\|copy-from\|start\|stop --backend incus NAME` | Operate on an existing Incus system container through typed backend methods. |
| `probe` | Print available backends as JSON (capability detection). |
| `manifest` | Print this host's capability manifest as JSON; with `--remote <addr>`, fetch a remote daemon's signed identity and manifest. |
| `backends` | Tabular listing of every known backend (`*` = registered here). |
| `shell` | (Placeholder) open an interactive shell into a baseline. |
| `snapshot create\|restore\|list` | Snapshot lifecycle for the resolved backend. |
| `baseline export\|import` | Export/import a baseline (and its snapshot tree). |
| `prune` | Reclaim ephemeral instances leaked by hard-killed launchers. |

### `provision`

```
gosti provision --backend <id|auto> --guest <linux|windows|macos> \
                --baseline <name> [--source-image <ref>] \
                [--cpus N] [--memory-mb N] [--disk-gb N] [--recipe <id>]
```

Builds the baseline if absent; no-op if present. `--baseline` is required.

### `boot`

```sh
gosti boot --backend auto --source-image <media> \
  [--acceleration <auto|kvm|tcg>] [--graphics <none|vnc|spice>] \
  [--ssh-ready-timeout-sec <seconds>] \
  (--keep | --expect <serial-regex>)
```

Libvirt defaults to hardware acceleration when it is available. Select `tcg`
for QEMU software emulation on hosts where KVM is unavailable or nested KVM is
unreliable; TCG uses libvirt's portable `qemu64` CPU model rather than
`host-model`.

For libvirt media boots, a command after `--` runs through the loopback SSH
forward. Select key-only authentication with `--ssh-forward-port auto`,
`--ssh-user <user>`, and `--ssh-private-key <path>`. Persist and verify the
guest host identity with `--ssh-known-hosts <path>` and a stable
`--ssh-host-key-alias <name>` when automatic forwarding may select a different
port on each boot. Password-based guests can instead use
`--ssh-password-env <name>`; the two authentication options are mutually
exclusive.

### `install`

```sh
gosti install --backend auto --source-image <installer.iso> \
  --target-disk <path> --disk-gb <GiB> --expect <serial-regex> \
  [--secondary-iso <seed.iso>] [--timeout-sec <seconds>]
```

`install` accepts ISO media only. It refuses to overwrite an existing target,
waits for both the required serial marker and a guest-initiated clean shutdown,
and preserves the resulting disk while deleting the transient VM. Use a
`.qcow2` target with libvirt and a `.vhdx` target with Hyper-V.

### `run`

```
gosti run --backend <id|auto> --guest <linux|windows|macos> \
          --baseline <name> --output-dir <path> \
          [--env KEY=VAL ...] [--copy-to host:guest ...] \
          [--copy-from guest:host ...] \
          [--install-shim binary:logpath ...] \
          [--timeout-sec N] [--log-format human|json] \
          -- <command args>
```

Provisions (idempotent), reverts to baseline, execs everything after `--` in the
guest, writes the [output envelope](/getting_started/getting-started#4-bring-a-vm-up-and-run-your-first-assertion)
to `--output-dir`, and always cleans up. `--baseline`, `--output-dir`, and a
command after `--` are required.

### `run --ephemeral`

libvirt (CoW-clone VM) or incus (fresh container). Launch a fresh clone, probe
it, destroy it leaving no residue.

- incus: `run --ephemeral --backend incus --baseline <container> [--base-image <alias>] [--user-data <file>] [--incus-security-nesting] [--incus-nested-kvm] -- <probe cmd>`. Default base image `gosti-base`; `--user-data` injects cloud-init (the JIT seam); the probe defaults to `true`. The capability flags are trusted-controller options configured before first start; nested KVM implies nesting.
- libvirt: `run --ephemeral --baseline <vm> --golden-image <qcow2> [--user-data <file>] [--kernel/-initrd/-kernel-cmdline ...] [--uefi-loader/-uefi-nvram-template ...] -- [expected-serial-marker]`. A positional arg after `--` is an expected serial boot-marker substring.
- `--keep`: clone + boot (UEFI) and leave the domain running (no probe/teardown); reclaim it later with `ephemeral-destroy`. Used to drive an out-of-band in-guest probe (e.g. the Windows JIT bootstrap over SSH).

### `ephemeral-destroy`

```
gosti ephemeral-destroy --backend <libvirt|incus> --baseline <instance>
```

For libvirt, reclaims a clone left running by `run --ephemeral --keep` with
`virsh destroy`, `virsh undefine --nvram`, and removal of its overlay,
config-drive ISO, and per-job OVMF nvram. For Incus, force-deletes only the
named container, retrying a busy delete, and exits non-zero if the container
still exists afterwards. The golden/base image is never touched.

### `instance` (Incus)

For retained installed Linux VMs, see [Durable media instances](/guides/durable-media).
These commands operate on an existing Incus container:

```console
gosti instance wait --backend incus <name>
gosti instance exec --backend incus <name> -- <command...>
gosti instance copy-to --backend incus <name> <host-path> <guest-path>
gosti instance copy-from --backend incus <name> <guest-path> <host-path>
gosti instance start --backend incus <name>
gosti instance stop --backend incus <name>
```

They never delete the container implicitly. `wait`, `exec`, and both transfer
commands require the container to be running and exec-ready. `start` is
idempotent for a running container; `stop` is idempotent for a stopped
container. Missing containers are hard errors.

### `probe` / `backends`

`probe` prints a JSON array of `{id, available, host, supported_guests}` — it
constructs each backend and calls `probeAvailability`. `backends` prints a table
of every backend the toolkit knows about, marking the ones registered on this
host with `*`.

### `snapshot`

```
gosti snapshot create [--running] <vm> <name>
gosti snapshot restore <vm> <name>
gosti snapshot list <vm>
```

`--running` captures RAM + CPU + device state so restore resumes from memory
instead of a fresh boot (Hyper-V Standard Checkpoint; libvirt live external
snapshot). Incus takes a filesystem snapshot either way. Tart does not support
`--running`. Backends without snapshot support raise `BackendUnavailableError`.

### `baseline`

```
gosti baseline export <vm> <dest-dir> [--baseline <name>]
gosti baseline import <src-dir>
```

Export a baseline (and its snapshot tree, on Hyper-V/libvirt) as a
self-contained artifact for CI baseline-caching; `--baseline` asserts the named
snapshot exists before exporting. `import` prints the names now available.
Bundle layouts are backend-specific and not cross-backend portable.

### `prune`

```
gosti prune --ephemeral-prefix <p> [--backend all|tart|qemu-windows-arm] \
            [--state-dir <dir>] [--older-than <sec>] [--sweep-tmp] [--dry-run]
```

Reclaims ephemeral instances/clones leaked by hard-killed launchers, scoped to
`--ephemeral-prefix` (required). Never removes a running instance (advisory lock
held, or creator PID alive). `--older-than` guards the PID-fallback path
(default 3600s; 0 disables). `--sweep-tmp` also age-removes transient `/tmp`
scratch (SSH password files, mount-share scripts). `--dry-run` reports only.

## Flag reference

### Backend / target selection

| Flag | Meaning |
| --- | --- |
| `--backend <id\|auto>` | One of `auto`, `noop`, `hyperv`, `wsl`, `tart-macos`, `tart-linux-arm`, `utm-windows-arm`, `qemu-windows-arm`, `qemu-boot`, `libvirt`, `lima`, `incus`. |
| `--guest <linux\|windows\|macos>` | Required when `--backend auto`. |
| `--allow-noop-fallback` | Use `NoopBackend` if the real backend isn't installed (selection tests on hypervisor-less hosts). |
| `--baseline <name>` | Logical baseline tag (== libvirt domain name). |
| `--name <vm>` | Alias for `--baseline` (the libvirt command shape); if both are given they must match. |

### Baseline sizing

| Flag | Default | Meaning |
| --- | --- | --- |
| `--cpus <int>` / `--vcpu <int>` | 2 | vCPU count (`--vcpu` is the libvirt spelling). Tart: applied to every per-job clone with `tart set --cpu` before it boots; when omitted the clone keeps the golden's own count instead of the default. |
| `--memory-mb <int>` | 4096 | Guest RAM in MiB. Tart: applied to every per-job clone with `tart set --memory` before it boots; when omitted the clone keeps the golden's own size instead of the default. A value Tart rejects fails the clone. |
| `--memory-gb <int>` | — | Alias for `--memory-mb`, in GiB (converted at parse time). |
| `--disk-gb <int>` | 50 | Per-job guest disk in GiB (Tart: decimal GB). A clone smaller than this is grown before boot: libvirt overlay / qcow2 import and Windows-ARM QEMU overlay via `qemu-img`, UTM clone via `qemu-img resize`, Hyper-V clone and qcow2 conversion via `Resize-VHD`, Tart Linux via `tart set --disk-size`. Once the guest is reachable its system volume is grown (Linux growpart + resize2fs, Windows `Resize-Partition`) and verified, failing with `GuestDiskNotGrownError` otherwise. Disks never shrink: an explicit value below the image's size is refused (`DiskSizeTooSmallError`); the omitted default keeps a larger image. Tart macOS clones keep the image's size. |
| `--source-image <ref>` | — | Backend-specific base image reference. |
| `--acceleration <auto\|kvm\|tcg>` | `auto` | Libvirt media-boot execution mode. `tcg` uses QEMU software emulation. |

### Recipe / Windows provisioning

| Flag | Meaning |
| --- | --- |
| `--recipe <id>` | Select `guest-recipes/<id>/` as the source of per-baseline artifacts. |
| `--recipe-build-dir <path>` | Writable location for the recipe's `build/` outputs (needed when the recipe is read-only under `/nix/store`). |
| `--first-boot-script <path>` | libvirt: host script the recipe wraps into the per-VM autounattend ISO. Requires `--recipe`; file must exist. |
| `--controller-pubkey <path>` | libvirt: SSH pubkey baked into the autounattend ISO so the guest installs it in `authorized_keys` before first boot. Requires `--recipe`. |
| `--network-bridge <name>` | libvirt: host bridge for the guest NIC (default `virbr0`). Ignored by other backends. |

### Ephemeral (per-job) clone

| Flag | Meaning |
| --- | --- |
| `--ephemeral` | Run one per-job CoW-clone VM / fresh container, then destroy it. |
| `--keep` | libvirt: with `--ephemeral`, leave the domain running for an out-of-band probe; reclaim with `ephemeral-destroy`. |
| `--golden-image <path>` | libvirt: golden qcow2 the overlay is cloned from. Requires `--ephemeral`. |
| `--base-image <alias>` | incus: base image alias the container launches from (default `gosti-base`). |
| `--incus-security-nesting` | Incus ephemeral runs only: before first start, enable `security.nesting` and the fixed mknod/setxattr intercepts needed by unprivileged nested containers. Default off. |
| `--incus-nested-kvm` | Incus ephemeral runs only: before first start, imply nesting and attach the fixed host `/dev/kvm` → guest `/dev/kvm` unix-char device at mode `0666`; verify that exact guest mode and a real read/write open before returning. Default off. |
| `--incus-share-host-nix-store` | Incus ephemeral runs only: before first start, share the host `/nix/store` read-only (device `nixstore`) and the nix-daemon socket directory (device `nixdaemon`); after it, write `/usr/local/bin/nix*` wrappers that run the host's Nix client with `NIX_REMOTE=daemon`, and check that `nix --version` runs, before returning. The guest is an untrusted daemon client. Default off. |
| `--incus-reprobuild-store <dir>` | Incus ephemeral runs only: before first start, share this host reprobuild CAS directory read-write (device `reprostore`). Must exist. Via `gosti serve` it must be on the daemon's `--allow-incus-reprobuild-store` list. |
| `--incus-reprobuild-store-guest-path <dir>` | Its in-guest mount point (default: the host path). Requires `--incus-reprobuild-store`. |
| `--kernel` / `--initrd` / `--kernel-cmdline` | libvirt: optional direct-kernel-boot for the tiny-Linux golden. |
| `--user-data <path>` | Cloud-init user-data injected into the ephemeral clone (config-drive on libvirt; `cloud-init.user-data` on incus). The JIT bootstrap seam. |
| `--meta-data <path>` | libvirt: optional config-drive `meta_data.json` override. |
| `--uefi-loader <path>` / `--uefi-nvram-template <path>` | libvirt: OVMF code fd + vars template for UEFI (Windows) ephemeral boot. |

### Gate execution

| Flag | Meaning |
| --- | --- |
| `--output-dir <path>` | Where the output envelope is written. Required for `run`. |
| `--env KEY=VAL` | Env var carried into the guest (repeatable). |
| `--copy-to host:guest` | Copy a host file into the guest before exec (repeatable). |
| `--copy-from guest:host` | Copy a guest file out after exec (repeatable). |
| `--install-shim binary:logpath` | Install an argv-trace shim around a guest binary (repeatable). |
| `--timeout-sec <int>` | Per-exec timeout (default 600). |
| `--ssh-ready-timeout-sec <int>` | Maximum wait for SSH before a boot command (default: the smaller of `--timeout-sec` and 300 seconds). |
| `--log-format <human\|json>` | Structured log output on stderr. |
| `--` | End of flags; everything after is the in-guest command. |

### `prune` flags

| Flag | Meaning |
| --- | --- |
| `--ephemeral-prefix <p>` | Project scope (required). |
| `--state-dir <dir>` | qemu-windows-arm state directory scope. |
| `--older-than <sec>` | PID-fallback age guard (default 3600; 0 disables). |
| `--sweep-tmp` | Also age-sweep transient `/tmp` scratch. |
| `--dry-run` | Report what would be reclaimed. |

### Path-pair arguments

`--copy-to`, `--copy-from` and `--mount` take two non-empty filesystem paths
separated by `:`. An absolute Windows source such as
`C:\source:/guest` keeps its drive colon; the following colon separates the
paths. The destination is preserved verbatim, including its own drive colon.
`--install-shim` instead takes a binary name and a log path, so
`C:/host/log` still names the binary `C` and the log `/host/log`.

A single-colon pair such as `a:/guest` retains its existing POSIX meaning.
The spelling `a:/guest:part` is ambiguous: it is treated as the Windows source
`a:/guest` and destination `part`. Spell a single-letter relative POSIX source
as `./a:/guest:part` to select source `./a` and destination `/guest:part`.
There is no new escaping syntax. Drive-relative and extended-length Windows
source paths are outside this syntax; only a drive-letter absolute source
gets special treatment.

## Environment variables

Beyond flags, several backends and recipes read `GOSTI_*` environment variables
(tool paths, credentials, timeouts, golden/ISO locations) and the recipes take
`GOSTI_RUNNER_*` build seams. These are catalogued in the
[Parameters catalog](/reference/parameters). The most commonly used from the CLI:

- `GOSTI_INCUS_CMD` — override the incus invocation, e.g. `"sudo -n incus"`.
- `GOSTI_RECIPES_DIR` — override where `--recipe <id>` is resolved from.
- `GOSTI_TART_CMD` — override the `tart` binary path (also honored by `prune`).

The Incus capability and shared-store flags are accepted only with
`run --ephemeral --backend incus`. They are host privileges selected by a local
Incus administrator or by the authenticated `gosti serve` fleet controller.
Through `gosti serve` (and `--remote`), only the subcommands and options in the
daemon's exec policy are accepted; host-path options such as `--mount`,
`--user-data` and `--state-dir` are refused there. `--incus-profile` must be
on the daemon's `--allow-incus-profile` list (default: `default` only),
`--incus-reprobuild-store` on its `--allow-incus-reprobuild-store` list
(default: `/var/lib/reprobuild/shared-store` only),
`--incus-runquota-host-socket` must be the RunQuota daemon's endpoint or the
socket of a class on its `--allow-runquota-class` list (default: none, so
the endpoint only), in a rendezvous directory no other user can write, and a
`--source-image`/`--base-image` file path must be a disk image of the
backend's format, with no backing file, data file or parent outside the same
check, under one of the daemon's `--allow-image-root` directories. When none
is set the location is not bounded, so set the roots on every daemon host
that serves a path-based backend. The daemon reads the same lists from
`GOSTI_SERVE_ALLOW_INCUS_PROFILES` (comma-separated) and
`GOSTI_SERVE_ALLOW_IMAGE_ROOTS` (a `PATH`-style list) when the flags are
absent.
They must never be derived from workflow or guest user-data. Their device
path, type, and mode are intentionally not parameterized.
