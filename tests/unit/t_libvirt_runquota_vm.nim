# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
## A libvirt VM registered with the host RunQuota daemon
## (``EphemeralCloneSpec.registerWithHostRunQuota``): the vsock device in its
## domain XML, the shape it registers, the order of the create (the host
## grants the shape BEFORE the domain starts, and learns the QEMU process
## and the vsock CID after), the teardown that reaps the holder, the
## refusals, and the restart probe.
##
## Mock justification: shell stand-ins for ``virsh``, ``qemu-img`` and the
## ``runquota`` client record their exact argv in one log, so the order of
## every call can be asserted without libvirtd, KVM or a RunQuota daemon.
## The backend, the filesystem and the subprocess boundary (pipes, the
## holder's line protocol, the probe script run by ``sh``) are real. The same
## capability against a real ``qemu:///session`` domain and a real
## ``runquotad`` is ``tests/e2e/t_libvirt_vm_runquota_register.nim``.

import std/[os, osproc, streams, strutils, tables, tempfiles, times, unittest]
import gosti
import gosti/cli

type Fixture = object
  root, name, virsh, qemu, runquota, log, disk, pidDir: string

proc fixture(): Fixture =
  result.root = createTempDir("gosti-libvirt-rqvm-", "")
  result.name = "repro-test-rqvm-" & result.root.extractFilename
  result.virsh = result.root / "virsh"
  result.qemu = result.root / "qemu-img"
  result.runquota = result.root / "runquota"
  result.log = result.root / "calls"
  result.disk = result.root / "golden.qcow2"
  result.pidDir = result.root / "run"
  createDir(result.pidDir)
  writeFile(result.disk, "golden preserved")
  writeFile(result.root / "mode", "")
  # The "QEMU" a started domain runs as: a copy of the shell named
  # qemu-system-x86_64 (its command name is what the provider checks), which
  # the fake virsh starts on `start` and ends on `destroy`/`shutdown`.
  copyFileWithPermissions(findExe("bash"), result.root / "qemu-system-x86_64")
  let prefix = "#!/bin/sh\nset -eu\nroot='" & result.root & "'\n"
  writeFile(result.virsh, prefix & """
printf 'virsh %s\n' "$*" >> "$root/calls"
cmd="$3"; shift 3
mode=$(cat "$root/mode")
case "$cmd" in
list)
  if [ -f "$root/name" ]; then
    if [ "$2" = --uuid ]; then cat "$root/uuid"; else cat "$root/name"; fi
  fi ;;
dominfo) [ -f "$root/name" ] ;;
domuuid) cat "$root/uuid" ;;
domstate) cat "$root/state" ;;
dumpxml) cat "$root/xml" ;;
define)
  cp "$1" "$root/xml"
  sed -n 's/.*<uuid>\([^<]*\)<\/uuid>.*/\1/p' "$1" > "$root/uuid"
  sed -n 's/.*<name>\([^<]*\)<\/name>.*/\1/p' "$1" > "$root/name"
  printf 'shut off\n' > "$root/state" ;;
start)
  [ "$mode" != startfail ] || exit 32
  printf 'running\n' > "$root/state"
  # libvirt writes the CID it assigned into the live XML.
  sed -i "s/<cid auto='yes'\/>/<cid auto='yes' address='91'\/>/" "$root/xml"
  "$root/qemu-system-x86_64" -c 'while :; do sleep 1; done' \
    < /dev/null > /dev/null 2>&1 &
  echo $! > "$root/qemu-real"
  cp "$root/qemu-real" "$root/qemu-pid"
  # stalepid: the pid file names another process (pid 1).
  if [ "$mode" = stalepid ]; then echo 1 > "$root/qemu-pid"; fi
  cp "$root/qemu-pid" "$root/run/$(cat "$root/name").pid" ;;
shutdown|destroy)
  printf 'shut off\n' > "$root/state"; rm -f "$root/run/$(cat "$root/name").pid"
  if [ -f "$root/qemu-real" ]; then
    kill "$(cat "$root/qemu-real")" 2>/dev/null || true
    rm -f "$root/qemu-real"
  fi ;;
undefine)
  # undefinefail: the cleanup's undefine is refused (the VM may still be
  # defined, and run).
  [ ! -f "$root/undefinefail" ] || exit 37
  rm "$root/name" "$root/uuid" ;;
*) exit 35 ;;
esac
""")
  writeFile(result.qemu, prefix & """
case "$1" in
info) printf '{"virtual-size":1048576}\n' ;;
create) path=''; for arg do case "$arg" in *.qcow2) path="$arg" ;; esac; done; printf 'owned image\n' > "$path" ;;
*) exit 36 ;;
esac
""")
  writeFile(result.runquota, prefix & """
printf 'runquota %s RUNQUOTA_SESSION=%s\n' "$*" "${RUNQUOTA_SESSION:-}" >> "$root/calls"
if [ "$(cat "$root/mode")" = refuse ]; then
  echo 'registration refused: no room' >&2; exit 1
fi
# badgrant: a grant line whose lease id is not a number.
if [ "$(cat "$root/mode")" = badgrant ]; then echo 'granted five'; else echo 'granted 5'; fi
if ! IFS= read -r line; then
  echo 'runquota stdin closed' >> "$root/calls"; exit 0
fi
printf 'runquota started %s\n' "$line" >> "$root/calls"
echo started
# AS THE REAL HOLDER DOES: hold while the domain is defined (its probe says a
# stopped domain may start again), release once it is undefined.
mode=$(cat "$root/mode")
# linger: a holder that does not exit in time, whatever the domain does.
if [ "$mode" = linger ]; then sleep 5; exit 0; fi
while [ -f "$root/name" ]; do sleep 0.1; done
echo 'runquota released' >> "$root/calls"
[ "$mode" = holdfail ] && exit 3
exit 0
""")
  for path in [result.virsh, result.qemu, result.runquota]:
    setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc backend(f: Fixture): LibvirtBackend =
  result = newLibvirtBackend(virshCmd = f.virsh, qemuImgCmd = f.qemu,
    libvirtUri = "qemu:///session", imagePoolDir = f.root / "pool")
  result.qemuPidDir = f.pidDir

