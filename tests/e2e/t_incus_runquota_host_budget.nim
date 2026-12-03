# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
## t_incus_runquota_host_budget — builds in an Incus container lease from the
## HOST's RunQuota daemon, so a container build and a host build that
## together ask for more than the host budget never run beyond it.
##
## Against REAL Incus and a REAL ``runquotad``, no mocks:
##
## * the "host daemon" is a private ``runquotad`` this test starts on a
##   socket in a fresh ``0700`` directory it owns (``RUNQUOTA_ENDPOINT_SCOPE=
##   private``), with a budget of 2 CPUs; the host's own daemon and its
##   rendezvous are never touched. The test points gosti at it the way any
##   RunQuota client is pointed at a daemon: ``RUNQUOTA_SOCKET`` in this
##   process's environment.
## * the container is created through gosti's Incus provider
##   (``provisionEphemeralClone`` with ``shareHostRunQuota``), which adds the
##   ``runquota`` proxy device that forwards the guest's standard rendezvous
##   (``/run/runquota/runquotad.sock``) to that socket. Besides the device,
##   the container gets read-only mounts of the RunQuota binaries and the
##   ``/nix/store`` paths they load, and one read-write mount of the test's
##   ledger directory. Nothing else of the host is shared.
## * four jobs of width 1 -- two on the host, two in the container, all
##   started together -- each run under ``runquota run --width 1`` and count
##   themselves in and out of a ledger under ``flock(1)``, which both sides
##   see through the shared mount. A job counts itself only while its
##   command runs, which is inside its lease, so the ledger's maximum is the
##   exact peak of concurrently running leased commands: no sampling, and no
##   slack. Together the jobs ask for 4 CPUs; the budget is 2, so the peak
##   must be exactly 2 (at most 2: the budget; at least 2: the jobs really
##   overlapped, so a run that serialised everything cannot pass).
##
## It also checks that the container's builds are attributed to the
## container's OWNER: while the jobs run, the daemon reports one session
## group, the session name this process carries in ``RUNQUOTA_SESSION``
## (gosti propagates it into the container), owned by this test's uid and
## holding more sessions than the host side opened.
##
## It then removes the device while a container job holds the whole budget,
## ending the forwarder mid-lease, and checks the daemon releases that lease
## (a host job gets the budget, and no lease is left) instead of holding it.
##
## Falsifying mutation: the container's builds lease from a
## daemon private to the container instead -- both daemons then admit 2, and
## the peak reaches 4.
##
## A second case creates the container the way a CI provider does: through
## a REAL ``gosti serve`` (this test binary in its serve role, with the
## production exec policy and the real CLI as its worker), over HTTP with a
## bearer token, with ``run --ephemeral --backend incus
## --incus-share-host-runquota --incus-runquota-session <job group>
## --incus-runquota-host-socket <class-ci.sock> --keep``. The private daemon
## declares a ``ci`` reservation, so it serves ``class-ci.sock`` beside its
## endpoint, and serve allows class ``ci`` (``--allow-runquota-class``). It
## checks that the policy refuses a host socket outside the rendezvous and
## the socket of a class it does not allow (403, no container), that the admitted argv's device forwards
## to the class socket, and that a build in the container then holds a lease
## in the job's group, in class ``ci``, owned by the container's owner.
## Falsifying mutations: the policy refusing the flag (no container is made),
## or the device forwarding to the shared endpoint instead (the group has no
## class).
##
## A third case gives the guest what a CI runner image carries: a
## ``runquota`` system group and account and an unprivileged ``runner`` in
## the group, baked into a private image alias built from the test image.
## A container made from it through gosti's create path gets a rendezvous
## for the group (``/run/runquota`` owned by the ``runquota`` account, group
## ``runquota``, ``0750``; the socket the same with ``0660``), and a
## ``runquota run`` as ``runner`` -- and one as root -- holds a lease of the
## host daemon. Falsifying mutation: the root-only layout (``0700`` /
## ``0600``) in such a guest -- ``runner`` cannot enter the directory, and
## both clients refuse it, since a guest with the group expects the shared
## layout. The first case's guest has no such group, so it keeps proving
## that root leases under the root-only layout.
##
## Prerequisites, each a printed SKIP when absent (a skip is not a pass):
## a Linux host; Incus reachable (``GOSTI_INCUS_CMD`` as for the other incus
## gates); ``GOSTI_RUNQUOTA_BIN_DIR`` naming a directory with ``runquota`` and
## ``runquotad`` built for this host; the image ``GOSTI_RUNQUOTA_INCUS_IMAGE``
## (default ``images:alpine/3.21``, ~3 MiB; it needs ``sh``, ``sleep`` and
## ``flock``, which busybox provides). Every Incus object is named
## ``rqtest-<pid>-…`` and deleted in a ``defer``; every process the test
## starts is recorded and only those are stopped.
##
## Run: GOSTI_RUNQUOTA_BIN_DIR=<runquota>/build/bin \
##        nim r --hints:off tests/e2e/t_incus_runquota_host_budget.nim

