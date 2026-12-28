# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
## gosti types
##
## Defines the public types of the ``gosti`` library:
##
## - ``VmBackend`` ref-object concept with the lifecycle every backend must
##   implement (provisionBaseline, revertToBaseline, startAndAwaitReady,
##   execInGuest, copyToGuest, copyFromGuest, installArgvTraceShim,
##   uninstallArgvTraceShim, stopAndCleanup).
## - Supporting value types (``BaselineSpec``, ``VmHandle``, ``SshAuth``,
##   ``ExecResult``, ``ArgvTraceShim``).
## - The exception hierarchy (``GostiError`` and friends).
## - The host/guest OS enums and the ``selectBackendId`` table that drives
##   ``--backend auto`` dispatch.
##
## See ``docs/contributors/architecture.md`` for the canonical contract; this module is the
## machine-readable mirror of design doc §3.2 + §3.6. Per-backend
## implementations live under ``src/gosti/backends/``.

import std/[options, strutils, tables]

type
  HostPlatform* = enum
    hpWindows = "windows"
    hpLinux = "linux"
    hpMacosArm = "macos-arm"

  GuestOs* = enum
    goWindows = "windows"
    goLinux = "linux"
    goMacos = "macos"

  GuestArch* = enum
    gaX86_64 = "x86_64"
    gaArm64 = "arm64"
    gaArmv7 = "armv7"
      ## 32-bit ARM with hardware floating point (Debian's and Ubuntu's
      ## ``armhf``), booted as a ``virt`` machine under TCG on non-ARM
      ## hosts. Realised by the ``qemu-boot`` backend.

  BackendId* = enum
    biNoop = "noop"
    biHyperv = "hyperv"
    biWsl = "wsl"
    biTartMacos = "tart-macos"
    biTartLinuxArm = "tart-linux-arm"
    biUtmWindowsArm = "utm-windows-arm"
    biQemuWindowsArm = "qemu-windows-arm"
    biQemuBoot = "qemu-boot"
    biLibvirt = "libvirt"
    biLima = "lima"
    biIncus = "incus"
    biMock = "mock"
      ## The deterministic in-memory/file-backed test fixture
      ## (``backends/mock.nim``). NEVER registered in the backend registry, so
      ## it is never advertised or auto-selected; the CLI builds it only when a
      ## caller names ``--backend mock`` (design doc §8.6).

  SshAuthKind* = enum
    saNone, saPassword, saKeyFile

  SshAuth* = object
    case kind*: SshAuthKind
    of saNone: discard
    of saPassword:
      password*: string
    of saKeyFile:
      keyPath*: string

  BaselineSpec* = object
    name*: string                ## human-readable baseline tag (e.g. "base-clean")
    sourceImage*: string         ## backend-specific reference (OCI ref, ISO URL, VHDX path...)
    cpus*: int                   ## defaults to 2 when zero
    memoryMB*: int               ## defaults to 4096 when zero
    cpusDefaulted*: bool         ## true when ``cpus`` was filled in by a
                                 ## default rather than requested by the
                                 ## caller (the CLI sets it when ``--cpus`` /
                                 ## ``--vcpu`` is omitted). A backend that
                                 ## clones an image whose own configuration
                                 ## already carries a CPU count (Tart) then
                                 ## keeps the image's count instead of
                                 ## applying the default.
    memoryMBDefaulted*: bool     ## Same as ``cpusDefaulted``, for
                                 ## ``memoryMB`` (``--memory-mb`` /
                                 ## ``--memory-gb``).
    diskGB*: int                 ## defaults to 50 when zero
    diskGBDefaulted*: bool       ## true when ``diskGB`` was filled in by a
                                 ## default rather than requested by the
                                 ## caller (the CLI sets it when ``--disk-gb``
                                 ## is omitted). A backend that clones an
                                 ## existing image may then keep an image that
                                 ## is already larger, where an explicitly
                                 ## requested smaller size is refused.
    guestOs*: GuestOs
    guestArch*: GuestArch
    recipeDir*: string           ## resolved path to ``guest-recipes/<id>/`` when
                                 ## the caller passed ``--recipe <id>``; empty
                                 ## when no recipe was supplied. Backends that
                                 ## consume recipes (libvirt windows-x64-base
                                 ## today) read companion artifacts relative to
                                 ## this directory.
    recipeBuildDir*: string      ## optional override for the recipe's per-run
                                 ## ``build/`` directory (autounattend.iso,
                                 ## virtio-win.iso, Win11_*.iso symlink). Empty
                                 ## falls back to ``<recipeDir>/build`` — which
                                 ## is writable for in-tree checkouts but
                                 ## read-only when ``recipeDir`` lives under
                                 ## ``/nix/store``. The CLI exposes this as
                                 ## ``--recipe-build-dir``.
    firstBootScript*: string     ## optional host path to a first-boot script
                                 ## (e.g. ``./bootstrap-windows-runner-001.ps1``)
                                 ## that the recipe wraps into the per-VM
                                 ## autounattend ISO at provision time.
    controllerPubKey*: string    ## optional host path to an SSH public key
                                 ## (typically ``id_ed25519.pub``) that the
                                 ## recipe wraps into the per-VM autounattend
                                 ## ISO. The autounattend's FirstLogonCommands
                                 ## block reads it back inside the guest and
                                 ## writes the key into
                                 ## ``C:\Users\<sshUser>\.ssh\authorized_keys``
                                 ## so the controller can reach the guest over
                                 ## SSH on first boot without a manual paste.
    networkBridge*: string       ## libvirt-specific: name of the host bridge
                                 ## the guest's primary NIC attaches to
                                 ## (``virbr0`` for default NAT, ``br0`` for an
                                 ## L2 bridge). Empty means "use the backend's
                                 ## configured default". Other backends ignore.
    imagePoolDir*: string        ## libvirt-specific: directory the domain's
                                 ## qcow2 disk is written to (the disk lands at
                                 ## ``<imagePoolDir>/<name>.qcow2``). Lets an
                                 ## operator whose storage lives outside the
                                 ## default ``/var/lib/libvirt/images`` (e.g. a
                                 ## large ZFS pool at ``/storage``) place the
                                 ## disk there without abandoning the CLI. Empty
                                 ## means "use the backend's configured default".
                                 ## Other backends ignore.
    provisionScripts*: seq[string]
                                 ## lima-specific: first-boot provisioning
                                 ## scripts (each a full shell-script body) baked
                                 ## into the generated Lima template's
                                 ## ``provision:`` section so every per-gate
                                 ## ephemeral comes up already provisioned,
                                 ## instead of the consumer re-running an
                                 ## in-guest setup script on every run. Empty ⇒
                                 ## no ``provision:`` block (default template
                                 ## unchanged). Other backends ignore.
    backendOptions*: Table[string, string]
                                 ## Free-form per-backend overrides. Used as the
                                 ## escape hatch for backend-specific knobs that
                                 ## haven't earned a typed field yet — callers
                                 ## must namespace keys (``libvirt.<x>``,
                                 ## ``hyperv.<x>``, ...). Unrecognised keys MUST
                                 ## be ignored by the backend, not error.
    userData*: string            ## GOSTI2 PR-3: optional cloud-init *user-data*
                                 ## CONTENT (not a path) the instance should boot
                                 ## with — how an agent-sandbox VM brings up its
                                 ## runner/agent. A backend that supports NoCloud
                                 ## seeding builds a "cidata" seed ISO from this
                                 ## (``cloud_init_seed.buildNoCloudIso``) and
                                 ## attaches it at first boot; a backend that
                                 ## cannot MUST ignore it rather than error (the
                                 ## field is optional). Empty ⇒ no seed. The CRUD
                                 ## façade (``crud create_vm --user-data``) is the
                                 ## first producer; the ah-vm binding forwards
                                 ## ``VmCreateOptions.cloud_init`` here.
                                 ## PLUMBED-BUT-GUARDED (PR-3): NO backend honours
                                 ## this yet, so ``crud create_vm --user-data``
                                 ## fails closed (backend-unavailable, exit 4) in
                                 ## ``cli.cmdCrud`` rather than silently booting
                                 ## without cloud-init. The guard lifts the moment
                                 ## a backend builds + attaches a NoCloud seed
                                 ## from this field (``cloud_init_seed.buildNoCloudIso``).
    mounts*: seq[tuple[host: string, guest: string]]
                                 ## GOSTI2 PR-3: optional host→guest directory
                                 ## share requests (``crud create_vm --mount
                                 ## host:guest``). Backends that model shared
                                 ## folders (lima, incus, libvirt virtiofs) may
                                 ## honour them; backends that cannot MUST ignore
                                 ## them. Empty ⇒ no extra mounts. The guest
                                 ## field may end in ``:ro``/``:rw``
                                 ## (``parseMountGuest``; default rw). Honoured
                                 ## by incus (disk devices); ``crud create_vm
                                 ## --mount`` fails closed (exit 4) on every
                                 ## backend whose ``honorsMounts`` is false.
    sshUser*: string             ## GOSTI2 PR-3: optional preferred SSH login the
                                 ## caller wants provisioned in the guest (``crud
                                 ## create_vm --ssh-user``). Advisory: a backend
                                 ## that fixes its own guest user ignores it.
                                 ## Empty ⇒ backend default.

  VmHandle* = ref object
    ## Live, started VM ready for ``execInGuest``. Backends construct one in
    ## ``revertToBaseline`` and pass it back to the consumer.
    backend*: VmBackend          ## owning backend (cyclic but safe — both
                                 ## live for the duration of one gate).
    name*: string                ## ephemeral name (e.g. ``repro-vm-12345``).
    baseline*: string            ## the baseline this VM was cloned from.
    ipAddress*: Option[string]
    sshPort*: int
    sshUser*: string
    sshAuth*: SshAuth
    extra*: Table[string, string] ## backend-specific scratch (mount paths etc.)

  ExecResult* = object
    exitCode*: int
    stdout*: string
    stderr*: string
    elapsedMs*: int

  ArgvTraceShim* = object
    wrappedBinaryName*: string   ## e.g. "useradd"
    traceLogPath*: string        ## in-guest path where argv lines accumulate

  LifecyclePhase* = enum
    lpProbe = "probe"
    lpProvisioning = "provisioning"
    lpRevert = "revert"
    lpStartup = "startup"
    lpExec = "exec"
    lpCopy = "copy"
    lpShim = "shim"
    lpCleanup = "cleanup"

  GostiError* = object of CatchableError
    backend*: string
    phase*: LifecyclePhase
    cause*: ref Exception

  TimeoutError* = object of GostiError
  BackendUnavailableError* = object of GostiError
  GuestBootFailureError* = object of GostiError
  CommandFailedError* = object of GostiError
    exitCode*: int
  InvalidSpecError* = object of GostiError
    ## The caller's request cannot be expressed by this backend as given (an
    ## instance name the hypervisor rejects, a relative mount path, user-data
    ## for an image with no cloud-init seed). Nothing was left behind. The
    ## CRUD façade maps it to ``bad-args`` (exit 2), not ``backend-error``.

  ImageInfo* = object
    ## One image a backend can create instances from (``crud list_images``).
    ## Stable wire shape: see ``crud.toJson(ImageInfo)``.
    id*: string                  ## backend-native identity (incus: fingerprint)
    aliases*: seq[string]        ## names it can be addressed by (may be empty)
    description*: string
    kind*: string                ## "container" | "virtual-machine" | backend-specific
    architecture*: string
    sizeBytes*: int64
    createdAt*: string           ## RFC 3339 as the backend reports it ("" if unknown)

  VmBackend* = ref object of RootObj
    id*: BackendId
    hostPlatform*: HostPlatform
    supportedGuests*: set[GuestOs]

  # -------------------------------------------------------------------------
  # M1.5: bootFromMedia + serial-stream primitives.
  #
  # Distinct from the BaselineSpec / revertToBaseline contract: BaselineSpec
  # provisions a long-lived known-good guest and revert spins up a fast clone
  # ready for ``execInGuest``. BootMediaSpec spins up a TRANSIENT VM around
  # a specific bootable artifact (VHDX / ISO / rootfs tarball) to capture
  # serial output during OS bring-up itself — before the guest is "ready"
  # enough for ``execInGuest`` to work. Motivated by ReproOS-MVP R0/R1: the
  # campaign needs to assert on systemd's serial output during a real boot.

  BootMediaKind* = enum
    bmkIso = "iso"             ## boot from CD/DVD (Hyper-V SCSI DVD drive)
    bmkVhdx = "vhdx"           ## boot from existing VHDX/VHD (no baseline)
    bmkQcow2 = "qcow2"         ## boot from qcow2 (libvirt/QEMU)
    bmkRootfsTar = "rootfs-tar" ## boot from tarball rootfs (WSL2)
    bmkKernel = "kernel"       ## direct kernel boot (QEMU ``-kernel``)
      ## ``mediaPath`` is a kernel image; ``extra["initrdPath"]`` and
      ## ``extra["kernelCmdline"]`` carry the rest. There is no disk, no
      ## bootloader and no partition table, so a purpose-built guest
      ## reaches userspace in about a second — which is what makes an
      ## unconditional, non-skipping boot gate affordable. Currently
      ## realised by the ``qemu-boot`` backend only; the others reject it
      ## explicitly rather than silently booting something else.

  BootGraphicsKind* = enum
    bgNone = "none"            ## no graphical console
    bgVnc = "vnc"              ## loopback-only VNC console
    bgSpice = "spice"          ## loopback-only SPICE console

  BootAcceleration* = enum
    baAuto = "auto"            ## backend selects hardware acceleration
    baKvm = "kvm"              ## require Linux KVM acceleration
    baTcg = "tcg"              ## QEMU software emulation

  GuestForward* = object
    ## One guest-visible TCP endpoint served by a host command
    ## (``BootMediaSpec.guestForwards``).
    guestAddress*: string           ## e.g. "10.0.2.100" (in the user net)
    guestPort*: int
    command*: seq[string]           ## run per connection, stdin/stdout = the
                                    ## connection; argv, absolute program

  ExtraNic* = object
    ## One more virtio NIC, on a point-to-point Ethernet link to one other
    ## VM of this host (``BootMediaSpec.extraNics``). The link is a pair of
    ## unix datagram sockets (QEMU ``-netdev dgram`` with ``local`` and
    ## ``remote`` of type ``unix``): each VM binds its own path and sends
    ## every frame to the other's, so the two need no start order, no
    ## privileges and no host bridge, and nothing they send leaves the
    ## host. A frame sent while the peer is not running is dropped, as on
    ## an unplugged cable.
    ## https://www.qemu.org/docs/master/system/invocation.html (``-netdev
    ## dgram``)
    id*: string            ## netdev and device id (``lan0``); ``setLink``
                           ## names the NIC by it. Lowercase letters and
                           ## digits, starting with a letter; not ``net0``
    mac*: string           ## ``52:54:00:xx:xx:xx``: fixed by the caller, so
                           ## the guest sees the same NIC across boots
    localSocket*: string   ## absolute path of the socket this VM binds
    remoteSocket*: string  ## absolute path of the peer's socket

  BootMediaSpec* = object
    ## Direct-boot media for testing OS bring-up itself (not test-in-guest).
    ## Distinct from BaselineSpec: BaselineSpec provisions a long-lived
    ## known-good guest; BootMediaSpec spins up a transient VM around a
    ## specific bootable artifact to capture serial output during boot.
    name*: string                   ## ephemeral VM name (backend-prefixed)
    instanceId*: string             ## durable libvirt UUID; empty for transient boots
    kind*: BootMediaKind
    mediaPath*: string              ## primary boot media (VHDX/ISO/tar path)
    secondaryIsoPath*: string       ## optional second ISO (e.g. cloud-init seed)
    dataDiskPaths*: seq[string]     ## caller-owned extra writable disks
      ## Attached after the boot disk, in order, as virtio disks the guest
      ## can write (qcow2 when the name ends ``.qcow2``, raw otherwise).
      ## The caller creates and removes them: the backend never deletes
      ## one, so a disk can outlive the VM and be attached to the next --
      ## the shape of a reinstall that keeps a data disk. Realised by
      ## ``qemu-boot``; other backends refuse a non-empty value.
    targetDiskPath*: string         ## optional caller-owned blank install disk
      ## Valid only with bmkIso. When set, the backend creates a blank disk at
      ## this exact path, installs into it, and never removes it during VM
      ## cleanup. Existing paths are rejected instead of overwritten.
    cpus*: int                      ## defaults to 2 when zero
    memoryMB*: int                  ## defaults to 2048 when zero
    generation*: int                ## 1 (legacy BIOS) or 2 (UEFI); defaults to 2
    secureBootEnabled*: bool        ## defaults to false (most test ISOs unsigned)
    acceleration*: BootAcceleration ## libvirt execution mode; defaults to auto
    graphics*: BootGraphicsKind     ## graphical console; defaults to none
    videoModel*: string             ## backend video model; defaults to virtio
    sshForwardPort*: int            ## loopback host port forwarded to guest SSH
    tpmEnabled*: bool               ## attach a virtual TPM 2.0
      ## Windows 11 Setup refuses to install without TPM 2.0 — it fails at the
      ## "This PC can't run Windows 11" gate long before the autounattend's
      ## specialize pass runs, so this is not optional for a Win11 guest.
      ## ReproOS attestation needs it for a different reason: without a TPM
      ## there is nothing to quote.
      ##
      ## Backends realise it differently and it is NOT free:
      ##
      ## - ``hyperv``: the vTPM is backed by a key protector that must be
      ##   created BEFORE the device is added (``Set-VMKeyProtector`` then
      ##   ``Enable-VMTPM``), which is why this is a spec field rather than
      ##   something a caller can bolt on afterwards. Generation 2 only —
      ##   Hyper-V has no vTPM for Generation 1 guests.
      ## - ``qemu-boot``: the backend starts a per-VM ``swtpm`` in the run
      ##   directory and passes QEMU an ``emulator`` tpmdev on a
      ##   ``tpm-tis`` device (the x86 spelling; ``tpm-tis-device`` is
      ##   aarch64's). Works under both generations, because QEMU publishes
      ##   the TPM through the ACPI tables it generates itself rather than
      ##   through the firmware.
      ## - ``libvirt``: ``virt-install --tpm emulator,model=tpm-tis,
      ##   version=2.0``; libvirtd owns the swtpm lifecycle.
      ##
      ## Backends that cannot honour it must say so rather than drop it: an
      ## unimplemented vTPM has to be a loud failure, because a guest that
      ## silently boots without a TPM looks exactly like a guest whose
      ## attestation is broken.
    diskGB*: int                    ## bmkIso scratch boot disk size; defaults to 8
      ## Only consulted when the boot disk is created by the backend (bmkIso);
      ## for bmkVhdx the media IS the disk and this is ignored. The 8 GB default
      ## suits a Linux install ISO; Windows 11 requires >= 64 GB and Setup's
      ## partitioning step fails on anything smaller. For image media
      ## (bmkQcow2, and qemu-boot's bmkVhdx) an EXPLICIT size grows the
      ## backend's own overlay/copy of the image when it is larger, and a size
      ## below the image's is refused (``DiskSizeTooSmallError``).
    diskGBDefaulted*: bool          ## ``diskGB`` is the default, not a request:
      ## image media then keep their own size.
    serialPipeName*: string         ## backend may override; otherwise auto-generated
    serialLogPath*: string          ## host-side path where serial bytes are logged
    guestArch*: GuestArch           ## guest CPU architecture; defaults to x86_64
      ## Realised by ``qemu-boot``: ``gaArm64`` boots ``qemu-system-aarch64
      ## -machine virt`` and ``gaArmv7`` boots ``qemu-system-arm -machine
      ## virt``, both with edk2 firmware and under TCG unless the host's own
      ## architecture matches. Other backends reject a non-default value
      ## rather than boot an x86 guest.
    diskReadonly*: bool             ## present the boot disk read-only
      ## The guest sees a write-protected virtio disk (QEMU
      ## ``readonly=on``), so no guest action can change the image. This is
      ## the "independently enforced read-only environment" a zero-write
      ## gate runs a probe in.
    networkRestricted*: bool        ## no guest-initiated traffic leaves the VM
      ## ``qemu-boot``: the user-mode network gets ``restrict=on``, so the
      ## guest reaches neither the host nor the outside world (DNS
      ## included); the SSH forward still works, and ``guestForwards`` are
      ## the only destinations the guest can open. Realised by ``qemu-boot``
      ## only; no other backend reads it.
    guestForwards*: seq[GuestForward]
    extraNics*: seq[ExtraNic]       ## more NICs, each on a link to one
      ## other VM (``ExtraNic``), after the user-mode NIC. Realised by
      ## ``qemu-boot`` only; other backends refuse a non-empty value.
    noDisplayDevice*: bool          ## the guest has no emulated display
      ## ``qemu-boot``: ``-vga none``, so the machine model's default VGA
      ## adapter (q35's ``VGA``, which a Linux guest drives with
      ## ``bochs-drm``) is not created. For guests reached only over SSH
      ## and the serial console: under a heavily loaded host that driver's
      ## vblank waits time out and the guest kernel raises a ``WARNING``
      ## (and taints itself), which a gate comparing kernel state reads as
      ## a change. Realised by ``qemu-boot`` only; no other backend reads
      ## it. https://www.qemu.org/docs/master/system/invocation.html
      ## (``-vga none``)
      ## ``qemu-boot`` only: guest-side addresses QEMU answers itself by
      ## running a command per connection (``guestfwd=tcp:IP:PORT-cmd:...``),
      ## e.g. a relay to a host-side proxy. The way a restricted guest is
      ## given exactly the services a test wants it to have.
    diskInPlace*: bool              ## boot ``mediaPath`` itself, not an overlay
      ## By default the backend boots a throwaway overlay over the image so
      ## the caller's artifact never changes. A gate that must observe what a
      ## guest did to ITS OWN disk across several boots (shut down, hash the
      ## qcow2, boot again) owns the disk file instead: with this set the
      ## backend boots ``mediaPath`` directly and never deletes it. The
      ## caller is responsible for that file's ownership and removal.
    extra*: Table[string, string]   ## backend-specific scratch (post-import scripts...)

  SerialMatch* = object
    ## Result of a single boot-time assertion.
    matched*: bool
    matchedText*: string            ## the line that matched
    elapsedMs*: int                 ## ms from assertion start to match (or timeout)
    timedOut*: bool

  SerialStream* = ref object of RootObj
    ## Backend-owned stream interface. The base type is an abstract handle;
    ## each backend constructs its own concrete subtype carrying the
    ## handle/pipe/process state it needs internally. Methods below dispatch
    ## via the owning backend.
    vm*: VmHandle                   ## owning VM (cyclic but safe)
    logPath*: string                ## host-side path of the captured serial log

