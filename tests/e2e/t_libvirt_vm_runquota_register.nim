# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
## t_libvirt_vm_runquota_register — a libvirt VM is a sub-machine of the
## host's RunQuota daemon: gosti's libvirt provider registers the VM's shape
## before its first start, reports its QEMU process and vsock CID after it,
## and the host holds the VM's memory and counts its vCPUs at the full shape
## (no guest daemon links here) until the VM is gone.
##
## Against REAL libvirt and KVM, and a REAL ``runquotad``. No mocks:
##
## * the "host daemon" is a private ``runquotad`` this test starts on a
##   socket in a fresh ``0700`` directory it owns, with a budget of 4 CPUs
##   and 3 GiB; the host's own daemon is never touched.
## * the VM (2 vCPUs, 512 MiB) runs in the USER's libvirt, ``qemu:///session``
##   -- never ``qemu:///system`` -- created by gosti's libvirt provider with
##   ``registerWithHostRunQuota`` from an EMPTY 64 MiB qcow2 golden: it boots
##   no OS (the firmware finds nothing to boot and waits), which is all the
##   host's accounting needs: a QEMU process, its memory and a vsock CID.
## * the vsock CID is the test's own (random, above 100000), and it is
##   checked: the live domain must carry exactly it. A CID another VM of the
##   host holds makes the kernel refuse the start; the test then tries
##   another, at most three in all.
##
## THE SESSION DAEMON RUNS OUTSIDE THIS TEST. libvirt starts the user's
## ``virtqemud`` on the first connection if none runs, as a child of the
## caller -- inside the caller's cgroup -- and every QEMU it starts runs in
## that daemon's cgroup. So the test starts none: ``virtqemud`` must already
## run (its pid file in ``$XDG_RUNTIME_DIR/libvirt``) in a cgroup outside
## the one this test runs in, or the test FAILS before it connects. It
## prints where the daemon and each QEMU really run: the host's lease
## charges a VM, but does not hold its QEMU to the lease's limits.
##
## Cases beside the registration: a provider that ends between the VM's
## start and its report (a ``virsh`` of the test's own, first in the
## provider's command, waits after a successful ``start`` until the test has
## ended the provider with SIGTERM): the holder asks its probe and keeps the
## running VM counted until it is gone. And QEMU's own memory beyond the
## guest's RAM, measured on a domain whose RAM is allocated at its start
## (``memoryBacking``/``allocation mode='immediate'``), at 512 and 1024 MiB.
##
## It touches no domain it did not create: each domain's name carries this
## process's pid, is checked absent before the create, and teardown acts on
## those names only. Teardown runs on every way out (the end of the cases, a
## failed setup, SIGTERM, SIGINT) -- for a signal, NOT in the handler, which
## only records it: the test's waits check for it and tear down. The domains
## are destroyed and undefined, their files deleted, the holders reaped and
## every process the test started stopped.
##
## Prerequisites, each a printed SKIP when absent (a skip is not a pass):
## Linux, ``/dev/kvm`` and ``/dev/vhost-vsock`` read-write, ``virsh`` and
## ``qemu-img`` on PATH, a reachable ``qemu:///session``, and
## ``GOSTI_RUNQUOTA_BIN_DIR`` naming a directory with ``runquota`` and
## ``runquotad`` built for this host. A session daemon started inside this
## test's cgroup, or none running, is a FAILURE, not a skip.

import std/[exitprocs, json, os, osproc, posix, random, streams, strtabs,
            strutils, tables, tempfiles, times, unittest]
import gosti

when not defined(linux):
  echo "[skip] t_libvirt_vm_runquota_register: Linux host required"
  quit(0)

const
  BudgetCpus = 4
  BudgetMemory = 3'i64 * 1024 * 1024 * 1024
  VmCpus = 2
  VmMemoryMB = 512
  SessionUri = "qemu:///session"
  CidAttempts = 3
  ChildEnv = "GOSTI_E2E_UNREPORTED_PROVIDER"
  MiB = 1024'i64 * 1024