import std/[json, net, os, osproc, posix, sets, streams, strtabs, strutils,
            tables, tempfiles, times, unittest]
import gosti
import gosti/cli

when isMainModule:
  # The serve case runs this binary as `gosti serve` and as its worker, so
  # the daemon, its exec policy and the worker's CLI are the production code.
  let roleParams = commandLineParams()
  if roleParams.len >= 1 and roleParams[0] == "__gosti_cli":
    quit(runCli(roleParams[1 .. ^1]))
  elif roleParams.len == 3 and roleParams[0] == "__serve":
    runServe(ServeConfig(listenHost: "127.0.0.1", listenPort: 0,
      token: readFile(roleParams[1]).strip(), workerExe: getAppFilename(),
      workerArgPrefix: @["__gosti_cli"], portFile: roleParams[2],
      quiet: true,
      # As `gosti serve --allow-runquota-class ci` on a host that reserves
      # capacity for its CI.
      allowRunquotaClasses: @["ci"]))
    quit(0)

when not defined(linux):
  echo "[skip] t_incus_runquota_host_budget: Linux host required"
  quit(0)

const
  BudgetCpus = 2
  JobsPerSide = 2
  JobSeconds = 3
  GuestBinDir = "/opt/rqtest/bin"
  GuestLedgerDir = "/rqtest/ledger"

let binDir = getEnv("GOSTI_RUNQUOTA_BIN_DIR")
let image = block:
  let e = getEnv("GOSTI_RUNQUOTA_INCUS_IMAGE")
  if e.len > 0: e else: "images:alpine/3.21"

proc skip(reason: string) =
  echo "[skip] t_incus_runquota_host_budget: " & reason
  quit(0)

if binDir.len == 0 or not fileExists(binDir / "runquota") or
    not fileExists(binDir / "runquotad"):
  skip("GOSTI_RUNQUOTA_BIN_DIR must name a directory holding runquota and " &
    "runquotad")

let incus = newIncusBackend(baseImage = image)
if not incus.probeAvailability():
  skip("Incus is not reachable")

# ---------------------------------------------------------------------------
# Processes this test starts: recorded at spawn, and only these are stopped.

var started: seq[Process] = @[]

proc spawn(exe: string; args: seq[string]; env: StringTableRef = nil): Process =
  result = startProcess(exe, args = args, env = env,
                        options = {poStdErrToStdOut})
  result.inputStream.close()
  started.add(result)

proc stopStarted() =
  for p in started:
    if p.running():
      p.terminate()
      discard p.waitForExit(5000)
      if p.running():
        p.kill()
        discard p.waitForExit(5000)
    p.close()
  started.setLen(0)

proc finish(p: Process): tuple[code: int, output: string] =
  let output = p.outputStream.readAll()
  (p.waitForExit(), output)

# ---------------------------------------------------------------------------
# The binaries' runtime closure, mounted read-only at the same paths.

proc storeRoots(binary: string): seq[string] =
  ## The ``/nix/store/<hash>-<name>`` directories ``binary`` loads from (its
  ## interpreter and libraries), from ``ldd`` with no preload in force.
  var env = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    if k != "LD_PRELOAD": env[k] = v
  let p = startProcess("ldd", args = @[binary], env = env,
                       options = {poUsePath, poStdErrToStdOut})
  let (code, output) = p.finish()
  p.close()
  doAssert code == 0, "ldd " & binary & " failed: " & output
  for token in output.splitWhitespace():
    if token.startsWith("/nix/store/"):
      let boundary = token.find('/', "/nix/store/".len)
      let root = if boundary < 0: token else: token[0 ..< boundary]
      if root notin result: result.add(root)

# ---------------------------------------------------------------------------
# The ledger: a job counts itself in and out under flock(1).

const JobScript = """#!/bin/sh
set -eu
d=$1
tag=$2
bump() {
  exec 9>>"$d/lock"
  flock -x 9
  read -r cur peak total < "$d/ledger"
  cur=$((cur + $1))
  if [ "$1" -gt 0 ]; then total=$((total + 1)); fi
  if [ "$cur" -gt "$peak" ]; then peak=$cur; fi
  printf '%s %s %s\n' "$cur" "$peak" "$total" > "$d/ledger"
  printf '%s %s %s\n' "$tag" "$1" "$cur" >> "$d/events"
  flock -u 9
  exec 9>&-
}
bump 1
sleep "$3"
bump -1
"""