# ---------------------------------------------------------------------------
# Concept methods. Every backend implements these by inheriting from
# ``VmBackend`` and using ``method ... of <Backend>`` overrides.

method probeAvailability*(b: VmBackend): bool {.base.} =
  ## Cheap capability check: is the underlying CLI installed and usable on
  ## this host? Backends typically check ``findExe`` for their core tool
  ## (``tart``, ``virsh``, ``utmctl``, ``wsl``, ``Get-VM`` via PowerShell).
  ##
  ## Used by ``gosti --backend auto`` and ``gosti probe``.
  raise newException(CatchableError, "probeAvailability not implemented")

method provisionBaseline*(b: VmBackend, spec: BaselineSpec) {.base.} =
  ## Idempotent: build the baseline image if absent, no-op when already
  ## present. Wall-clock budget: minutes to hours (one-time per baseline).
  raise newException(CatchableError, "provisionBaseline not implemented")

method revertToBaseline*(b: VmBackend, baselineName: string): VmHandle {.base.} =
  ## Fast per-gate reset. Returns a ``VmHandle`` for a started VM ready for
  ## ``execInGuest``. Per-backend wall-clock budgets (the Per-Gate Reset
  ## Performance Contract from M0):
  ##
  ## ====================  ============  =====================================
  ## Backend               Target time   Mechanism
  ## ====================  ============  =====================================
  ## Hyper-V               ≤ 10 s        ``Restore-VMCheckpoint``
  ## libvirt/QEMU          ≤ 10 s        ``virsh snapshot-revert --running``
  ## UTM                   ≤ 20 s        ``utmctl clone`` from local bundle
  ## Tart                  ≤ 30 s        ``tart clone`` from local OCI cache
  ## WSL                   ≤ 20 s        ``wsl --import`` from rootfs tarball
  ## Lima                  ≤ 30 s        ``limactl delete + create + start``
  ## ====================  ============  =====================================
  ##
  ## Budgets are *targets*; miss-by-more-than-50% triggers a regression
  ## flag in ``e2e_gosti_per_gate_revert_meets_m0_budget``.
  raise newException(CatchableError, "revertToBaseline not implemented")