# THE PROVIDER THAT ENDS BEFORE ITS REPORT: this executable, started again
# with ``ChildEnv`` set to the create's parameters, creates one registered VM
# through the provider and nothing else. The test ends it with SIGTERM while
# its ``virsh start`` waits (see the case).
if getEnv(ChildEnv).len > 0:
  let a = parseJson(getEnv(ChildEnv))
  let b = newLibvirtBackend(virshCmd = a["virsh"].getStr,
    libvirtUri = SessionUri, imagePoolDir = a["pool"].getStr)
  discard b.provisionEphemeralClone(EphemeralCloneSpec(
    name: a["name"].getStr, goldenImage: a["golden"].getStr,
    serialLogPath: a["serial"].getStr, cpus: VmCpus, memoryMB: VmMemoryMB,
    sshForwardPort: a["port"].getInt, vsockCid: uint32(a["cid"].getInt),
    registerWithHostRunQuota: true,
    runquotaCommand: @[a["runquota"].getStr], runquotaWaitSec: 60))
  quit(0)

proc skip(reason: string) =
  echo "[skip] t_libvirt_vm_runquota_register: " & reason
  quit(0)

proc fail(reason: string) =
  echo "[FAILED] t_libvirt_vm_runquota_register: " & reason
  quit(1)

proc cgroupOf(pid: int): string =
  ## The process's cgroup v2 path, e.g. /user.slice/.../x.service.
  try:
    for line in readFile("/proc/" & $pid & "/cgroup").splitLines():
      if line.startsWith("0::"): return line[3 .. ^1]
  except CatchableError: discard
  ""

proc unitOf(cgroup: string): string =
  ## The unit a cgroup belongs to in the user's manager: the first
  ## ``.service`` or ``.scope`` below ``user@UID.service``, as a path prefix.
  var prefix = ""
  var inUserManager = false
  for part in cgroup.split('/'):
    if part.len == 0: continue
    prefix.add("/" & part)
    if part.startsWith("user@"):
      inUserManager = true
    elif inUserManager and (part.endsWith(".service") or part.endsWith(".scope")):
      return prefix
  prefix

let binDir = getEnv("GOSTI_RUNQUOTA_BIN_DIR")
if binDir.len == 0 or not fileExists(binDir / "runquota") or
    not fileExists(binDir / "runquotad"):
  skip("GOSTI_RUNQUOTA_BIN_DIR must name a directory holding runquota and " &
    "runquotad")
for dev in ["/dev/kvm", "/dev/vhost-vsock"]:
  if access(dev.cstring, R_OK or W_OK) != 0:
    skip(dev & " must be readable and writable")
if findExe("virsh").len == 0 or findExe("qemu-img").len == 0:
  skip("virsh and qemu-img are required")

# BEFORE ANY CONNECTION: the session daemon runs, outside this test's unit.
let ownUnit = unitOf(cgroupOf(getCurrentProcessId()))
var sessionDaemonPid = 0
for pidName in ["virtqemud.pid", "libvirtd.pid"]:
  let pidFile = getEnv("XDG_RUNTIME_DIR") / "libvirt" / pidName
  if sessionDaemonPid == 0 and fileExists(pidFile):
    try:
      let pid = parseInt(readFile(pidFile).strip())
      if dirExists("/proc/" & $pid): sessionDaemonPid = pid
    except ValueError: discard
if sessionDaemonPid == 0:
  fail("no session libvirt daemon runs; start virtqemud outside this " &
    "test's cgroup first (the test starts none, so that no VM runs in it)")
let sessionDaemonCgroup = cgroupOf(sessionDaemonPid)
echo "  session daemon: " & readFile("/proc/" & $sessionDaemonPid &
  "/comm").strip() & " " & $sessionDaemonPid & " in " & sessionDaemonCgroup &
  "; this test in " & ownUnit
if ownUnit.len > 0 and (sessionDaemonCgroup == ownUnit or
    sessionDaemonCgroup.startsWith(ownUnit & "/")):
  fail("the session daemon runs inside this test's unit (" & ownUnit &
    "): its VMs would run in this test's cgroup")
if execCmdEx("virsh --connect " & SessionUri & " uri").exitCode != 0:
  skip(SessionUri & " is not reachable")

# ---------------------------------------------------------------------------
# Processes this test starts: recorded at spawn, and only these are stopped.

var started: seq[Process] = @[]

var pendingSignal {.volatile.}: cint = 0
proc checkSignal()

proc spawn(exe: string; args: seq[string]; env: StringTableRef = nil): Process =
  result = startProcess(exe, args = args, env = env,
                        options = {poStdErrToStdOut, poUsePath})
  result.inputStream.close()
  started.add(result)

