# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
## Incus backend — ephemeral per-job Linux SYSTEM CONTAINERS.
##
## This is the container-based analog of the libvirt backend (which runs
## per-job Windows/Linux VMs on KVM). Incus system containers launch in
## well under a second and cost a fraction of a VM, so the ephemeral loop
## (fresh container per job → run one job → destroy) is far cheaper than
## the libvirt path. Plain containers need no ``/dev/kvm``; a trusted host
## controller may explicitly attach it for a nested-virtualisation class.
##
## The backend is a thin adapter around the ``incus`` CLI. Command map
## (one CLI verb per VmBackend method):
##
##   probeAvailability        ``incus info``
##   provisionBaseline        ``incus image list <alias>`` (ensure present)
##   provisionEphemeralClone  default ``incus launch <base> <name>`` (+
##                            optional ``--ephemeral`` and raw ``incus config
##                            set`` keys); operator capabilities instead use
##                            ``incus init`` → fixed config/device → ``incus
##                            start``. The runner bootstrap payload is
##                            delivered + launched over ``incus exec`` after
##                            readiness (``injectAndRunBootstrap``), NOT via
##                            cloud-init.
##   startAndAwaitReady       poll ``incus exec <name> -- true`` until it
##                            succeeds (container Running + init up)
##   execInGuest              ``incus exec <name> -- <cmd>``
##   copyToGuest              ``incus file push <host> <name>/<guest>``
##   copyFromGuest            ``incus file pull <name>/<guest> <host>``
##   stopAndCleanup           ``incus delete --force <name>``  (no residue —
##                            the per-container storage volume goes with it)
##   createInstance (crud)    ``incus init`` → ``config set cloud-init.user-data
##                            -`` (stdin; image template checked) → ``config
##                            device add … disk`` per mount → ``incus start``
##   listImages (crud)        ``incus image list --format json``
##
## Snapshot methods map onto ``incus snapshot`` / ``incus restore`` /
## ``incus delete <name>/<snap>``.
##
## *Socket access:* the ``incus`` CLI talks to ``/var/lib/incus/unix.socket``,
## which is group ``incus-admin``. In production the service/runner user is
## in that group (declared in the host's NixOS config) so a plain ``incus``
## invocation works. When the current login session pre-dates the group
## grant (or in a sandbox), export ``GOSTI_INCUS_CMD="sudo -n incus"`` and the
## backend prefixes every call with it. The command vector is configurable
## via ``newIncusBackend(incusCmd = ...)`` for tests.
##
## *Compile-time portability:* like the other backends this module compiles
## on any host so the small unit tests can run anywhere; ``probeAvailability``
## returns false on non-Linux hosts / when ``incus`` is absent.

import std/[json, options, os, osproc, strtabs,
            strutils, sysrand, tables, times]
when not defined(posix):
  import std/streams
import ../types
import ../auto
import ../ephemeral_inventory
import ../process_capture
import ../runquota_vm
import ../runquota_rendezvous
export runquota_rendezvous

# ---------------------------------------------------------------------------
# Backend type.

type
  IncusBackend* = ref object of VmBackend
    ## Adapter around the ``incus`` CLI.
    incusCmd*: seq[string]
      ## The command vector used to invoke incus, e.g. ``@["incus"]`` or
      ## ``@["sudo", "incus"]``. Defaults to ``@["incus"]``; overridden by
      ## the ``GOSTI_INCUS_CMD`` env var (space-split) when set.
    baseImage*: string
      ## Default base image alias/fingerprint used by
      ## ``provisionEphemeralClone`` when the spec doesn't override it.
      ## Defaults to ``gosti-base``.
    storagePool*: string
      ## Storage pool the ephemeral containers land in (used by the
      ## no-residual-volume assertion). Defaults to ``default``.
    execUser*: string
      ## User the in-guest ``incus exec`` runs as. Empty ⇒ incus default
      ## (root). Kept for parity with the SSH-user seam on other backends.
    readyTimeoutSec*: int
      ## How long ``startAndAwaitReady`` polls for ``incus exec -- true``.
    hostNixClient*: string
      ## The HOST's Nix client, resolved (through every symlink) into the
      ## store directory whose tools the shared-store guests execute (see
      ## ``EphemeralIncusSpec.shareHostNixStore``). Defaults to
      ## ``DefaultIncusHostNixClient``, the NixOS system profile's ``nix``.

  EphemeralIncusSpec* = object
    ## Inputs for one per-job ephemeral container.
    name*: string          ## container name (must be unique per job)
    baseImage*: string     ## base image alias/fingerprint to launch
                           ## from; empty ⇒ backend default ``baseImage``
    ephemeral*: bool       ## pass ``--ephemeral`` to ``incus launch``
                           ## so the daemon auto-removes the container
                           ## on stop (defence in depth; explicit
                           ## ``delete --force`` in stopAndCleanup is
                           ## still the reliable teardown)
    profiles*: seq[string] ## optional profiles (``--profile p``); empty
                           ## ⇒ the ``default`` profile
    userData*: string      ## optional bootstrap payload (GARM's rendered
                           ## runner registration script). NOTE: on incus
                           ## this is NOT consumed via cloud-init — the
                           ## guest API is served on ``/dev/incus/sock``
                           ## while a cloud-init built for LXD probes
                           ## ``/dev/lxd/sock``, so its datasource never
                           ## initialises and injected user-data is never
                           ## executed. The payload is instead delivered +
                           ## launched DETACHED via ``incus exec`` once the
                           ## container is exec-ready (see
                           ## ``injectAndRunBootstrap``). This field carries
                           ## the payload; the CLI drives the exec-injection.
    config*: Table[string, string]
      ## optional raw ``incus config set`` keys
      ## (e.g. ``security.nesting`` ,
      ## ``cloud-init.vendor-data``). Callers are trusted host-side
      ## controllers; guest input is never interpreted as config keys.
    securityNesting*: bool
      ## Operator-controlled nested-container capability. When true, the
      ## container is initialised STOPPED, then receives security.nesting and
      ## the mknod/setxattr syscall intercepts before its first start.
    nestedKvm*: bool
      ## Operator-controlled nested-virtualisation capability. When true, the
      ## container is initialised STOPPED, security.nesting is enabled, and a
      ## fixed /dev/kvm unix-char device is attached before its first start.
      ## The device path/type/mode are not caller-selectable.
    shareHostNixStore*: bool
      ## Operator-controlled shared Nix store (PM2). When true, the container
      ## is initialised STOPPED and receives, before its first start, the host
      ## ``/nix/store`` READ-ONLY and the host nix-daemon socket directory
      ## (``/nix/var/nix/daemon-socket``) read-write, under the fixed device
      ## names ``nixstore`` / ``nixdaemon``. After start, small wrappers in
      ## ``/usr/local/bin`` execute the host's own Nix client through the
      ## store mount with ``NIX_REMOTE=daemon``, so every guest build goes
      ## through the host daemon. Neither path is caller-selectable.
      ##
      ## Safe by design: the store bytes are immutable from the guest, and
      ## Incus's default idmap makes guest root an unprivileged host uid that
      ## is not in Nix's ``trusted-users``, so the daemon serves it as an
      ## UNTRUSTED client (``Trusted: 0``): it can build and add
      ## content-addressed paths but cannot change substituters or trusted
      ## keys. The residual risk is disk exhaustion, which the host bounds
      ## (``min-free`` / ``max-free``).
    reprobuildStore*: string
      ## Operator-controlled shared reprobuild CAS (PM3): when non-empty, this
      ## HOST directory is attached READ-WRITE before the first start under
      ## the fixed device name ``reprostore``. The CAS is content-addressed
      ## (BLAKE3), so a guest can add entries but cannot corrupt an existing
      ## one: a tampered blob hashes to a different digest. Must be an
      ## absolute, existing directory.
    reprobuildStoreGuestPath*: string
      ## In-guest mount point for ``reprobuildStore``. Empty ⇒ the host path.
    ownerToken*: string
      ## When non-empty, the container is created with the config key
      ## ``user.gosti.owner`` set to this value IN THE SAME ``incus
      ## launch``/``init`` call, and every later ``execInGuest``,
      ## ``copyToGuest``, ``copyFromGuest`` and ``stopAndCleanup`` on the
      ## handle first checks that the live container still carries it. A
      ## container with the same name that this run did not create -- a
      ## production runner, another gate's guest -- is refused rather than
      ## touched (the "per-run ownership" rule). Use a fresh random token per
      ## run.
    network*: string
      ## When non-empty, ``eth0`` is attached to this managed network
      ## (``incus launch … --network <name>``) instead of the profile's
      ## default bridge, so a gate can give its guest a network it created
      ## and owns (see ``createOwnedNetwork``).
    cloudInitUserData*: string
      ## GOSTI2 (crud create_vm --user-data): cloud-init user-data written to
      ## the instance's ``cloud-init.user-data`` key BEFORE its first start, so
      ## the image's NoCloud seed template (``/var/lib/cloud/seed/nocloud-net/
      ## user-data``, shipped by the ``images:<distro>/cloud`` variants)
      ## renders it at first boot. Distinct from ``userData`` (the GARM
      ## bootstrap payload, delivered over ``incus exec``). Non-empty selects
      ## the pre-start path and FAILS CLOSED (``InvalidSpecError``, container
      ## removed) when the image has no cloud-init user-data template — the
      ## key would otherwise be set and never read. Passed on stdin, never on
      ## argv.
    mounts*: seq[IncusDiskMount]
      ## GOSTI2 (crud create_vm --mount): host directories attached as
      ## ``disk`` devices (``gosti-mount-<i>``) before the first start.
      ## Non-empty selects the pre-start path.
    shareHostRunQuota*: bool
      ## Operator-controlled: give the container the HOST's RunQuota daemon,
      ## so builds in it lease CPU and memory from the host budget instead of
      ## running unbounded or under a daemon of their own. After the first
      ## start, the fixed ``proxy`` device ``runquota`` listens in the guest
      ## at the standard rendezvous (``/run/runquota/runquotad.sock``) and
      ## forwards each connection to the host endpoint (``RUNQUOTA_SOCKET``
      ## of THIS process when set, else the provisioned
      ## ``/run/runquota/runquotad.sock``), or to one of
      ## its class sockets (``runquotaHostSocket``). The proxy connects as
      ## this process's uid, so the host daemon reads the container's builds
      ## as the container's owner -- whoever ran gosti -- and admits them in
      ## that owner's share; the uid is not caller-selectable, and the host
      ## socket is limited to the daemon's own. Inside the guest, only root
      ## may connect, unless the guest has a ``runquota`` group and a
      ## ``runquota`` account: then the members of that group may
      ## (``runquotaGuestLayout``). See ``runquotaProxyDeviceArgs``.
    runquotaHostSocket*: string
      ## The host socket the rendezvous forwards to. Empty ⇒ the daemon's
      ## shared endpoint (``hostRunQuotaEndpoint()``). Otherwise it must be
      ## that endpoint or a class socket beside it (``class-<class>.sock``
      ## in the endpoint's directory; ``runquotaHostSocketProblem``), so a
      ## host whose CI work has a reserved class can put a container's
      ## builds in it: on a class socket every session gets the class.
      ## Requires ``shareHostRunQuota``. The create also refuses it when
      ## its directory is not one only root or the RunQuota daemon's
      ## account can write, or when a symlink or other non-socket sits at
      ## the path (``runquotaHostSocketTrustProblem``). The guest side is
      ## unchanged
      ## (``/run/runquota/runquotad.sock``), so clients in the guest need no
      ## configuration either way.
    runquotaSession*: string
      ## The RunQuota session group the container's builds join, written to
      ## the container's ``environment.RUNQUOTA_SESSION`` before the first
      ## start. Empty ⇒ this process's own ``RUNQUOTA_SESSION`` (the agent
      ## session or CI job that asked for the container), and none when that
      ## is unset too. Requires ``shareHostRunQuota`` or
      ## ``registerWithHostRunQuota`` (for a VM, the group its registration
      ## is held in). A group name only ranks work within its owner's share,
      ## so choosing one grants nothing.
    virtualMachine*: bool
      ## Create an Incus VIRTUAL MACHINE (``incus init --vm``) instead of a
      ## container. The image must be a VM image; exec and file transfer go
      ## through the Incus agent, as for containers.
    registerWithHostRunQuota*: bool
      ## VM only, operator-controlled: register the VM with the HOST's
      ## RunQuota daemon (``RUNQUOTA_SOCKET`` of this process, else the
      ## provisioned rendezvous) for its whole life. Before the first start a
      ## holder (``runquota vm hold``) registers the VM's shape --
      ## ``limits.cpu`` vCPUs and ``limits.memory``, both required -- and the
      ## create waits until the host grants it; after the start it reports
      ## the VM's process and vsock CID, and it releases the registration
      ## when that process exits (teardown). The host holds the VM's memory
      ## the whole time, and charges its vCPUs at their full count unless a
      ## RunQuota daemon in the guest links to it over vsock, in which case
      ## at what the guest's own leases hold. See ``runquota_vm``.
    runquotaCommand*: seq[string]
      ## The RunQuota client the holder runs; empty ⇒ ``GOSTI_RUNQUOTA_CMD``,
      ## else ``runquota`` on ``PATH``.
    runquotaWaitSec*: int
      ## How long the create waits for the host to grant the VM's shape;
      ## 0 ⇒ ``DefaultRunQuotaVmWaitSec``.

  IncusDiskMount* = object
    ## One host→guest bind share (an incus ``disk`` device).
    hostPath*: string      ## absolute host path (must exist)
    guestPath*: string     ## absolute in-guest mount point
    readOnly*: bool        ## ``readonly=true`` on the device
    shift*: bool
      ## ``shift=true`` on the device (``--mount host:guest:shift``): an
      ## idmapped mount, so guest uid/gid N reads and writes as host uid/gid
      ## N. OFF by default: unshifted, the unprivileged container's ids are
      ## mapped (guest root = host uid 1000000 on a stock idmap), so the guest
      ## can only write where that mapped uid may, and nothing it creates is
      ## owned by a real host account. With ``shift`` guest ROOT acts as host
      ## root inside the shared tree (it can create root-owned and setuid
      ## files there), so it is an explicit opt-in. Needs kernel idmapped-mount
      ## support for the source filesystem; without it ``incus start`` fails
      ## and the create is a backend-error with the container removed.

const
  DefaultIncusBaseImage* = "gosti-base"
  DefaultIncusStoragePool* = "default"
  DefaultIncusReadyTimeoutSec* = 60
  IncusCrudHandleKey* = "crud"
    ## ``VmHandle.extra`` marker for a container made by ``createInstance``.
  IncusBootstrapGuestPath* = "/root/garm-bootstrap.sh"
    ## In-guest path the bootstrap payload is delivered to (root-only, 0700).
  IncusHostNixStorePath* = "/nix/store"
    ## The host store shared read-only by ``shareHostNixStore``.
  IncusHostNixDaemonSocketDir* = "/nix/var/nix/daemon-socket"
    ## The host nix-daemon socket directory shared by ``shareHostNixStore``.
    ## Shared read-write because a guest must be able to ``connect()`` to the
    ## socket inside it; the daemon owns the Nix database and validates every
    ## path a guest adds.
  DefaultIncusHostNixClient* = "/run/current-system/sw/bin/nix"
    ## The host Nix client a shared-store guest executes (NixOS).
    ## ``/run/current-system`` is not shared into the guest, so the client is
    ## resolved to its ``/nix/store`` directory on the host first.
  IncusSharedNixClientDir* = "/usr/local/bin"
    ## Where the shared-store guest's Nix client wrappers are written. It is
    ## on the default ``PATH`` of every Debian/Ubuntu user and service,
    ## including the runner's systemd unit, which does not inherit the
    ## container's ``environment.*`` keys.
  IncusSharedNixClientTools* = ["nix", "nix-build", "nix-channel",
    "nix-collect-garbage", "nix-copy-closure", "nix-env", "nix-hash",
    "nix-instantiate", "nix-prefetch-url", "nix-shell", "nix-store"]
    ## The Nix entry points wrapped when the host client provides them. The
    ## same set, and the same wrapper body, as nixos-modules'
    ## ``garm-provider-gosti`` local Incus backend
    ## (``internal/backend/shared_nix_client.sh``), so a guest sees one
    ## contract whichever controller created it.
  IncusSharedNixClientScript* = """set -eu
nix_bin_dir="$1"
wrapper_dir="$2"
shift 2
mkdir -p "$wrapper_dir"
for tool in "$@"; do
  target="$nix_bin_dir/$tool"
  [ -x "$target" ] || continue
  rm -f "$wrapper_dir/$tool"
  printf '#!/bin/sh\nexport NIX_REMOTE=daemon\nexec "%s" "$@"\n' "$target" > "$wrapper_dir/$tool"
  chmod 0755 "$wrapper_dir/$tool"
done
test -x "$wrapper_dir/nix"
"""
    ## Runs IN the guest (``sh -c``) with the resolved host Nix bin dir, the
    ## wrapper dir and the tool names as positional arguments, so no
    ## caller-chosen text is ever interpolated into the script.
  IncusBootstrapLogPath* = "/var/log/garm-bootstrap.log"
    ## In-guest log the detached bootstrap's stdout/stderr is redirected to;
    ## deliberately NOT streamed back (the runner foregrounds and never ends).

proc resolveIncusCmd(incusCmd: seq[string]): seq[string] =
  ## Honour the ``GOSTI_INCUS_CMD`` env var (space-split) when the caller
  ## left the default. Lets the gate run under ``sudo incus`` in a session
  ## that pre-dates the ``incus-admin`` group grant without changing the
  ## production registration (plain ``incus``).
  if incusCmd != @["incus"]:
    return incusCmd
  let envCmd = getEnv("GOSTI_INCUS_CMD")
  if envCmd.len > 0:
    return envCmd.splitWhitespace()
  return incusCmd

proc newIncusBackend*(incusCmd: seq[string] = @["incus"],
                      baseImage: string = DefaultIncusBaseImage,
                      storagePool: string = DefaultIncusStoragePool,
                      execUser: string = "",
                      readyTimeoutSec: int =
                        DefaultIncusReadyTimeoutSec,
                      hostNixClient: string =
                        DefaultIncusHostNixClient): IncusBackend =
  ## Construct an IncusBackend. Defaults match the host layout: the
  ## ``gosti-base`` Debian image, the ``default`` storage pool, ``incus`` on
  ## PATH (overridable via ``GOSTI_INCUS_CMD``).
  result = IncusBackend(
    id: biIncus,
    hostPlatform: detectHostPlatform(),
    supportedGuests: {goLinux},
    incusCmd: resolveIncusCmd(incusCmd),
    baseImage: baseImage,
    storagePool: storagePool,
    execUser: execUser,
    readyTimeoutSec: readyTimeoutSec,
    hostNixClient: hostNixClient)

# ---------------------------------------------------------------------------
# Process invocation helper. Mirrors ``runProcessCapture`` in the other
# backend modules (standalone so this slice doesn't drag their deps).