# ---------------------------------------------------------------------------
# GOSTI2 (honor-userdata follow-up): per-INSTANCE cloud-init seam + backend
# capability signals.
#
# ``revertToBaseline`` takes only the baseline NAME, so per-instance
# ``BaselineSpec.userData`` was dropped at instance-creation time. Threading
# it by widening ``revertToBaseline``'s signature would silently break method
# dispatch for every backend (a multimethod override matches the FULL
# signature — an added-parameter base would leave the existing 2-arg
# overrides bound to nothing the new call dispatches to). So the seam is an
# ADDITIVE new method whose DEFAULT delegates to ``revertToBaseline`` and
# ignores ``userData``. Every existing backend inherits the default unchanged
# and keeps compiling; a backend that actually honours cloud-init (libvirt)
# overrides it to build + attach a NoCloud "cidata" seed built from
# ``userData``. For CI, user-data is per-INSTANCE (each ephemeral runner gets
# its own registration token), which is exactly what this seam threads.

method revertToBaselineWithUserData*(b: VmBackend, baselineName: string,
                                     userData: string = ""): VmHandle {.base.} =
  ## Materialise an instance from ``baselineName`` that boots with the caller's
  ## per-instance cloud-init ``userData``. The DEFAULT ignores ``userData`` and
  ## delegates to ``revertToBaseline`` — so every backend that does not model
  ## cloud-init keeps its existing behaviour with zero changes. A backend that
  ## builds + attaches a NoCloud seed (libvirt) overrides this. ``userData``
  ## empty ⇒ identical to ``revertToBaseline``.
  b.revertToBaseline(baselineName)