proc exitedWithin(p: Process; millis: int): bool =
  let deadline = epochTime() + float(millis) / 1000.0
  while p.running():
    checkSignal()
    if epochTime() >= deadline:
      return false
    sleep(50)
  true

proc stopOne(p: Process) =
  if p.running():
    p.terminate()
    let deadline = epochTime() + 5.0
    while p.running() and epochTime() < deadline: sleep(50)
    if p.running():
      p.kill()
      let hard = epochTime() + 5.0
      while p.running() and epochTime() < hard: sleep(50)

proc stopStarted() =
  for p in started:
    p.stopOne()
    p.close()
  started.setLen(0)

proc finish(p: Process): tuple[code: int, output: string] =
  let output = p.outputStream.readAll()
  (p.waitForExit(), output)

proc run(cmd: seq[string]; timeoutSec = 120): tuple[code: int, output: string] =
  let p = startProcess(cmd[0], args = cmd[1 .. ^1],
    options = {poUsePath, poStdErrToStdOut})
  p.inputStream.close()
  started.add(p)
  if not p.exitedWithin(timeoutSec * 1000):
    return (-1, "timed out: " & cmd.join(" "))
  p.finish()

proc virsh(args: varargs[string]): tuple[code: int, output: string] =
  run(@["virsh", "--connect", SessionUri] & @args, 60)

proc waitForSocket(path: string; daemon: Process): bool =
  let deadline = epochTime() + 20.0
  while epochTime() < deadline:
    checkSignal()
    var info: Stat
    if lstat(path.cstring, info) == 0 and S_ISSOCK(info.st_mode):
      return true
    if not daemon.running(): return false
    sleep(50)
  false

var hostEnv: StringTableRef

proc status(): JsonNode =
  try:
    parseJson(execProcess(binDir / "runquota", args = ["status", "--json"],
      env = hostEnv, options = {}))
  except CatchableError:
    newJNull()

proc vmEntry(name: string): JsonNode =
  let s = status()
  if s.kind == JObject and s.hasKey("virtual_machines"):
    for vm in s["virtual_machines"]:
      if vm{"name"}.getStr == name:
        return vm
  newJNull()

proc leaseCount(): int =
  try:
    parseJson(execProcess(binDir / "runquota", args = ["leases", "--json"],
      env = hostEnv, options = {}))["leases"].len
  except CatchableError:
    -1

proc fitsNow(cpuMilli: int; memoryBytes: int64): tuple[granted: bool, output: string] =
  ## Whether a host lease of this size is granted NOW: ``runquota acquire``
  ## is refused ("does not fit") rather than queued when it does not fit,
  ## so each call is one admission decision of the host daemon.
  let p = spawn(binDir / "runquota", @["acquire", "--cpu", $cpuMilli,
    "--mem", $memoryBytes, "--", "/bin/sh", "-c", "true"], hostEnv)
  if not p.exitedWithin(15_000):
    return (false, "no answer within 15 s")
  let (code, output) = p.finish()
  (code == 0, output)

proc fitsWithin(cpuMilli: int; memoryBytes: int64;
                seconds: int): tuple[granted: bool, output: string] =
  let deadline = epochTime() + float(seconds)
  while true:
    checkSignal()
    result = fitsNow(cpuMilli, memoryBytes)
    if result.granted or epochTime() >= deadline:
      return
    sleep(250)

proc residentBytes(pid: int): tuple[rss, peak: int64] =
  ## ``VmRSS`` and ``VmHWM`` (the peak resident set) of ``pid``, in bytes;
  ## zeros once it is gone.
  try:
    for line in readFile("/proc/" & $pid & "/status").splitLines():
      let f = line.splitWhitespace()
      if f.len >= 2 and f[0] == "VmRSS:": result.rss = parseBiggestInt(f[1]) * 1024
      if f.len >= 2 and f[0] == "VmHWM:": result.peak = parseBiggestInt(f[1]) * 1024
  except CatchableError: discard

proc domainNames(): seq[string] =
  let listed = virsh("list", "--all", "--name")
  doAssert listed.code == 0, "virsh list failed: " & listed.output
  for line in listed.output.splitLines():
    if line.strip().len > 0: result.add(line.strip())

# ---------------------------------------------------------------------------
# The world the cases share: one host daemon, one VM; torn down once.