proc runProcessCapture(cmd: seq[string], cwd: string = "",
                       timeoutSec: int = 0,
                       env: Table[string, string] = initTable[string, string](),
                       stdinData: string = ""): ExecResult =
  if cmd.len == 0:
    raise newException(ValueError, "runProcessCapture: empty cmd")
  when not defined(posix):
    let start = epochTime()
  var procEnv: StringTableRef = nil
  if env.len > 0:
    procEnv = newStringTable(modeStyleInsensitive)
    for k, v in env:
      procEnv[k] = v
  var p = startProcess(cmd[0], workingDir = cwd, args = cmd[1 .. ^1],
                       env = procEnv,
                       options = {poUsePath, poStdErrToStdOut})
  defer: p.close()
  # ALWAYS close the child's stdin (after writing any stdinData). Nim's
  # startProcess hands the child a stdin PIPE whose write end stays open until
  # we close it; leaving it open makes any tool that slurps an optional config
  # from a non-tty stdin block forever on EOF. ``incus create``/``launch`` does
  # exactly this — ``cmd/incus/create.go`` calls ``io.ReadAll(os.Stdin)`` when
  # stdin is not a terminal — so an un-closed stdin wedges every launch
  # indefinitely. Closing stdin gives the child immediate EOF.
  when defined(posix):
    # Bounded also for a child that prints nothing: ``incus init``, ``config
    # set``, ``start`` and ``delete`` are silent for as long as incusd is slow.
    result = superviseChild(p, stdinData, timeoutSec)
  else:
    block:
      let s = p.inputStream
      if s != nil:
        try:
          if stdinData.len > 0:
            s.write(stdinData)
          s.close()
        except CatchableError: discard
    let outStream = p.outputStream
    var stdout = ""
    let deadline = if timeoutSec > 0: epochTime() + timeoutSec.float else: 0.0
    while true:
      var chunk = newString(4096)
      let n = outStream.readData(addr chunk[0], chunk.len)
      if n > 0:
        chunk.setLen(n)
        stdout.add(chunk)
      elif n == 0:
        if not p.running:
          break
        if timeoutSec > 0 and epochTime() > deadline:
          p.terminate()
          return ExecResult(
            exitCode: -1,
            stdout: stdout,
            stderr: "gosti: process timed out after " & $timeoutSec & "s",
            elapsedMs: int((epochTime() - start) * 1000))
        sleep(50)
    let code = p.waitForExit(timeout = -1)
    ExecResult(
      exitCode: code,
      stdout: stdout,
      stderr: "",
      elapsedMs: int((epochTime() - start) * 1000))

# ---------------------------------------------------------------------------
# incus CLI primitives.

proc incusArgs(b: IncusBackend, sub: openArray[string]): seq[string] =
  ## Build a full ``<incusCmd...> <sub...>`` invocation.
  result = b.incusCmd
  for s in sub: result.add(s)

proc runIncus*(b: IncusBackend, sub: openArray[string],
               timeoutSec: int = 120,
               env: Table[string, string] = initTable[string, string](),
               stdinData: string = ""): ExecResult =
  runProcessCapture(b.incusArgs(sub), timeoutSec = timeoutSec,
                    env = env, stdinData = stdinData)

# ---- create-path timeouts and concurrency -----------------------------------
#
# The per-job create path (`init`/`launch`, the pre-start `config set`s and
# `start`) used fixed timeouts of 120 / 30 / 60 s. On a loaded host incusd
# serialises its operations and one CLI round-trip alone can take 15 s+, so a
# create that WOULD have succeeded was killed (exit -1), torn down and retried
# by the caller (GARM), which piled more operations onto the same incusd
# (observed on high-mem-server 2026-10-01 at load ~220: every Terraform-lane
# create failed this way). The timeouts are now operator-tunable with
# load-tolerant defaults, and creates of one base image can be capped host-wide.
#
#   GOSTI_INCUS_INIT_TIMEOUT_SEC    `incus init|launch`        (default 900)
#   GOSTI_INCUS_CONFIG_TIMEOUT_SEC  each pre-start `config set` (default 600)
#   GOSTI_INCUS_START_TIMEOUT_SEC   `incus start`               (default 300)
#   GOSTI_INCUS_KILLED_CREATE_WAIT_SEC  how long a create killed at its limit
#                                 keeps its slot while incusd finishes (240)
#   GOSTI_INCUS_CREATE_CONCURRENCY  max concurrent creates per base image on this
#                                 host (default 0 = unlimited); excess creates
#                                 wait for a slot rather than adding incusd load.
#   GOSTI_INCUS_CREATE_LOCK_DIR     where the slot lock files live (default
#                                 $RUNTIME_DIRECTORY, else the temp dir). Every
#                                 worker sharing a limit must see the same dir;
#                                 serve's workers inherit its environment.
const
  # Until 2026-12-28 no limit in this file held for a silent child, so calls
  # that ran past theirs usually succeeded late. The values below are chosen
  # to keep those working, from incusd operation ages sampled every ~5 min on
  # high-mem-server from 2026-11-22 to 12-25 at load 100-350. An age can
  # read up to 59 s high (incus gives minutes), and says nothing about how much
  # longer the operation went on.
  DefaultIncusInitTimeoutSec* = 900
    ## Oldest running create 496 s (n=275), and one init on 2026-12-06 ran
    ## past 600 s. GARM gives up on the whole create at 1200 s.
  DefaultIncusConfigTimeoutSec* = 600
    ## Oldest running instance update 200-260 s (n=509, p99 about 105 s).
  DefaultIncusStartTimeoutSec* = 300
    ## Oldest running start 76 s (n=93).
  IncusCreateSlotWaitMaxSec* = 600
    ## Longest wait for a create slot, however long an init may take. Raising
    ## the init limit must not also lengthen the queue: GARM gives up on slot
    ## wait and init together at 1200 s.
  DefaultIncusKilledCreateWaitSec* = 240
    ## How long a create whose client was killed at its limit keeps its slot,
    ## waiting for incusd to finish the operation, which nothing can cancel.
  IncusStopTimeoutSec* = 180
    ## Oldest running stop 80-140 s (n=90).
  IncusQueryTimeoutSec* = 120
    ## ``list``, ``info``, ``config get`` and the like. Bounded only from
    ## above: one sampler run (two lists, a 5 s pause, journals, ssh) took
    ## 16 s median, 34 s p99, and more than 72 s in 5 of 2271.
  IncusGuestSetupTimeoutSec* = 120
    ## One-shot ``incus exec`` of a short setup command. No exec operation
    ## older than 51 s was seen (n=346), client overhead not included.
  IncusExecProbeTimeoutSec* = 60
    ## One attempt of a readiness probe. Its loop has the real budget; a limit
    ## near one CLI round trip on a loaded host (15 s and more) could fail
    ## every attempt of a guest that is ready.
  IncusBulkTimeoutSec* = 3600
    ## Image publish/export/import and file push/pull. Not measured, except one
    ## ``incus publish`` of a runner image that was still packing after 8 min.

proc envSeconds(name: string, default: int): int =
  ## A positive integer from the environment, else ``default``.
  let v = getEnv(name).strip()
  if v.len == 0: return default
  try:
    let n = parseInt(v)
    result = (if n > 0: n else: default)
  except ValueError:
    result = default

proc incusInitTimeoutSec*(): int =
  envSeconds("GOSTI_INCUS_INIT_TIMEOUT_SEC", DefaultIncusInitTimeoutSec)
proc incusConfigTimeoutSec*(): int =
  envSeconds("GOSTI_INCUS_CONFIG_TIMEOUT_SEC", DefaultIncusConfigTimeoutSec)
proc incusCreateSlotWaitSec*(): int =
  min(incusInitTimeoutSec(), IncusCreateSlotWaitMaxSec)
proc incusKilledCreateWaitSec*(): int =
  envSeconds("GOSTI_INCUS_KILLED_CREATE_WAIT_SEC",
             DefaultIncusKilledCreateWaitSec)
proc incusStartTimeoutSec*(): int =
  envSeconds("GOSTI_INCUS_START_TIMEOUT_SEC", DefaultIncusStartTimeoutSec)
proc incusCreateConcurrency*(): int =
  envSeconds("GOSTI_INCUS_CREATE_CONCURRENCY", 0)
proc incusCreateLockDir*(): string =
  ## Writable by the serve user: /run/lock is root-only on NixOS, and the serve
  ## daemon runs unprivileged.
  result = getEnv("GOSTI_INCUS_CREATE_LOCK_DIR").strip()
  if result.len == 0: result = getEnv("RUNTIME_DIRECTORY").strip()
  if result.len == 0: result = getTempDir()

const CreateSlotBusy* = cint(-2)
  ## `acquireCreateSlot(failOpen = false)`: every slot stayed held for the whole
  ## wait, so the create must NOT start (a start would add an incusd operation
  ## that cannot be cancelled once past the image download).

proc createSlotPrefix*(base: string): string =
  ## Lock-file prefix for one base image: per base image is per GARM
  ## provider in practice (each provider maps its own image alias).
  var key = ""
  for c in base:
    key.add(if c.isAlphaNumeric or c in {'-', '_', '.'}: c else: '_')
  incusCreateLockDir() / ("gosti-incus-create-" & key)


when defined(posix):
  import std/posix
  proc c_flock(fd: cint, op: cint): cint {.importc: "flock",
                                            header: "<sys/file.h>".}
  const LockEx = cint(2)
  const LockNb = cint(4)

  proc acquireCreateSlot*(base: string, slots: int,
                          waitSec: int, failOpen = true): cint =
    ## Take one of ``slots`` host-wide flock slots for creates of ``base``.
    ## Returns the held fd (close it to release), or -1 when ``slots <= 0``
    ## (unlimited) or no slot freed up within ``waitSec`` (the create then
    ## proceeds unthrottled rather than failing the job). With
    ## ``failOpen = false`` a wait that times out returns ``CreateSlotBusy``
    ## instead, and the caller must refuse the create.
    if slots <= 0: return -1
    let prefix = createSlotPrefix(base)
    let deadline = epochTime() + waitSec.float
    while true:
      var opened = 0
      for i in 0 ..< slots:
        let fd = posix.open(cstring(prefix & "." & $i & ".lock"),
                            O_RDWR or O_CREAT or O_CLOEXEC, 0o666)
        if fd < 0: continue
        inc opened
        if c_flock(fd, LockEx or LockNb) == 0:
          return fd
        discard posix.close(fd)
      if opened == 0:
        # A throttle that silently never engages is worse than a loud one.
        stderr.writeLine("gosti: GOSTI_INCUS_CREATE_CONCURRENCY=" & $slots &
          " ignored: cannot open lock files under " & prefix.parentDir)
        return -1
      if epochTime() > deadline:
        return (if failOpen: cint(-1) else: CreateSlotBusy)
      sleep(1000)

  proc releaseCreateSlot*(fd: cint) =
    if fd >= 0: discard posix.close(fd)
elif defined(windows):
  import std/widestrs

  {.emit: """
#include <windows.h>
#include <io.h>
#include <fcntl.h>
#include <share.h>
#include <sys/stat.h>
#include <stdlib.h>
static int gosti_try_create_slot(const wchar_t *path, int *contended) {
  int fd = -1;
  unsigned long error = 0;
  *contended = 0;
  if (_wsopen_s(&fd, path, _O_RDWR | _O_CREAT | _O_NOINHERIT,
                _SH_DENYRW, _S_IREAD | _S_IWRITE) == 0) return fd;
  _get_doserrno(&error);
  *contended = error == ERROR_SHARING_VIOLATION || error == ERROR_LOCK_VIOLATION;
  return -1;
}
""".}
  proc tryCreateSlot(path: WideCString, contended: ptr cint): cint
    {.importc: "gosti_try_create_slot", nodecl.}
  proc closeCreateSlot(fd: cint): cint {.importc: "_close", header: "<io.h>".}

  proc acquireCreateSlot*(base: string, slots: int, waitSec: int,
                          failOpen = true): cint =
    ## A non-inherited CRT descriptor holds a Windows exclusive file share.
    ## A second open conflicts even in the same process; process exit releases
    ## the share automatically. This matches the POSIX flock lifetime.
    if slots <= 0: return -1
    let prefix = createSlotPrefix(base)
    let deadline = epochTime() + waitSec.float
    while true:
      var anyContended = false
      for i in 0 ..< slots:
        var contended: cint
        let path = newWideCString(prefix & "." & $i & ".lock")
        let fd = tryCreateSlot(path, addr contended)
        if fd >= 0: return fd
        anyContended = anyContended or contended != 0
      if not anyContended:
        stderr.writeLine("gosti: GOSTI_INCUS_CREATE_CONCURRENCY=" & $slots &
          " ignored: cannot open lock files under " & prefix.parentDir)
        return -1
      if epochTime() > deadline:
        return (if failOpen: cint(-1) else: CreateSlotBusy)
      sleep(1000)

  proc releaseCreateSlot*(fd: cint) =
    if fd >= 0: discard closeCreateSlot(fd)
else:
  proc acquireCreateSlot*(base: string, slots: int, waitSec: int,
                          failOpen = true): cint = -1
  proc releaseCreateSlot*(fd: cint) = discard

proc requireAnswer(b: IncusBackend, r: ExecResult, what: string) =
  ## A query ended at its time limit is "I do not know". Read as "absent" it
  ## would, for example, let a create go ahead, fail on the taken name, and
  ## delete the live container in its cleanup.
  if r.exitCode == -1:
    raise newGostiError($b.id, lpExec,
      "incus did not answer (" & what & "): " & r.stderr)

proc containerExists*(b: IncusBackend, name: string;
                      timeoutSec = IncusQueryTimeoutSec): bool =
  ## ``incus info <name>`` exits 0 iff the container is defined. Raises when
  ## incus does not answer in time.
  let r = b.runIncus(@["info", name], timeoutSec = timeoutSec)
  b.requireAnswer(r, "info " & name)
  r.exitCode == 0

proc listContainerNames*(b: IncusBackend): seq[string] =
  ## ``incus list --format csv -c n`` — every container the daemon knows
  ## about (running or stopped). Used by the ephemeral gate to assert NO
  ## residual per-job container survives teardown. Returns an empty seq on
  ## error. NOTE: this lists ALL containers on the host — callers assert
  ## only on their OWN job names, never on unrelated production containers.
  let r = b.runIncus(@["list", "--format", "csv", "-c", "n"], timeoutSec = IncusQueryTimeoutSec)
  if r.exitCode != 0:
    return @[]
  for line in r.stdout.splitLines():
    let s = line.strip()
    if s.len > 0:
      result.add(s)

proc containerState*(b: IncusBackend, name: string): string =
  ## ``incus list <name> --format csv -c s`` — the RUNNING/STOPPED status
  ## string, or "" when the container doesn't exist.
  let r = b.runIncus(@["list", name, "--format", "csv", "-c", "s"],
                     timeoutSec = IncusQueryTimeoutSec)
  b.requireAnswer(r, "list " & name)
  if r.exitCode != 0:
    return ""
  result = r.stdout.strip()

proc containerStateIfKnown(b: IncusBackend, name: string): string =
  ## ``containerState``, or "UNKNOWN" when incus did not answer.
  try: b.containerState(name)
  except GostiError: "UNKNOWN"

proc storageVolumeExists*(b: IncusBackend, name: string): bool =
  ## Whether a ``container/<name>`` storage volume still exists on the
  ## backend's pool. After ``incus delete --force`` the per-container
  ## volume must be gone — the ephemeral gate's no-residue assertion.
  let r = b.runIncus(@["storage", "volume", "list", b.storagePool,
                       "--format", "csv"], timeoutSec = IncusQueryTimeoutSec)
  if r.exitCode != 0:
    return false
  for line in r.stdout.splitLines():
    let cols = line.split(',')
    # Rows look like: ``container,<name>,,filesystem,<usedby>``.
    if cols.len >= 2 and cols[0].strip() == "container" and
       cols[1].strip() == name:
      return true
  false

const
  DefaultDestroyBudgetSec* = 240
    ## How long ``destroyContainerVerified`` keeps retrying one teardown.
    ## Bounded on purpose: the caller (GARM, through the provider) retries a
    ## FAILED delete with its own backoff, so a long ZFS-busy spell costs a few
    ## failed attempts rather than one request pinning a serve slot for half an
    ## hour. What must never happen is the old behaviour — reporting success.
  IncusDeleteTimeoutSec* = 300
    ## Per-attempt ``incus delete --force`` budget. The previous 60s was below
    ## what a ZFS ``destroy -r`` takes on a loaded pool, and the timeout path
    ## TERMINATED the client mid-delete — after the stop, before the destroy —
    ## which is precisely how a container is left STOPPED.
  IncusStopSettleBudgetSec* = 60
    ## How long to wait for a container to actually reach ``STOPPED`` after
    ## ``incus stop --force``, before giving up and falling back to the old
    ## fold-the-stop-into-the-delete behaviour. Bounded because a container
    ## that will not stop must not consume the whole destroy budget before a
    ## single delete has been attempted.
  IncusStopPollMs* = 500
    ## Poll interval while waiting for ``STOPPED``. Short: the wait is almost
    ## always sub-second, and the point of the wait is ordering, not patience.

proc deleteContainer*(b: IncusBackend, name: string): ExecResult =
  ## ``incus delete --force <name>`` — force-stop + delete in one shot.
  ## Idempotent-ish: incus returns non-zero for a missing container, which
  ## the caller treats as already-clean.
  b.runIncus(@["delete", "--force", name], timeoutSec = IncusDeleteTimeoutSec)

proc tryListContainers*(b: IncusBackend): InventoryResult =
  ## Every instance the incus daemon knows about, with its state — or
  ## ``ok = false`` when incus could not answer.
  ##
  ## Unlike ``listContainerNames`` (empty-on-error, fine for a no-residue
  ## ASSERTION) this is safe to act on: a daemon that is down, a socket this
  ## user cannot reach, or a missing ``incus`` binary is "I do not know", and
  ## is reported as such rather than as an empty host.
  var r: ExecResult
  try:
    r = b.runIncus(@["list", "--format", "csv", "-c", "ns"], timeoutSec = IncusQueryTimeoutSec)
  except CatchableError as err:
    return inventoryFailure("could not run incus: " & err.msg)
  if r.exitCode != 0:
    return inventoryFailure("incus list exited " & $r.exitCode & ": " &
                            r.stdout.strip() & r.stderr.strip())
  try:
    inventorySuccess(parseIncusListCsv(r.stdout))
  except ValueError as err:
    inventoryFailure(err.msg)

type
  IncusInstanceImage* = object
    ## One instance (container or VM, ANY state) and the image it was
    ## created from.
    name*: string
    project*: string
    image*: string
      ## ``volatile.base_image`` — the full image FINGERPRINT, which is also
      ## the file name incusd stores the image under
      ## (``<incus-dir>/images/<fingerprint>``, plus ``<fingerprint>.rootfs``
      ## for a split image). "" for an instance created without an image
      ## (``incus init --empty``).

proc parseIncusInstanceImages*(text: string): seq[IncusInstanceImage] =
  ## Parse ``incus list --format json``. RAISES ``ValueError`` on anything
  ## that is not an array of named instance objects: the caller deletes on
  ## the strength of this answer, so output it cannot read is "I do not
  ## know", never "no instances".
  var doc: JsonNode
  try:
    doc = parseJson(text)
  except CatchableError as err:
    raise newException(ValueError,
      "incus list --format json: unparseable output: " & err.msg)
  if doc.kind != JArray:
    raise newException(ValueError,
      "incus list --format json: expected a JSON array, got " & $doc.kind)
  for item in doc:
    if item.kind != JObject or not item.hasKey("name") or
        item["name"].kind != JString or item["name"].getStr().len == 0:
      raise newException(ValueError,
        "incus list --format json: an entry has no instance name")
    var entry = IncusInstanceImage(name: item["name"].getStr(),
      project: item{"project"}.getStr("default"))
    # `config` is the instance's own keys; `volatile.*` lives there. Fall
    # back to `expanded_config` rather than reading a missing key as "".
    for key in ["config", "expanded_config"]:
      let cfg = item{key}
      if cfg != nil and cfg.kind == JObject and
          cfg{"volatile.base_image"} != nil:
        entry.image = cfg["volatile.base_image"].getStr()
        break
    result.add(entry)