method honorsUserData*(b: VmBackend): bool {.base.} =
  ## Capability signal: does this backend BUILD + ATTACH a cloud-init seed
  ## from ``BaselineSpec.userData`` (so a create with ``--user-data`` actually
  ## boots the guest with it)? Defaults false — the CRUD ``create_vm`` guard
  ## fails closed on ``--user-data`` for any backend that returns false, rather
  ## than silently reporting success for a VM that would boot without it. A
  ## backend that honours user-data (libvirt) overrides this to true.
  false

method honorsMounts*(b: VmBackend): bool {.base.} =
  ## Capability signal: does this backend attach the host→guest shares in
  ## ``BaselineSpec.mounts``? Defaults false, so ``crud create_vm --mount``
  ## fails closed; incus overrides it (disk devices in ``createInstance``).
  false

# ---------------------------------------------------------------------------
# GOSTI2 incus-parity seams (create with the full spec, keep-on-stop, images).

method createInstance*(b: VmBackend, instanceName: string,
                       spec: BaselineSpec): VmHandle {.base.} =
  ## Materialise the CRUD instance ``instanceName`` from the provisioned
  ## ``spec`` with EVERY per-instance option the spec carries (user-data,
  ## mounts, sizes). The DEFAULT delegates to ``revertToBaselineWithUserData``
  ## — exactly what ``crud create_vm`` called before this seam existed — so
  ## every backend that does not override it is unchanged. A backend whose
  ## instances are created fresh per call (incus) overrides it, because the
  ## baseline-name-only revert cannot carry the instance name or the mounts.
  b.revertToBaselineWithUserData(spec.name, spec.userData)