var
  root, socket, name, xmlPath, serialTempPath: string
  backend: LibvirtBackend
  vm: VmHandle
  haveVm = false
  cid = 0'u32
  qemuPid = 0
  tornDown = false
  tearDownDone = false
  golden = ""
  otherNames: seq[string] = @[]
    ## Further domains this test creates (the unreported provider's, the
    ## measurement's); each name carries this process's pid.

proc tearDown() =
  ## Every way out ends here. The provider's own cleanup first (it checks
  ## the domain's UUID); then, for a create the test stopped half-way, the
  ## domain by its name -- which carries this process's pid and was absent
  ## before the create, so it is this test's.
  ## A signal that arrives meanwhile is only recorded (``checkSignal``): no
  ## step is cut short, and none asserts, so each one runs.
  if tornDown: return
  tornDown = true
  if haveVm:
    try: backend.stopAndCleanup(vm, deleteVm = true)
    except CatchableError: discard
  # When the listing fails, each name is destroyed and undefined anyway.
  let listed = virsh("list", "--all", "--name")
  var present: seq[string] = @[]
  for line in listed.output.splitLines():
    if line.strip().len > 0: present.add(line.strip())
  for n in @[name] & otherNames:
    if n.len > 0 and (listed.code != 0 or n in present):
      discard virsh("destroy", n)
      discard virsh("undefine", n, "--nvram")
  if name.len > 0:
    try:
      let problem = reapVmHolderProblem(name)
      if problem.len > 0: echo "  teardown: " & problem
    except CatchableError as e:
      echo "  teardown: the holder's reap failed: " & e.msg
  stopStarted()
  for path in [xmlPath, serialTempPath]:
    if path.len > 0 and fileExists(path): removeFile(path)
  for n in otherNames:
    let x = getTempDir() / "gosti-ephemeral" / (n & ".xml")
    if fileExists(x): removeFile(x)
  if root.len > 0:
    removeDir(root)
  delEnv("RUNQUOTA_SOCKET")
  delEnv("RUNQUOTA_ENDPOINT_SCOPE")
  delEnv("RUNQUOTA_SESSION")
  tearDownDone = true