proc tryListInstanceImages*(b: IncusBackend):
    tuple[ok: bool; instances: seq[IncusInstanceImage]; message: string] =
  ## Every instance in EVERY project, in any state, with the image it was
  ## created from — or ``ok = false`` when incus could not answer.
  ##
  ## Same contract as ``tryListContainers`` and libvirt's
  ## ``tryListAllDomainNames``: a missing binary (``startProcess`` raises), a
  ## non-zero exit (daemon down, socket not reachable by this user, a project
  ## this user may not list) and output that does not parse all fold into
  ## ``ok = false``. An image file is shared by every project, so a listing
  ## scoped to one project would under-report its users; ``--all-projects``
  ## is not optional.
  var r: ExecResult
  try:
    r = b.runIncus(@["list", "--all-projects", "--format", "json"],
                   timeoutSec = IncusQueryTimeoutSec)
  except CatchableError as err:
    return (false, @[], "could not run " & b.incusCmd.join(" ") & ": " &
      err.msg)
  if r.exitCode != 0:
    let detail = (r.stdout.strip() & " " & r.stderr.strip()).strip()
    return (false, @[], b.incusCmd.join(" ") &
      " list --all-projects --format json exited " & $r.exitCode &
      (if detail.len > 0: ": " & detail else: ""))
  try:
    (true, parseIncusInstanceImages(r.stdout), "")
  except ValueError as err:
    (false, @[], err.msg)

const DefaultIncusDir* = "/var/lib/incus"

proc incusStateCandidates*(): seq[string] =
  ## Every path whose existence would mean an Incus daemon has (or had) state
  ## on this host: ``$INCUS_DIR`` and ``$INCUS_SOCKET`` when set (the client
  ## and daemon both honour them), plus the defaults ``/var/lib/incus`` and
  ## ``/run/incus``. The defaults are ALWAYS included, even when
  ## ``INCUS_DIR`` is set: this process's environment need not be the
  ## daemon's, and a candidate checked needlessly costs nothing while one
  ## skipped could read a populated host as empty.
  for name in ["INCUS_DIR", "INCUS_SOCKET"]:
    let v = getEnv(name).strip()
    if v.len > 0: result.add(v)
  for p in [DefaultIncusDir, "/run/incus"]:
    if p notin result: result.add(p)

proc pathMayExist(p: string): bool =
  ## True unless ``p`` PROVABLY does not exist. ``lstat`` failing with
  ## ENOENT/ENOTDIR is proof; any other failure (EACCES on a parent, EIO, …)
  ## is "cannot tell" and counts as present.
  when defined(posix):
    var st: Stat
    if lstat(p.cstring, st) == 0: return true
    let e = errno
    return e != ENOENT and e != ENOTDIR
  else:
    fileExists(p) or dirExists(p) or symlinkExists(p)

proc incusClientMissing*(b: IncusBackend): bool =
  ## True only when the configured command's EXECUTABLE provably does not
  ## exist: a bare name not found on ``PATH``, or a path that is not there.
  ## A wrapper (``sudo -n incus``) whose first word exists is not "missing" —
  ## it runs, and its failure is an ordinary enumeration failure.
  if b.incusCmd.len == 0: return true
  let exe = b.incusCmd[0]
  if exe.len == 0: return true
  if DirSep in exe or AltSep in exe:
    return not pathMayExist(exe)
  findExe(exe).len == 0

proc tryListHostInstanceImages*(b: IncusBackend;
    stateCandidates: seq[string] = incusStateCandidates()):
    tuple[ok: bool; instances: seq[IncusInstanceImage]; message: string] =
  ## ``tryListInstanceImages`` for a caller that deletes on the answer
  ## (``gosti layer``), with ONE extra way to reach "no instances": the
  ## ``incus`` client is not installed AND no Incus state exists on this
  ## host (none of ``stateCandidates`` may exist). With no daemon state there
  ## is no instance to reference any file, so the empty list is KNOWN, not
  ## guessed — which is what lets a libvirt-only host keep running
  ## ``gosti layer``. On success ``message`` then carries a note saying so.
  ##
  ## Every other shape still fails closed: a missing client with ANY state
  ## candidate present (or unstat-able) is ``ok = false`` — the daemon may
  ## have instances that cannot be listed — and a client that is present but
  ## cannot answer is ``ok = false`` whether or not state exists.
  if b.incusClientMissing():
    var present: seq[string]
    for p in stateCandidates:
      if pathMayExist(p): present.add(p)
    let cmd = b.incusCmd.join(" ")
    if present.len == 0:
      return (true, @[], "incus client (" & cmd & ") not installed and no " &
        "Incus state on this host (checked " & stateCandidates.join(", ") &
        "): no Incus instances exist")
    return (false, @[], "incus client (" & cmd & ") not installed, but " &
      "Incus state exists at " & present.join(", ") &
      ", so instances may exist that cannot be listed")
  b.tryListInstanceImages()

proc containerPresent(b: IncusBackend, name: string): bool =
  ## Exact-name presence check that RAISES when incus cannot answer. (``incus
  ## info`` would conflate "absent" with "daemon unreachable", and ``incus list
  ## <name>`` is a prefix filter.)
  let inv = b.tryListContainers()
  if not inv.ok:
    raise newGostiError($b.id, lpCleanup,
      "cannot determine whether container " & name & " exists: " & inv.message)
  for e in inv.entries:
    if e.name == name: return true
  false

const
  DefaultBusyDatasetReport* = "/run/incus-busy-dataset-guard/pins.json"
    ## Where the host's incus-busy-dataset-guard (infra
    ## services/incus-busy-dataset-guard.nix, a root timer) publishes which
    ## mount namespaces hold which container datasets. World-readable, so this
    ## unprivileged process can name a holder it could never find itself:
    ## finding one means reading every namespace's mount table as root.
    ## Overridable with ``GOSTI_INCUS_BUSY_DATASET_REPORT``.
  BusyReportMaxAgeSec* = 600
    ## How old the guard's report may be and still be trusted to say a pin is
    ## ``locked``. The guard runs every 2 minutes; a report older than five of
    ## its intervals means the guard has stopped, and a holder it named may
    ## have exited since. A stale report never makes a teardown fail fast; it
    ## still names the holder when the retry budget runs out.

proc describeBusyPin(pin: JsonNode): string =
  result = pin{"namespace"}.getStr() & " (" & pin{"kind"}.getStr()
  if pin.hasKey("pid"):
    result.add(": pid " & $pin{"pid"}.getInt() & " " & pin{"comm"}.getStr() &
      ", uid " & $pin{"uid"}.getInt() & ", unit " & pin{"unit"}.getStr() &
      ", age " & $pin{"age_seconds"}.getInt() & "s")
  result.add(")")

proc busyReportPath(): string =
  getEnv("GOSTI_INCUS_BUSY_DATASET_REPORT", DefaultBusyDatasetReport)

proc busyDatasetHolders*(name: string): string =
  ## One line naming what pins container ``name``'s dataset, from the guard's
  ## report; "" when the host runs no guard, the report is unreadable, or it
  ## lists no holder for ``name``. Never raises: this only enriches an error.
  let path = busyReportPath()
  if path.len == 0 or not fileExists(path):
    return ""
  try:
    let report = parseFile(path)
    var parts: seq[string]
    for pin in report{"pins"}.getElems():
      if pin{"container"}.getStr() != name:
        continue
      parts.add(describeBusyPin(pin))
    if parts.len == 0:
      return ""
    let age = int(epochTime()) - report{"generated"}.getInt()
    result = "held by mount namespace " & parts.join("; ") &
      " per " & path & " (" & $age & "s old)"
  except CatchableError:
    result = ""

proc lockedDatasetHolders*(name: string): string =
  ## Non-empty only when retrying the delete of ``name`` cannot help: the
  ## guard's report is fresh (``BusyReportMaxAgeSec``) and from a successful
  ## run, lists at least one pin for ``name``, and gives EVERY such pin
  ## ``release: "locked"``. A locked copy is one the guard tried to detach and
  ## the kernel refused (EINVAL: the mount is locked into a less privileged
  ## user namespace), so only the holding process's exit frees the dataset.
  ##
  ## Any other reason (``in_use``, ``error``, ``report_only``), a missing
  ## ``release`` field (a guard older than infra #2396), a mix of locked and
  ## other pins, or no usable report at all returns "", and the caller keeps
  ## retrying as before. Never raises.
  let path = busyReportPath()
  if path.len == 0 or not fileExists(path):
    return ""
  try:
    let report = parseFile(path)
    if not report{"success"}.getBool(false):
      return ""
    let age = int(epochTime()) - report{"generated"}.getInt()
    if age < 0 or age > BusyReportMaxAgeSec:
      return ""
    var parts: seq[string]
    for pin in report{"pins"}.getElems():
      if pin{"container"}.getStr() != name:
        continue
      if pin{"release"}.getStr() != "locked":
        return ""
      parts.add(describeBusyPin(pin))
    if parts.len == 0:
      return ""
    result = "held by locked mount namespace " & parts.join("; ") &
      " per " & path & " (" & $age & "s old)"
  except CatchableError:
    result = ""

const CreateOperationBusyNeedle* = "busy running a \"create\" operation"
  ## incusd's refusal to delete an instance whose create operation is still
  ## running. MEASURED on a real incus 7.0 daemon (2026-11-06): the operation
  ## ("Creating instance") reports ``may_cancel: true`` only while the image is
  ## still downloading; afterwards ``incus init`` answers SIGINT with "This
  ## operation can't be cancelled" and the operation runs to SUCCESS. So the
  ## only reliable way to a deletable instance is to wait the operation out.

proc createOperationIds(b: IncusBackend, name: string):
    tuple[known: bool, ids: seq[string]] =
  ## Ids of the running "Creating instance" operations whose resources name
  ## ``name``. ``known`` is false when incus could not tell us, and then an
  ## empty list does not mean that there is none.
  result.known = true
  let l = b.runIncus(@["operation", "list", "--format", "csv"], timeoutSec = IncusQueryTimeoutSec)
  if l.exitCode != 0: return (false, @[])
  for row in l.stdout.splitLines():
    let cols = row.split(',')
    # id,class,description,status,may_cancel,created
    if cols.len < 4 or cols[2] != "Creating instance" or
       cols[3].toUpperAscii() != "RUNNING":
      continue
    let s = b.runIncus(@["operation", "show", cols[0]], timeoutSec = IncusQueryTimeoutSec)
    if s.exitCode == 0:
      # exact entry: `- /1.0/instances/garm-ab` must not match garm-abc
      for ln in s.stdout.splitLines():
        let e = ln.strip().strip(chars = {'-', ' '})
        if e.split('?')[0] == "/1.0/instances/" & name:
          result.ids.add(cols[0])
          break
    elif "not found" notin (s.stdout & s.stderr).toLowerAscii():
      result.known = false     # not found: it ended since the list was read

proc waitCreateOperationsSec(b: IncusBackend, name: string,
                             maxSec: int): bool =
  ## Block until every running create operation of ``name`` has ended or
  ## ``maxSec`` has passed. True only when there WAS one and none is left
  ## running; false when none was found (nothing to wait for: the caller backs
  ## off as usual instead of retrying hot) or one is still running. The server-side
  ## ``/wait`` endpoint is used because ``incus operation`` has no ``wait``
  ## verb; a finished or purged operation answers "not found", which is also
  ## the success case.
  let ids = b.createOperationIds(name).ids
  if ids.len == 0: return false
  let t0 = epochTime()
  for id in ids:
    # one shared deadline for all ids, not maxSec each
    let left = maxSec - int(epochTime() - t0)
    if left < 1: break
    discard b.runIncus(@["query",
      "/1.0/operations/" & id & "/wait?timeout=" & $left],
      timeoutSec = left + 30)
  let after = b.createOperationIds(name)
  after.known and after.ids.len == 0

proc createEndedWithin(b: IncusBackend, name: string, maxSec: int): bool =
  ## Wait up to ``maxSec`` until incus SAYS that no create of ``name`` is
  ## running. An incusd too busy to answer is asked again: that is when a
  ## create is most likely to be still running.
  let deadline = epochTime() + maxSec.float
  while true:
    let ops = b.createOperationIds(name)
    if ops.known and ops.ids.len == 0: return true
    let left = int(deadline - epochTime())
    if left < 1: return false
    if ops.ids.len > 0:
      discard b.runIncus(@["query",
        "/1.0/operations/" & ops.ids[0] & "/wait?timeout=" & $left],
        timeoutSec = left + 30)
    sleep(1000)

proc destroyContainerVerified*(b: IncusBackend, name: string;
                               budgetSec = DefaultDestroyBudgetSec;
                               sleeper: proc (ms: int) = nil) =
  ## Delete ``name`` and PROVE it is gone, retrying transient failures with
  ## backoff. Absence (before or after) is success; anything else that
  ## outlives ``budgetSec`` RAISES, so ``ephemeral-destroy`` exits non-zero and
  ## the caller keeps the instance on its retry list instead of forgetting a
  ## container that still exists.
  ##
  ## ``sleeper`` is injectable so the unit gate can run the backoff schedule
  ## without waiting it out.
  let injected = sleeper != nil
  let doSleep = if injected: sleeper else: (proc (ms: int) = sleep(ms))
  let started = epochTime()
  var sleptMs = 0
  # Time spent = wall clock, plus the backoff an injected sleeper did not
  # really wait (so a test's schedule consumes the budget like production's).
  proc spentSec(): float =
    epochTime() - started + (if injected: sleptMs.float / 1000.0 else: 0.0)
  var delayMs = 2000
  var attempt = 0
  var lastOutput = ""

  # ── H7: SETTLE THE CONTAINER BEFORE DESTROYING IT ───────────────────────────
  #
  # `incus delete --force` folds the stop into the delete, so incusd starts
  # unmounting the container rootfs while its own stop is still tearing the
  # guest down. On a `security.nesting` + nested-KVM + Docker runner that rootfs
  # is referenced by hundreds of processes across dozens of mount namespaces,
  # and `zfs destroy -r` then loses the race with:
  #
  #     cannot destroy '<pool>/containers/<name>': dataset is busy
  #
  # Measured on high-mem-server 2026-10-17: 11 instances wedged for a MEDIAN OF
  # 169 MINUTES (max 174), 46-48 attempts each, every one that message. The
  # retry loop below is well-built and still could not win, because each attempt
  # recreated the same race. Retrying an ordering bug harder does not fix it.
  #
  # So: stop as a SEPARATE, COMPLETED step, confirm `STOPPED`, then delete
  # WITHOUT `--force`. That is the whole fix.
  #
  # FALLS BACK, deliberately. If the container will not reach `STOPPED` inside
  # `IncusStopSettleBudgetSec` we still issue the old `delete --force`: a
  # container that cannot stop must not become a container nobody ever tries to
  # delete. The fallback is also what keeps this change safe for the
  # non-GARM callers' expectations — worst case we behave exactly as before.
  proc settled(): bool =
    ## Best-effort stop-and-wait. True when the container is confirmed
    ## `STOPPED` (so a plain `delete` is correct), false when it is not — or
    ## when incus could not tell us, which must not be read as stopped.
    let state = b.containerStateIfKnown(name)
    if state.len == 0 or state == "UNKNOWN":
      return false
    if state == "STOPPED":
      return true
    # `stop --force` rather than a graceful stop: these are ephemeral CI
    # runners whose job is already over by the time teardown runs, and a
    # graceful shutdown on a loaded host is exactly the latency this defect
    # is made of.
    discard b.runIncus(@["stop", "--force", name], timeoutSec = IncusStopTimeoutSec)
    var waitedMs = 0
    while waitedMs < IncusStopSettleBudgetSec * 1000:
      let s = b.containerStateIfKnown(name)
      if s == "UNKNOWN": return false
      # Gone entirely is also settled — the delete below no-ops on absence.
      if s.len == 0 or s == "STOPPED":
        return true
      doSleep(IncusStopPollMs)
      waitedMs += IncusStopPollMs
      sleptMs += IncusStopPollMs
    false

  while true:
    if not b.containerPresent(name):
      return
    inc attempt
    let wasSettled = settled()
    let args =
      if wasSettled: @["delete", name]
      else: @["delete", "--force", name]
    let r = b.runIncus(args, timeoutSec = IncusDeleteTimeoutSec)
    lastOutput = (r.stdout & r.stderr).strip()
    if r.exitCode == 0 and not b.containerPresent(name):
      return
    # A dataset pinned only by LOCKED mount copies stays busy until the
    # processes holding them exit, which can be days (2026-11-16..18: three
    # leaked sandboxes pinned garm-* datasets on two hosts until they were
    # ended by hand). Retrying cannot win, so fail now and say what to end.
    # GARM retries the failed delete with its own backoff.
    if "dataset is busy" in lastOutput.toLowerAscii():
      let locked = lockedDatasetHolders(name)
      if locked.len > 0:
        stderr.writeLine("[gosti] incus delete " & name & " attempt " &
          $attempt & " failed: dataset is busy and every holder is locked; " &
          "not retrying")
        raise newGostiError($b.id, lpCleanup,
          "incus delete " & name & " cannot complete: its dataset is busy " &
          "and every holder is a locked mount copy, " & locked & ". This " &
          "will not clear until that holder ends; not retrying (gave up " &
          "after " & $attempt & " attempt(s); last output: " & lastOutput & ")")
    let transient = isTransientIncusDeleteError(lastOutput) or r.exitCode == -1
    # Record WHICH shape was used. An operator reading
    # `docs/CI-Runner-Fleet-Status.md`'s H7 section needs to tell at a glance
    # whether a wedged teardown came from the settled path or from the
    # fold-the-stop fallback, because they have different causes: the first
    # means the rootfs is pinned by something outside the container, the second
    # means the container would not stop.
    stderr.writeLine("[gosti] incus delete " & name & " attempt " &
      $attempt & " (" & (if wasSettled: "stopped-first" else: "--force fallback") &
      ") failed (exit " & $r.exitCode & ", " &
      (if transient: "transient" else: "unexpected") & "): " & lastOutput)
    if spentSec() + (delayMs.float / 1000.0) > budgetSec.float:
      break
    # The delete was refused because the instance's CREATE is still running
    # (GARM gave up on it at its deadline). Backing off cannot help: wait the
    # operation out, bounded by what is left of the budget, then retry at once.
    if CreateOperationBusyNeedle in lastOutput:
      let left = max(1, int(budgetSec.float - spentSec()))
      if b.waitCreateOperationsSec(name, left):
        continue
      if spentSec() > budgetSec.float:
        break
    doSleep(delayMs)
    sleptMs += delayMs
    delayMs = min(delayMs * 2, 30_000)
  # A busy dataset that outlives the budget is almost never a teardown race:
  # another mount namespace holds a copy of the rootfs. Name it when the host's
  # guard has, so the provider's log (and GARM's) says what to end.
  var holders = ""
  if "dataset is busy" in lastOutput.toLowerAscii():
    holders = busyDatasetHolders(name)
  raise newGostiError($b.id, lpCleanup,
    "incus delete " & name & " did not complete after " & $attempt &
    " attempt(s) in " & $budgetSec & "s; the container still exists " &
    "(last output: " & lastOutput & ")" &
    (if holders.len > 0: "; " & holders else: ""))

proc startContainer*(b: IncusBackend, name: string) =
  ## Start an existing container without replacing it. Already-running is a
  ## successful no-op; a missing container remains a hard operator error.
  let state = b.containerState(name)
  if state.len == 0:
    raise newGostiError($b.id, lpStartup,
      "IncusBackend.startContainer: container not found: " & name)
  if state == "RUNNING":
    return
  let r = b.runIncus(@["start", name], timeoutSec = incusStartTimeoutSec())
  if r.exitCode != 0:
    raise newGostiError($b.id, lpStartup,
      "incus start " & name & " failed (exit " & $r.exitCode & "): " &
      r.stdout)

proc stopContainer*(b: IncusBackend, name: string) =
  ## Stop an existing container without deleting its storage or snapshots.
  let state = b.containerState(name)
  if state.len == 0:
    raise newGostiError($b.id, lpCleanup,
      "IncusBackend.stopContainer: container not found: " & name)
  if state == "STOPPED":
    return
  let r = b.runIncus(@["stop", "--force", name], timeoutSec = IncusStopTimeoutSec)
  if r.exitCode != 0:
    raise newGostiError($b.id, lpCleanup,
      "incus stop " & name & " failed (exit " & $r.exitCode & "): " &
      r.stdout)