method keepsInstanceOnStop*(b: VmBackend): bool {.base.} =
  ## Does ``stopAndCleanup(vm, deleteVm = false)`` leave a stopped instance
  ## that ``startAndAwaitReady(vm)`` can boot again? Defaults false: the CRUD
  ## façade then releases the handle on ``stop_vm`` and re-materialises from
  ## the baseline on ``start_vm`` (the original PR-1 mapping). A backend that
  ## returns true keeps its handle across stop/start, so ``delete_vm`` after a
  ## stop still removes the instance.
  false

method deleteRemovesInstance*(b: VmBackend): bool {.base.} =
  ## Whether ``stopAndCleanup(deleteVm = true)`` always removes the instance,
  ## so that one still present afterwards means a failed delete. False by
  ## default: hyperv and libvirt keep a baseline VM on purpose.
  false

method listImages*(b: VmBackend): seq[ImageInfo] {.base.} =
  ## Every image this backend can create instances from (``crud
  ## list_images``). RAISES ``BackendUnavailableError`` when the backend has
  ## no image enumeration (the default) or its daemon cannot be reached, and
  ## a ``GostiError`` when it answered with an error or with output gosti
  ## cannot read. Never returns a partial or guessed list.
  raise (ref BackendUnavailableError)(backend: $b.id, phase: lpProbe,
    msg: "backend '" & $b.id & "' does not enumerate images (list_images)")