proc setUpHostAndVm() =
  root = createTempDir("rqlv-", "", "/tmp")
  doAssert chmod(root.cstring, Mode(0o700)) == 0
  socket = root / "d.sock"
  var daemonEnv = newStringTable(modeCaseSensitive)
  for k, v in envPairs(): daemonEnv[k] = v
  for k in ["RUNQUOTA_SOCKET", "RUNQUOTA_ENDPOINT_OWNER_UID",
            "RUNQUOTA_ENDPOINT_GROUP", "RUNQUOTA_SESSION",
            "RUNQUOTA_EXIT_WITH_PARENT", "LISTEN_PID", "LISTEN_FDS"]:
    daemonEnv.del(k)
  daemonEnv["RUNQUOTA_ENDPOINT_SCOPE"] = "private"
  # THE HOST'S LOAD AND PRESSURE ARE PINNED for this private daemon, as
  # RunQuota's own fixtures pin them: a daemon grants no new lease while
  # the host's one-minute load is above its limit, or CPU or I/O pressure
  # holds, and a shared test host's load would decide this test. Memory
  # pressure is off. What the test checks is the VM's CHARGE.
  let quietPressure = "some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n" &
    "full avg10=0.00 avg60=0.00 avg300=0.00 total=0\n"
  writeFile(root / "load", "0.00 0.00 0.00 1/1 1\n")
  writeFile(root / "cpu-pressure", quietPressure)
  writeFile(root / "io-pressure", quietPressure)
  let daemon = spawn(binDir / "runquotad", @["--socket", socket,
    "--host-config", root / "host.toml",
    "--host-identity-file", root / "host-id",
    "--estimate-db", root / "est.sqlite",
    "--no-write-stats",
    "--ambient-sample-interval-millis", "0",
    "--memory-pressure-source", "unavailable",
    "--cpu-pressure-file", root / "cpu-pressure",
    "--io-pressure-file", root / "io-pressure",
    "--load-file", root / "load",
    "--cpu-milli", $(BudgetCpus * 1000),
    "--memory-bytes", $BudgetMemory], daemonEnv)
  doAssert waitForSocket(socket, daemon), "the host runquotad did not start"
  hostEnv = newStringTable(modeCaseSensitive)
  for k, v in daemonEnv: hostEnv[k] = v
  hostEnv["RUNQUOTA_SOCKET"] = socket
  putEnv("RUNQUOTA_SOCKET", socket)
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  putEnv("RUNQUOTA_SESSION", "rqlv-" & $getCurrentProcessId())

  # The golden: an empty disk, so the VM boots no OS.
  golden = root / "golden.qcow2"
  let made = run(@["qemu-img", "create", "-f", "qcow2", golden, "64M"])
  doAssert made.code == 0, "qemu-img create failed: " & made.output

  name = StaleSweepPrefix & "rqlv-" & $getCurrentProcessId()
  doAssert name notin domainNames(), "a domain named " & name &
    " already exists; it is not this test's, and the test touches nothing"
  xmlPath = getTempDir() / "gosti-ephemeral" / (name & ".xml")
  backend = newLibvirtBackend(libvirtUri = SessionUri,
    imagePoolDir = root / "pool")
  randomize()
  var lastError = ""
  for attempt in 1 .. CidAttempts:
    cid = uint32(100_000 + rand(1_000_000_000))
    # The provider refuses paths that exist; a failed attempt's are this
    # test's (the name carries its pid).
    serialTempPath = root / ("serial-" & $attempt & ".log")
    if fileExists(xmlPath): removeFile(xmlPath)
    try:
      vm = backend.provisionEphemeralClone(EphemeralCloneSpec(
        name: name, goldenImage: golden, serialLogPath: serialTempPath,
        cpus: VmCpus, memoryMB: VmMemoryMB,
        sshForwardPort: 20_000 + rand(20_000), vsockCid: cid,
        registerWithHostRunQuota: true,
        runquotaCommand: @[binDir / "runquota"], runquotaWaitSec: 60))
      haveVm = true
      break
    except CatchableError as e:
      lastError = e.msg
      # The provider cleaned up after itself; only a CID in use is retried.
      if not ("in use" in e.msg.toLowerAscii() or "eaddrinuse" in e.msg.toLowerAscii()):
        break
  if not haveVm:
    # What held it, in the daemon's own words.
    echo "  leases when the create gave up: " & execProcess(binDir / "runquota",
      args = ["leases", "--json"], env = hostEnv, options = {}).strip()
  doAssert haveVm, "the VM was not created: " & lastError
  doAssert vm.extra["runquotaLease"].len > 0
  qemuPid = parseInt(readFile(backend.qemuPidFile(name)).strip())

proc onSignal(sig: cint) {.noconv.} =
  # ONLY RECORDED: the teardown runs from the test's own waits
  # (``checkSignal``), not from a signal handler.
  pendingSignal = sig

proc checkSignal() =
  let sig = pendingSignal
  if sig == 0: return
  # DURING THE TEARDOWN a signal is kept, not acted on: the teardown runs
  # to its end, and its caller ends the process by the signal after it.
  if tornDown and not tearDownDone: return
  pendingSignal = 0
  tearDown()
  # End BY the signal, so the caller sees it (128 + sig in a shell). quit()
  # cannot say so: it exits 127 for any code above 127.
  signal(sig, SIG_DFL)
  discard posix.kill(getpid(), sig)
  quit(1)  # not reached

signal(SIGTERM, onSignal)
signal(SIGINT, onSignal)
# A failed `require` quits the program: the clean-up runs then too.
addExitProc(tearDown)

try:
  setUpHostAndVm()
  checkSignal()
except CatchableError, AssertionDefect:
  # A signal that interrupted the create ends the test BY the signal.
  checkSignal()
  tearDown()
  raise