# ---------------------------------------------------------------------------
# Network + NIC-device primitives — the S2 (network-primitive) surface. These
# map Incus managed networks and per-container NIC attachment onto the CLI in
# the same style the deployment rehearsal wires the topology (managed bridge
# with ``ipv4.nat`` + ``ipv6.address=none``; extra segments attached as
# ``eth1``/``eth2`` NIC devices). Each is a thin ``runIncus`` wrapper following
# the existing error-raising convention; ``networkExists`` / ``listNetworks`` /
# ``listDevices`` let the resource driver's ``observe`` check existence first so
# apply stays idempotent-friendly.

const
  IncusOwnerKey* = "user.gosti.owner"
    ## The config key that records which run created a container or a
    ## managed network (``EphemeralIncusSpec.ownerToken``,
    ## ``createOwnedNetwork``).

proc containerOwnerToken*(b: IncusBackend, name: string): string =
  ## The ``user.gosti.owner`` value of a container, or "" when it has none
  ## or does not exist. Raises when incus does not answer in time.
  let r = b.runIncus(@["config", "get", name, IncusOwnerKey],
                     timeoutSec = IncusQueryTimeoutSec)
  b.requireAnswer(r, "config get " & name)
  if r.exitCode != 0: "" else: r.stdout.strip()

proc requireContainerOwner*(b: IncusBackend, vm: VmHandle) =
  ## Refuse to act on a container whose live owner token is not the one
  ## this handle was created with. A handle created without a token is
  ## not checked (the pre-existing contract for callers that do not opt
  ## in).
  let want = vm.extra.getOrDefault("ownerToken")
  if want.len == 0: return
  let have = b.containerOwnerToken(vm.name)
  if have != want:
    raise newGostiError($b.id, lpExec,
      "incus container '" & vm.name & "' is not owned by this run (" &
      IncusOwnerKey & " is '" & have & "'); refusing to touch it")

proc networkExists*(b: IncusBackend, name: string): bool =
  ## ``incus network info <name>`` exits 0 iff the managed network is defined.
  let r = b.runIncus(@["network", "info", name], timeoutSec = IncusQueryTimeoutSec)
  b.requireAnswer(r, "network info " & name)
  r.exitCode == 0

proc createNetwork*(b: IncusBackend, name, cidr: string;
                    config: Table[string, string] =
                      initTable[string, string]()): ExecResult =
  ## ``incus network create <name> ipv4.address=<cidr> ipv4.nat=true
  ##   ipv6.address=none [<k>=<v> ...]`` — a managed bridge with the topology's
  ## network config style (the deployment rehearsal uses ipv4.nat + ipv6 none).
  ## ``cidr`` is passed verbatim as ``ipv4.address`` (Incus reads a CIDR-form
  ## address as the gateway + subnet). Extra ``config`` keys are appended as
  ## additional ``k=v`` settings (they override the defaults if they repeat a
  ## key, since Incus takes the last value). Raises on non-zero exit.
  if name.len == 0:
    raise newException(ValueError, "createNetwork: empty name")
  if cidr.len == 0:
    raise newException(ValueError, "createNetwork: empty cidr")
  var sub = @["network", "create", name,
              "ipv4.address=" & cidr,
              "ipv4.nat=true",
              "ipv6.address=none"]
  for k, v in config:
    sub.add(k & "=" & v)
  result = b.runIncus(sub, timeoutSec = IncusQueryTimeoutSec)
  if result.exitCode != 0:
    raise newGostiError($b.id, lpProvisioning,
      "incus network create " & name & " failed (exit " &
      $result.exitCode & "): " & result.stdout)

proc deleteNetwork*(b: IncusBackend, name: string): ExecResult =
  ## ``incus network delete <name>``. Idempotent-ish: Incus returns non-zero
  ## for a missing network, which the caller treats as already-clean.
  b.runIncus(@["network", "delete", name], timeoutSec = IncusQueryTimeoutSec)

proc listNetworks*(b: IncusBackend): seq[string] =
  ## ``incus network list --format csv -c n`` — every network the daemon knows
  ## about (managed + the physical/unmanaged ones it can see). Returns an empty
  ## seq on error. NOTE: this lists ALL networks on the host — callers assert
  ## only on their OWN throwaway names, never on live bridges (incusbr0/lxdbr0).
  let r = b.runIncus(@["network", "list", "--format", "csv", "-c", "n"],
                     timeoutSec = IncusQueryTimeoutSec)
  if r.exitCode != 0:
    return @[]
  for line in r.stdout.splitLines():
    let s = line.strip()
    if s.len > 0:
      result.add(s)

proc networkConfigGet*(b: IncusBackend, name, key: string): string =
  ## ``incus network get <name> <key>`` — a single managed-network config
  ## value (e.g. ``ipv4.address``), stripped. Empty on error / unset. Lets a
  ## caller assert the CIDR actually took effect.
  let r = b.runIncus(@["network", "get", name, key], timeoutSec = IncusQueryTimeoutSec)
  b.requireAnswer(r, "network get " & name)
  if r.exitCode != 0:
    return ""
  result = r.stdout.strip()

proc createOwnedNetwork*(b: IncusBackend, name, cidr, ownerToken: string;
                         config: Table[string, string] =
                           initTable[string, string]()): ExecResult =
  ## ``createNetwork`` that records ``ownerToken`` in the network's
  ## ``user.gosti.owner`` key, and refuses a name that already exists.
  if ownerToken.len == 0:
    raise newException(ValueError, "createOwnedNetwork: empty ownerToken")
  if b.networkExists(name):
    raise newGostiError($b.id, lpProvisioning,
      "incus network '" & name & "' already exists; an owned network must " &
      "be created by this run")
  var cfg = config
  cfg[IncusOwnerKey] = ownerToken
  b.createNetwork(name, cidr, cfg)

proc deleteOwnedNetwork*(b: IncusBackend, name, ownerToken: string): ExecResult =
  ## Delete ``name`` only if its ``user.gosti.owner`` equals
  ## ``ownerToken``; raise otherwise. A network that is already gone is a
  ## clean no-op (exit 0, empty output).
  if not b.networkExists(name):
    return ExecResult(exitCode: 0)
  let have = b.networkConfigGet(name, IncusOwnerKey)
  if ownerToken.len == 0 or have != ownerToken:
    raise newGostiError($b.id, lpCleanup,
      "incus network '" & name & "' is not owned by this run (" &
      IncusOwnerKey & " is '" & have & "'); refusing to delete it")
  b.deleteNetwork(name)

proc addDeviceToContainer*(b: IncusBackend, container, nic,
                           network: string): ExecResult =
  ## ``incus config device add <container> <nic> nic network=<network>
  ##   name=<nic>`` — attach a managed-network NIC to a container as device
  ## ``<nic>`` with the in-guest interface name ``<nic>`` (matching the
  ## rehearsal's ``eth1``/``eth2`` additional-segment wiring). Raises on
  ## non-zero exit.
  if container.len == 0 or nic.len == 0 or network.len == 0:
    raise newException(ValueError,
      "addDeviceToContainer: container/nic/network must be non-empty")
  let r = b.runIncus(@["config", "device", "add", container, nic, "nic",
                       "network=" & network, "name=" & nic], timeoutSec = incusConfigTimeoutSec())
  if r.exitCode != 0:
    raise newGostiError($b.id, lpProvisioning,
      "incus config device add " & container & " " & nic & " failed (exit " &
      $r.exitCode & "): " & r.stdout)
  result = r

proc removeDevice*(b: IncusBackend, container, nic: string): ExecResult =
  ## ``incus config device remove <container> <nic>``. Idempotent-ish:
  ## removing a missing device returns non-zero, treated as already-clean.
  b.runIncus(@["config", "device", "remove", container, nic], timeoutSec = incusConfigTimeoutSec())

proc listDevices*(b: IncusBackend, container: string): seq[string] =
  ## ``incus config device list <container>`` — the NIC/disk/... device names
  ## explicitly attached to the container (one per line). Returns an empty seq
  ## on error. Used to assert a declared NIC actually attached.
  let r = b.runIncus(@["config", "device", "list", container], timeoutSec = IncusQueryTimeoutSec)
  b.requireAnswer(r, "config device list " & container)
  if r.exitCode != 0:
    return @[]
  for line in r.stdout.splitLines():
    let s = line.strip()
    if s.len > 0:
      result.add(s)

# ---------------------------------------------------------------------------
# provisionEphemeralClone + teardown (the per-job core).

const
  IncusLimitsCpuKey* = "limits.cpu"
  IncusLimitsMemoryKey* = "limits.memory"
  IncusRawLxcKey* = "raw.lxc"

proc incusEphemeralLimits*(cpus, memoryMB: int; cpuIdle = false;
                           memoryLowMB = 0): Table[string, string] =
  ## The ``incus config`` keys that bound one per-job container's resources.
  ##
  ## ``cpus > 0`` ⇒ ``limits.cpu = "<cpus>"`` (a CPU COUNT: incusd pins the
  ## container to that many host CPUs, so ``nproc`` inside it — and every
  ## ``make -j$(nproc)`` / ``cargo`` / ``nix build --cores 0`` sized from it —
  ## reports the cap rather than the whole host). ``memoryMB > 0`` ⇒
  ## ``limits.memory = "<memoryMB>MiB"``. A zero/negative value sets no key,
  ## so a caller that passes neither gets an empty table and a container that
  ## is byte-identical to one created without limits.
  ##
  ## ``cpuIdle`` ⇒ the container's cgroup runs ``cpu.idle = 1``: it gets CPU
  ## only when no normal task wants it, and takes every core nobody else
  ## does. ``memoryLowMB > 0`` ⇒ ``memory.low`` protects that much of its
  ## working set from reclaim. incus exposes neither, so both are ``raw.lxc``
  ## cgroup2 lines. Its own ``limits.cpu.priority`` maps 0..10 onto
  ## ``cpu.weight`` 90..100, too narrow to give priority (infra
  ## docs/CI-Runner-Priority.md §4, measured on incus 7.0.1).
  result = initTable[string, string]()
  if cpus > 0:
    result[IncusLimitsCpuKey] = $cpus
  if memoryMB > 0:
    result[IncusLimitsMemoryKey] = $memoryMB & "MiB"
  var rawLxc: seq[string]
  if cpuIdle:
    rawLxc.add("lxc.cgroup2.cpu.idle = 1")
  if memoryLowMB > 0:
    rawLxc.add("lxc.cgroup2.memory.low = " & $(memoryLowMB * 1024 * 1024))
  if rawLxc.len > 0:
    result[IncusRawLxcKey] = rawLxc.join("\n")

proc hasResourceLimits(spec: EphemeralIncusSpec): bool =
  spec.config.hasKey(IncusLimitsCpuKey) or
    spec.config.hasKey(IncusLimitsMemoryKey)

proc applyConfig(b: IncusBackend, name: string, spec: EphemeralIncusSpec) =
  ## Apply any raw ``incus config set`` keys from ``spec.config``.
  ##
  ## NOTE: ``spec.userData`` is deliberately NOT written to
  ## ``cloud-init.user-data`` here. On incus the guest API lives on
  ## ``/dev/incus/sock`` while the golden's cloud-init probes
  ## ``/dev/lxd/sock``, so its datasource never comes up and the injected
  ## user-data is never executed. The bootstrap payload is instead delivered
  ## and launched over ``incus exec`` after the container is exec-ready — see
  ## ``injectAndRunBootstrap``. Keeping the token OUT of the container config
  ## (``incus config show`` would otherwise expose it) is a bonus.
  for k, v in spec.config:
    let r = b.runIncus(@["config", "set", name, k, v],
                       timeoutSec = incusConfigTimeoutSec())
    if r.exitCode != 0:
      raise newGostiError($b.id, lpProvisioning,
        "incus config set " & k & " failed (exit " & $r.exitCode & "): " &
        r.stdout)

proc setRequiredConfig(b: IncusBackend, name, key, value: string) =
  # ``--`` ends incus's options, so a value (a RunQuota session group a
  # caller chose, say) that starts with ``-`` is read as part of the
  # setting, not as an option.
  # The ``<key>=<value>`` form: incus deprecates the separate-arguments
  # one. Incus splits at the FIRST ``=``, so a value may contain ``=``.
  let r = b.runIncus(@["config", "set", "--", name, key & "=" & value],
                     timeoutSec = incusConfigTimeoutSec())
  if r.exitCode != 0:
    raise newGostiError($b.id, lpProvisioning,
      "incus config set " & key & " failed (exit " & $r.exitCode & "): " &
      r.stdout)

proc applyOperatorCapabilities(b: IncusBackend, name: string,
                               spec: EphemeralIncusSpec) =
  ## Apply the fixed, operator-selected capability set while the container is
  ## still stopped. These booleans intentionally do not expose arbitrary
  ## device paths, device types, modes, or Incus config values.
  if spec.securityNesting:
    for key in ["security.nesting",
                "security.syscalls.intercept.mknod",
                "security.syscalls.intercept.setxattr"]:
      b.setRequiredConfig(name, key, "true")
  elif spec.nestedKvm:
    # Nested KVM implies nesting, but does not need the Docker-specific
    # mknod/setxattr intercepts unless securityNesting was selected too.
    b.setRequiredConfig(name, "security.nesting", "true")

  if spec.nestedKvm:
    let r = b.runIncus(@["config", "device", "add", name, "kvm", "unix-char",
                         "source=/dev/kvm", "path=/dev/kvm", "mode=0666"],
                       timeoutSec = incusConfigTimeoutSec())
    if r.exitCode != 0:
      raise newGostiError($b.id, lpProvisioning,
        "incus config device add kvm failed (exit " & $r.exitCode & "): " &
        r.stdout)

proc awaitExecReady(b: IncusBackend, name, purpose: string) =
  ## Poll ``incus exec <name> -- true`` for up to ``readyTimeoutSec``; raise
  ## a ``GostiError`` naming ``purpose`` when the container never answers.
  let deadline = epochTime() + b.readyTimeoutSec.float
  while epochTime() < deadline:
    let r = b.runIncus(@["exec", name, "--", "true"], timeoutSec = IncusExecProbeTimeoutSec)
    if r.exitCode == 0:
      return
    sleep(200)
  raise newGostiError($b.id, lpStartup,
    "incus container " & name & " did not become exec-ready for " & purpose)

proc hasSharedStores(spec: EphemeralIncusSpec): bool =
  spec.shareHostNixStore or spec.reprobuildStore.len > 0

proc sharedStoreDevices*(spec: EphemeralIncusSpec):
    seq[tuple[device: string, mount: IncusDiskMount]] =
  ## The fixed ``disk`` devices the PM2/PM3 shared stores attach, in order.
  ## The device names match nixos-modules' ``garm-provider-gosti`` local
  ## Incus backend, so ``incus config show`` reads the same on every host.
  if spec.shareHostNixStore:
    result.add((device: "nixstore", mount: IncusDiskMount(
      hostPath: IncusHostNixStorePath, guestPath: IncusHostNixStorePath,
      readOnly: true)))
    result.add((device: "nixdaemon", mount: IncusDiskMount(
      hostPath: IncusHostNixDaemonSocketDir,
      guestPath: IncusHostNixDaemonSocketDir)))
  if spec.reprobuildStore.len > 0:
    let guest =
      if spec.reprobuildStoreGuestPath.len > 0: spec.reprobuildStoreGuestPath
      else: spec.reprobuildStore
    result.add((device: "reprostore", mount: IncusDiskMount(
      hostPath: spec.reprobuildStore, guestPath: guest)))

proc diskDeviceArgs(container, device: string, m: IncusDiskMount):
    seq[string] =
  result = @["config", "device", "add", container, device, "disk",
             "source=" & m.hostPath, "path=" & m.guestPath]
  if m.readOnly: result.add("readonly=true")
  if m.shift: result.add("shift=true")

proc attachSharedStores(b: IncusBackend, name: string,
                        spec: EphemeralIncusSpec) =
  ## Attach the PM2/PM3 shared stores while the container is still stopped,
  ## so they are present before cloud-init or the runner bootstrap runs.
  for d in sharedStoreDevices(spec):
    let r = b.runIncus(diskDeviceArgs(name, d.device, d.mount),
                       timeoutSec = incusConfigTimeoutSec())
    if r.exitCode != 0:
      raise newGostiError($b.id, lpProvisioning,
        "incus config device add " & d.device & " (" & d.mount.hostPath &
        " -> " & d.mount.guestPath & ", readonly=" & $d.mount.readOnly &
        ") failed (exit " & $r.exitCode & "): " & r.stdout)

# ---------------------------------------------------------------------------
# The host RunQuota daemon inside a container (``shareHostRunQuota``).
#
# WHY A PROXY DEVICE AND NOT A BIND MOUNT. A provisioned host's rendezvous
# directory is ``0750 runquota:runquota``: the kernel admits members of the
# ``runquota`` group and nobody else. An unprivileged container's processes
# are host uids from the container's idmap (guest root is host uid 1000000 on
# a stock idmap), in no host group, so a bind-mounted socket or directory is
# one they cannot ``connect(2)`` to. Granting them the group would need a
# host idmap entry for it, which is host configuration, not a per-container
# choice. An Incus ``proxy`` device instead runs a forwarder (``forkproxy``)
# ON THE HOST that drops to ``security.uid`` / ``security.gid`` and holds
# exactly those credentials with no supplementary groups, and listens INSIDE
# the guest. So:
#
# * reachability: the forwarder connects as the container's OWNER (this
#   process's uid) with the rendezvous directory's group when the owner is a
#   member of it (``runquotaProxyGid``), so it reaches the host socket exactly
#   when the owner could;
# * attribution: the host daemon reads SO_PEERCRED from the forwarder, so
#   every build in the container is the owner's -- in the owner's share
#   between users, and able to join the owner's session groups -- and never
#   some host-mapped uid no account has, nor root;
# * no escalation: the uid is this process's own and the gid one it already
#   holds, so the container can reach nothing its owner could not.
#
# The device is added AFTER the first start: a guest init that mounts a
# fresh tmpfs on ``/run`` would otherwise hide a listener created before it.
# Per-job containers are never restarted; one that is restarted gets its
# listener back from Incus but may have it hidden the same way.
# ---------------------------------------------------------------------------

const
  IncusRunQuotaDevice* = "runquota"
    ## The fixed name of the ``proxy`` device that carries the rendezvous.
  IncusRunQuotaGuestDir* = "/run/runquota"
  IncusRunQuotaGuestSocket* = "/run/runquota/runquotad.sock"
    ## The standard Linux rendezvous, so a client in the guest finds the
    ## daemon with no configuration (RunQuota's endpoint discovery).
  IncusRunQuotaSessionKey* = "environment.RUNQUOTA_SESSION"
  # ``DefaultRunQuotaHostEndpoint``, ``hostRunQuotaEndpoint``,
  # ``runquotaSessionProblem`` and the class-socket rule live in
  # ``runquota_rendezvous`` (re-exported here), which serve's exec policy
  # shares.

proc effectiveRunQuotaHostSocket*(spec: EphemeralIncusSpec): string =
  ## The host socket the rendezvous forwards to: the spec's, else the
  ## daemon's shared endpoint.
  if spec.runquotaHostSocket.len > 0: spec.runquotaHostSocket
  else: hostRunQuotaEndpoint()

proc effectiveRunQuotaSession*(spec: EphemeralIncusSpec): string =
  ## The group the container's builds join: the spec's, else this process's
  ## own ``RUNQUOTA_SESSION``.
  if spec.runquotaSession.len > 0: spec.runquotaSession
  else: getEnv("RUNQUOTA_SESSION")