proc spec(f: Fixture): EphemeralCloneSpec =
  EphemeralCloneSpec(name: f.name, goldenImage: f.disk,
    serialLogPath: f.root / "serial", cpus: 3, memoryMB: 1536,
    sshForwardPort: 0, registerWithHostRunQuota: true,
    runquotaCommand: @[f.runquota], runquotaSession: "rqvm-group",
    runquotaWaitSec: 20)

proc calls(f: Fixture): seq[string] =
  if fileExists(f.log): readFile(f.log).strip().splitLines() else: @[]

proc indexOf(lines: seq[string]; prefix: string): int =
  for i, line in lines:
    if line.startsWith(prefix): return i
  -1

proc cleanup(f: Fixture) =
  # A fake QEMU this fixture started and no teardown ended (a case that
  # undefines by hand): end it, by the pid the fake virsh recorded.
  let real = f.root / "qemu-real"
  if fileExists(real):
    try:
      let pid = parseInt(readFile(real).strip())
      if pid > 1: discard execCmdEx("kill " & $pid)
    except ValueError: discard
  removeDir(f.root)
  for path in [getTempDir() / "gosti-ephemeral" / (f.name & ".serial.log"),
               getTempDir() / "gosti-ephemeral" / (f.name & ".xml")]:
    if fileExists(path): removeFile(path)