proc parseMountGuest*(guest: string):
    tuple[path: string, readOnly: bool, shift: bool] =
  ## Split the optional option suffix off a ``--mount host:guest[:opts]``
  ## guest field (``BaselineSpec.mounts`` keeps the pair shape; the options
  ## ride on the guest side). ``opts`` is a comma-separated list of ``ro`` |
  ## ``rw`` (the access mode; default ``rw``) and ``shift`` (opt-in uid/gid
  ## shifting, see the incus backend); ``ro`` and ``rw`` together raise
  ## ``ValueError``. A trailing ``:segment`` that is not such a list is part of
  ## the path and is rejected by the caller's path validation (a guest path
  ## must be absolute and colon-free).
  result = (guest, false, false)
  let colon = guest.rfind(':')
  if colon < 0: return
  let opts = guest[colon + 1 .. ^1].split(',')
  var seenRo, seenRw, seenShift = false
  for o in opts:
    case o
    of "ro": seenRo = true
    of "rw": seenRw = true
    of "shift": seenShift = true
    else: return  # not an option list: leave it on the path
  if seenRo and seenRw:
    raise newException(ValueError,
      "mount options '" & guest[colon + 1 .. ^1] & "': ro and rw conflict")
  result = (guest[0 ..< colon], seenRo, seenShift)

type
  InstancePresence* = enum
    ## What the hypervisor itself says about one instance (design doc §8.6).
    ## ``ipUnknown`` means "not asked or could not be asked" and must never be
    ## read as absence: callers that forget instances on ``ipGone`` rely on
    ## that.
    ipUnknown = "unknown"
    ipRunning = "running"
    ipStopped = "stopped"
    ipGone = "gone"

method instancePresence*(b: VmBackend, vm: VmHandle): InstancePresence {.base.} =
  ## Ask the hypervisor whether ``vm`` still exists and whether it is running.
  ## Used by the crud store to derive state across invocations. The default
  ## answers ``ipUnknown`` (trust the persisted record); a backend overrides it
  ## only with a probe that distinguishes "gone" from "could not ask".
  ipUnknown

method startAndAwaitReady*(b: VmBackend, vm: VmHandle, timeoutSec: int = 120) {.base.} =
  ## Many backends fold start-and-wait into ``revertToBaseline``; this hook
  ## exists for backends that want to expose a separate ready-poll step
  ## (useful when the consumer wants to inspect a stopped clone before
  ## starting it). The default is a no-op for backends that already return
  ## a started VM from ``revertToBaseline``.
  discard

method execInGuest*(b: VmBackend, vm: VmHandle,
                   env: Table[string, string],
                   cmd: seq[string],
                   stdin: string = "",
                   timeoutSec: int = 600): ExecResult {.base.} =
  raise newException(CatchableError, "execInGuest not implemented")

method copyToGuest*(b: VmBackend, vm: VmHandle,
                   hostPath: string, guestPath: string) {.base.} =
  raise newException(CatchableError, "copyToGuest not implemented")

method copyFromGuest*(b: VmBackend, vm: VmHandle,
                     guestPath: string, hostPath: string) {.base.} =
  raise newException(CatchableError, "copyFromGuest not implemented")

method installArgvTraceShim*(b: VmBackend, vm: VmHandle,
                            shim: ArgvTraceShim) {.base.} =
  ## Replace the named binary in the guest with a wrapper that appends the
  ## invocation argv to ``shim.traceLogPath`` and then exec's the original.
  ## The implementation is backend-specific but the contract is identical
  ## across guest OSes.
  raise newException(CatchableError, "installArgvTraceShim not implemented")

method uninstallArgvTraceShim*(b: VmBackend, vm: VmHandle,
                              wrappedBinaryName: string) {.base.} =
  ## Restore the original binary from its ``.real`` backup. Backends that
  ## treat revert-to-baseline as definitive cleanup can no-op this.
  discard

method stopAndCleanup*(b: VmBackend, vm: VmHandle, deleteVm: bool = true) {.base.} =
  ## Must be safe to call from a ``finally`` block: this method NEVER
  ## raises. Errors are logged and swallowed. Implementations should also
  ## be safe to call multiple times for the same ``VmHandle``.
  discard