proc runquotaProxyGid*(endpointDirGid, egid: int64;
                       groups: openArray[int64]): int64 =
  ## The gid the forwarder connects with. It holds no supplementary groups,
  ## so the one gid must be the one that opens the rendezvous: the endpoint
  ## directory's group when this process is a member of it (a provisioned
  ## host: ``runquota``), else this process's effective gid. Never a group
  ## this process does not already hold.
  if endpointDirGid >= 0 and (endpointDirGid == egid or endpointDirGid in groups):
    endpointDirGid
  else:
    egid

# ---------------------------------------------------------------------------
# Who may connect INSIDE the guest.
#
# A RunQuota client checks the rendezvous before it connects, and what it
# checks depends on the machine it runs on (``runquota_ipc``'s rendezvous
# policy, the same rule the host's own clients follow):
#
# * no ``runquota`` group: the single-user layout -- directory ``0700`` and
#   socket ``0600``, owned by the ``runquota`` account if there is one, else
#   by the client itself. For guest root in a guest with neither, that is a
#   root-owned ``0700`` directory, and only root may connect.
# * a ``runquota`` group: the shared layout -- the directory must be exactly
#   ``0750``, in group ``runquota``, owned by the ``runquota`` account when
#   one exists and otherwise by the client itself. Members of the group
#   connect to a ``0660`` socket in that group.
#
# A CI job runs as an unprivileged guest user (a runner image's ``runner``),
# which the single-user layout shuts out. An image whose jobs must lease
# therefore carries a ``runquota`` group with that user in it AND a
# ``runquota`` system account, and the rendezvous is created for them. The
# account is not optional: with the group alone, every client expects the
# directory to be owned by ITSELF, so root and ``runner`` would each refuse
# the directory the other accepts. Likewise an account without the group
# leaves every client expecting the account to own a ``0700`` directory that
# only it could enter. So a guest with exactly one of the two fails the
# create instead of getting a rendezvous some of its clients refuse.
#
# The ids are resolved inside the guest (``getent``, or the account files in a
# guest without it) every time the device is added: nothing assumes the image
# and the host, or two images, agree on them. Two limits of that lookup:
#
# * glibc's ``getent`` also exits 2 ("no such entry") when a directory
#   service backend (LDAP, sssd) is unreachable, so a guest whose
#   ``runquota`` accounts live only in a directory service can be read as
#   having neither and get the root-only layout. Its clients, once the
#   service answers, then refuse that rendezvous. Runner images keep both
#   accounts in the local files, which is what this is built for.
# * The guest's ``RUNQUOTA_ENDPOINT_GROUP`` and ``RUNQUOTA_ENDPOINT_OWNER_UID``
#   overrides, which change the group and owner a client expects, are not
#   consulted: gosti lays out the default ``runquota`` group and account.
#
# After the device is added, the create reads the directory's and the
# socket's owner and mode back from the guest (``runquotaRendezvousProblem``)
# and fails on any difference from the layout, so a guest whose ``/run`` or
# Incus build does not honour them is caught at create, not by the first
# client that refuses the rendezvous.
# The host side is unchanged by any of this -- every connection still reaches
# the host daemon as the forwarder's credential, the container's owner.
# ---------------------------------------------------------------------------

const
  IncusRunQuotaGuestGroup* = "runquota"
    ## The group a guest's RunQuota clients treat as the admission boundary.
  IncusRunQuotaGuestAccount* = "runquota"
    ## The system account a guest's clients expect to own the rendezvous
    ## once the group exists.
  GetentKeyNotFound = 2
    ## ``getent``'s exit status for "no such entry" (glibc and musl alike).
  MaxGuestId = 4294967294'i64
    ## The largest valid uid/gid; ``4294967295`` is ``(uid_t)-1``, "no id".

type
  RunQuotaGuestLayout* = object
    ## Owner and mode of the guest rendezvous directory and socket.
    dirUid*, dirGid*: int64
    dirMode*: int
    socketUid*, socketGid*: int64
    socketMode*: int

  GuestIdLookup* = object
    ## One ``getent`` answer from the guest. ``problem`` non-empty means the
    ## answer could not be trusted, and the create must fail with it.
    found*: bool
    id*: int64
    problem*: string

const RunQuotaSingleUserGuestLayout* = RunQuotaGuestLayout(
  dirUid: 0, dirGid: 0, dirMode: 0o700,
  socketUid: 0, socketGid: 0, socketMode: 0o600)
  ## A guest with neither a ``runquota`` group nor account: root only.

proc modeOctal*(mode: int): string =
  ## ``0o750`` -> ``"0750"``, the spelling ``chmod`` and Incus take.
  "0" & toOct(mode, 3)

proc parseGuestId(field: string): int64 =
  ## A decimal uid/gid, or -1. No sign, no spaces, no leading ``+``; at most
  ## ten digits so the conversion cannot overflow.
  if field.len == 0 or field.len > 10: return -1
  for c in field:
    if c notin {'0' .. '9'}: return -1
  let value = parseBiggestInt(field)
  if value > MaxGuestId: -1 else: int64(value)

proc parseEntries(what, database, name, output: string;
                  absentWhenNone: bool): GuestIdLookup =
  ## The ``name`` entry among ``output``'s lines, in ``group`` format
  ## (``name:passwd:gid:members``) or ``passwd`` format
  ## (``name:passwd:uid:gid:gecos:home:shell``). Lines for other names are
  ## ignored; no line for ``name`` is "absent" when ``absentWhenNone``, else
  ## a problem; a second line for it, a wrong field count or an id that is
  ## not a plain decimal in range is refused rather than guessed at.
  ##
  ## Leading blanks before an entry are skipped, as glibc's ``nss_files``
  ## does when it reads ``/etc/group`` and ``/etc/passwd`` (its line parser
  ## skips leading whitespace), so the account-file fallback sees the same
  ## entries a client resolving through NSS would. The refusal messages name
  ## the source and the entry, never the rest of ``output``: a whole account
  ## file does not belong in an error.
  let wantFields = if database == "group": 4 else: 7
  let idField = 2
  var matches: seq[string] = @[]
  for raw in output.splitLines():
    let line = raw.strip(trailing = false, chars = {' ', '\t'}).strip(
      leading = false, chars = {'\r', '\n'})
    if line.startsWith(name & ":"):
      matches.add(line)
  if matches.len == 0 and absentWhenNone:
    return GuestIdLookup(found: false, id: -1)
  if matches.len != 1:
    return GuestIdLookup(found: false, id: -1, problem: what & " printed " &
      $matches.len & " entries for '" & name & "', expected 1")
  let fields = matches[0].split(':')
  if fields.len != wantFields:
    return GuestIdLookup(found: false, id: -1, problem: what & " printed a " &
      "malformed entry (" & $fields.len & " fields, expected " &
      $wantFields & "): " & matches[0])
  let id = parseGuestId(fields[idField])
  if id < 0:
    return GuestIdLookup(found: false, id: -1, problem: what & " printed " &
      "an id that is not a decimal in 0.." & $MaxGuestId & ": '" &
      fields[idField] & "'")
  GuestIdLookup(found: true, id: id)

proc getentMissing*(exitCode: int; output: string): bool =
  ## Whether an ``incus exec <c> -- getent ...`` failed because the guest has
  ## no ``getent`` at all (a minimal image): exit 127, or a non-getent exit
  ## status whose message says the command was not found. Such a guest
  ## worked before the lookup existed, so it is answered from the account
  ## files instead (``parseAccountFile``) rather than failing the create.
  if exitCode == 127: return true
  if exitCode in [0, GetentKeyNotFound]: return false
  let text = output.toLowerAscii()
  "getent" in text and ("not found" in text or "no such file" in text)

proc parseGetentAnswer*(database, name: string; exitCode: int;
                        output: string): GuestIdLookup =
  ## Interpret ``getent <database> <name>`` run in the guest (``database``
  ## is ``group`` or ``passwd``). Exit 2 is "no such entry". Exit 0 must
  ## carry exactly one well-formed line for ``name`` (``parseEntries``;
  ## other lines are ignored, since the capture interleaves stderr). Any
  ## other exit -- an unknown database, a timeout, or a missing ``getent``
  ## the caller did not route to ``parseAccountFile`` -- is refused too:
  ## "could not tell" must not read as "absent", which would hand clients in
  ## a guest that does have the group a rendezvous they refuse.
  let what = "getent " & database & " " & name
  if exitCode == GetentKeyNotFound:
    return GuestIdLookup(found: false, id: -1)
  if exitCode != 0:
    return GuestIdLookup(found: false, id: -1, problem: what &
      " exited " & $exitCode & " in the guest: " & output.strip())
  parseEntries(what, database, name, output, absentWhenNone = false)

proc accountFile*(database: string): string =
  ## The file a guest without ``getent`` keeps ``database`` in.
  if database == "group": "/etc/group" else: "/etc/passwd"

proc parseAccountFile*(database, name: string; exitCode: int;
                       output: string): GuestIdLookup =
  ## Interpret ``cat /etc/group`` or ``cat /etc/passwd`` run in a guest that
  ## has no ``getent``: no line for ``name`` is "absent", and the entry is
  ## held to the same rules as a ``getent`` answer. A file that cannot be
  ## read (``cat`` failing, even for a missing file) is refused: such a
  ## guest's clients could not resolve the accounts either, but gosti
  ## cannot tell that from a lookup that merely went wrong.
  let what = "reading " & accountFile(database) & " for " & name
  if exitCode != 0:
    return GuestIdLookup(found: false, id: -1, problem: what &
      " exited " & $exitCode & " in the guest: " & output.strip())
  parseEntries(what, database, name, output, absentWhenNone = true)

proc runquotaGuestLayout*(group, account: GuestIdLookup):
    tuple[layout: RunQuotaGuestLayout, problem: string] =
  ## The rendezvous layout for a guest whose ``runquota`` group and account
  ## lookups returned ``group`` and ``account``: single-user with neither,
  ## shared (``runquota:runquota``, ``0750`` / ``0660``) with both, and a
  ## problem with only one, or with a lookup that failed.
  if group.problem.len > 0:
    return (RunQuotaSingleUserGuestLayout, group.problem)
  if account.problem.len > 0:
    return (RunQuotaSingleUserGuestLayout, account.problem)
  if not group.found and not account.found:
    return (RunQuotaSingleUserGuestLayout, "")
  if group.found and account.found:
    return (RunQuotaGuestLayout(
      dirUid: account.id, dirGid: group.id, dirMode: 0o750,
      socketUid: account.id, socketGid: group.id, socketMode: 0o660), "")
  let (has, lacks) =
    if group.found: ("a '" & IncusRunQuotaGuestGroup & "' group",
                     "no '" & IncusRunQuotaGuestAccount & "' account")
    else: ("a '" & IncusRunQuotaGuestAccount & "' account",
           "no '" & IncusRunQuotaGuestGroup & "' group")
  (RunQuotaSingleUserGuestLayout, "the guest has " & has & " but " & lacks &
    "; RunQuota clients in it would each expect a different owner for " &
    IncusRunQuotaGuestDir & ". Give the image both (a system group and a " &
    "system account named runquota, with the users that must lease in the " &
    "group) or neither")

proc runquotaRendezvousStatArgs*(container: string): seq[string] =
  ## ``incus exec`` that prints ``<uid>:<gid> <octal mode>`` for the guest
  ## rendezvous directory, then for its socket, one per line.
  @["exec", container, "--", "stat", "-c", "%u:%g %a", "--",
    IncusRunQuotaGuestDir, IncusRunQuotaGuestSocket]

proc runquotaRendezvousProblem*(layout: RunQuotaGuestLayout; exitCode: int;
                                output: string): string =
  ## Whether the guest's rendezvous, as ``runquotaRendezvousStatArgs``
  ## printed it, is the one ``layout`` asked for: "" when the directory and
  ## the socket both have the layout's owner, group and mode, else a message
  ## with the expected and the actual value.
  if exitCode != 0:
    return "stat of the rendezvous exited " & $exitCode & ": " & output.strip()
  var lines: seq[string] = @[]
  for raw in output.splitLines():
    let line = raw.strip()
    if line.len > 0: lines.add(line)
  if lines.len != 2:
    return "stat of the rendezvous printed " & $lines.len &
      " lines, expected 2: " & output.strip()
  let checks = [
    (IncusRunQuotaGuestDir, layout.dirUid, layout.dirGid, layout.dirMode),
    (IncusRunQuotaGuestSocket, layout.socketUid, layout.socketGid,
     layout.socketMode)]
  for i, (path, uid, gid, mode) in checks:
    let want = $uid & ":" & $gid & " " & modeOctal(mode)
    var ok = false
    let parts = lines[i].split(' ')
    if parts.len == 2:
      let ids = parts[0].split(':')
      try:
        ok = ids.len == 2 and parseGuestId(ids[0]) == uid and
          parseGuestId(ids[1]) == gid and
          parts[1].allCharsInSet({'0' .. '7'}) and
          parseOctInt(parts[1]) == mode
      except ValueError:
        ok = false
    if not ok:
      return path & " is " & lines[i] & ", expected " & want
  ""

proc runquotaGuestDirArgs*(container: string;
                           layout: RunQuotaGuestLayout): seq[string] =
  ## ``incus exec`` that creates the guest rendezvous directory with
  ## ``layout``'s owner and mode. The values are positional parameters, not
  ## spliced into the script.
  @["exec", container, "--", "sh", "-c",
    "mkdir -p \"$1\" && chown \"$2\" \"$1\" && chmod \"$3\" \"$1\"",
    "gosti-runquota-dir", IncusRunQuotaGuestDir,
    $layout.dirUid & ":" & $layout.dirGid, modeOctal(layout.dirMode)]

proc runquotaProxyDeviceArgs*(container, hostEndpoint: string;
                              uid, gid: int64;
                              layout = RunQuotaSingleUserGuestLayout):
    seq[string] =
  ## ``incus config device add`` for the rendezvous proxy. ``bind=container``
  ## puts the LISTENER in the guest, owned and moded as ``layout`` says (see
  ## ``RunQuotaGuestLayout``): root's ``0600`` socket in a guest with no
  ## ``runquota`` group and account, ``runquota:runquota`` ``0660`` in one
  ## that has both. ``uid`` / ``gid`` are the HOST forwarder's credentials
  ## (``hostRunQuotaCredentials``) and are independent of the layout: every
  ## connection, whoever made it inside the guest, reaches the host daemon
  ## as the container's owner.
  ## https://linuxcontainers.org/incus/docs/main/reference/devices_proxy/
  @["config", "device", "add", container, IncusRunQuotaDevice, "proxy",
    "connect=unix:" & hostEndpoint,
    "listen=unix:" & IncusRunQuotaGuestSocket,
    "bind=container", "uid=" & $layout.socketUid,
    "gid=" & $layout.socketGid, "mode=" & modeOctal(layout.socketMode),
    "security.uid=" & $uid, "security.gid=" & $gid]

when defined(posix):
  from std/posix import Stat, Gid, stat, geteuid, getegid, getgroups

  proc callerGroups(): seq[int64] =
    var buffer: array[0 .. 255, Gid]
    let count = getgroups(cint(buffer.len), addr buffer)
    for i in 0 ..< max(0, int(count)):
      result.add(int64(buffer[i]))

  proc endpointDirGid(hostEndpoint: string): int64 =
    var info: Stat
    if stat(parentDir(hostEndpoint).cstring, info) == 0:
      int64(info.st_gid)
    else:
      -1

  proc hostRunQuotaCredentials*(hostEndpoint: string): tuple[uid, gid: int64] =
    ## The forwarder's credentials: this process's effective uid, and
    ## ``runquotaProxyGid`` for the endpoint.
    (int64(geteuid()),
     runquotaProxyGid(endpointDirGid(hostEndpoint), int64(getegid()),
                      callerGroups()))
else:
  proc hostRunQuotaCredentials*(hostEndpoint: string): tuple[uid, gid: int64] =
    raise newException(ValueError,
      "sharing the host RunQuota daemon needs a POSIX host")

proc vmShapeFromSpec*(spec: EphemeralIncusSpec;
                      cpuMilli: var uint32; memoryBytes: var uint64): string =
  ## The VM shape a host registration holds: ``limits.cpu`` (a vCPU count)
  ## and ``limits.memory``. "" when both parse, else why not.
  if not spec.config.hasKey(IncusLimitsCpuKey) or
      not spec.config.hasKey(IncusLimitsMemoryKey):
    return "registering a VM with the host RunQuota daemon needs its shape: " &
      "set " & IncusLimitsCpuKey & " and " & IncusLimitsMemoryKey &
      " (--cpus and --memory-mb)"
  try:
    let cpus = parseUInt(spec.config[IncusLimitsCpuKey].strip())
    if cpus == 0 or cpus > 4096:
      return IncusLimitsCpuKey & " must be a vCPU count, got '" &
        spec.config[IncusLimitsCpuKey] & "'"
    cpuMilli = uint32(cpus) * 1000'u32
  except ValueError:
    return IncusLimitsCpuKey & " must be a vCPU count to register a VM " &
      "(a CPU set or allowance has no shape), got '" &
      spec.config[IncusLimitsCpuKey] & "'"
  try:
    memoryBytes = parseMemoryBytes(spec.config[IncusLimitsMemoryKey])
  except ValueError as e:
    return IncusLimitsMemoryKey & ": " & e.msg
  if memoryBytes == 0'u64:
    return IncusLimitsMemoryKey & " must be non-zero"
  ""

proc runquotaSpecProblem*(spec: EphemeralIncusSpec): string =
  ## Why the RunQuota part of ``spec`` cannot be honoured, or "".
  if spec.runquotaSession.len > 0 and not spec.shareHostRunQuota and
      not spec.registerWithHostRunQuota:
    return "runquotaSession is set without shareHostRunQuota or " &
      "registerWithHostRunQuota"
  if spec.registerWithHostRunQuota:
    if not spec.virtualMachine:
      return "registerWithHostRunQuota is for VMs (a container's builds " &
        "lease from the host directly: shareHostRunQuota)"
    var cpu: uint32
    var memory: uint64
    let shape = vmShapeFromSpec(spec, cpu, memory)
    if shape.len > 0:
      return shape
    return runquotaSessionProblem(effectiveRunQuotaSession(spec))
  if spec.shareHostRunQuota and spec.virtualMachine:
    return "shareHostRunQuota forwards a socket into a container; a VM is " &
      "registered instead (registerWithHostRunQuota)"
  if spec.runquotaHostSocket.len > 0 and not spec.shareHostRunQuota:
    return "runquotaHostSocket is set without shareHostRunQuota"
  if not spec.shareHostRunQuota:
    return ""
  let endpoint = hostRunQuotaEndpoint()
  if not endpoint.isAbsolute or '\0' in endpoint:
    return "the host RunQuota endpoint '" & endpoint &
      "' (RUNQUOTA_SOCKET) is not an absolute path"
  if spec.runquotaHostSocket.len > 0:
    let socketProblem = runquotaHostSocketProblem(spec.runquotaHostSocket,
                                                  endpoint)
    if socketProblem.len > 0:
      return socketProblem
  # Whichever socket the forwarder will connect to -- one the caller named,
  # or the endpoint by default -- is only what it claims to be if nobody
  # else can put entries in its directory. Both forms are judged alike.
  let trustProblem = runquotaHostSocketTrustProblem(
    spec.effectiveRunQuotaHostSocket())
  if trustProblem.len > 0:
    return trustProblem
  runquotaSessionProblem(effectiveRunQuotaSession(spec))

proc runquotaHostSocketWarning*(spec: EphemeralIncusSpec): string =
  ## A warning for a create whose host socket does not exist yet, or "".
  ## The create still goes ahead (the daemon may start, or the class may be
  ## declared, later), but until then every build in the container fails to
  ## reach a daemon and RunQuota's client runs it unleased, so the operator
  ## is told which socket is missing. The backend does not print it: the
  ## caller emits it through its own log (the CLI's ``logEvent``, so
  ## ``--log-format json`` gets a JSON event), as for every other event of a
  ## create.
  if not spec.shareHostRunQuota: return ""
  let socket = spec.effectiveRunQuotaHostSocket()
  if runquotaHostSocketMissing(socket):
    "the host RunQuota socket " & socket & " does not exist; until a " &
      "daemon serves it, builds in the container cannot reach RunQuota and " &
      "run unleased"
  else: ""