suite "libvirt VM registered with the host RunQuota daemon":
  test "the domain gets a vsock device: libvirt's CID when registering, " &
      "a given one when set, none otherwise":
    let f = fixture()
    defer: f.cleanup()
    let b = f.backend
    var s = f.spec
    let auto = b.buildEphemeralDomainXml(s, "/o.qcow2", "/serial")
    check "<vsock model='virtio'>" in auto
    check "<cid auto='yes'/>" in auto
    check auto.find("<vsock") < auto.find("</devices>")
    s.vsockCid = 1234
    let fixed = b.buildEphemeralDomainXml(s, "/o.qcow2", "/serial")
    check "<cid auto='no' address='1234'/>" in fixed
    s.registerWithHostRunQuota = false
    check "<cid auto='no' address='1234'/>" in
      b.buildEphemeralDomainXml(s, "/o.qcow2", "/serial")
    s.vsockCid = 0
    check "<vsock" notin b.buildEphemeralDomainXml(s, "/o.qcow2", "/serial")

  test "the live XML's CID is read, and none without a device":
    check parseVsockCid("<domain><devices><vsock model='virtio'>" &
      "<cid auto='yes' address='91'/></vsock></devices></domain>") == 91'u32
    check parseVsockCid("<domain><devices><vsock model='virtio'>" &
      "<cid auto='yes'/></vsock></devices></domain>") == 0'u32
    check parseVsockCid("<domain><devices/></domain>") == 0'u32

  test "where libvirt writes the QEMU pid":
    let f = fixture()
    defer: f.cleanup()
    var b = f.backend
    check b.qemuPidFile("vm1") == f.pidDir / "vm1.pid"
    b.qemuPidDir = ""
    b.libvirtUri = "qemu:///system"
    check b.qemuPidFile("vm1") == "/run/libvirt/qemu/vm1.pid"
    # Both spellings of the local session use the user's directory.
    for uri in ["qemu:///session", "qemu+unix:///session"]:
      checkpoint uri
      b.libvirtUri = uri
      check b.qemuPidFile("vm1") != "/run/libvirt/qemu/vm1.pid"
      let runtime = getEnv("XDG_RUNTIME_DIR")
      if runtime.len > 0:
        check b.qemuPidFile("vm1") ==
          runtime / "libvirt" / "qemu" / "run" / "vm1.pid"

  test "the host grants the shape before the start, learns pid and CID " &
      "after, and the teardown reaps the holder":
    let f = fixture()
    defer: f.cleanup()
    let b = f.backend
    let vm = b.provisionEphemeralClone(f.spec)
    let lines = f.calls
    checkpoint lines.join("\n")
    let define = lines.indexOf("virsh --connect qemu:///session define")
    let hold = lines.indexOf("runquota vm hold")
    let start = lines.indexOf("virsh --connect qemu:///session start")
    let started = lines.indexOf("runquota started")
    check define >= 0 and hold > define and start > hold and started > start
    let holdLine = lines[hold]
    check ("vm hold --name " & f.name & " --cpu-milli 3000 --memory-bytes " &
      $(uint64(1536 + LibvirtQemuOverheadMiB) shl 20) & " --started-from-stdin --restart-grace " &
      $DefaultRunQuotaVmRestartGraceSec & " -- sh -c ") in holdLine
    check holdLine.endsWith(f.virsh & " --connect qemu:///session " &
      "RUNQUOTA_SESSION=rqvm-group")
    check lines[started] == "runquota started " &
      readFile(f.root / "qemu-pid").strip() &
      " 91"
    check vm.extra["runquotaLease"] == "5"
    check vm.extra["vsockCid"] == "91"
    check vmHolderLease(f.name) == 5'u64
    let t0 = epochTime()
    b.stopAndCleanup(vm)
    let took = epochTime() - t0
    checkpoint "teardown took " & $took & " s"
    check vmHolderLease(f.name) == 0'u64
    check not fileExists(f.root / "name")
    let after = f.calls
    checkpoint after.join("\n")
    let undefine = after.indexOf("virsh --connect qemu:///session undefine")
    check after.indexOf("virsh --connect qemu:///session destroy") > 0
    check undefine > 0
    # The holder held until the undefine and released after it; the reap
    # waited for that instead of timing out (30 s) on a defined domain.
    check after.indexOf("runquota released") > undefine
    check took < 15.0

  test "the teardown reports a holder that fails or does not exit":
    for (mode, expected) in [("holdfail", "exited 3"),
                             ("linger", "did not exit within 1 s")]:
      checkpoint mode
      let f = fixture()
      defer: f.cleanup()
      writeFile(f.root / "mode", mode)
      let b = f.backend
      discard b.provisionEphemeralClone(f.spec)
      # The domain is undefined (as the teardown's undefine does).
      removeFile(f.root / "name")
      let problem = reapVmHolderProblem(f.name, timeoutSec = 1)
      checkpoint problem
      check expected in problem
      check ("VM " & f.name & " (process ") in problem
      check "lease 5" in problem
      check vmHolderLease(f.name) == 0'u64
      if mode == "linger": sleep(6000)  # the stand-in ends by itself
    # CONTROL: a holder that releases and exits 0 is no problem.
    let f = fixture()
    defer: f.cleanup()
    let b = f.backend
    discard b.provisionEphemeralClone(f.spec)
    removeFile(f.root / "name")
    check reapVmHolderProblem(f.name, timeoutSec = 5) == ""

  test "a pid file that names another process fails the start, and " &
      "leaves no domain and no registration":
    let f = fixture()
    defer: f.cleanup()
    # pid 1: running, but not a QEMU and started long before the domain.
    writeFile(f.root / "mode", "stalepid")
    let b = f.backend
    try:
      discard b.provisionEphemeralClone(f.spec)
      check false
    except CatchableError as e:
      checkpoint e.msg
      check "which is not its QEMU" in e.msg
    let lines = f.calls
    checkpoint lines.join("\n")
    check lines.indexOf("runquota started") < 0
    check lines.indexOf("runquota stdin closed") > 0
    check not fileExists(f.root / "name")
    check vmHolderLease(f.name) == 0'u64

  test "qemuProcessProblem: a live QEMU started after the ask is accepted":
    let f = fixture()
    defer: f.cleanup()
    let asked = epochTime()
    let qemu = startProcess(f.root / "qemu-system-x86_64",
      args = ["-c", "while :; do sleep 1; done"], options = {})
    defer:
      qemu.terminate()
      discard qemu.waitForExit()
      qemu.close()
    sleep(200)
    check qemuProcessProblem(qemu.processID, asked) == ""
    check "started before" in qemuProcessProblem(qemu.processID, asked + 60.0)
    check "not a QEMU" in qemuProcessProblem(getCurrentProcessId(), 0.0)
    check "does not run" in qemuProcessProblem(0, asked)

  test "qemuProcessProblem: a Nix-wrapped QEMU is a QEMU too":
    # Its binary is .qemu-system-x86_64-wrapped, its command name
    # .qemu-system-x8; a name that only ends in qemu is still refused. The
    # loop keeps bash itself running (`bash -c "sleep 30"` becomes sleep).
    let f = fixture()
    defer: f.cleanup()
    let asked = epochTime()
    copyFileWithPermissions(findExe("bash"),
      f.root / ".qemu-system-x86_64-wrapped")
    copyFileWithPermissions(findExe("bash"), f.root / "notqemu")
    let wrapped = startProcess(f.root / ".qemu-system-x86_64-wrapped",
      args = ["-c", "while :; do sleep 1; done"], options = {})
    let other = startProcess(f.root / "notqemu",
      args = ["-c", "while :; do sleep 1; done"], options = {})
    defer:
      for p in [wrapped, other]:
        p.terminate()
        discard p.waitForExit()
        p.close()
    sleep(200)
    checkpoint "the wrapped one's command name: " &
      readFile("/proc/" & $wrapped.processID & "/comm").strip()
    check readFile("/proc/" & $wrapped.processID & "/comm").strip() ==
      ".qemu-system-x8"
    check qemuProcessProblem(wrapped.processID, asked) == ""
    check "not a QEMU" in qemuProcessProblem(other.processID, asked)

  test "a refused registration starts nothing and leaves no domain":
    let f = fixture()
    defer: f.cleanup()
    writeFile(f.root / "mode", "refuse")
    let b = f.backend
    expect GostiError:
      discard b.provisionEphemeralClone(f.spec)
    let lines = f.calls
    checkpoint lines.join("\n")
    check lines.indexOf("runquota vm hold") >= 0
    check lines.indexOf("virsh --connect qemu:///session start") < 0
    check not fileExists(f.root / "name")
    check not fileExists(b.overlayPathFor(f.name))
    check vmHolderLease(f.name) == 0'u64

  test "a failed start ends the holder, which releases, and leaves no domain":
    let f = fixture()
    defer: f.cleanup()
    writeFile(f.root / "mode", "startfail")
    let b = f.backend
    expect CatchableError:
      discard b.provisionEphemeralClone(f.spec)
    let lines = f.calls
    checkpoint lines.join("\n")
    check lines.indexOf("runquota stdin closed") > 0
    check lines.indexOf("runquota started") < 0
    check not fileExists(f.root / "name")
    check vmHolderLease(f.name) == 0'u64

  test "an unreadable grant ends the holder and starts nothing":
    let f = fixture()
    defer: f.cleanup()
    writeFile(f.root / "mode", "badgrant")
    let b = f.backend
    expect CatchableError:
      discard b.provisionEphemeralClone(f.spec)
    let lines = f.calls
    checkpoint lines.join("\n")
    check lines.indexOf("runquota stdin closed") > 0
    check lines.indexOf("virsh --connect qemu:///session start") < 0
    check not fileExists(f.root / "name")
    check vmHolderLease(f.name) == 0'u64

  test "after a refused cleanup the holder is left to its probe, still " &
      "registered (CONTROL: after a clean one it is ended)":
    for refused in [false, true]:
      checkpoint "the cleanup's undefine refused: " & $refused
      let f = fixture()
      defer: f.cleanup()
      # The start succeeds, then the pid check fails: a VM that may run.
      writeFile(f.root / "mode", "stalepid")
      if refused: writeFile(f.root / "undefinefail", "")
      let b = f.backend
      expect CatchableError:
        discard b.provisionEphemeralClone(f.spec)
      checkpoint f.calls.join("\n")
      # The holder's stdin is closed either way. Left to its probe, it is
      # not waited for, so its own line can come a moment later.
      let deadline = epochTime() + 5.0
      while f.calls.indexOf("runquota stdin closed") < 0 and
          epochTime() < deadline:
        sleep(50)
      check f.calls.indexOf("runquota stdin closed") > 0
      if refused:
        check vmHolderLease(f.name) == 5'u64
        removeFile(f.root / "undefinefail")
        check reapVmHolderProblem(f.name) == ""
      check vmHolderLease(f.name) == 0'u64

  test "an unregistered clone runs no holder and has no vsock device":
    let f = fixture()
    defer: f.cleanup()
    let b = f.backend
    var s = f.spec
    s.registerWithHostRunQuota = false
    s.runquotaCommand = @[]
    s.runquotaSession = ""
    s.runquotaWaitSec = 0
    let vm = b.provisionEphemeralClone(s)
    check f.calls.indexOf("runquota") < 0
    check "<vsock" notin readFile(f.root / "xml")
    check not vm.extra.hasKey("runquotaLease")
    b.stopAndCleanup(vm)
    check not fileExists(f.root / "name")

  test "QEMU's overhead is charged at no less than the measured figure":
    # The charge is the guest's RAM plus what QEMU itself holds: never less
    # than what was measured, with the margin on top.
    check LibvirtQemuOverheadMeasuredMiB == 58
    check LibvirtQemuOverheadMiB >= LibvirtQemuOverheadMeasuredMiB
    check LibvirtQemuOverheadMiB == 128

  test "spec refusals":
    const Session = "qemu:///session"
    var s = EphemeralCloneSpec(name: "x", goldenImage: "/g")
    check ephemeralRegistrationProblem(s, Session) == ""
    for bad in [1'u32, 2'u32, 0xFFFF_FFFF'u32]:
      s.vsockCid = bad
      check "cannot be a guest's" in ephemeralRegistrationProblem(s, Session)
    s.vsockCid = 3
    check ephemeralRegistrationProblem(s, Session) == ""
    s.runquotaSession = "g"
    check "need registerWithHostRunQuota" in ephemeralRegistrationProblem(s, Session)
    s.registerWithHostRunQuota = true
    check ephemeralRegistrationProblem(s, Session) == ""
    s.runquotaWaitSec = -1
    check "must not be negative" in ephemeralRegistrationProblem(s, Session)

  test "registration only on the local session: the default system " &
      "connection and a remote session are refused before anything runs":
    var s = EphemeralCloneSpec(name: "x", goldenImage: "/g",
      registerWithHostRunQuota: true)
    # CONTROL: the user's own session on this host.
    check ephemeralRegistrationProblem(s, "qemu:///session") == ""
    check ephemeralRegistrationProblem(s, "qemu+unix:///session") == ""
    for uri in [DefaultLibvirtUri, "qemu+ssh://elsewhere/session",
                "qemu+tcp://elsewhere/session"]:
      checkpoint uri
      check "needs the local qemu:///session" in
        ephemeralRegistrationProblem(s, uri)
    # The whole create with the DEFAULT connection: refused before the
    # define, so no domain, no overlay and no holder.
    let f = fixture()
    defer: f.cleanup()
    var b = f.backend
    b.libvirtUri = DefaultLibvirtUri
    check DefaultLibvirtUri == "qemu:///system"
    expect ValueError:
      discard b.provisionEphemeralClone(f.spec)
    checkpoint f.calls.join("\n")
    check f.calls.indexOf("runquota") < 0
    check f.calls.indexOf("virsh --connect qemu:///system define") < 0
    check not fileExists(f.root / "name")
    check not fileExists(b.overlayPathFor(f.name))
    check vmHolderLease(f.name) == 0'u64

  test "the restart probe: the QEMU pid while running, 0 while stopped, " &
      "nothing once undefined":
    let f = fixture()
    defer: f.cleanup()
    let b = f.backend
    let uuid = "22222222-2222-4222-8222-222222222222"
    writeFile(f.root / "name", f.name & "\n")
    writeFile(f.root / "uuid", uuid & "\n")
    writeFile(f.root / "xml", "<domain/>")
    proc probe(): tuple[output: string, code: int] =
      let argv = b.vmRestartProbe(uuid, f.name)
      let p = startProcess(argv[0], args = argv[1 .. ^1],
        options = {poUsePath, poStdErrToStdOut})
      let output = p.outputStream.readAll()
      let code = p.waitForExit()
      p.close()
      (output.strip(), code)
    writeFile(f.root / "state", "running\n")
    writeFile(f.pidDir / (f.name & ".pid"), "4321\n")
    check probe() == ("4321", 0)
    # QEMU lives while the domain is paused, shutting down or suspended to
    # memory: its pid, not 0.
    for state in ["paused", "in shutdown", "pmsuspended"]:
      writeFile(f.root / "state", state & "\n")
      check probe() == ("4321", 0)
    # A pid file that cannot be read while QEMU should run is a failed
    # probe, which the holder asks again, not "stopped".
    writeFile(f.root / "state", "running\n")
    removeFile(f.pidDir / (f.name & ".pid"))
    check probe().code != 0
    writeFile(f.root / "state", "shut off\n")
    check probe() == ("0", 0)
    removeFile(f.root / "name")
    removeFile(f.root / "uuid")
    check probe() == ("", 0)
    # A name or UUID is an argument, never part of the script.
    check LibvirtVmProcessProbeScript.find(uuid) < 0

  test "the flag: run --ephemeral --backend libvirt only":
    let opts = parseCliOpts(@["run", "--ephemeral", "--backend", "libvirt",
      "--baseline", "b", "--libvirt-register-host-runquota"])
    check opts.libvirtRegisterHostRunQuota
    expect ValueError:
      discard parseCliOpts(@["run", "--ephemeral", "--backend", "incus",
        "--baseline", "b", "--libvirt-register-host-runquota"])
    expect ValueError:
      discard parseCliOpts(@["run", "--backend", "libvirt",
        "--baseline", "b", "--libvirt-register-host-runquota"])