# ---------------------------------------------------------------------------
# M30: Snapshot/Restore primitives. These mirror the
# ``snapshot`` / ``restore_snapshot`` / ``list_snapshots`` trait methods on
# the Rust ``ah-vm::VmOrchestrator`` side. The default base implementations
# raise ``BackendUnavailableError`` so backends that lack snapshot support
# remain fully conformant. Each backend that *does* support snapshots (Tart,
# UTM, Lima, libvirt, hyperv, wsl) overrides them.
#
# Snapshot naming convention (matches the Rust port):
#   - Tart/UTM (clone-based)  : `<vm>-snap-<name>`
#   - libvirt (native)        : virsh-managed name
#   - hyperv  (native)        : Restore-VMCheckpoint name
#   - Lima/WSL (record-based) : files in a side directory
# Returned identifiers are opaque strings that ``restoreSnapshot`` accepts.

method snapshot*(b: VmBackend, vmName: string, snapshotName: string): string {.base.} =
  raise newException(BackendUnavailableError,
    "snapshot not implemented for backend " & $b.id)

method restoreSnapshot*(b: VmBackend, vmName: string, snapshotName: string) {.base.} =
  raise newException(BackendUnavailableError,
    "restoreSnapshot not implemented for backend " & $b.id)

method removeSnapshot*(b: VmBackend, vmName, snapshotName: string) {.base.} =
  ## Remove a previously-created snapshot. The symmetric counterpart of
  ## ``snapshot`` / ``snapshotRunning``. Backends that lack a separate
  ## "delete" primitive (clone-based Tart, UTM today) implement this by
  ## removing the named clone.
  ##
  ## Idempotent: removing a missing snapshot is a no-op, not an error.
  ## This is required so test-harness teardown blocks can be safely
  ## re-entered.
  raise newException(BackendUnavailableError,
    "removeSnapshot not implemented for backend " & $b.id)

method snapshotRunning*(b: VmBackend, vmName, snapshotName: string): string {.base.} =
  ## Capture a snapshot of a **running** VM that includes the guest's
  ## RAM + CPU + device state, not just disk state. ``restoreSnapshot``
  ## to such a snapshot resumes the guest from the saved memory image
  ## rather than performing a fresh boot, which on Hyper-V cuts per-revert
  ## wall-clock from 28-46 s down to ~5 s — see
  ## ``docs/contributors/per-backend-notes/hyperv-snapshot-benchmarks.md``.
  ##
  ## Backends that lack a memory-state snapshot primitive (the M30
  ## clone-based Tart/UTM implementations, today) raise
  ## ``BackendUnavailableError``. Tart's ``tart suspend`` + ``tart run``
  ## is the planned implementation path (see ``docs/contributors/architecture.md`` running-
  ## state snapshots note); Hyper-V uses ``Checkpoint-VM`` with the VM
  ## in the ``Running`` state and ``CheckpointType = Standard``.
  ##
  ## ``vmName`` must refer to a VM that is currently running. The
  ## returned identifier is the same opaque string ``restoreSnapshot``
  ## accepts, identical in shape to the cold ``snapshot`` return value.
  raise newException(BackendUnavailableError,
    "snapshotRunning not implemented for backend " & $b.id)

method exportBaseline*(b: VmBackend, vmName, destDir: string;
                       baselineName: string = "") {.base.} =
  ## Export a previously-provisioned baseline VM (and its snapshot tree)
  ## to ``destDir`` as a self-contained, transferable artifact. Used by
  ## CI artifact-caching workflows where one "warmer" host pays the
  ## cold-boot cost once and the resulting image is then consumed by
  ## every other runner.
  ##
  ## On backends that store snapshots inside a VM (Hyper-V, libvirt) the
  ## export includes the full snapshot tree. ``baselineName`` is then an
  ## optional sanity-check hint — if non-empty, the export operation
  ## verifies the named snapshot exists before writing. On clone-based
  ## backends (Tart, UTM) the export is the single named clone.
  ##
  ## ``destDir`` may be on the same volume as the VM's storage (in which
  ## case the backend may use reflinks/hardlinks for VHDX or qcow2
  ## content) or on a different volume (in which case a byte copy occurs).
  raise newException(BackendUnavailableError,
    "exportBaseline not implemented for backend " & $b.id)

method importBaseline*(b: VmBackend, srcDir: string): seq[string] {.base.} =
  ## Import a previously-exported baseline bundle into the receiving
  ## backend. Returns the list of baseline / snapshot names now available
  ## via ``revertToBaseline`` and ``restoreSnapshot``.
  ##
  ## The bundle layout is backend-specific (Hyper-V's ``Export-VM``
  ## produces a folder with ``Virtual Machines/*.vmcx``; Tart's clone is
  ## an OCI layer; libvirt uses ``virsh save`` + ``virsh restore``).
  ## ``srcDir`` must contain the layout produced by the *same* backend's
  ## ``exportBaseline`` call — cross-backend portability is out of scope.
  raise newException(BackendUnavailableError,
    "importBaseline not implemented for backend " & $b.id)

method listSnapshots*(b: VmBackend, vmName: string): seq[string] {.base.} =
  raise newException(BackendUnavailableError,
    "listSnapshots not implemented for backend " & $b.id)

# ---------------------------------------------------------------------------
# M1.5 — bootFromMedia + serial-stream primitives. Distinct from the
# baseline-oriented lifecycle (provisionBaseline + revertToBaseline +
# execInGuest): these primitives spin up a transient VM directly around a
# bootable artifact (VHDX/ISO/rootfs tar) and capture serial output during
# OS bring-up. The returned VmHandle must be paired with ``stopAndCleanup``
# in a try/finally; the orchestrator's ``runGate`` does this for the
# consumer.