proc attachHostRunQuota(b: IncusBackend, name: string;
                        spec: EphemeralIncusSpec) =
  ## After the first start: resolve the guest's ``runquota`` group and
  ## account (``runquotaGuestLayout``), create the guest rendezvous directory
  ## for them, add the proxy device, and prove its listener is there. A
  ## guest with only one of the two, or whose lookup cannot be read, fails
  ## the create. A guest that already has something at the rendezvous (a
  ## daemon of its own) fails the add, and the create with it: a container
  ## whose builds would lease elsewhere is exactly what this capability
  ## exists to prevent.
  b.awaitExecReady(name, "the RunQuota rendezvous")
  proc lookup(database, key: string): GuestIdLookup =
    let r = b.runIncus(@["exec", name, "--", "getent", database, key],
                       timeoutSec = IncusGuestSetupTimeoutSec)
    if not getentMissing(r.exitCode, r.stdout):
      return parseGetentAnswer(database, key, r.exitCode, r.stdout)
    # A minimal guest with no getent: the account files hold the answer.
    let f = b.runIncus(@["exec", name, "--", "cat", accountFile(database)],
                       timeoutSec = IncusGuestSetupTimeoutSec)
    parseAccountFile(database, key, f.exitCode, f.stdout)
  let (layout, layoutProblem) = runquotaGuestLayout(
    lookup("group", IncusRunQuotaGuestGroup),
    lookup("passwd", IncusRunQuotaGuestAccount))
  if layoutProblem.len > 0:
    raise newGostiError($b.id, lpStartup,
      "cannot lay out the RunQuota rendezvous in " & name & ": " &
      layoutProblem)
  let dir = b.runIncus(runquotaGuestDirArgs(name, layout), timeoutSec = IncusGuestSetupTimeoutSec)
  if dir.exitCode != 0:
    raise newGostiError($b.id, lpStartup,
      "creating " & IncusRunQuotaGuestDir & " in " & name & " failed (exit " &
      $dir.exitCode & "): " & dir.stdout)
  let endpoint = spec.effectiveRunQuotaHostSocket()
  # A class socket sits in the shared endpoint's directory, so the gid that
  # searches that directory is the same for both. The forwarder holds that
  # ONE gid and no supplementary groups, so a class socket it can connect to
  # must admit this uid with that gid: owned by this uid, or in the
  # rendezvous group with ``0660``, or ``0666``. A class socket whose group
  # is some other group (one this process is also a member of) refuses the
  # forwarder even though this process itself could connect.
  let creds = hostRunQuotaCredentials(endpoint)
  let add = b.runIncus(runquotaProxyDeviceArgs(name, endpoint, creds.uid,
                                               creds.gid, layout),
                       timeoutSec = incusConfigTimeoutSec())
  if add.exitCode != 0:
    raise newGostiError($b.id, lpStartup,
      "incus config device add " & IncusRunQuotaDevice & " (" & endpoint &
      " -> " & IncusRunQuotaGuestSocket & ") failed (exit " &
      $add.exitCode & "): " & add.stdout)
  let probe = b.runIncus(@["exec", name, "--", "test", "-S",
                           IncusRunQuotaGuestSocket], timeoutSec = IncusGuestSetupTimeoutSec)
  if probe.exitCode != 0:
    raise newGostiError($b.id, lpStartup,
      "the RunQuota rendezvous " & IncusRunQuotaGuestSocket & " is not a " &
      "socket in " & name & " after the proxy device was added (exit " &
      $probe.exitCode & ")")
  let st = b.runIncus(runquotaRendezvousStatArgs(name), timeoutSec = IncusGuestSetupTimeoutSec)
  let mismatch = runquotaRendezvousProblem(layout, st.exitCode, st.stdout)
  if mismatch.len > 0:
    raise newGostiError($b.id, lpStartup,
      "the RunQuota rendezvous in " & name & " is not laid out as created: " &
      mismatch)

proc resolveHostNixBinDir*(client: string): string =
  ## Resolve the host Nix client into the ``/nix/store`` directory that holds
  ## it. A shared-store guest reaches the host's tools only through the
  ## read-only store mount, so a client that resolves anywhere else (or not
  ## at all) cannot be executed there: refuse rather than hand the controller
  ## a runner without a usable ``nix``.
  let path = if client.len > 0: client else: DefaultIncusHostNixClient
  var resolved: string
  try:
    resolved = expandFilename(path)
  except OSError as e:
    raise newGostiError($biIncus, lpProvisioning,
      "cannot resolve the host Nix client " & path & ": " & e.msg)
  if not resolved.startsWith(IncusHostNixStorePath & "/"):
    raise newGostiError($biIncus, lpProvisioning,
      "the host Nix client " & path & " resolves outside " &
      IncusHostNixStorePath & " (" & resolved & "), so a shared-store " &
      "guest could not execute it")
  resolved.parentDir

proc installSharedNixClient(b: IncusBackend, name, nixBinDir: string) =
  ## Write the guest's Nix client wrappers (``IncusSharedNixClientScript``)
  ## and prove one runs. Mounting the store and the daemon socket is not
  ## enough on an image with no Nix of its own: a job's Nix installer would
  ## otherwise attempt a single-user install, which fails moving files into
  ## the separately mounted ``/nix/store`` (EXDEV). This runs before the
  ## caller delivers the runner bootstrap, so no job can see the guest
  ## without a usable ``nix``.
  b.awaitExecReady(name, "shared Nix client setup")
  var argv = @["exec", name, "--", "sh", "-c", IncusSharedNixClientScript,
               "gosti-shared-nix-client", nixBinDir, IncusSharedNixClientDir]
  for tool in IncusSharedNixClientTools: argv.add(tool)
  let r = b.runIncus(argv, timeoutSec = IncusGuestSetupTimeoutSec)
  if r.exitCode != 0:
    raise newGostiError($b.id, lpStartup,
      "shared Nix client setup on " & name & " failed (exit " &
      $r.exitCode & "): " & r.stdout)
  let probe = b.runIncus(@["exec", name, "--",
                           IncusSharedNixClientDir / "nix", "--version"],
                         timeoutSec = IncusGuestSetupTimeoutSec)
  if probe.exitCode != 0:
    raise newGostiError($b.id, lpStartup,
      "the shared Nix client in " & name & " does not run (exit " &
      $probe.exitCode & "): " & probe.stdout)

proc convergeNestedKvmAccess(b: IncusBackend, name: string) =
  ## Incus requests mode=0666 on the unix-char device, but host udev state and
  ## cloud-init group convergence can still leave the guest node at 0660.
  ## Before returning a nested-KVM runner to its controller, wait for exec,
  ## converge the guest-local mode, verify the exact mode, and actually open
  ## the character device read/write so a cgroup/device-policy denial cannot
  ## masquerade as usable KVM.
  b.awaitExecReady(name, "nested KVM setup")

  let chmodRes = b.runIncus(@["exec", name, "--", "chmod", "0666", "/dev/kvm"],
                            timeoutSec = IncusGuestSetupTimeoutSec)
  if chmodRes.exitCode != 0:
    raise newGostiError($b.id, lpStartup,
      "nested KVM access setup on " & name & " failed (exit " &
      $chmodRes.exitCode & "): " & chmodRes.stdout)
  # A root `test -r -w` would be a false proof because root can bypass mode
  # bits. Assert the node's numeric mode instead, which is independent of the
  # user selected by the runner image and proves access for its unprivileged
  # process as well.
  let accessRes = b.runIncus(@["exec", name, "--", "stat", "-c", "%a",
                              "/dev/kvm"], timeoutSec = IncusGuestSetupTimeoutSec)
  if accessRes.exitCode != 0 or accessRes.stdout.strip() != "666":
    raise newGostiError($b.id, lpStartup,
      "nested KVM device in " & name & " does not have mode 0666")
  let openRes = b.runIncus(@["exec", name, "--", "sh", "-c",
                            "exec 3<>/dev/kvm"], timeoutSec = IncusGuestSetupTimeoutSec)
  if openRes.exitCode != 0:
    raise newGostiError($b.id, lpStartup,
      "nested KVM device in " & name & " cannot be opened read/write (exit " &
      $openRes.exitCode & "): " & openRes.stdout)

const
  IncusUserDataKey* = "cloud-init.user-data"
  IncusMountDevicePrefix* = "gosti-mount-"
  IncusCloudInitUserDataTemplate* = "cloud-init-user-data.tpl"
    ## The template the ``images:<distro>/cloud`` variants render
    ## ``cloud-init.user-data`` through (into the NoCloud seed).

proc imageRendersUserData*(metadataYaml: string): bool =
  ## Whether ``incus config metadata show <instance>`` names a template that
  ## renders ``cloud-init.user-data`` into a cloud-init seed: either the
  ## stock ``cloud-init-user-data.tpl`` or any template TARGET under
  ## ``/var/lib/cloud/seed/`` ending in ``/user-data``.
  for raw in metadataYaml.splitLines():
    let line = raw.strip()
    if line == "template: " & IncusCloudInitUserDataTemplate: return true
    if line.startsWith("/var/lib/cloud/seed/") and line.endsWith("/user-data:"):
      return true
  false

proc applyCloudInitUserData(b: IncusBackend, name, base, userData: string) =
  ## Set ``cloud-init.user-data`` on the still-stopped container, after
  ## proving the image will actually consume it (fail closed otherwise). The
  ## content goes on stdin (``config set <name> <key> -``): user-data often
  ## carries a registration secret, which must not appear in a process argv.
  let meta = b.runIncus(@["config", "metadata", "show", name],
                        timeoutSec = incusConfigTimeoutSec())
  if meta.exitCode != 0:
    raise newGostiError($b.id, lpProvisioning,
      "incus config metadata show " & name & " failed (exit " &
      $meta.exitCode & "): " & meta.stdout)
  if not imageRendersUserData(meta.stdout):
    raise (ref InvalidSpecError)(backend: $b.id, phase: lpProvisioning,
      msg: "--user-data: image '" & base & "' has no cloud-init user-data " &
        "template (" & IncusCloudInitUserDataTemplate & "), so " &
        IncusUserDataKey & " would never be read; use a cloud-init image " &
        "variant such as images:debian/12/cloud")
  let r = b.runIncus(@["config", "set", name, IncusUserDataKey, "-"],
                     timeoutSec = incusConfigTimeoutSec(), stdinData = userData)
  if r.exitCode != 0:
    raise newGostiError($b.id, lpProvisioning,
      "incus config set " & IncusUserDataKey & " failed (exit " &
      $r.exitCode & "): " & r.stdout)

proc diskMountArgs*(container: string, idx: int,
                    m: IncusDiskMount): seq[string] =
  ## ``config device add <c> gosti-mount-<i> disk source=<host> path=<guest>
  ## [readonly=true] [shift=true]`` — the exact argv for one share. Each
  ## ``key=value`` is ONE argv element and incus splits it at the first
  ## ``=``, so a ``,``/``=``/space in a path stays inside that path's value.
  diskDeviceArgs(container, IncusMountDevicePrefix & $idx, m)

proc attachDiskMounts(b: IncusBackend, name: string,
                      mounts: seq[IncusDiskMount]) =
  for i, m in mounts:
    let r = b.runIncus(diskMountArgs(name, i, m),
                       timeoutSec = incusConfigTimeoutSec())
    if r.exitCode != 0:
      raise newGostiError($b.id, lpProvisioning,
        "incus config device add " & IncusMountDevicePrefix & $i &
        " (" & m.hostPath & " -> " & m.guestPath & ") failed (exit " &
        $r.exitCode & "): " & r.stdout)

proc vmProcessAndCid*(b: IncusBackend, name: string): tuple[pid: int, cid: uint32] =
  ## A running Incus VM's host process (the QEMU that runs it) and its
  ## vsock CID (``volatile.vsock_id``, assigned at start).
  let state = b.runIncus(@["query", "/1.0/instances/" & name & "/state"],
                         timeoutSec = IncusQueryTimeoutSec)
  if state.exitCode != 0:
    raise newGostiError($b.id, lpStartup,
      "incus query " & name & " state failed (exit " & $state.exitCode &
      "): " & state.stdout)
  try:
    result.pid = parseJson(state.stdout){"pid"}.getInt()
  except CatchableError as e:
    raise newGostiError($b.id, lpStartup,
      "incus query " & name & " state: no pid: " & e.msg)
  let cid = b.runIncus(@["config", "get", name, "volatile.vsock_id"],
                       timeoutSec = IncusQueryTimeoutSec)
  if cid.exitCode == 0 and cid.stdout.strip().len > 0:
    try:
      result.cid = uint32(parseUInt(cid.stdout.strip()))
    except ValueError:
      result.cid = 0'u32
  if result.pid <= 0:
    raise newGostiError($b.id, lpStartup,
      "incus reports no process for VM " & name)

const IncusVmProcessProbeScript* =
  "name=$1; shift; " &
  "out=$(\"$@\" list \"^${name}\\$\" -c sp --format csv) || exit 1; " &
  "[ -n \"$out\" ] || exit 0; " &
  "case $out in RUNNING,*) p=${out#*,}; echo \"${p:-0}\" ;; *) echo 0 ;; esac"
  ## The probe a VM's RunQuota holder runs after the VM's process exits
  ## (``runquota vm hold --restart-grace``): the VM's QEMU pid while it runs,
  ## ``0`` while it exists but does not run (an Incus guest reboot stops the
  ## VM for a few seconds and starts a new QEMU), and nothing once it is
  ## gone. The name and the Incus command are positional arguments, never
  ## interpolated into the script.

proc vmRestartProbe*(b: IncusBackend, name: string): seq[string] =
  result = @["sh", "-c", IncusVmProcessProbeScript, "sh", name]
  result.add(b.incusCmd)

proc reportVmToHolder(b: IncusBackend, name: string;
                      holder: var RunQuotaVmHolder) =
  let (pid, cid) = b.vmProcessAndCid(name)
  try:
    holder.reportVmStarted(pid, cid)
  except RunQuotaVmError as e:
    raise newGostiError($b.id, lpStartup, e.msg)

proc provisionEphemeralClone*(b: IncusBackend,
                              spec: EphemeralIncusSpec): VmHandle =
  ## Materialise ONE fresh per-job container from the base image.
  ##
  ## Default steps retain the original exact command shape:
  ##   1. ``incus launch <base> <name> [--ephemeral] [--profile p ...]``
  ##      — a brand-new container whose rootfs is a fresh copy of the base
  ##      image. Nothing from a prior job can bleed in.
  ##   2. optional raw ``incus config set <name> <k> <v>`` keys from
  ##      ``spec.config``. The bootstrap payload (``spec.userData``) is NOT
  ##      applied here — it is delivered + launched over ``incus exec`` after
  ##      the container is exec-ready (see ``injectAndRunBootstrap``), because
  ##      incus does not drive the golden's cloud-init datasource.
  ##
  ## Operator-selected security nesting or nested KVM instead uses the
  ## ordered, pre-start path ``init -> config/device -> start``. This prevents
  ## cloud-init or any other guest process from running before the fixed host
  ## capability policy is attached. Defaults remain false and preserve the
  ## launch path byte-for-byte.
  ##
  ## The PM2/PM3 shared stores (``shareHostNixStore``, ``reprobuildStore``)
  ## take the same pre-start path: their ``disk`` devices are attached before
  ## the first start, and with ``shareHostNixStore`` the guest's Nix client
  ## wrappers are written and probed after it, before this proc returns.
  ##
  ## The returned handle is marked ``ephemeral=true`` so ``stopAndCleanup``
  ## (the DeleteInstance path) force-deletes the container AND its storage
  ## volume, leaving no residue.
  if spec.name.len == 0:
    raise newException(ValueError,
      "provisionEphemeralClone: spec.name is empty")
  let base = if spec.baseImage.len > 0: spec.baseImage else: b.baseImage
  if base.len == 0:
    raise newException(ValueError,
      "provisionEphemeralClone: no base image (spec.baseImage empty and " &
      "backend baseImage unset)")
  if b.containerExists(spec.name):
    raise newGostiError($b.id, lpProvisioning,
      "provisionEphemeralClone: container '" & spec.name &
      "' already exists; per-job clones require a fresh name")
  if spec.reprobuildStore.len > 0 and
      (not spec.reprobuildStore.isAbsolute or
       not dirExists(spec.reprobuildStore)):
    raise (ref InvalidSpecError)(backend: $b.id, phase: lpProvisioning,
      msg: "provisionEphemeralClone: the shared reprobuild store '" &
        spec.reprobuildStore & "' is not an existing absolute directory " &
        "on this host")
  if spec.reprobuildStoreGuestPath.len > 0 and spec.reprobuildStore.len == 0:
    raise (ref InvalidSpecError)(backend: $b.id, phase: lpProvisioning,
      msg: "provisionEphemeralClone: reprobuildStoreGuestPath is set " &
        "without reprobuildStore")
  let runquotaProblem = runquotaSpecProblem(spec)
  if runquotaProblem.len > 0:
    raise (ref InvalidSpecError)(backend: $b.id, phase: lpProvisioning,
      msg: "provisionEphemeralClone: " & runquotaProblem)
  let runquotaSession =
    if spec.shareHostRunQuota or spec.registerWithHostRunQuota:
      effectiveRunQuotaSession(spec)
    else: ""
  # Resolved before anything is created, so a host whose Nix client cannot be
  # shared fails the create without leaving a half-built container.
  let nixBinDir =
    if spec.shareHostNixStore: resolveHostNixBinDir(b.hostNixClient)
    else: ""

  # Resource limits also take the pre-start path: a cap applied after
  # `incus launch` would leave the guest's first seconds (cloud-init, the
  # runner bootstrap) running uncapped, and would let the guest observe the
  # host's full CPU count at boot.
  let needsPreStartCapabilities =
    spec.securityNesting or spec.nestedKvm or spec.hasResourceLimits or
    spec.cloudInitUserData.len > 0 or spec.mounts.len > 0 or
    spec.hasSharedStores or spec.shareHostRunQuota or
    spec.registerWithHostRunQuota
  var launchArgs = @[
    (if needsPreStartCapabilities: "init" else: "launch"), base, spec.name]
  if spec.virtualMachine:
    launchArgs.add("--vm")
  if spec.ephemeral:
    launchArgs.add("--ephemeral")
  if spec.ownerToken.len > 0:
    launchArgs.add(@["--config", IncusOwnerKey & "=" & spec.ownerToken])
  if spec.network.len > 0:
    launchArgs.add(@["--network", spec.network])
  for p in spec.profiles:
    launchArgs.add("--profile")
    launchArgs.add(p)
  # Throttle concurrent creates of this base image host-wide (opt-in), so a
  # burst of retries cannot multiply incusd operations. The wait is bounded
  # (incusCreateSlotWaitSec); past it the create is REFUSED (GARM retries it later).
  # It used to proceed unthrottled, which on a loaded host stacked up
  # incusd create operations that cannot be cancelled (F14.2, TF2b).
  let createSlot = acquireCreateSlot(base, incusCreateConcurrency(),
                                     incusCreateSlotWaitSec(), failOpen = false)
  if createSlot == CreateSlotBusy:
    raise newGostiError($b.id, lpProvisioning,
      "create queue full: " & $incusCreateConcurrency() &
      " create(s) of " & base & " already in flight after waiting " &
      $incusCreateSlotWaitSec() & "s; not starting " & spec.name &
      " (retry later)")
  defer: releaseCreateSlot(createSlot)
  var holder: RunQuotaVmHolder
  var holding = false
  let launchRes = b.runIncus(launchArgs, timeoutSec = incusInitTimeoutSec())
  if launchRes.exitCode != 0:
    # Best-effort teardown of any half-built container.
    if launchRes.exitCode == -1:
      # Only the client is gone; incusd is still creating. Keep the slot while
      # it does, or slow creates would stack up beyond the limit. The wait is
      # bounded: a create that hangs for good must not close the lane, so
      # from here on it is one more operation than the limit allows.
      if not b.createEndedWithin(spec.name, incusKilledCreateWaitSec()):
        stderr.writeLine("[gosti] incusd is still creating " & spec.name &
          ", or does not answer; its create slot is released all the same")
    discard b.deleteContainer(spec.name)
    raise newGostiError($b.id, lpProvisioning,
      "incus " & launchArgs[0] & " " & base & " " & spec.name &
      " failed (exit " &
      $launchRes.exitCode & "): " & launchRes.stdout)

  try:
    b.applyConfig(spec.name, spec)
    if needsPreStartCapabilities:
      if spec.securityNesting or spec.nestedKvm:
        b.applyOperatorCapabilities(spec.name, spec)
      if spec.cloudInitUserData.len > 0:
        b.applyCloudInitUserData(spec.name, base, spec.cloudInitUserData)
      b.attachDiskMounts(spec.name, spec.mounts)
      b.attachSharedStores(spec.name, spec)
      # Before the first start, so the guest's init and every later
      # ``incus exec`` carry the group (a systemd service in the guest does
      # not inherit ``environment.*``; see the per-backend notes).
      if runquotaSession.len > 0:
        b.setRequiredConfig(spec.name, IncusRunQuotaSessionKey,
                            runquotaSession)
      # THE HOST GRANTS THE VM'S SHAPE BEFORE IT BOOTS: a VM whose memory
      # the host does not have does not start.
      if spec.registerWithHostRunQuota:
        var cpuMilli: uint32
        var memoryBytes: uint64
        discard vmShapeFromSpec(spec, cpuMilli, memoryBytes)
        try:
          holder = startVmHolder(runquotaVmCommand(spec.runquotaCommand),
            spec.name, cpuMilli, memoryBytes, runquotaSession,
            if spec.runquotaWaitSec > 0: spec.runquotaWaitSec
            else: DefaultRunQuotaVmWaitSec,
            b.vmRestartProbe(spec.name))
        except RunQuotaVmError as e:
          raise newGostiError($b.id, lpProvisioning, e.msg)
        holding = true
      let startRes = b.runIncus(@["start", spec.name],
                                timeoutSec = incusStartTimeoutSec())
      if startRes.exitCode != 0:
        raise newGostiError($b.id, lpStartup,
          "incus start " & spec.name & " failed (exit " &
          $startRes.exitCode & "): " & startRes.stdout)
      if holding:
        b.reportVmToHolder(spec.name, holder)
      if spec.nestedKvm:
        b.convergeNestedKvmAccess(spec.name)
      if spec.shareHostNixStore:
        b.installSharedNixClient(spec.name, nixBinDir)
      if spec.shareHostRunQuota:
        b.attachHostRunQuota(spec.name, spec)
  except CatchableError as e:
    discard b.deleteContainer(spec.name)
    if holding:
      if holder.started:
        # The VM ran: deleting it ends its process, and the holder releases.
        discard reapVmHolder(spec.name)
      else:
        holder.abandonVmHolder()
    raise e

  var extra = initTable[string, string]()
  extra["container"] = spec.name
  if spec.virtualMachine:
    extra["virtualMachine"] = "true"
  if holding:
    extra["runquotaLease"] = $holder.leaseId
  extra["ephemeral"] = "true"
  extra["baseImage"] = base
  extra["storagePool"] = b.storagePool
  if spec.ownerToken.len > 0:
    extra["ownerToken"] = spec.ownerToken
  result = VmHandle(
    backend: b,
    name: spec.name,
    baseline: base,
    ipAddress: none(string),
    sshPort: 0,
    sshUser: b.execUser,
    sshAuth: SshAuth(kind: saNone),
    extra: extra)