suite "a libvirt VM registered with the host RunQuota daemon":
  test "it runs with the test's own vsock CID, registered with its QEMU " &
      "process, counted at its full shape":
    let live = virsh("dumpxml", name)
    check live.code == 0
    check parseVsockCid(live.output) == cid
    check vm.extra["vsockCid"] == $cid
    let entry = vmEntry(name)
    checkpoint("registration: " & $entry)
    check entry{"lease_state"}.getStr == "running"
    check entry{"process_id"}.getInt == qemuPid
    check entry{"vsock_cid"}.getInt == int(cid)
    check entry{"link"}.getStr == "unlinked"
    check entry{"counted_at"}.getStr == "full-shape"
    check entry{"charged_cpu_milli"}.getInt == VmCpus * 1000
    check entry{"memory_bytes"}.getInt ==
      (VmMemoryMB + LibvirtQemuOverheadMiB) * 1024 * 1024
    check entry{"lease_id"}.getInt == parseInt(vm.extra["runquotaLease"])
    # What is left of the host's CPU budget fits; one CPU more does not.
    let left = fitsNow((BudgetCpus - VmCpus) * 1000, 1 shl 20)
    checkpoint("the CPUs left: " & left.output)
    check left.granted
    let more = fitsNow((BudgetCpus - VmCpus + 1) * 1000, 1 shl 20)
    checkpoint("one CPU more: " & more.output)
    check not more.granted
    # Where the QEMU process REALLY runs: the session daemon's cgroup, not
    # this test's and not the lease's. The host's lease charges the VM; it
    # does not hold QEMU to the lease's limits.
    let qemuCgroup = cgroupOf(qemuPid)
    echo "  QEMU cgroup: " & qemuCgroup & " (session daemon's unit: " &
      unitOf(sessionDaemonCgroup) & ")"
    check not (qemuCgroup == ownUnit or qemuCgroup.startsWith(ownUnit & "/"))
    echo "  registered: QEMU " & $qemuPid & ", vsock CID " & $cid &
      ", charged " & $entry{"charged_cpu_milli"}.getInt & "m; " &
      $(BudgetCpus - VmCpus) & " CPUs fit, " & $(BudgetCpus - VmCpus + 1) &
      " do not"

  test "its memory is never granted to host leases while it runs, and " &
      "comes back when it is gone; nothing is left":
    # The VM is charged its RAM plus QEMU's overhead: the budget minus both
    # fits, and the budget minus the RAM alone does not, so the overhead is
    # held too.
    let budgetLeft = BudgetMemory -
      int64(VmMemoryMB + LibvirtQemuOverheadMiB) * 1024 * 1024
    let ramOnly = BudgetMemory - int64(VmMemoryMB) * 1024 * 1024
    let bigWhileRunning = fitsNow(1000, ramOnly)
    checkpoint("budget minus the VM's RAM alone while the VM runs: " &
      bigWhileRunning.output)
    check not bigWhileRunning.granted
    let fits = fitsNow(1000, budgetLeft)
    checkpoint("budget minus the VM's RAM and QEMU's overhead while the VM " &
      "runs: " & fits.output)
    check fits.granted
    let unallocated = residentBytes(qemuPid)
    echo "  registered VM's QEMU (RAM not allocated ahead): peak resident " &
      $(unallocated.peak div MiB) & " MiB for a " & $VmMemoryMB &
      " MiB guest that boots no OS"
    backend.stopAndCleanup(vm, deleteVm = true)
    haveVm = false
    check name notin domainNames()
    check not dirExists("/proc/" & $qemuPid)
    check vmHolderPid(name) == 0
    let bigAfter = fitsWithin(1000, ramOnly, 20)
    checkpoint("budget minus the VM's RAM alone after the VM was deleted: " &
      bigAfter.output)
    check bigAfter.granted
    check leaseCount() == 0
    check vmEntry(name).kind == JNull
    check not fileExists(backend.overlayPathFor(name))
    echo "  memory: " & $(ramOnly shr 20) & " MiB refused while the VM ran, " &
      $(budgetLeft shr 20) & " MiB granted; after the delete " &
      $(ramOnly shr 20) & " MiB granted=" & $bigAfter.granted &
      ", leases left=" & $leaseCount()

  test "a provider that ends between the VM's start and its report: the " &
      "holder asks its probe and keeps the running VM counted until it is " &
      "gone":
    let n = StaleSweepPrefix & "rqlv-" & $getCurrentProcessId() & "-u"
    check n notin domainNames()
    otherNames.add(n)
    # The provider's virsh: the real one, which after a SUCCESSFUL start
    # waits until the test lets it go. The domain then runs and the
    # provider has not reported it: the test ends the provider there.
    let gate = root / "gate"
    createDir(gate)
    let wrapper = root / "virsh-waits-after-start"
    writeFile(wrapper, "#!/bin/sh\n" &
      "'" & findExe("virsh") & "' \"$@\"; rc=$?\n" &
      "for a in \"$@\"; do\n" &
      "  if [ \"$a\" = start ] && [ $rc -eq 0 ]; then\n" &
      "    : > '" & gate & "/started'\n" &
      "    while [ ! -e '" & gate & "/go' ] && [ -d '" & gate &
        "' ]; do sleep 0.1; done\n" &
      "  fi\n" &
      "done\nexit $rc\n")
    setFilePermissions(wrapper, {fpUserRead, fpUserWrite, fpUserExec})
    var env = newStringTable(modeCaseSensitive)
    for k, v in envPairs(): env[k] = v
    env[ChildEnv] = $(%*{"virsh": wrapper, "pool": root / "pool-u",
      "name": n, "golden": golden, "serial": root / "serial-u.log",
      "port": 20_000 + rand(20_000),
      "cid": 100_000 + rand(1_000_000_000),
      "runquota": binDir / "runquota"})
    let provider = spawn(getAppFilename(), @[], env)
    var reached = false
    let deadline = epochTime() + 180.0
    while epochTime() < deadline:
      checkSignal()
      if fileExists(gate / "started"):
        reached = true
        break
      if not provider.running(): break
      sleep(100)
    if not reached:
      checkpoint("the provider: " & provider.outputStream.readAll())
    require reached
    let upid = parseInt(readFile(backend.qemuPidFile(n)).strip())
    # Granted, and NOT reported: the provider never wrote the pid.
    let before = vmEntry(n)
    check before{"process_id"}.getInt == 0
    let leaseBefore = before{"lease_id"}.getInt
    check leaseBefore != 0
    discard posix.kill(Pid(provider.processID), SIGTERM)
    check provider.exitedWithin(10_000)
    let providerExit = provider.peekExitCode
    check providerExit != -1
    writeFile(gate / "go", "")
    # The holder's stdin has ended: it asks its probe, which finds the
    # domain running, and holds its QEMU.
    var held = newJNull()
    let until = epochTime() + 30.0
    while epochTime() < until:
      checkSignal()
      let e = vmEntry(n)
      if e.kind == JObject and e{"process_id"}.getInt == upid:
        held = e
        break
      sleep(250)
    checkpoint("after the provider ended: " & $vmEntry(n))
    check held.kind == JObject
    # THE SAME LEASE now has QEMU's pid. The provider was gone, so only the
    # holder's probe, asked after the holder's stdin ended, can have
    # reported it.
    check held{"lease_id"}.getInt == leaseBefore
    echo "  unreported path: lease " & $leaseBefore & " had process_id " &
      $before{"process_id"}.getInt & " while the provider lived; the " &
      "provider ended (SIGTERM, exit " & $providerExit & ") without " &
      "reporting; then the same lease " & $held{"lease_id"}.getInt &
      " had process_id " & $held{"process_id"}.getInt & " = QEMU " & $upid &
      ", reported by the holder's probe after its stdin ended"
    check held{"lease_state"}.getStr == "running"
    check held{"counted_at"}.getStr == "full-shape"
    check held{"charged_cpu_milli"}.getInt == VmCpus * 1000
    sleep(3000)
    check vmEntry(n){"process_id"}.getInt == upid
    check not fitsNow((BudgetCpus - VmCpus + 1) * 1000, 1 shl 20).granted
    # The VM goes: the holder's probe finds it gone, and it releases.
    discard virsh("destroy", n)
    discard virsh("undefine", n, "--nvram")
    var released = false
    let gone = epochTime() + 30.0
    while epochTime() < gone:
      checkSignal()
      if vmEntry(n).kind == JNull and leaseCount() == 0:
        released = true
        break
      sleep(250)
    check released
    echo "  unreported: the provider ended after the start; QEMU " & $upid &
      " held at " & $held{"charged_cpu_milli"}.getInt & "m, released=" &
      $released & " once the domain was undefined"

  test "a VM request held back by the host's load waits, and the daemon " &
      "says why":
    # A second private daemon, whose one-minute load reads far above its
    # limit: what a busy host looks like to it. A VM registration then
    # waits, and `runquota leases --json` gives the daemon's own reason --
    # which is how a user finds out why a VM does not start.
    let busySocket = root / "busy.sock"
    let busyLoad = root / "busy-load"
    writeFile(busyLoad, "512.00 512.00 512.00 1/1 1\n")
    var busyEnv = newStringTable(modeCaseSensitive)
    for k, v in hostEnv: busyEnv[k] = v
    busyEnv["RUNQUOTA_SOCKET"] = busySocket
    let busy = spawn(binDir / "runquotad", @["--socket", busySocket,
      "--host-config", root / "busy-host.toml",
      "--host-identity-file", root / "busy-host-id",
      "--estimate-db", root / "busy-est.sqlite",
      "--no-write-stats",
      "--ambient-sample-interval-millis", "0",
      "--memory-pressure-source", "unavailable",
      "--cpu-pressure-file", root / "cpu-pressure",
      "--io-pressure-file", root / "io-pressure",
      "--load-file", busyLoad,
      "--cpu-milli", $(BudgetCpus * 1000),
      "--memory-bytes", $BudgetMemory], busyEnv)
    require waitForSocket(busySocket, busy)
    let hold = spawn(binDir / "runquota", @["vm", "hold", "--name",
      "rqlv-busy-" & $getCurrentProcessId(), "--cpu-milli", "1000",
      "--memory-bytes", "64MiB", "--started-from-stdin"], busyEnv)
    var reason = ""
    let until = epochTime() + 20.0
    while epochTime() < until:
      checkSignal()
      let leases = execProcess(binDir / "runquota", args = ["leases",
        "--json"], env = busyEnv, options = {})
      let at = leases.find("waiting on host load (")
      if at >= 0:
        reason = leases[at ..< min(leases.len, leases.find(')', at) + 1)]
        break
      sleep(250)
    echo "  busy host: " & reason
    check reason.startsWith("waiting on host load (512.00 > ")
    check fitsNow(1000, 1 shl 20).granted  # the test's own daemon is unaffected
    hold.stopOne()
    busy.stopOne()

  test "QEMU's own memory beyond the guest's RAM, with the RAM resident " &
      "(512 and 1024 MiB)":
    var overheads: seq[int64] = @[]
    for memMB in [512, 1024]:
      let n = StaleSweepPrefix & "rqlv-" & $getCurrentProcessId() & "-m" &
        $memMB
      check n notin domainNames()
      otherNames.add(n)
      let overlay = root / (n & ".qcow2")
      let made = run(@["qemu-img", "create", "-f", "qcow2", "-b", golden,
        "-F", "qcow2", overlay])
      require made.code == 0
      var xml = backend.buildEphemeralDomainXml(EphemeralCloneSpec(name: n,
        goldenImage: golden, serialLogPath: root / (n & ".serial"),
        cpus: VmCpus, memoryMB: memMB,
        # User-mode networking, as every other case here: the session
        # libvirt has no `default` network.
        sshForwardPort: 20_000 + rand(20_000),
        vsockCid: uint32(100_000 + rand(1_000_000_000))), overlay,
        root / (n & ".serial"))
      # The guest boots no OS and touches none of its RAM: libvirt
      # allocates it all at the start, so QEMU's peak holds it all.
      let at = xml.find("  <vcpu>")
      require at > 0
      xml.insert("  <memoryBacking>\n    <allocation mode='immediate'/>\n" &
        "  </memoryBacking>\n", at)
      let xp = root / (n & ".xml")
      writeFile(xp, xml)
      require virsh("define", xp).code == 0
      let st = virsh("start", n)
      checkpoint(st.output)
      require st.code == 0
      let pid = parseInt(readFile(backend.qemuPidFile(n)).strip())
      var rssMax, peak = 0'i64
      let until = epochTime() + 15.0
      while epochTime() < until:
        checkSignal()
        let r = residentBytes(pid)
        rssMax = max(rssMax, r.rss)
        peak = max(peak, r.peak)
        sleep(500)
      discard virsh("destroy", n)
      discard virsh("undefine", n, "--nvram")
      let guest = int64(memMB) * MiB
      echo "  overhead: guest " & $memMB & " MiB; QEMU resident at most " &
        $(rssMax div MiB) & " MiB, peak (VmHWM) " & $(peak div MiB) &
        " MiB; so QEMU's own " & $((peak - guest) div MiB) & " MiB"
      check rssMax >= guest  # the guest's RAM was resident
      # What QEMU held beyond the RAM is within what a VM is charged for it.
      check peak - guest <= int64(LibvirtQemuOverheadMiB) * MiB
      overheads.add(peak - guest)
    if overheads.len == 2:
      echo "  overhead with twice the RAM: " & $(overheads[0] div MiB) &
        " -> " & $(overheads[1] div MiB) & " MiB (" &
        $((overheads[1] - overheads[0]) div MiB) & " MiB more)"

tearDown()
# A signal that came during the teardown ends the process by it now.
checkSignal()