proc readLedger(dir: string): tuple[current, peak, total: int] =
  let fields = readFile(dir / "ledger").splitWhitespace()
  doAssert fields.len == 3, "ledger is not three numbers: " & $fields
  (parseInt(fields[0]), parseInt(fields[1]), parseInt(fields[2]))

proc makeShared(path: string; mode: int) =
  ## Guest root is an unmapped host uid, so the ledger it writes to must be
  ## writable by others. Only the test's own scratch files get these modes.
  doAssert chmod(path.cstring, Mode(mode)) == 0, "chmod " & path

# ---------------------------------------------------------------------------

proc uniqueName(tag: string): string =
  "rqtest-" & $getCurrentProcessId() & "-" & tag

proc waitForSocket(path: string; daemon: Process): bool =
  let deadline = epochTime() + 20.0
  while epochTime() < deadline:
    var info: Stat
    if lstat(path.cstring, info) == 0 and S_ISSOCK(info.st_mode):
      return true
    if not daemon.running(): return false
    sleep(50)
  false

proc startPrivateDaemon(root, socket: string; hostConfig = ""):
    tuple[daemon: Process, env: StringTableRef] =
  ## The stand-in host daemon: a private ``runquotad`` on ``socket`` with a
  ## ``BudgetCpus`` budget, every file it would otherwise reach for on the
  ## host kept under ``root``, capture and ambient sampling off. ``env`` is
  ## this process's environment without any RunQuota variable that would
  ## point a client elsewhere.
  var daemonEnv = newStringTable(modeCaseSensitive)
  for k, v in envPairs(): daemonEnv[k] = v
  for k in ["RUNQUOTA_SOCKET", "RUNQUOTA_ENDPOINT_OWNER_UID",
            "RUNQUOTA_ENDPOINT_GROUP", "RUNQUOTA_SESSION", "RUNQUOTA_CLASS",
            "RUNQUOTA_PARENT_LEASE", "RUNQUOTA_EXIT_WITH_PARENT",
            "LISTEN_PID", "LISTEN_FDS"]:
    daemonEnv.del(k)
  daemonEnv["RUNQUOTA_ENDPOINT_SCOPE"] = "private"
  if hostConfig.len > 0:
    writeFile(root / "host.toml", hostConfig)
  let daemon = spawn(binDir / "runquotad", @["--socket", socket,
    "--host-config", root / "host.toml",
    "--host-identity-file", root / "host-id",
    "--estimate-db", root / "est.sqlite",
    "--no-write-stats",
    "--ambient-sample-interval-millis", "0",
    "--memory-pressure-source", "unavailable",
    "--cpu-pressure-file", root / "cpu-pressure",
    "--cpu-milli", $(BudgetCpus * 1000), "--memory-bytes",
    $(16'i64 * 1024 * 1024 * 1024)], daemonEnv)
  (daemon, daemonEnv)

proc waitForPort(portFile: string; serve: Process): int =
  let deadline = epochTime() + 20.0
  while epochTime() < deadline:
    if fileExists(portFile):
      let raw = readFile(portFile).strip()
      if raw.len > 0:
        try: return parseInt(raw)
        except ValueError: discard
    if not serve.running(): return -1
    sleep(50)
  -1

type ServeReply = object
  status: int
  body: string          ## non-200 response body
  lines: seq[string]    ## ``log`` lines
  errors: seq[string]   ## ``error`` events
  code: int             ## ``exit`` code; -1 when none

proc postExec(port: int; token: string; argv: seq[string]): ServeReply =
  ## ``POST /v1/exec`` as garm-provider-gosti's remote backend sends it.
  result.code = -1
  var sock = newSocket()
  defer: sock.close()
  sock.connect("127.0.0.1", Port(port))
  let body = $toJson(ExecRequest(v: ProtocolVersion, argv: argv))
  sock.sendRequest("POST", PathExec, "127.0.0.1:" & $port,
                   @[("Authorization", AuthScheme & token),
                     ("Content-Type", "application/json")], body)
  let head = sock.readResponseHead()
  result.status = head.status
  if head.status != 200:
    result.body = sock.readBodyByLength(head.headers)
    return
  for chunk in sock.readChunks():
    for raw in chunk.splitLines():
      let line = raw.strip()
      if line.len == 0: continue
      let ev = parseEvent(line)
      case ev.kind
      of ekLog: result.lines.add(ev.line)
      of ekError: result.errors.add(ev.message)
      of ekExit: result.code = ev.code

suite "incus container builds lease from the host daemon":
  test "a container build counts against the host budget":
    # Short root: sun_path is 108 bytes.
    let root = createTempDir("rqhost-", "", "/tmp")
    defer: removeDir(root)
    doAssert chmod(root.cstring, Mode(0o700)) == 0
    let socket = root / "d.sock"
    let ledger = createTempDir("rqhost-ledger-", "", "/tmp")
    defer: removeDir(ledger)
    makeShared(ledger, 0o777)
    writeFile(ledger / "ledger", "0 0 0\n")
    writeFile(ledger / "lock", "")
    writeFile(ledger / "events", "")
    writeFile(ledger / "job.sh", JobScript)
    makeShared(ledger / "ledger", 0o666)
    makeShared(ledger / "lock", 0o666)
    makeShared(ledger / "events", 0o666)
    makeShared(ledger / "job.sh", 0o755)

    let group = uniqueName("session")
    defer: stopStarted()
    # The budget is the only input admission reads here.
    let (daemon, daemonEnv) = startPrivateDaemon(root, socket)
    require waitForSocket(socket, daemon)

    # Point gosti (and the host jobs) at the private daemon, and give this
    # process the session the container must join.
    var hostEnv = newStringTable(modeCaseSensitive)
    for k, v in daemonEnv: hostEnv[k] = v
    hostEnv["RUNQUOTA_SOCKET"] = socket
    hostEnv["RUNQUOTA_SESSION"] = group
    putEnv("RUNQUOTA_SOCKET", socket)
    putEnv("RUNQUOTA_SESSION", group)
    defer:
      delEnv("RUNQUOTA_SOCKET")
      delEnv("RUNQUOTA_SESSION")

    var mounts = @[
      IncusDiskMount(hostPath: binDir, guestPath: GuestBinDir, readOnly: true),
      IncusDiskMount(hostPath: ledger, guestPath: GuestLedgerDir)]
    var roots: seq[string] = @[]
    for exe in ["runquota", "runquotad"]:
      for r in storeRoots(binDir / exe):
        if r notin roots: roots.add(r)
    for r in roots:
      mounts.add(IncusDiskMount(hostPath: r, guestPath: r, readOnly: true))

    let name = uniqueName("share")
    let owner = uniqueName("owner")
    defer:
      if incus.containerExists(name):
        discard incus.deleteContainer(name)
    var vm: VmHandle
    try:
      vm = incus.provisionEphemeralClone(EphemeralIncusSpec(
        name: name, ephemeral: false, ownerToken: owner, mounts: mounts,
        shareHostRunQuota: true))
    except GostiError as e:
      if "Failed getting remote image info" in e.msg or
          "unable to resolve" in e.msg.toLowerAscii():
        stopStarted()
        skip("the image " & image & " cannot be resolved: " & e.msg)
      raise

    # The proxy device is the one gosti added, with the owner's credentials.
    let device = incus.runIncus(@["config", "device", "get", name,
      IncusRunQuotaDevice, "security.uid"], timeoutSec = 30)
    check device.exitCode == 0
    check device.stdout.strip() == $geteuid()
    let sessionKey = incus.runIncus(@["config", "get", name,
      IncusRunQuotaSessionKey], timeoutSec = 30)
    check sessionKey.stdout.strip() == group

    # ---- the jobs: all four started together ---------------------------
    var jobs: seq[(string, Process)] = @[]
    for i in 1 .. JobsPerSide:
      let tag = "host-" & $i
      jobs.add((tag, spawn(binDir / "runquota", @["run", "--verbose",
        "--width", "1", "--", "/bin/sh", ledger / "job.sh", ledger, tag,
        $JobSeconds], hostEnv)))
    for i in 1 .. JobsPerSide:
      let tag = "container-" & $i
      var argv = incus.incusCmd[1 .. ^1]
      argv.add(@["exec", name, "--", GuestBinDir / "runquota", "run",
        "--verbose", "--width", "1", "--", "/bin/sh",
        GuestLedgerDir / "job.sh", GuestLedgerDir, tag, $JobSeconds])
      jobs.add((tag, startProcess(incus.incusCmd[0], args = argv,
        options = {poUsePath, poStdErrToStdOut})))
      started.add(jobs[^1][1])

    # ---- while they run: who does the daemon say they belong to ---------
    var statusEnv = newStringTable(modeCaseSensitive)
    for k, v in hostEnv: statusEnv[k] = v
    statusEnv.del("RUNQUOTA_SESSION")
    var maxGroupSessions = 0
    var owners = initHashSet[int]()
    var foreignLeases = 0
    let watchUntil = epochTime() + float(JobSeconds * 2 + 10)
    while epochTime() < watchUntil:
      var allDone = true
      for (_, p) in jobs:
        if p.running(): allDone = false
      if allDone: break
      let s = execProcess(binDir / "runquota", args = ["status", "--json"],
                          env = statusEnv, options = {})
      try:
        for g in parseJson(s)["session_groups"]:
          owners.incl(g["owner_uid"].getInt)
          if g["name"].getStr == group:
            maxGroupSessions = max(maxGroupSessions, g["sessions"].getInt)
      except CatchableError:
        discard
      let l = execProcess(binDir / "runquota", args = ["leases", "--json"],
                          env = statusEnv, options = {})
      try:
        var n = 0
        for lease in parseJson(l)["leases"]:
          if lease{"foreign_pid_namespace"}.getBool(false): inc n
        foreignLeases = max(foreignLeases, n)
      except CatchableError:
        discard
      sleep(200)

    var outputs = initTable[string, string]()
    for (tag, p) in jobs:
      let (code, output) = p.finish()
      outputs[tag] = output
      checkpoint(tag & " exit " & $code & ":\n" & output)
      check code == 0
      # Leased, never the "no daemon reached ... running unchanged" path.
      check "lease " in output
      check "no daemon reached" notin output

    let counted = readLedger(ledger)
    checkpoint("ledger: current=" & $counted.current & " peak=" &
      $counted.peak & " total=" & $counted.total & "\nevents:\n" &
      readFile(ledger / "events"))
    check counted.total == 2 * JobsPerSide
    check counted.current == 0
    check counted.peak <= BudgetCpus
    check counted.peak == BudgetCpus
    # Attribution: one group, the session's, owned by this uid, joined by
    # more sessions than the host side opened (so the container's joined it).
    checkpoint("owners seen: " & $owners & ", sessions in " & group & ": " &
      $maxGroupSessions & ", foreign-namespace leases: " & $foreignLeases)
    echo "  measured: peak=" & $counted.peak & " of budget " & $BudgetCpus &
      ", jobs=" & $counted.total & ", group " & group & " sessions<=" &
      $maxGroupSessions & ", owners=" & $owners &
      ", foreign-namespace leases<=" & $foreignLeases
    echo "  events: " & readFile(ledger / "events").strip().replace("\n", "; ")
    check owners == toHashSet([int(getuid())])
    check maxGroupSessions > JobsPerSide
    check foreignLeases >= 1

    # ---- the forwarder dies mid-lease -----------------------------------
    # A container job holds the whole budget; then the device is removed,
    # which ends its forwarder (the connection's peer, watched in the
    # foreign-namespace child's place). The lease must be released -- the
    # budget is free for a host job and no lease is left behind -- rather
    # than held for the daemon's lifetime.
    var holdArgv = incus.incusCmd[1 .. ^1]
    holdArgv.add(@["exec", name, "--", GuestBinDir / "runquota", "run",
      "--verbose", "--width", $BudgetCpus, "--", "/bin/sh", "-c", "sleep 25"])
    let holder = startProcess(incus.incusCmd[0], args = holdArgv,
                              options = {poUsePath, poStdErrToStdOut})
    started.add(holder)
    var held = false
    let holdDeadline = epochTime() + 20.0
    while epochTime() < holdDeadline and not held:
      let l = execProcess(binDir / "runquota", args = ["leases", "--json"],
                          env = statusEnv, options = {})
      try:
        for lease in parseJson(l)["leases"]:
          if lease["state"].getStr == "running" and
              lease{"foreign_pid_namespace"}.getBool(false):
            held = true
      except CatchableError:
        discard
      if not held: sleep(200)
    # `check`, not `require`: `require` ends the test without running the
    # `defer`s that delete the container and stop the daemon.
    check held
    if held:
      let removed = incus.runIncus(@["config", "device", "remove", name,
        IncusRunQuotaDevice], timeoutSec = 60)
      check removed.exitCode == 0
      let after = startProcess(binDir / "runquota", args = @["run",
        # `/bin/sh`, not `/bin/true`: NixOS has only the former.
        "--verbose", "--width", $BudgetCpus, "--", "/bin/sh", "-c", "true"],
        env = hostEnv, options = {poStdErrToStdOut})
      started.add(after)
      # On POSIX `waitForExit` kills a process still running at its bound, so
      # a host job still waiting for the budget after 20 s reads as 137.
      let afterCode = after.waitForExit(20_000)
      let afterText = after.outputStream.readAll()
      checkpoint("host job after the forwarder died: exit " & $afterCode &
        "\n" & afterText)
      check afterCode == 0
      check "lease " in afterText
      var leftover = -1
      try:
        leftover = parseJson(execProcess(binDir / "runquota",
          args = ["leases", "--json"], env = statusEnv,
          options = {}))["leases"].len
      except CatchableError:
        discard
      check leftover == 0
      echo "  forwarder removed mid-lease: host job exit=" & $afterCode &
        ", leases left=" & $leftover & ", container job still running=" &
        $holder.running()

    incus.stopAndCleanup(vm, deleteVm = true)
    check not incus.containerExists(name)

  test "a container made through gosti serve leases in the job's group and class":
    let root = createTempDir("rqserve-", "", "/tmp")
    defer: removeDir(root)
    doAssert chmod(root.cstring, Mode(0o700)) == 0
    let socket = root / "d.sock"
    # A `ci` reservation: the daemon serves `class-ci.sock` beside its
    # endpoint, with the default owner (the daemon's account, this uid) and
    # mode 0600, which the forwarder (this uid) may connect to.
    defer: stopStarted()
    let (daemon, daemonEnv) = startPrivateDaemon(root, socket,
      "[reservation.ci]\ncpu-milli = 1000\n")
    let classSocket = runquotaClassSocket(socket, "ci")
    check classSocket == root / "class-ci.sock"
    require waitForSocket(socket, daemon)
    require waitForSocket(classSocket, daemon)

    # `gosti serve`, configured like a deployed one: its workers inherit its
    # environment, so they forward for the endpoint it names.
    let token = "rqserve-bearer-" & $getCurrentProcessId()
    writeFile(root / "token", token)
    var serveEnv = newStringTable(modeCaseSensitive)
    for k, v in daemonEnv: serveEnv[k] = v
    serveEnv["RUNQUOTA_SOCKET"] = socket
    serveEnv["GOSTI_EPHEMERAL_STATE_DIR"] = root / "ephemeral"
    serveEnv["GOSTI_CRUD_STATE_DIR"] = root / "crud"
    let serve = spawn(getAppFilename(), @["__serve", root / "token",
                                          root / "port"], serveEnv)
    let port = waitForPort(root / "port", serve)
    require port > 0

    let name = uniqueName("serve")
    let group = "ci/metacraft-labs/gosti/" & $getCurrentProcessId() & ".1/e2e"
    defer:
      if incus.containerExists(name):
        discard incus.deleteContainer(name)
    proc providerArgv(hostSocket: string): seq[string] =
      @["run", "--ephemeral", "--backend", "incus", "--baseline", name,
        "--base-image", image, "--incus-share-host-runquota",
        "--incus-runquota-session", group,
        "--incus-runquota-host-socket", hostSocket,
        "--keep", "--log-format", "json"]

    # Refused before any worker runs: a host socket outside the rendezvous.
    let refused = postExec(port, token,
                           providerArgv("/var/lib/incus/unix.socket"))
    checkpoint("refused: " & $refused.status & " " & refused.body)
    check refused.status == 403
    check "--incus-runquota-host-socket" in refused.body
    check not incus.containerExists(name)
    # ...and a class socket of a class the operator did not allow.
    let otherClass = postExec(port, token, providerArgv(
      runquotaClassSocket(socket, "other")))
    checkpoint("other class: " & $otherClass.status & " " & otherClass.body)
    check otherClass.status == 403
    check "class 'other' is not allowed" in otherClass.body
    check not incus.containerExists(name)

    let made = postExec(port, token, providerArgv(classSocket))
    checkpoint("serve: status " & $made.status & " " & made.body &
      "\nexit " & $made.code & "\n" & made.lines.join("\n") & "\n" &
      made.errors.join("\n"))
    if made.status == 200 and made.code != 0:
      let all = (made.lines & made.errors).join("\n")
      if "Failed getting remote image info" in all or
          "unable to resolve" in all.toLowerAscii():
        stopStarted()
        skip("the image " & image & " cannot be resolved: " & all)
    check made.status == 200
    check made.code == 0
    require incus.containerExists(name)

    # The device the worker added forwards to the class socket, as gosti's
    # owner; the job's group is in the container's environment.
    let connect = incus.runIncus(@["config", "device", "get", name,
      IncusRunQuotaDevice, "connect"], timeoutSec = 30)
    check connect.stdout.strip() == "unix:" & classSocket
    let listen = incus.runIncus(@["config", "device", "get", name,
      IncusRunQuotaDevice, "listen"], timeoutSec = 30)
    check listen.stdout.strip() == "unix:" & IncusRunQuotaGuestSocket
    let uid = incus.runIncus(@["config", "device", "get", name,
      IncusRunQuotaDevice, "security.uid"], timeoutSec = 30)
    check uid.stdout.strip() == $geteuid()
    let sessionKey = incus.runIncus(@["config", "get", name,
      IncusRunQuotaSessionKey], timeoutSec = 30)
    check sessionKey.stdout.strip() == group

    # The RunQuota client and its closure, mounted by the test (a provider's
    # image carries its own client; serve does not admit host mounts).
    var shares = @[(binDir, GuestBinDir)]
    var roots: seq[string] = @[]
    for exe in ["runquota", "runquotad"]:
      for r in storeRoots(binDir / exe):
        if r notin roots: roots.add(r)
    for r in roots: shares.add((r, r))
    for i, (host, guest) in shares:
      let added = incus.runIncus(@["config", "device", "add", name,
        "rqtest-" & $i, "disk", "source=" & host, "path=" & guest,
        "readonly=true"], timeoutSec = 60)
      check added.exitCode == 0

    # A build in the container: leased through the guest's standard
    # rendezvous, with no RunQuota configuration of its own.
    var jobArgv = incus.incusCmd[1 .. ^1]
    jobArgv.add(@["exec", name, "--", GuestBinDir / "runquota", "run",
      "--verbose", "--width", "1", "--", "/bin/sh", "-c", "sleep 6"])
    let job = startProcess(incus.incusCmd[0], args = jobArgv,
                           options = {poUsePath, poStdErrToStdOut})
    started.add(job)
    var statusEnv = newStringTable(modeCaseSensitive)
    for k, v in daemonEnv: statusEnv[k] = v
    statusEnv["RUNQUOTA_SOCKET"] = socket
    var seenClass = ""
    var seenOwner = -1
    var seenActive = 0
    var foreignLeases = 0
    let watchUntil = epochTime() + 20.0
    while epochTime() < watchUntil and job.running():
      let st = execProcess(binDir / "runquota", args = ["status", "--json"],
                           env = statusEnv, options = {})
      try:
        for g in parseJson(st)["session_groups"]:
          if g["name"].getStr == group and g["active_leases"].getInt > 0:
            seenClass = g{"class"}.getStr("")
            seenOwner = g["owner_uid"].getInt
            seenActive = max(seenActive, g["active_leases"].getInt)
      except CatchableError:
        discard
      let l = execProcess(binDir / "runquota", args = ["leases", "--json"],
                          env = statusEnv, options = {})
      try:
        var n = 0
        for lease in parseJson(l)["leases"]:
          if lease{"foreign_pid_namespace"}.getBool(false): inc n
        foreignLeases = max(foreignLeases, n)
      except CatchableError:
        discard
      sleep(200)
    let (jobCode, jobOutput) = job.finish()
    checkpoint("container job exit " & $jobCode & ":\n" & jobOutput)
    echo "  measured: group " & group & " class=" & seenClass & " owner=" &
      $seenOwner & " active<=" & $seenActive & ", foreign-namespace leases<=" &
      $foreignLeases
    check jobCode == 0
    check "lease " in jobOutput
    check "no daemon reached" notin jobOutput
    check seenActive >= 1
    check seenClass == "ci"
    check seenOwner == int(geteuid())
    check foreignLeases >= 1

    # The provider's DeleteInstance, through serve as well.
    let destroyed = postExec(port, token, @["ephemeral-destroy", "--backend",
      "incus", "--baseline", name, "--log-format", "json"])
    checkpoint("destroy: " & $destroyed.status & " exit " & $destroyed.code &
      " " & destroyed.lines.join("\n"))
    check destroyed.status == 200
    check destroyed.code == 0
    check not incus.containerExists(name)

  test "a non-root guest user in the guest's runquota group leases from the host":
    # A CI image: a `runquota` system group and account, and an unprivileged
    # `runner` in the group (as gosti's runner recipes bake them). Built here
    # from the test image and published as a private alias, so gosti's own
    # create path (`provisionEphemeralClone`) is what lays out the guest
    # rendezvous.
    let root = createTempDir("rqgrp-", "", "/tmp")
    defer: removeDir(root)
    doAssert chmod(root.cstring, Mode(0o700)) == 0
    let socket = root / "d.sock"
    defer: stopStarted()
    let (daemon, daemonEnv) = startPrivateDaemon(root, socket)
    require waitForSocket(socket, daemon)
    putEnv("RUNQUOTA_SOCKET", socket)
    defer: delEnv("RUNQUOTA_SOCKET")
    var statusEnv = newStringTable(modeCaseSensitive)
    for k, v in daemonEnv: statusEnv[k] = v
    statusEnv["RUNQUOTA_SOCKET"] = socket

    block grp:
      let source = uniqueName("grp-src")
      let alias = uniqueName("grp-img")
      defer:
        if incus.containerExists(source):
          discard incus.deleteContainer(source)
        discard incus.runIncus(@["image", "delete", alias], timeoutSec = 60)
      let launched = incus.runIncus(@["launch", image, source],
                                    timeoutSec = 600)
      if launched.exitCode != 0 and
          ("Failed getting remote image info" in launched.stdout or
           "unable to resolve" in launched.stdout.toLowerAscii()):
        stopStarted()
        skip("the image " & image & " cannot be resolved: " & launched.stdout)
      # `check` + `break grp`, not `require`, from here on: `require` ends the
      # test without running the `defer`s that delete what was made.
      check launched.exitCode == 0
      if launched.exitCode != 0: break grp
      # Busybox (Alpine) and shadow (Debian, NixOS) spellings of the same
      # accounts; `id` proves the membership either way.
      let accounts = incus.runIncus(@["exec", source, "--", "sh", "-c", """
set -e
if command -v groupadd >/dev/null 2>&1; then
  groupadd --system runquota
  useradd --system --no-create-home --gid runquota \
    --shell /usr/sbin/nologin runquota
  useradd --create-home --shell /bin/sh runner
  usermod -aG runquota runner
else
  addgroup -S runquota
  adduser -S -D -H -G runquota -s /sbin/nologin runquota
  adduser -D -s /bin/sh runner
  addgroup runner runquota
fi
id runner
"""], timeoutSec = 120)
      checkpoint("accounts: " & accounts.stdout)
      check accounts.exitCode == 0
      check "(runquota)" in accounts.stdout
      if accounts.exitCode != 0 or "(runquota)" notin accounts.stdout: break grp
      let stopped = incus.runIncus(@["stop", source], timeoutSec = 300)
      check stopped.exitCode == 0
      if stopped.exitCode != 0: break grp
      let published = incus.runIncus(@["publish", source, "--alias", alias],
                                     timeoutSec = 600)
      checkpoint("publish: " & published.stdout)
      check published.exitCode == 0
      if published.exitCode != 0: break grp
      discard incus.deleteContainer(source)

      var mounts = @[
        IncusDiskMount(hostPath: binDir, guestPath: GuestBinDir, readOnly: true)]
      var roots: seq[string] = @[]
      for exe in ["runquota", "runquotad"]:
        for r in storeRoots(binDir / exe):
          if r notin roots: roots.add(r)
      for r in roots:
        mounts.add(IncusDiskMount(hostPath: r, guestPath: r, readOnly: true))

      let grouped = newIncusBackend(baseImage = alias)
      let name = uniqueName("grp")
      defer:
        if incus.containerExists(name):
          discard incus.deleteContainer(name)
      let vm = grouped.provisionEphemeralClone(EphemeralIncusSpec(
        name: name, ephemeral: false, ownerToken: uniqueName("grp-owner"),
        mounts: mounts, shareHostRunQuota: true))

      # The rendezvous is the group's: the account's, 0750, and a 0660 socket.
      proc guest(command: string): string =
        incus.runIncus(@["exec", name, "--", "sh", "-c", command],
                       timeoutSec = 60).stdout.strip()
      let ids = guest("echo $(id -u runquota):$(getent group runquota | " &
                      "cut -d: -f3)")
      let dirStat = guest("stat -c '%u:%g %a' /run/runquota")
      let sockStat = guest("stat -c '%u:%g %a' /run/runquota/runquotad.sock")
      checkpoint("runquota ids " & ids & ", dir " & dirStat & ", socket " &
        sockStat)
      check dirStat == ids & " 750"
      check sockStat == ids & " 660"
      # The host side is unchanged: the forwarder is still the owner.
      let forwarderUid = incus.runIncus(@["config", "device", "get", name,
        "runquota", "security.uid"], timeoutSec = 30)
      check forwarderUid.stdout.strip() == $geteuid()

      # `runner` and root each hold a lease from the host daemon.
      for user in ["runner", "root"]:
        var argv = incus.incusCmd[1 .. ^1]
        # `--` ends su's own options: busybox su would otherwise take the
        # client's `--verbose` for one of its own.
        argv.add(@["exec", name, "--", "su", "-s", "/bin/sh", "-c",
          "exec \"$0\" \"$@\"", "--", user, GuestBinDir / "runquota", "run",
          "--verbose",
          "--width", "1", "--", "/bin/sh", "-c", "id -un; sleep 4"])
        let job = startProcess(incus.incusCmd[0], args = argv,
                               options = {poUsePath, poStdErrToStdOut})
        started.add(job)
        var held = false
        let deadline = epochTime() + 20.0
        while epochTime() < deadline and job.running() and not held:
          let l = execProcess(binDir / "runquota", args = ["leases", "--json"],
                              env = statusEnv, options = {})
          try:
            for lease in parseJson(l)["leases"]:
              if lease["state"].getStr == "running" and
                  lease{"foreign_pid_namespace"}.getBool(false):
                held = true
          except CatchableError:
            discard
          if not held: sleep(200)
        let (code, output) = job.finish()
        checkpoint(user & " job exit " & $code & ":\n" & output)
        echo "  measured: " & user & " in a guest with a runquota group: exit=" &
          $code & ", lease held on the host=" & $held
        check code == 0
        check held
        check "lease " in output
        check "no daemon reached" notin output
        check output.splitLines().find(user) >= 0

      grouped.stopAndCleanup(vm, deleteVm = true)
      check not incus.containerExists(name)