proc injectAndRunBootstrap*(b: IncusBackend, vm: VmHandle, payload: string,
                            guestPath: string = IncusBootstrapGuestPath,
                            logPath: string = IncusBootstrapLogPath,
                            networkTimeoutSec: int = 120) =
  ## Deliver the runner bootstrap ``payload`` into an already-exec-ready
  ## container and launch it DETACHED. This replaces the cloud-init datasource
  ## path that incus does not drive.
  ##
  ## The payload is GARM's rendered ``#!/bin/bash`` registration script (it
  ## sets the callback/metadata URLs + bearer token, then downloads and runs
  ## the actions runner in the FOREGROUND). Because incus serves its guest API
  ## on ``/dev/incus/sock`` while the golden's cloud-init probes
  ## ``/dev/lxd/sock``, that datasource never comes up and the injected
  ## user-data is never executed — so we deliver and start the script directly.
  ##
  ## Delivery: the payload is streamed on STDIN into an in-guest ``cat`` (never
  ## placed on the argv), so the registration TOKEN it carries never reaches a
  ## command line, the host process table, or this backend's command log. The
  ## file is created root-only (``umask 077`` + explicit ``chmod 0700``).
  ##
  ## Launch: ``setsid --fork`` starts the script in a NEW session, detached
  ## from the exec channel, with stdout/stderr redirected to an in-guest log
  ## and stdin closed. The ``incus exec`` call therefore RETURNS PROMPTLY — it
  ## does not block on ``run.sh`` (which foregrounds, listening for jobs) —
  ## which is what the ``run --ephemeral --keep`` = "launch + return" contract
  ## needs. The runner log is deliberately NOT streamed back (it never ends).
  when defined(linux):
    if payload.len == 0:
      raise newException(ValueError, "injectAndRunBootstrap: empty payload")
    # 1. Deliver the payload root-only, contents on STDIN (never on the argv).
    let deliver = b.execInGuest(vm, initTable[string, string](),
      @["sh", "-c",
        "umask 077 && cat > '" & guestPath & "' && chmod 0700 '" &
        guestPath & "'"],
      stdin = payload, timeoutSec = IncusGuestSetupTimeoutSec)
    if deliver.exitCode != 0:
      # The payload travelled on stdin; keep the message generic regardless so
      # nothing derived from the payload/token can leak into an error string.
      raise newGostiError($b.id, lpProvisioning,
        "injectAndRunBootstrap: delivering bootstrap into '" & vm.name &
        "' failed (exit " & $deliver.exitCode & ")")
    # 1.5 Wait for the guest NETWORK before launching. `startAndAwaitReady`
    # only proves `incus exec -- true` (init far enough to exec); it does NOT
    # prove DHCP has assigned an address or that DNS resolves. GARM's bootstrap
    # curls the metadata/callback URLs and downloads the runner the instant it
    # starts, so launching it before the network is up makes its first request
    # fail (curl exit 7 / "HTTP 000000") and the script aborts — the runner
    # never registers. Poll from the host for a default route AND working DNS
    # (the runner download needs name resolution), then launch. On timeout fail
    # the create so the controller recreates rather than leaving a dead guest.
    block awaitNet:
      let netDeadline = epochTime() + networkTimeoutSec.float
      var lastRc = -1
      while epochTime() < netDeadline:
        let probe = b.execInGuest(vm, initTable[string, string](),
          @["sh", "-c",
            "ip route 2>/dev/null | grep -q '^default' && " &
            "getent hosts github.com >/dev/null 2>&1"],
          timeoutSec = IncusExecProbeTimeoutSec)
        lastRc = probe.exitCode
        if lastRc == 0:
          break awaitNet
        sleep(1000)
      if lastRc != 0:
        raise newGostiError($b.id, lpStartup,
          "injectAndRunBootstrap: guest '" & vm.name & "' network not ready " &
          "(no default route / DNS) within " & $networkTimeoutSec & "s")
    # 2. Launch DETACHED so the exec call returns and run.sh keeps running.
    let launch = b.execInGuest(vm, initTable[string, string](),
      @["setsid", "--fork", "bash", "-lc",
        "'" & guestPath & "' > '" & logPath & "' 2>&1 </dev/null"],
      timeoutSec = IncusGuestSetupTimeoutSec)
    if launch.exitCode != 0:
      raise newGostiError($b.id, lpProvisioning,
        "injectAndRunBootstrap: launching bootstrap in '" & vm.name &
        "' failed (exit " & $launch.exitCode & ")")
  else:
    raise newException(BackendUnavailableError,
      "IncusBackend.injectAndRunBootstrap requires a Linux host")

# ---------------------------------------------------------------------------
# VmBackend method overrides.

method probeAvailability*(b: IncusBackend): bool =
  ## ``incus info`` succeeds ⇒ the daemon is reachable through our command
  ## vector. Never raises (the auto-selector treats a raise as "no").
  when defined(linux):
    # A client that is not installed is unavailable without a launch. serve
    # probes every backend on each /v1/info and /v1/manifest request.
    if b.incusClientMissing():
      return false
    try:
      let r = b.runIncus(@["info"], timeoutSec = IncusQueryTimeoutSec)
      return r.exitCode == 0
    except CatchableError:
      return false
  else:
    return false

proc parseIncusImageList*(text: string): seq[ImageInfo] =
  ## Parse ``incus image list --format json``. RAISES ``ValueError`` on
  ## anything that is not an array of objects carrying a fingerprint: a
  ## listing gosti cannot read is an error, never "no images".
  var doc: JsonNode
  try:
    doc = parseJson(text)
  except CatchableError as err:
    raise newException(ValueError,
      "incus image list --format json: unparseable output: " & err.msg)
  if doc.kind != JArray:
    raise newException(ValueError,
      "incus image list --format json: expected a JSON array, got " &
      $doc.kind)
  for item in doc:
    if item.kind != JObject or item{"fingerprint"} == nil or
        item["fingerprint"].kind != JString or
        item["fingerprint"].getStr().len == 0:
      raise newException(ValueError,
        "incus image list --format json: an entry has no fingerprint")
    var info = ImageInfo(
      id: item["fingerprint"].getStr(),
      kind: item{"type"}.getStr(""),
      architecture: item{"architecture"}.getStr(""),
      sizeBytes: item{"size"}.getBiggestInt(0).int64,
      createdAt: item{"created_at"}.getStr(""))
    let props = item{"properties"}
    if props != nil and props.kind == JObject:
      info.description = props{"description"}.getStr("")
    let aliases = item{"aliases"}
    if aliases != nil and aliases.kind == JArray:
      for a in aliases:
        let n = a{"name"}.getStr("")
        if n.len > 0: info.aliases.add(n)
    result.add(info)

type
  IncusImageResolution* = enum
    irFound, irMissing, irAmbiguous

proc imageRefName(reference: string): string =
  ## ``remote:name`` → ``name`` (the part incus resolves on that remote).
  let c = reference.find(':')
  if c >= 0: reference[c + 1 .. ^1] else: reference

proc looksLikeFingerprintRef*(reference: string): bool =
  ## Whether ``[remote:]name`` may name an image by fingerprint: ``name`` is
  ## non-empty lowercase hex (at most a SHA-256). Such a ref is resolved
  ## exactly (``resolveIncusImageRef``); any other ref is an alias.
  let n = imageRefName(reference)
  if n.len == 0 or n.len > 64: return false
  for c in n:
    if c notin {'0'..'9', 'a'..'f'}: return false
  true

proc resolveIncusImageRef*(images: seq[ImageInfo],
                           reference: string): IncusImageResolution =
  ## Incus's own lookup order for ``incus init <ref>``: an exact alias wins;
  ## otherwise ``ref`` is a fingerprint prefix that must match exactly one
  ## image (more than one is ambiguous, which incus refuses as well).
  let n = imageRefName(reference)
  var prefixHits = 0
  for img in images:
    if n in img.aliases: return irFound
    if img.id.startsWith(n): inc prefixHits
  if prefixHits == 1: irFound
  elif prefixHits == 0: irMissing
  else: irAmbiguous

method provisionBaseline*(b: IncusBackend, spec: BaselineSpec) =
  ## Ensure the base image exists. ``spec.sourceImage`` (when set) names the
  ## image alias/fingerprint to check; otherwise the backend default
  ## ``baseImage``. Idempotent — no-op when the image is already present.
  ## Provisioning a *new* image (pulling from a remote) is a host-init
  ## concern (IM0) done out-of-band; this method only verifies presence so
  ## the per-job path fails fast with a clear message.
  when defined(linux):
    let alias = if spec.sourceImage.len > 0: spec.sourceImage else: b.baseImage
    if alias.len == 0:
      raise newGostiError($b.id, lpProvisioning,
        "provisionBaseline: no image alias (spec.sourceImage empty and " &
        "backend baseImage unset)")
    proc notFound(): ref GostiError =
      newGostiError($b.id, lpProvisioning,
        "provisionBaseline: base image '" & alias & "' not found in the " &
        "local image store. Pull it first (e.g. `incus image copy " &
        "images:debian/12 local: --alias " & alias & "`).")
    if looksLikeFingerprintRef(alias):
      # A (possibly partial) fingerprint: the alias column is empty for an
      # alias-less image, so resolve it the way incus does (exact alias
      # first, else a UNIQUE fingerprint prefix) from the JSON listing.
      let r = b.runIncus(@["image", "list", alias, "--format", "json"],
                         timeoutSec = IncusQueryTimeoutSec)
      if r.exitCode != 0: raise notFound()
      var images: seq[ImageInfo]
      try:
        images = parseIncusImageList(r.stdout)
      except ValueError as err:
        raise newGostiError($b.id, lpProvisioning,
          "provisionBaseline: " & err.msg)
      case resolveIncusImageRef(images, alias)
      of irFound: discard
      of irMissing: raise notFound()
      of irAmbiguous:
        raise (ref InvalidSpecError)(backend: $b.id, phase: lpProvisioning,
          msg: "image '" & alias & "' is an ambiguous fingerprint prefix " &
            "(it matches more than one image); give more of the fingerprint")
    else:
      # Alias (or remote:alias): the original presence check, unchanged.
      let r = b.runIncus(@["image", "list", alias, "--format", "csv", "-c", "l"],
                         timeoutSec = IncusQueryTimeoutSec)
      if r.exitCode != 0 or r.stdout.strip().len == 0:
        raise notFound()
  else:
    raise newException(BackendUnavailableError,
      "IncusBackend.provisionBaseline requires a Linux host")

method startAndAwaitReady*(b: IncusBackend, vm: VmHandle,
                          timeoutSec: int = 120) =
  ## Wait until the container is Running and its init is far enough along
  ## that ``incus exec -- true`` succeeds. Containers reach this in well
  ## under a second, but a short poll makes the contract robust.
  when defined(linux):
    let budget = if timeoutSec > 0: timeoutSec else: b.readyTimeoutSec
    let deadline = epochTime() + budget.float
    # A CRUD container left STOPPED by ``stopAndCleanup(deleteVm = false)``
    # (crud stop_vm; see ``keepsInstanceOnStop``) is booted again rather than
    # polled until the budget runs out. Only CRUD handles: the per-job
    # ephemeral path keeps its exact poll-only behaviour (a stopped runner
    # there is a failure, not something to restart).
    if vm.extra.getOrDefault(IncusCrudHandleKey) == "true" and
        b.containerState(vm.name) == "STOPPED":
      b.requireContainerOwner(vm)
      let st = b.runIncus(@["start", vm.name],
                          timeoutSec = incusStartTimeoutSec())
      if st.exitCode != 0:
        raise newGostiError($b.id, lpStartup,
          "incus start " & vm.name & " failed (exit " & $st.exitCode &
          "): " & st.stdout)
    while epochTime() < deadline:
      if b.containerStateIfKnown(vm.name) == "RUNNING":
        let r = b.runIncus(@["exec", vm.name, "--", "true"], timeoutSec = IncusExecProbeTimeoutSec)
        if r.exitCode == 0:
          return
      sleep(200)
    raise (ref GuestBootFailureError)(
      backend: $b.id, phase: lpStartup,
      msg: "IncusBackend.startAndAwaitReady: container '" & vm.name &
           "' did not become exec-ready within " & $budget & "s",
      cause: nil)
  else:
    raise newException(BackendUnavailableError,
      "IncusBackend.startAndAwaitReady requires a Linux host")

method execInGuest*(b: IncusBackend, vm: VmHandle,
                   env: Table[string, string],
                   cmd: seq[string],
                   stdin: string = "",
                   timeoutSec: int = 600): ExecResult =
  ## ``incus exec <name> [--env K=V ...] [--user <uid?>] -- <cmd...>``.
  ## The argv is passed through verbatim after ``--`` (no shell quoting
  ## games — incus exec forwards the vector directly to execvp in the
  ## container), which is cleaner than the SSH backends' cmd-line joining.
  when defined(linux):
    b.requireContainerOwner(vm)
    if cmd.len == 0:
      raise newException(ValueError, "execInGuest: empty cmd")
    var sub = @["exec", vm.name]
    for k, v in env:
      sub.add("--env")
      sub.add(k & "=" & v)
    if b.execUser.len > 0:
      sub.add("--user")
      sub.add(b.execUser)
    sub.add("--")
    for a in cmd:
      sub.add(a)
    return b.runIncus(sub, timeoutSec = timeoutSec, stdinData = stdin)
  else:
    raise newException(BackendUnavailableError,
      "IncusBackend.execInGuest requires a Linux host")

method copyToGuest*(b: IncusBackend, vm: VmHandle,
                   hostPath: string, guestPath: string) =
  ## ``incus file push [-r] <host> <name><guest>``.
  when defined(linux):
    b.requireContainerOwner(vm)
    if not fileExists(hostPath) and not dirExists(hostPath):
      raise newGostiError($b.id, lpCopy,
        "IncusBackend.copyToGuest: source not found: " & hostPath)
    var sub = @["file", "push"]
    if dirExists(hostPath):
      sub.add("-r")
    sub.add(hostPath)
    sub.add(vm.name & guestPath)
    let r = b.runIncus(sub, timeoutSec = IncusBulkTimeoutSec)
    if r.exitCode != 0:
      raise newGostiError($b.id, lpCopy,
        "incus file push failed (exit " & $r.exitCode & "): " & r.stdout)
  else:
    raise newException(BackendUnavailableError,
      "IncusBackend.copyToGuest requires a Linux host")

method copyFromGuest*(b: IncusBackend, vm: VmHandle,
                     guestPath: string, hostPath: string) =
  ## ``incus file pull [-r] <name><guest> <host>``.
  when defined(linux):
    b.requireContainerOwner(vm)
    createDir(parentDir(hostPath))
    var sub = @["file", "pull", "-r", vm.name & guestPath, hostPath]
    let r = b.runIncus(sub, timeoutSec = IncusBulkTimeoutSec)
    if r.exitCode != 0:
      raise newGostiError($b.id, lpCopy,
        "incus file pull failed (exit " & $r.exitCode & "): " & r.stdout)
  else:
    raise newException(BackendUnavailableError,
      "IncusBackend.copyFromGuest requires a Linux host")

method installArgvTraceShim*(b: IncusBackend, vm: VmHandle,
                            shim: ArgvTraceShim) =
  ## Not implemented for the Incus slice (the ephemeral runner path does
  ## not need the argv shim). A future slice can port the ``.real``-rename
  ## wrapper the hyperv backend uses, driven through ``incus exec``.
  raise newException(BackendUnavailableError,
    "IncusBackend.installArgvTraceShim is not implemented for the " &
    "ephemeral-container slice")

method uninstallArgvTraceShim*(b: IncusBackend, vm: VmHandle,
                              wrappedBinaryName: string) =
  ## No-op: nothing installed. A per-job container is destroyed wholesale.
  discard