method bootFromMedia*(b: VmBackend, spec: BootMediaSpec): VmHandle {.base.} =
  ## Boot a transient VM directly from media (VHDX/ISO/rootfs tar). The
  ## returned VmHandle is connected; the guest may still be booting. Call
  ## ``captureSerial`` on the returned handle to drive boot-time assertions
  ## via the SerialStream.
  ##
  ## Distinct from ``revertToBaseline``: no baseline lookup, no
  ## provision step, ephemeral by design. The handle MUST be passed to
  ## ``stopAndCleanup`` when done (the try/finally orchestrator already
  ## does this for the consumer).
  ##
  ## Backends that lack direct-boot support raise BackendUnavailableError.
  raise newException(BackendUnavailableError,
    "bootFromMedia not implemented for backend " & $b.id)

method captureSerial*(b: VmBackend, vm: VmHandle): SerialStream {.base.} =
  ## Open the serial console stream for boot-time pattern assertions. The
  ## backend writes the captured bytes to ``result.logPath`` AND returns
  ## a stream the consumer can ``expectLine`` / ``serialSend`` /
  ## ``captureUntil`` on.
  ##
  ## Pre-condition: ``vm`` was returned by ``bootFromMedia`` (or by a
  ## backend that explicitly documents serial-after-revertToBaseline).
  raise newException(BackendUnavailableError,
    "captureSerial not implemented for backend " & $b.id)

method waitForShutdown*(b: VmBackend, vm: VmHandle,
                        timeoutSec: int): bool {.base.} =
  ## Wait for a guest-initiated clean poweroff. Returns false on timeout or
  ## when the backend can no longer prove the VM reached its normal off state.
  ## This is deliberately separate from stopAndCleanup: installer consumers
  ## must distinguish a completed install from a controller-forced teardown.
  raise newException(BackendUnavailableError,
    "waitForShutdown not implemented for backend " & $b.id)

method captureScreenshot*(b: VmBackend, vm: VmHandle,
                          outputPath: string) {.base.} =
  ## Capture the guest's primary graphical console to ``outputPath``.
  ## Callers must request a graphical console when booting the VM. Backends
  ## should return only after the file exists and is non-empty.
  raise newException(BackendUnavailableError,
    "captureScreenshot not implemented for backend " & $b.id)

method expectLine*(b: VmBackend, stream: SerialStream,
                  pattern: string, timeoutSec: int = 60): SerialMatch {.base.} =
  ## Block until ``pattern`` (Perl-flavoured regex) matches a line in the
  ## serial stream, or ``timeoutSec`` elapses. Returns the match outcome.
  raise newException(BackendUnavailableError,
    "expectLine not implemented for backend " & $b.id)

method serialSend*(b: VmBackend, stream: SerialStream, text: string) {.base.} =
  ## Write ``text`` to the guest's serial input (e.g. a login response).
  ## Newlines must be explicit (caller provides ``\n`` where wanted).
  raise newException(BackendUnavailableError,
    "serialSend not implemented for backend " & $b.id)

method closeSerial*(b: VmBackend, stream: SerialStream) {.base.} =
  ## Close the serial connection. Safe in finally blocks; never raises.
  discard

# ---------------------------------------------------------------------------
# Helpers used by the CLI dispatcher and the docs.

proc selectBackendId*(host: HostPlatform, guest: GuestOs): BackendId =
  ## Backend selection table for ``--backend auto`` per design doc §6.
  ##
  ## ====================  =================  ============================
  ## Host                  Guest              Backend
  ## ====================  =================  ============================
  ## Windows               Windows            hyperv
  ## Windows               Linux              wsl
  ## Linux                 Linux              libvirt
  ## Linux                 Windows            libvirt (QEMU+autounattend)
  ## macOS (Apple Silicon) macOS              tart-macos
  ## macOS (Apple Silicon) Linux              tart-linux-arm
  ## macOS (Apple Silicon) Windows            utm-windows-arm
  ## ====================  =================  ============================
  case host
  of hpWindows:
    case guest
    of goWindows: biHyperv
    of goLinux: biWsl
    of goMacos:
      raise newException(BackendUnavailableError,
        "macOS guests are not supported on Windows hosts (Apple licensing)")
  of hpLinux:
    case guest
    of goLinux: biLibvirt
    of goWindows: biLibvirt
    of goMacos:
      raise newException(BackendUnavailableError,
        "macOS guests are not supported on Linux hosts (Apple licensing)")
  of hpMacosArm:
    case guest
    of goMacos: biTartMacos
    of goLinux: biTartLinuxArm
    of goWindows: biUtmWindowsArm

proc detectHostPlatform*(): HostPlatform =
  ## Runtime probe of the host OS. Returns the ``HostPlatform`` value that
  ## matches ``defined(...)`` at compile time. Compile-time platforms that
  ## are not in the supported set raise ``BackendUnavailableError``.
  when defined(windows):
    hpWindows
  elif defined(linux):
    hpLinux
  elif defined(macosx):
    when defined(arm64) or defined(arm) or defined(aarch64):
      hpMacosArm
    else:
      # x86_64 Macs are unsupported targets for this campaign (Tart needs
      # Apple Virtualization.framework on Apple Silicon).
      hpMacosArm
  else:
    raise newException(BackendUnavailableError,
      "Unsupported host platform for gosti")

proc isCleanupSafe*(p: LifecyclePhase): bool =
  ## True for phases where the consumer should always run ``stopAndCleanup``
  ## even if the phase failed. Used by the ``try/finally`` orchestrator to
  ## decide whether a failure should still trigger cleanup.
  p in {lpRevert, lpStartup, lpExec, lpCopy, lpShim}

proc newGostiError*(backend: string, phase: LifecyclePhase,
                       msg: string, cause: ref Exception = nil): ref GostiError =
  result = newException(GostiError, msg)
  result.backend = backend
  result.phase = phase
  result.cause = cause