method stopAndCleanup*(b: IncusBackend, vm: VmHandle, deleteVm: bool = true) =
  ## Safe from ``finally`` blocks: NEVER raises. When ``deleteVm`` is true
  ## the container is force-deleted (``incus delete --force``) which stops
  ## it and removes its per-container storage volume in one shot — no
  ## residue. When false the container is only stopped (kept for a later
  ## job / inspection). Idempotent: deleting a missing container is fine.
  when defined(linux):
    # A handle created with an owner token never deletes or stops a
    # container that no longer carries it (renamed away and replaced, or
    # a stale handle): teardown of someone else's container is exactly
    # what the ownership rule forbids. It does not raise -- this method is
    # called from finally blocks -- but it does nothing.
    try:
      b.requireContainerOwner(vm)
    except CatchableError:
      return
  when defined(linux):
    try:
      if deleteVm:
        discard b.deleteContainer(vm.name)
      else:
        discard b.runIncus(@["stop", "--force", vm.name], timeoutSec = IncusStopTimeoutSec)
    except CatchableError:
      discard
    # A VM registered with the host RunQuota daemon: its holder releases the
    # registration when the VM's process ends, and is reaped here. Stopping
    # (not deleting) ends the process too.
    discard reapVmHolder(vm.name)
  else:
    discard

# ---------------------------------------------------------------------------
# Snapshot primitives — ``incus snapshot`` / ``incus restore`` /
# ``incus delete <name>/<snap>``. The per-job ephemeral path does not need
# these (each job gets a brand-new container from the base image), but they
# are implemented for parity so consumers that snapshot a longer-lived
# container work.

method snapshot*(b: IncusBackend, vmName: string,
    snapshotName: string): string =
  when defined(linux):
    # ``incus snapshot create <name> <snap>`` is the current subcommand form
    # (incus 6.0.x). The bare top-level ``incus snapshot <name> <snap>`` is
    # no longer accepted and errors "unknown command", so we spell out the
    # ``create`` subcommand explicitly.
    let r = b.runIncus(@["snapshot", "create", vmName, snapshotName],
                       timeoutSec = IncusDeleteTimeoutSec)
    if r.exitCode != 0:
      raise newGostiError($b.id, lpProvisioning,
        "incus snapshot create " & vmName & " " & snapshotName &
        " failed (exit " & $r.exitCode & "): " & r.stdout)
    return snapshotName
  else:
    raise newException(BackendUnavailableError,
      "IncusBackend.snapshot requires a Linux host")

method snapshotRunning*(b: IncusBackend, vmName,
                        snapshotName: string): string =
  ## Incus snapshots capture the container state regardless of run status
  ## (a stateful snapshot needs CRIU; the default is a filesystem snapshot,
  ## which is what the per-gate reset model wants). Behaves as ``snapshot``.
  b.snapshot(vmName, snapshotName)

method restoreSnapshot*(b: IncusBackend, vmName, snapshotName: string) =
  when defined(linux):
    # ``incus snapshot restore <name> <snap>`` — the bare top-level
    # ``incus restore`` form is no longer accepted on incus 6.0.x.
    let r = b.runIncus(@["snapshot", "restore", vmName, snapshotName],
                       timeoutSec = IncusDeleteTimeoutSec)
    if r.exitCode != 0:
      raise newGostiError($b.id, lpRevert,
        "incus snapshot restore " & vmName & " " & snapshotName &
        " failed (exit " & $r.exitCode & "): " & r.stdout)
  else:
    raise newException(BackendUnavailableError,
      "IncusBackend.restoreSnapshot requires a Linux host")

method listSnapshots*(b: IncusBackend, vmName: string): seq[string] =
  when defined(linux):
    let r = b.runIncus(@["snapshot", "list", vmName, "--format", "csv"],
                       timeoutSec = IncusQueryTimeoutSec)
    b.requireAnswer(r, "snapshot list " & vmName)
    if r.exitCode != 0:
      return @[]
    for line in r.stdout.splitLines():
      let cols = line.split(',')
      if cols.len >= 1 and cols[0].strip().len > 0:
        result.add(cols[0].strip())
  else:
    raise newException(BackendUnavailableError,
      "IncusBackend.listSnapshots requires a Linux host")

method removeSnapshot*(b: IncusBackend, vmName, snapshotName: string) =
  ## Idempotent: removing a missing snapshot is a no-op, not an error.
  when defined(linux):
    let r = b.runIncus(@["delete", vmName & "/" & snapshotName],
                       timeoutSec = IncusDeleteTimeoutSec)
    b.requireAnswer(r, "delete " & vmName & "/" & snapshotName)
  else:
    discard

# ---------------------------------------------------------------------------
# Layered base images — the "install-once, reuse-everywhere" machinery on
# the container surface. A base image is a
# chain of snapshot edges: ``publishAsImage`` turns a snapshot (an edge's
# cached output) into a reusable local base image, and
# ``exportBaseline``/``importBaseline`` bridge that base image to a
# transferable on-disk bundle (the cache-payload artifact).

const IncusBaselineManifest = "incus-baseline.manifest"

proc publishAsImage*(b: IncusBackend, source: string, alias: string): string =
  ## Turn a container OR a container snapshot into a reusable LOCAL base
  ## image (``incus publish <source> --alias <alias> --reuse``). ``source``
  ## is either ``<container>`` or ``<container>/<snapshot>``.
  ##
  ## The snapshot form (``c1/edge-a``) is PREFERRED: publishing from a
  ## snapshot works while the container keeps running and does not disturb
  ## it — the clean path for the layered-base-image model where the running
  ## node is snapshotted, then that snapshot is published as the next
  ## layer's base. ``--reuse`` makes a re-publish overwrite an existing
  ## image of the same alias (idempotent republish). ``--force`` is NOT
  ## needed when publishing from a snapshot.
  ##
  ## Returns ``alias``. Raises ``newGostiError`` on non-zero exit.
  when defined(linux):
    if source.len == 0:
      raise newException(ValueError, "publishAsImage: empty source")
    if alias.len == 0:
      raise newException(ValueError, "publishAsImage: empty alias")
    let r = b.runIncus(@["publish", source, "--alias", alias, "--reuse"],
                       timeoutSec = IncusBulkTimeoutSec)
    if r.exitCode != 0:
      raise newGostiError($b.id, lpProvisioning,
        "incus publish " & source & " --alias " & alias &
        " failed (exit " & $r.exitCode & "): " & r.stdout)
    return alias
  else:
    raise newException(BackendUnavailableError,
      "IncusBackend.publishAsImage requires a Linux host")

method exportBaseline*(b: IncusBackend, vmName, destDir: string;
                       baselineName: string = "") =
  ## Export a published base-image bundle (the cache payload) for ``vmName``
  ## at snapshot ``baselineName`` into ``destDir``.
  ##
  ## Steps: verify the named snapshot exists on ``vmName``; publish
  ## ``vmName/baselineName`` to a deterministic temp alias
  ## (``gosti-export-<vm>-<snap>``); ``incus image export <alias>
  ## <destDir>/<prefix>`` — on this incus (6.0.6) a CONTAINER image exports
  ## as a SINGLE unified ``<prefix>.tar.gz`` (metadata + rootfs in one
  ## gzip'd tarball), which ``importBaseline`` re-imports directly. The
  ## resulting filename is recorded in the manifest so import stays robust
  ## if a future incus splits it. The transient publish alias is deleted
  ## after export — the on-disk bundle is the artifact.
  ##
  ## ``baselineName`` is REQUIRED for incus: unlike VM backends there is no
  ## "whole snapshot tree" to export, only a specific snapshot to publish.
  when defined(linux):
    if baselineName.len == 0:
      raise newGostiError($b.id, lpProvisioning,
        "IncusBackend.exportBaseline requires a snapshot name " &
        "(baselineName) — incus export publishes one named snapshot")
    if baselineName notin b.listSnapshots(vmName):
      raise newGostiError($b.id, lpProvisioning,
        "exportBaseline: snapshot '" & baselineName & "' not found on " &
        "container '" & vmName & "'")
    createDir(destDir)
    let alias = "gosti-export-" & vmName & "-" & baselineName
    discard b.publishAsImage(vmName & "/" & baselineName, alias)
    # Export the published image to a deterministic file prefix.
    let filePrefix = "incus-baseline-" & vmName & "-" & baselineName
    let exportRes = b.runIncus(@["image", "export", alias,
                                 destDir / filePrefix], timeoutSec = IncusBulkTimeoutSec)
    if exportRes.exitCode != 0:
      # Best-effort cleanup of the transient alias before surfacing.
      discard b.runIncus(@["image", "delete", alias], timeoutSec = IncusDeleteTimeoutSec)
      raise newGostiError($b.id, lpProvisioning,
        "incus image export " & alias & " failed (exit " &
        $exportRes.exitCode & "): " & exportRes.stdout)
    # incus 6.0.x writes a single ``<prefix>.tar.gz`` for a container image.
    let tarball = filePrefix & ".tar.gz"
    if not fileExists(destDir / tarball):
      discard b.runIncus(@["image", "delete", alias], timeoutSec = IncusDeleteTimeoutSec)
      raise newGostiError($b.id, lpProvisioning,
        "exportBaseline: expected tarball '" & tarball & "' not produced " &
        "in " & destDir & " (export output: " & exportRes.stdout & ")")
    writeFile(destDir / IncusBaselineManifest,
              "vm=" & vmName & "\n" &
              "snapshot=" & baselineName & "\n" &
              "alias=" & alias & "\n" &
              "tarball=" & tarball & "\n")
    # The bundle on disk is the artifact; the local publish alias is
    # transient — drop it so a fresh consumer genuinely re-imports.
    discard b.runIncus(@["image", "delete", alias], timeoutSec = IncusDeleteTimeoutSec)
  else:
    raise newException(BackendUnavailableError,
      "IncusBackend.exportBaseline requires a Linux host")

method importBaseline*(b: IncusBackend, srcDir: string): seq[string] =
  ## Consume a bundle produced by ``exportBaseline``: read
  ## ``incus-baseline.manifest``, ``incus image import
  ## <srcDir>/<tarball> --alias <alias>`` (single unified tarball on this
  ## incus), and return ``@[alias]`` so callers can assert the round-trip.
  ## Raises if the manifest or tarball is missing.
  when defined(linux):
    let manifest = srcDir / IncusBaselineManifest
    if not fileExists(manifest):
      raise newGostiError($b.id, lpProvisioning,
        "importBaseline: manifest not found at " & manifest)
    var alias = ""
    var tarball = ""
    for line in readFile(manifest).splitLines():
      if line.startsWith("alias="):
        alias = line["alias=".len .. ^1]
      elif line.startsWith("tarball="):
        tarball = line["tarball=".len .. ^1]
    if alias.len == 0 or tarball.len == 0:
      raise newGostiError($b.id, lpProvisioning,
        "importBaseline: malformed manifest (missing alias= or tarball=) " &
        "at " & manifest)
    let tarPath = srcDir / tarball
    if not fileExists(tarPath):
      raise newGostiError($b.id, lpProvisioning,
        "importBaseline: bundle tarball not found at " & tarPath)
    let r = b.runIncus(@["image", "import", tarPath, "--alias", alias],
                       timeoutSec = IncusBulkTimeoutSec)
    if r.exitCode != 0:
      raise newGostiError($b.id, lpProvisioning,
        "incus image import " & tarPath & " --alias " & alias &
        " failed (exit " & $r.exitCode & "): " & r.stdout)
    return @[alias]
  else:
    raise newException(BackendUnavailableError,
      "IncusBackend.importBaseline requires a Linux host")

# ---------------------------------------------------------------------------
# Backend registration. Importing this module is enough to make
# ``--backend incus`` and ``gosti probe`` see the backend.

registerBackend(biIncus,
  proc(): VmBackend = newIncusBackend())

# ---------------------------------------------------------------------------
# Crud-store reconciliation (design doc §8.6).

proc incusPresenceFrom*(exitCode: int, csvNameState, name: string): InstancePresence =
  ## ``incus list <name> --format csv -c ns``. The name argument is a FILTER
  ## (it also matches ``<name>2``), so the exact row is looked up. A failed
  ## listing is "could not ask" (``ipUnknown``), never absence.
  if exitCode != 0: return ipUnknown
  var rows: seq[EphemeralEntry]
  try:
    rows = parseIncusListCsv(csvNameState)
  except ValueError:
    return ipUnknown
  for r in rows:
    if r.name == name:
      return (case r.state
              of "running": ipRunning
              of "stopped": ipStopped
              else: ipUnknown)
  ipGone

method instancePresence*(b: IncusBackend, vm: VmHandle): InstancePresence =
  let r = b.runIncus(@["list", vm.name, "--format", "csv", "-c", "ns"],
                     timeoutSec = IncusQueryTimeoutSec)
  incusPresenceFrom(r.exitCode, r.stdout, vm.name)

# ---------------------------------------------------------------------------
# GOSTI2 incus parity: the CRUD façade's create (with mounts + cloud-init
# user-data), keep-on-stop, and image enumeration (``crud list_images``).

proc validIncusInstanceName*(name: string): bool =
  ## Incus instance names are hostnames: 1..63 of ``[A-Za-z0-9-]``, starting
  ## with a letter and not ending with ``-``.
  if name.len == 0 or name.len > 63: return false
  if name[0] notin {'a'..'z', 'A'..'Z'} or name[^1] == '-': return false
  for c in name:
    if c notin {'a'..'z', 'A'..'Z', '0'..'9', '-'}: return false
  true

proc incusMountsFromSpec*(mounts: seq[tuple[host: string, guest: string]]):
    seq[IncusDiskMount] =
  ## Validate + convert ``BaselineSpec.mounts`` (``host:guest[:ro|:rw]``).
  ## RAISES ``InvalidSpecError`` for a relative/missing host path or a
  ## relative guest path; nothing has been created at that point.
  proc bad(msg: string): ref InvalidSpecError =
    (ref InvalidSpecError)(backend: $biIncus, phase: lpProvisioning,
                           msg: "--mount: " & msg)
  for m in mounts:
    var parsed: tuple[path: string, readOnly: bool, shift: bool]
    try:
      parsed = parseMountGuest(m.guest)
    except ValueError as err:
      raise bad(err.msg)
    let (guest, ro, shift) = parsed
    if not m.host.isAbsolute:
      raise bad("host path '" & m.host & "' must be absolute")
    if not dirExists(m.host) and not fileExists(m.host):
      raise bad("host path '" & m.host & "' does not exist")
    if not guest.isAbsolute or ':' in guest:
      raise bad("guest path '" & m.guest & "' must be absolute " &
                "(optionally suffixed :ro, :rw, :shift, :ro,shift or :rw,shift)")
    result.add(IncusDiskMount(hostPath: m.host, guestPath: guest,
                              readOnly: ro, shift: shift))

proc newOwnerToken(): string =
  ## A fresh per-instance ``user.gosti.owner`` token (128 random bits).
  var bytes: array[16, byte]
  if not urandom(bytes):
    raise newGostiError($biIncus, lpProvisioning,
      "could not read random bytes for the instance owner token")
  result = "crud-"
  for x in bytes: result.add(toHex(x.int, 2).toLowerAscii())

proc crudCloneSpec*(instanceName: string, spec: BaselineSpec,
                    defaultImage: string): EphemeralIncusSpec =
  ## The ``EphemeralIncusSpec`` a ``crud create_vm`` materialises. Pure
  ## apart from the mount-path existence check, so a gate can assert it.
  if not validIncusInstanceName(instanceName):
    raise (ref InvalidSpecError)(backend: $biIncus, phase: lpProvisioning,
      msg: "vm name '" & instanceName & "' is not a valid incus instance " &
        "name (1-63 letters, digits and '-', starting with a letter, not " &
        "ending with '-')")
  result = EphemeralIncusSpec(
    name: instanceName,
    baseImage: (if spec.sourceImage.len > 0: spec.sourceImage
                else: defaultImage),
    ephemeral: false,  # stop_vm keeps the container (keepsInstanceOnStop)
    config: incusEphemeralLimits(spec.cpus, spec.memoryMB),
    cloudInitUserData: spec.userData,
    mounts: incusMountsFromSpec(spec.mounts))

method createInstance*(b: IncusBackend, instanceName: string,
                       spec: BaselineSpec): VmHandle =
  ## ``crud create_vm`` on incus: a FRESH container named ``instanceName``
  ## (the CRUD name, verbatim — an existing container of that name is
  ## refused, never adopted) from ``spec.sourceImage`` (else the backend's
  ## ``baseImage``), with the mounts attached and ``cloud-init.user-data``
  ## set BEFORE its first start, owned by a fresh ``user.gosti.owner`` token,
  ## and exec-ready on return. cloud-init itself runs asynchronously in the
  ## guest; a caller that needs it finished runs ``cloud-init status --wait``.
  when defined(linux):
    var clone = crudCloneSpec(instanceName, spec, b.baseImage)
    clone.ownerToken = newOwnerToken()
    result = b.provisionEphemeralClone(clone)
    result.extra[IncusCrudHandleKey] = "true"
    try:
      b.startAndAwaitReady(result, b.readyTimeoutSec)
    except CatchableError as e:
      discard b.deleteContainer(instanceName)
      raise e
  else:
    raise newException(BackendUnavailableError,
      "IncusBackend.createInstance requires a Linux host")

method revertToBaseline*(b: IncusBackend, baselineName: string): VmHandle =
  ## Incus has no baseline-revert: every instance is a fresh container
  ## (``createInstance`` / ``provisionEphemeralClone``). A categorised failure
  ## (backend-error) instead of the base's uncategorised "not implemented".
  raise newGostiError($b.id, lpRevert,
    "incus has no baseline revert for '" & baselineName & "': the " &
    "container is gone; delete_vm it and create_vm again")

method deleteRemovesInstance*(b: IncusBackend): bool = true

method keepsInstanceOnStop*(b: IncusBackend): bool =
  ## ``stopAndCleanup(deleteVm = false)`` is ``incus stop --force``: the
  ## container (and its owner token) stays, and ``startAndAwaitReady`` boots
  ## it again.
  true

method honorsUserData*(b: IncusBackend): bool =
  ## ``createInstance`` sets ``cloud-init.user-data`` before first start and
  ## fails closed for an image that has no cloud-init template.
  true

method honorsMounts*(b: IncusBackend): bool =
  ## ``createInstance`` attaches each mount as an incus ``disk`` device.
  true

method listImages*(b: IncusBackend): seq[ImageInfo] =
  ## ``incus image list --format json`` — the local image store, i.e. what
  ## ``create_vm --source-image <alias|fingerprint>`` launches without a
  ## pull. Failure mapping (the §8.1 contract): no ``incus`` client, or a
  ## failed listing while ``incus info`` also fails (daemon down / socket not
  ## reachable) ⇒ ``BackendUnavailableError`` (exit 4); a failed listing from
  ## a reachable daemon, or output that does not parse ⇒ ``GostiError``
  ## (exit 5).
  proc unavailable(msg: string): ref BackendUnavailableError =
    (ref BackendUnavailableError)(backend: $b.id, phase: lpProbe, msg: msg)
  if b.incusClientMissing():
    raise unavailable("incus client (" & b.incusCmd.join(" ") &
                      ") is not installed")
  var r: ExecResult
  try:
    r = b.runIncus(@["image", "list", "--format", "json"], timeoutSec = IncusQueryTimeoutSec)
  except CatchableError as err:
    raise unavailable("could not run " & b.incusCmd.join(" ") & ": " & err.msg)
  if r.exitCode != 0:
    var reachable = false
    try:
      reachable = b.runIncus(@["info"], timeoutSec = IncusQueryTimeoutSec).exitCode == 0
    except CatchableError:
      reachable = false
    let msg = b.incusCmd.join(" ") & " image list exited " & $r.exitCode &
      ": " & r.stdout.strip()
    if not reachable:
      raise unavailable(msg & " (and `incus info` fails: daemon unreachable)")
    raise newGostiError($b.id, lpProbe, msg)
  try:
    parseIncusImageList(r.stdout)
  except ValueError as err:
    raise newGostiError($b.id, lpProbe, err.msg)
