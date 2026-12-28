# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
## Unit tests for ``gosti prune``: project-scoped, lock-guarded reclamation
## of leaked ephemeral resources.
##
## Justified fakes: a tiny ``tart`` stand-in script backs the tart-clone
## reaping path so the test can assert delete behavior without a real Tart
## install or macOS VMs. Everything else (qemu instance dirs, temp scratch
## files, the advisory lock) runs against the real filesystem and real
## ``flock``.

import std/[options, os, osproc, strutils, tables, tempfiles, times, unittest]
import gosti
import gosti/backends/qemu_windows_arm
import gosti/crud_store
import gosti/ephemeral_handle
import gosti/prune
when defined(posix):
  import std/posix

const
  LockLauncherArg = "--qwa-lock-launcher"
  LockLiveArg = "--qwa-lock-live"
  PruneHoldArg = "--qwa-prune-hold"
  OrphanPidName = ".orphan-pid"
  LauncherReadyName = ".launcher-ready"

when defined(posix):
  proc findSleep(): string =
    result = findExe("sleep")
    if result.len == 0:
      raise newException(IOError, "sleep is not on PATH")

  proc startSleep(workingDir = ""): Process =
    ## Invoke the PATH name, not ``findExe``'s result. On Nix, ``sleep`` is a
    ## symlink to the coreutils multicall binary; starting that resolved path
    ## with only a duration argument exits immediately.
    discard findSleep()
    if workingDir.len > 0:
      startProcess("sleep", args = @["120"], workingDir = workingDir,
                   options = {poUsePath})
    else:
      startProcess("sleep", args = @["120"], options = {poUsePath})

  proc runLockLauncher() =
    ## Re-exec entry: take the instance lock the way a launcher does, start a
    ## child that outlives this process (or stay alive as the owner), then
    ## leave. Used by the prune tests so they never need a VM.
    if paramCount() < 3:
      quit(2)
    let mode = paramStr(1)
    let vmDir = paramStr(2)
    let name = paramStr(3)
    if mode notin [LockLauncherArg, LockLiveArg]:
      return
    let b = newQemuWindowsArmBackend()
    b.acquireInstanceLock(name, vmDir)
    if mode == LockLiveArg:
      writeFile(vmDir / LauncherReadyName, $getCurrentProcessId())
      while true:
        sleep(1000)
    # A child started after the lock is taken inherits every descriptor that
    # was opened without close-on-exec. ``sleep`` stands in for QEMU.
    let child = startSleep(vmDir)
    noteQwaInstanceProcess(vmDir, "swtpm", child.processID)
    noteQwaInstanceProcess(vmDir, "qemu", child.processID)
    writeFile(vmDir / OrphanPidName, $child.processID)
    quit(0)

  proc waitForFile(path: string, timeoutMs: int): bool =
    let deadline = epochTime() + timeoutMs.float / 1000.0
    while epochTime() < deadline:
      if fileExists(path):
        return true
      sleep(20)
    false

  proc processStillRunning(pid: int): bool =
    ## Same rule as prune: a zombie is already gone, even when ``kill(pid, 0)``
    ## still succeeds because PID 1 has not reaped it. Linux and macOS both
    ## report zombies; ``kill(pid, 0)`` alone is not enough on either.
    qwaProcessStillRunning(pid)

  proc waitUntilDead(pid: int, timeoutMs: int): bool =
    let deadline = epochTime() + timeoutMs.float / 1000.0
    while epochTime() < deadline:
      if not processStillRunning(pid):
        return true
      sleep(20)
    not processStillRunning(pid)

  proc killIfAlive(pid: int) =
    if pid > 0 and processStillRunning(pid):
      discard posix.kill(Pid(pid), SIGKILL)

  proc runPruneHoldChild() =
    ## Re-exec entry: run prune against the state dir named on argv. Used by
    ## the lock-hold test so the parent can inspect the instance lock while
    ## prune is blocked reading a FIFO in the handle store.
    if paramCount() < 3:
      quit(2)
    let stateDir = paramStr(2)
    let prefix = paramStr(3)
    discard runPrune(PruneScope(
      ephemeralPrefix: prefix, stateDir: stateDir,
      olderThanSec: 3600, backend: "qemu-windows-arm"))
    quit(0)

  if paramCount() >= 1 and paramStr(1) in [LockLauncherArg, LockLiveArg]:
    runLockLauncher()
  if paramCount() >= 1 and paramStr(1) == PruneHoldArg:
    runPruneHoldChild()

const
  Prefix = "repro-vm-test-garm"
  DeadPid = 2147480000          # far above any live PID on the host
  OldEpochMs = 1700000000000    # 2023-11-14, well past any age guard

proc mkInstance(stateDir, name: string, withLockFile: bool): string =
  let dir = ephemeralDirFor(stateDir, name)
  createDir(dir)
  writeFile(dir / QwaOverlayDiskName, "overlay-bytes")
  if withLockFile:
    writeFile(qwaInstanceLockPath(dir), "")
  dir

suite "prune: qemu-windows-arm instance dirs":
  test "reaps dead+old instances, keeps live and fresh and out-of-scope":
    let root = createTempDir("gosti-prune-qemu-", "")
    defer: removeDir(root)
    let stateDir = root / "state"
    createDir(stateDir / "instances")

    let deadDir = mkInstance(stateDir, Prefix & "-" & $OldEpochMs & "-" & $DeadPid,
                             withLockFile = true)
    let freshDir = mkInstance(stateDir,
                              Prefix & "-" & $(int64(epochTime() * 1000)) & "-" & $DeadPid,
                              withLockFile = false)
    let otherDir = mkInstance(stateDir, "some-other-prefix-" & $OldEpochMs & "-" & $DeadPid,
                              withLockFile = true)

    # A live instance: hold its lock for the duration of the prune.
    let liveName = Prefix & "-" & $OldEpochMs & "-" & $getCurrentProcessId()
    let liveDir = ephemeralDirFor(stateDir, liveName)
    createDir(liveDir)
    let b = newQemuWindowsArmBackend()
    b.acquireInstanceLock(liveName, liveDir)
    defer: b.releaseInstanceLock(liveName)

    let rep = runPrune(PruneScope(
      ephemeralPrefix: Prefix, stateDir: stateDir,
      olderThanSec: 3600, backend: "qemu-windows-arm"))

    check deadDir in rep.removedInstanceDirs
    check not dirExists(deadDir)
    check liveDir in rep.liveInstanceDirs
    check dirExists(liveDir)
    check freshDir in rep.freshInstanceDirs
    check dirExists(freshDir)
    # Out-of-scope prefix is never inspected or removed.
    check dirExists(otherDir)
    check otherDir notin rep.removedInstanceDirs

  test "dry-run reports the dead instance but deletes nothing":
    let root = createTempDir("gosti-prune-dry-", "")
    defer: removeDir(root)
    let stateDir = root / "state"
    createDir(stateDir / "instances")
    let deadDir = mkInstance(stateDir, Prefix & "-" & $OldEpochMs & "-" & $DeadPid,
                             withLockFile = true)

    let rep = runPrune(PruneScope(
      ephemeralPrefix: Prefix, stateDir: stateDir,
      olderThanSec: 3600, dryRun: true, backend: "qemu-windows-arm"))

    check deadDir in rep.removedInstanceDirs
    check dirExists(deadDir)   # dry-run: still there

  test "the instance lock is free once the launcher is gone":
    # Today QEMU (here: sleep) inherits ``.instance.lock``, so a crashed
    # launcher still looks alive and prune never reclaims the folder.
    when defined(posix):
      let root = createTempDir("gosti-lock-inherit-", "")
      defer: removeDir(root)
      let stateDir = root / "state"
      createDir(stateDir / "instances")
      let name = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let vmDir = mkInstance(stateDir, name, withLockFile = false)

      let launcher = startProcess(getAppFilename(),
        args = @[LockLauncherArg, vmDir, name], options = {})
      check launcher.waitForExit(10_000) == 0
      launcher.close()

      let orphanPid = parseInt(readFile(vmDir / OrphanPidName).strip())
      defer:
        if pidAlive(orphanPid):
          discard posix.kill(Pid(orphanPid), SIGKILL)
      check pidAlive(orphanPid)
      check not instanceDirOwnerAlive(vmDir)
    else:
      skip()

  test "prune ends the orphaned child and removes the folder":
    when defined(posix):
      let root = createTempDir("gosti-prune-orphan-", "")
      defer: removeDir(root)
      let stateDir = root / "state"
      createDir(stateDir / "instances")
      let name = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let vmDir = mkInstance(stateDir, name, withLockFile = false)

      let launcher = startProcess(getAppFilename(),
        args = @[LockLauncherArg, vmDir, name], options = {})
      check launcher.waitForExit(10_000) == 0
      launcher.close()
      let orphanPid = parseInt(readFile(vmDir / OrphanPidName).strip())
      defer: killIfAlive(orphanPid)
      check pidAlive(orphanPid)
      check not instanceDirOwnerAlive(vmDir)

      let rep = runPrune(PruneScope(
        ephemeralPrefix: Prefix, stateDir: stateDir,
        olderThanSec: 3600, backend: "qemu-windows-arm"))

      check vmDir in rep.removedInstanceDirs
      check not dirExists(vmDir)
      check waitUntilDead(orphanPid, 5_000)
    else:
      skip()

  test "a live launcher is spared and its child is not signalled":
    when defined(posix):
      let root = createTempDir("gosti-prune-live-launcher-", "")
      defer: removeDir(root)
      let stateDir = root / "state"
      createDir(stateDir / "instances")
      let name = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let vmDir = mkInstance(stateDir, name, withLockFile = false)

      var launcher = startProcess(getAppFilename(),
        args = @[LockLiveArg, vmDir, name], options = {})
      defer:
        if launcher.running:
          launcher.terminate()
          discard launcher.waitForExit(5_000)
        launcher.close()
      check waitForFile(vmDir / LauncherReadyName, 10_000)
      let launcherPid = parseInt(readFile(vmDir / LauncherReadyName).strip())
      check pidAlive(launcherPid)
      check instanceDirOwnerAlive(vmDir)

      let rep = runPrune(PruneScope(
        ephemeralPrefix: Prefix, stateDir: stateDir,
        olderThanSec: 3600, backend: "qemu-windows-arm"))

      check vmDir in rep.liveInstanceDirs
      check dirExists(vmDir)
      check pidAlive(launcherPid)
    else:
      skip()

  test "a reused pid whose record does not match is not signalled":
    when defined(posix):
      let root = createTempDir("gosti-prune-reused-pid-", "")
      defer: removeDir(root)
      let stateDir = root / "state"
      createDir(stateDir / "instances")
      let name = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let vmDir = mkInstance(stateDir, name, withLockFile = true)

      let outsider = startSleep()
      defer:
        if outsider.running:
          outsider.terminate()
          discard outsider.waitForExit(5_000)
        outsider.close()
      let pid = outsider.processID
      check pidAlive(pid)
      let realToken = qwaProcessStartToken(pid)
      check realToken.len > 0
      writeFile(qwaInstanceProcsPath(vmDir),
                "swtpm " & $DeadPid & " 1\n" &
                "qemu " & $pid & " reused-" & realToken & "\n")

      let rep = runPrune(PruneScope(
        ephemeralPrefix: Prefix, stateDir: stateDir,
        olderThanSec: 3600, backend: "qemu-windows-arm"))

      check pidAlive(pid)
      check vmDir in rep.removedInstanceDirs
      check not dirExists(vmDir)
    else:
      skip()

  test "dry-run of an orphan signals nothing and deletes nothing":
    when defined(posix):
      let root = createTempDir("gosti-prune-orphan-dry-", "")
      defer: removeDir(root)
      let stateDir = root / "state"
      createDir(stateDir / "instances")
      let name = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let vmDir = mkInstance(stateDir, name, withLockFile = false)

      let launcher = startProcess(getAppFilename(),
        args = @[LockLauncherArg, vmDir, name], options = {})
      check launcher.waitForExit(10_000) == 0
      launcher.close()
      let orphanPid = parseInt(readFile(vmDir / OrphanPidName).strip())
      defer: killIfAlive(orphanPid)
      check pidAlive(orphanPid)

      let rep = runPrune(PruneScope(
        ephemeralPrefix: Prefix, stateDir: stateDir,
        olderThanSec: 3600, dryRun: true, backend: "qemu-windows-arm"))

      check pidAlive(orphanPid)
      check dirExists(vmDir)
      check vmDir in rep.removedInstanceDirs
    else:
      skip()

  test "a folder without a process record is kept while a process still uses it":
    when defined(posix):
      let root = createTempDir("gosti-prune-no-record-", "")
      defer: removeDir(root)
      let stateDir = root / "state"
      createDir(stateDir / "instances")
      let name = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let vmDir = mkInstance(stateDir, name, withLockFile = true)

      let leftover = startSleep(vmDir)
      defer:
        if leftover.running:
          leftover.terminate()
          discard leftover.waitForExit(5_000)
        leftover.close()
      check pidAlive(leftover.processID)
      check not fileExists(qwaInstanceProcsPath(vmDir))
      check not instanceDirOwnerAlive(vmDir)

      let rep = runPrune(PruneScope(
        ephemeralPrefix: Prefix, stateDir: stateDir,
        olderThanSec: 3600, backend: "qemu-windows-arm"))

      check leftover.running
      check pidAlive(leftover.processID)
      check dirExists(vmDir)
      check vmDir in rep.liveInstanceDirs
      check vmDir notin rep.removedInstanceDirs
    else:
      skip()

  test "a fresh orphan is not signalled before the age guard":
    when defined(posix):
      let root = createTempDir("gosti-prune-fresh-orphan-", "")
      defer: removeDir(root)
      let stateDir = root / "state"
      createDir(stateDir / "instances")
      let name = Prefix & "-" & $(int64(epochTime() * 1000)) & "-" & $DeadPid
      let vmDir = mkInstance(stateDir, name, withLockFile = false)

      let launcher = startProcess(getAppFilename(),
        args = @[LockLauncherArg, vmDir, name], options = {})
      check launcher.waitForExit(10_000) == 0
      launcher.close()
      let orphanPid = parseInt(readFile(vmDir / OrphanPidName).strip())
      defer: killIfAlive(orphanPid)
      check pidAlive(orphanPid)

      let rep = runPrune(PruneScope(
        ephemeralPrefix: Prefix, stateDir: stateDir,
        olderThanSec: 3600, backend: "qemu-windows-arm"))

      check pidAlive(orphanPid)
      check dirExists(vmDir)
      check vmDir in rep.freshInstanceDirs
    else:
      skip()

  test "a kept instance with a saved handle is not touched after its launcher ends":
    # `run --ephemeral --keep` saves a handle and exits while the VM stays
    # up. Close-on-exec frees the lock; prune must still leave the guest
    # and its disk alone, including when `--dry-run` is omitted.
    when defined(posix):
      let root = createTempDir("gosti-prune-kept-handle-", "")
      defer: removeDir(root)
      let handleRoot = root / "ephemeral"
      let savedHandleDir = getEnv(EphemeralStateDirEnv)
      let hadHandleDir = existsEnv(EphemeralStateDirEnv)
      putEnv(EphemeralStateDirEnv, handleRoot)
      defer:
        if hadHandleDir: putEnv(EphemeralStateDirEnv, savedHandleDir)
        else: delEnv(EphemeralStateDirEnv)
      let stateDir = root / "state"
      createDir(stateDir / "instances")
      let name = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let vmDir = mkInstance(stateDir, name, withLockFile = false)

      let launcher = startProcess(getAppFilename(),
        args = @[LockLauncherArg, vmDir, name], options = {})
      check launcher.waitForExit(10_000) == 0
      launcher.close()
      let orphanPid = parseInt(readFile(vmDir / OrphanPidName).strip())
      defer: killIfAlive(orphanPid)
      check processStillRunning(orphanPid)
      check not instanceDirOwnerAlive(vmDir)

      saveEphemeralHandle("qemu-windows-arm", "kept-baseline", VmHandle(
        name: name, baseline: "kept-baseline",
        extra: {"vmDir": vmDir, "qemuPid": $orphanPid}.toTable))

      let rep = runPrune(PruneScope(
        ephemeralPrefix: Prefix, stateDir: stateDir,
        olderThanSec: 3600, backend: "qemu-windows-arm"))

      check processStillRunning(orphanPid)
      check dirExists(vmDir)
      check vmDir in rep.liveInstanceDirs
      check vmDir notin rep.removedInstanceDirs
    else:
      skip()

  test "an incomplete process record never permits deletion":
    # A launcher that dies after swtpm starts but before QEMU is recorded
    # leaves a partial `.instance.procs`. Prune must keep the folder while
    # the unrecorded child is still running.
    when defined(posix):
      let root = createTempDir("gosti-prune-incomplete-record-", "")
      defer: removeDir(root)
      let stateDir = root / "state"
      createDir(stateDir / "instances")
      let name = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let vmDir = mkInstance(stateDir, name, withLockFile = true)

      let qemu = startSleep(vmDir)
      defer:
        if qemu.running:
          qemu.terminate()
          discard qemu.waitForExit(5_000)
        qemu.close()
      writeFile(qwaInstanceProcsPath(vmDir),
                "swtpm " & $DeadPid & " 1\n")
      check processStillRunning(qemu.processID)
      check not instanceDirOwnerAlive(vmDir)

      let rep = runPrune(PruneScope(
        ephemeralPrefix: Prefix, stateDir: stateDir,
        olderThanSec: 3600, backend: "qemu-windows-arm"))

      check processStillRunning(qemu.processID)
      check dirExists(vmDir)
      check vmDir in rep.liveInstanceDirs
      check vmDir notin rep.removedInstanceDirs
    else:
      skip()

  test "a complete record still scans the folder before deletion":
    when defined(posix):
      let root = createTempDir("gosti-prune-scan-before-delete-", "")
      defer: removeDir(root)
      let stateDir = root / "state"
      createDir(stateDir / "instances")
      let name = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let vmDir = mkInstance(stateDir, name, withLockFile = true)

      let leftover = startSleep(vmDir)
      defer:
        if leftover.running:
          leftover.terminate()
          discard leftover.waitForExit(5_000)
        leftover.close()
      writeFile(qwaInstanceProcsPath(vmDir),
                "swtpm " & $DeadPid & " 1\n" &
                "qemu " & $(DeadPid - 1) & " 1\n")
      check processStillRunning(leftover.processID)

      let rep = runPrune(PruneScope(
        ephemeralPrefix: Prefix, stateDir: stateDir,
        olderThanSec: 3600, backend: "qemu-windows-arm"))

      check processStillRunning(leftover.processID)
      check dirExists(vmDir)
      check vmDir in rep.liveInstanceDirs
      check vmDir notin rep.removedInstanceDirs
    else:
      skip()

  test "the folder scan matches a process through a symlink path":
    when defined(posix):
      let realRoot = createTempDir("gosti-prune-symlink-real-", "")
      let linkRoot = realRoot & "-link"
      createSymlink(realRoot, linkRoot)
      defer:
        try: removeFile(linkRoot)
        except CatchableError: discard
        removeDir(realRoot)
      let stateDir = linkRoot / "state"
      createDir(realRoot / "state" / "instances")
      let name = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let vmDir = mkInstance(stateDir, name, withLockFile = true)

      let leftover = startSleep(vmDir)
      defer:
        if leftover.running:
          leftover.terminate()
          discard leftover.waitForExit(5_000)
        leftover.close()
      check processStillRunning(leftover.processID)
      check not fileExists(qwaInstanceProcsPath(vmDir))

      let rep = runPrune(PruneScope(
        ephemeralPrefix: Prefix, stateDir: stateDir,
        olderThanSec: 3600, backend: "qemu-windows-arm"))

      check processStillRunning(leftover.processID)
      check dirExists(vmDir)
      check vmDir in rep.liveInstanceDirs
      check vmDir notin rep.removedInstanceDirs
    else:
      skip()

  test "a folder without a process record is reaped when nothing uses it":
    # Windows cannot scan for a process that uses the folder. Today's
    # prune still removes a dead folder that has no record, and the
    # POSIX scan must not change that when the folder is unused.
    let root = createTempDir("gosti-prune-no-record-unused-", "")
    defer: removeDir(root)
    let stateDir = root / "state"
    createDir(stateDir / "instances")
    let name = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
    let vmDir = mkInstance(stateDir, name, withLockFile = true)
    check not fileExists(qwaInstanceProcsPath(vmDir))
    check not instanceDirOwnerAlive(vmDir)

    let rep = runPrune(PruneScope(
      ephemeralPrefix: Prefix, stateDir: stateDir,
      olderThanSec: 3600, backend: "qemu-windows-arm"))

    check vmDir in rep.removedInstanceDirs
    check not dirExists(vmDir)

  test "sleep is resolved through PATH and a zombie counts as gone":
    when defined(posix):
      check findSleep().len > 0
      check findExe("sleep") == findSleep()
      let child = startSleep()
      let pid = child.processID
      check processStillRunning(pid)
      discard posix.kill(Pid(pid), SIGKILL)
      check waitUntilDead(pid, 5_000)
      # Reap if this process is still the parent; a zombie that remains
      # unreaped must already have counted as dead above.
      try:
        discard child.waitForExit(1_000)
      except CatchableError:
        discard
      child.close()
    else:
      skip()

  test "a CRUD-created qemu-windows-arm machine is kept after its launcher ends":
    # `gosti crud create_vm --backend qemu-windows-arm` stores the VM in the
    # CRUD store, not as an ephemeral handle. Once the launcher is gone and
    # the age limit has passed, prune must still leave that machine alone.
    when defined(posix):
      let root = createTempDir("gosti-prune-crud-kept-", "")
      defer: removeDir(root)
      let crudRoot = root / "crud"
      let savedCrud = getEnv(CrudStateDirEnv)
      let hadCrud = existsEnv(CrudStateDirEnv)
      putEnv(CrudStateDirEnv, crudRoot)
      defer:
        if hadCrud: putEnv(CrudStateDirEnv, savedCrud)
        else: delEnv(CrudStateDirEnv)
      let stateDir = root / "state"
      createDir(stateDir / "instances")
      let name = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let vmDir = mkInstance(stateDir, name, withLockFile = false)

      let launcher = startProcess(getAppFilename(),
        args = @[LockLauncherArg, vmDir, name], options = {})
      check launcher.waitForExit(10_000) == 0
      launcher.close()
      let orphanPid = parseInt(readFile(vmDir / OrphanPidName).strip())
      defer: killIfAlive(orphanPid)
      check processStillRunning(orphanPid)
      check not instanceDirOwnerAlive(vmDir)

      let store = newCrudStore(crudRoot)
      store.save(CrudStoredVm(
        name: "win-guest", backend: "qemu-windows-arm",
        baseline: "win-base", state: "running",
        handle: some(handleToJson(VmHandle(
          name: name, baseline: "win-base",
          extra: {"vmDir": vmDir, "qemuPid": $orphanPid}.toTable)))))

      let rep = runPrune(PruneScope(
        ephemeralPrefix: Prefix, stateDir: stateDir,
        olderThanSec: 3600, backend: "qemu-windows-arm"))

      check processStillRunning(orphanPid)
      check dirExists(vmDir)
      check vmDir in rep.liveInstanceDirs
      check vmDir notin rep.removedInstanceDirs
    else:
      skip()

  test "an unreadable handle store keeps every candidate machine":
    # walkDir on a directory that cannot be read yields nothing, which must
    # not be mistaken for "no machine was kept".
    when defined(posix):
      let root = createTempDir("gosti-prune-unreadable-store-", "")
      defer: removeDir(root)
      let handleRoot = root / "ephemeral"
      let savedHandleDir = getEnv(EphemeralStateDirEnv)
      let hadHandleDir = existsEnv(EphemeralStateDirEnv)
      putEnv(EphemeralStateDirEnv, handleRoot)
      defer:
        if hadHandleDir: putEnv(EphemeralStateDirEnv, savedHandleDir)
        else: delEnv(EphemeralStateDirEnv)
      let stateDir = root / "state"
      createDir(stateDir / "instances")
      let name = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let vmDir = mkInstance(stateDir, name, withLockFile = false)

      let launcher = startProcess(getAppFilename(),
        args = @[LockLauncherArg, vmDir, name], options = {})
      check launcher.waitForExit(10_000) == 0
      launcher.close()
      let orphanPid = parseInt(readFile(vmDir / OrphanPidName).strip())
      defer: killIfAlive(orphanPid)
      check processStillRunning(orphanPid)

      saveEphemeralHandle("qemu-windows-arm", "kept-baseline", VmHandle(
        name: name, baseline: "kept-baseline",
        extra: {"vmDir": vmDir, "qemuPid": $orphanPid}.toTable))
      let handleDir = handleRoot / "qemu-windows-arm"
      check dirExists(handleDir)
      setFilePermissions(handleDir, {})
      defer:
        try:
          setFilePermissions(handleDir,
            {fpUserRead, fpUserWrite, fpUserExec})
        except CatchableError:
          discard

      let rep = runPrune(PruneScope(
        ephemeralPrefix: Prefix, stateDir: stateDir,
        olderThanSec: 3600, backend: "qemu-windows-arm"))

      check processStillRunning(orphanPid)
      check dirExists(vmDir)
      check vmDir in rep.liveInstanceDirs
      check vmDir notin rep.removedInstanceDirs
    else:
      skip()

  test "prune holds the instance lock while it reads the keep stores":
    # The handle index must be built after the launcher lock is taken, and
    # the lock must stay held through deletion. A FIFO in the handle store
    # blocks prune on that read: if the lock is free then, a --keep launcher
    # can save its handle and exit in the gap and lose the machine.
    when defined(posix):
      let root = createTempDir("gosti-prune-lock-during-store-", "")
      defer: removeDir(root)
      let handleRoot = root / "ephemeral"
      let savedHandleDir = getEnv(EphemeralStateDirEnv)
      let hadHandleDir = existsEnv(EphemeralStateDirEnv)
      putEnv(EphemeralStateDirEnv, handleRoot)
      defer:
        if hadHandleDir: putEnv(EphemeralStateDirEnv, savedHandleDir)
        else: delEnv(EphemeralStateDirEnv)
      let stateDir = root / "state"
      createDir(stateDir / "instances")
      let name = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let vmDir = mkInstance(stateDir, name, withLockFile = true)
      check not instanceDirOwnerAlive(vmDir)

      let handleDir = handleRoot / "qemu-windows-arm"
      createDir(handleDir)
      let fifoPath = handleDir / "block.json"
      check posix.mkfifo(fifoPath.cstring, Mode(0o600)) == 0

      var pruner = startProcess(getAppFilename(),
        args = @[PruneHoldArg, stateDir, Prefix], options = {})
      defer:
        if pruner.running:
          pruner.terminate()
          discard pruner.waitForExit(5_000)
        pruner.close()

      # Opening the FIFO for write returns only once prune is reading it.
      var writer = posix.open(fifoPath.cstring, O_WRONLY)
      check writer >= 0
      defer:
        if writer >= 0:
          discard posix.close(writer)

      # The owner probe takes the same flock. If prune is holding the lock
      # during the store read, the probe reports the owner as alive.
      check instanceDirOwnerAlive(vmDir)

      let payload = "{}\n"
      check posix.write(writer, payload.cstring, payload.len) == payload.len
      discard posix.close(writer)
      writer = -1
      check pruner.waitForExit(10_000) == 0
    else:
      skip()

  test "an incomplete record with a live swtpm is stopped and removed":
    # A crash between swtpm start and QEMU start leaves only the swtpm line.
    # Prune must look at that process: stop it when identity matches, then
    # remove the folder. Rejecting the record first leaves swtpm running.
    when defined(posix):
      let root = createTempDir("gosti-prune-incomplete-live-swtpm-", "")
      defer: removeDir(root)
      let stateDir = root / "state"
      createDir(stateDir / "instances")
      let name = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let vmDir = mkInstance(stateDir, name, withLockFile = true)

      let swtpm = startSleep(vmDir)
      defer:
        if swtpm.running:
          swtpm.terminate()
          discard swtpm.waitForExit(5_000)
        swtpm.close()
      let pid = swtpm.processID
      let token = qwaProcessStartToken(pid)
      check token.len > 0
      writeFile(qwaInstanceProcsPath(vmDir), "swtpm " & $pid & " " & token & "\n")
      check processStillRunning(pid)
      check not instanceDirOwnerAlive(vmDir)

      let rep = runPrune(PruneScope(
        ephemeralPrefix: Prefix, stateDir: stateDir,
        olderThanSec: 3600, backend: "qemu-windows-arm"))

      check waitUntilDead(pid, 5_000)
      check vmDir in rep.removedInstanceDirs
      check not dirExists(vmDir)
    else:
      skip()

  test "an incomplete record whose processes are gone is removed":
    # The same partial record, once nothing still runs, must not keep the
    # folder forever.
    when defined(posix):
      let root = createTempDir("gosti-prune-incomplete-dead-", "")
      defer: removeDir(root)
      let stateDir = root / "state"
      createDir(stateDir / "instances")
      let name = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let vmDir = mkInstance(stateDir, name, withLockFile = true)
      writeFile(qwaInstanceProcsPath(vmDir), "swtpm " & $DeadPid & " 1\n")
      check not instanceDirOwnerAlive(vmDir)

      let rep = runPrune(PruneScope(
        ephemeralPrefix: Prefix, stateDir: stateDir,
        olderThanSec: 3600, backend: "qemu-windows-arm"))

      check vmDir in rep.removedInstanceDirs
      check not dirExists(vmDir)
    else:
      skip()

  test "dry-run does not ignore a recycled pid that now uses the folder":
    # Dry-run currently drops every recorded pid from the folder scan, even
    # one that belongs to another program. The real run then refuses the
    # removal the dry-run reported.
    when defined(posix):
      let root = createTempDir("gosti-prune-dry-recycled-", "")
      defer: removeDir(root)
      let stateDir = root / "state"
      createDir(stateDir / "instances")
      let name = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let vmDir = mkInstance(stateDir, name, withLockFile = true)

      let outsider = startSleep(vmDir)
      defer:
        if outsider.running:
          outsider.terminate()
          discard outsider.waitForExit(5_000)
        outsider.close()
      let pid = outsider.processID
      let realToken = qwaProcessStartToken(pid)
      check realToken.len > 0
      writeFile(qwaInstanceProcsPath(vmDir),
                "swtpm " & $DeadPid & " 1\n" &
                "qemu " & $pid & " reused-" & realToken & "\n")
      check processStillRunning(pid)

      let dry = runPrune(PruneScope(
        ephemeralPrefix: Prefix, stateDir: stateDir,
        olderThanSec: 3600, dryRun: true, backend: "qemu-windows-arm"))
      check processStillRunning(pid)
      check dirExists(vmDir)
      check vmDir in dry.liveInstanceDirs
      check vmDir notin dry.removedInstanceDirs

      let real = runPrune(PruneScope(
        ephemeralPrefix: Prefix, stateDir: stateDir,
        olderThanSec: 3600, backend: "qemu-windows-arm"))
      check processStillRunning(pid)
      check dirExists(vmDir)
      check vmDir in real.liveInstanceDirs
      check vmDir notin real.removedInstanceDirs
    else:
      skip()

  test "a handle file whose JSON is not an object does not crash prune":
    when defined(posix):
      let root = createTempDir("gosti-prune-handle-array-", "")
      defer: removeDir(root)
      let handleRoot = root / "ephemeral"
      let savedHandleDir = getEnv(EphemeralStateDirEnv)
      let hadHandleDir = existsEnv(EphemeralStateDirEnv)
      putEnv(EphemeralStateDirEnv, handleRoot)
      defer:
        if hadHandleDir: putEnv(EphemeralStateDirEnv, savedHandleDir)
        else: delEnv(EphemeralStateDirEnv)
      let stateDir = root / "state"
      createDir(stateDir / "instances")
      let name = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let vmDir = mkInstance(stateDir, name, withLockFile = true)
      let handleDir = handleRoot / "qemu-windows-arm"
      createDir(handleDir)
      writeFile(handleDir / "broken.json", "[]\n")

      let rep = runPrune(PruneScope(
        ephemeralPrefix: Prefix, stateDir: stateDir,
        olderThanSec: 3600, backend: "qemu-windows-arm"))

      check dirExists(vmDir)
      check vmDir in rep.liveInstanceDirs
      check vmDir notin rep.removedInstanceDirs
    else:
      skip()

suite "prune: temp scratch files":
  test "age-sweeps matching tmp files, keeps recent and unrelated ones":
    const TmpVar = when defined(windows): "TMP" else: "TMPDIR"
    let savedTmp = getEnv(TmpVar)
    let hadTmp = existsEnv(TmpVar)
    let sweepDir = createTempDir("gosti-prune-tmp-", "")
    putEnv(TmpVar, sweepDir)
    defer:
      if hadTmp: putEnv(TmpVar, savedTmp)
      else: delEnv(TmpVar)
      removeDir(sweepDir)
    check getTempDir() == sweepDir or getTempDir() == sweepDir & DirSep

    let oldQemuPwd = sweepDir / "gosti-qemu-win-arm-pwd-123-456"
    let oldTartPwd = sweepDir / "gosti-tart-pwd-1700.0-789"
    let recentPwd = sweepDir / "gosti-tart-pwd-9999.0-321"
    let unrelated = sweepDir / "keepme.txt"
    for f in [oldQemuPwd, oldTartPwd, recentPwd, unrelated]:
      writeFile(f, "x")
    # Backdate the two "old" files well past the guard; leave the others fresh.
    setLastModificationTime(oldQemuPwd, fromUnix(1))
    setLastModificationTime(oldTartPwd, fromUnix(1))

    let rep = runPrune(PruneScope(
      ephemeralPrefix: Prefix, olderThanSec: 3600,
      backend: "all", sweepTmp: true))

    check not fileExists(oldQemuPwd)
    check not fileExists(oldTartPwd)
    check fileExists(recentPwd)    # too new to sweep
    check fileExists(unrelated)    # not a gosti scratch file
    check oldQemuPwd in rep.removedTmpFiles
    check oldTartPwd in rep.removedTmpFiles

  test "without --sweep-tmp, tmp files are left alone":
    let savedTmp = getEnv("TMPDIR")
    let sweepDir = createTempDir("gosti-prune-notmp-", "")
    putEnv("TMPDIR", sweepDir)
    defer:
      putEnv("TMPDIR", savedTmp)
      removeDir(sweepDir)
    let oldPwd = sweepDir / "gosti-tart-pwd-1700.0-789"
    writeFile(oldPwd, "x")
    setLastModificationTime(oldPwd, fromUnix(1))

    let rep = runPrune(PruneScope(
      ephemeralPrefix: Prefix, olderThanSec: 3600, backend: "all"))

    check fileExists(oldPwd)
    check rep.removedTmpFiles.len == 0

proc writeFakeTart(dir, stateFile: string): string =
  ## A minimal ``tart`` that reports/deletes VMs from a state file. Each line
  ## of the state file is ``<name> <state>``, matching the Name and State
  ## columns of real ``tart list`` output — the run state is load-bearing for
  ## the reap decision, so the fixture has to carry it rather than hard-code
  ## one value for every VM.
  let script = dir / "fake-tart.sh"
  writeFile(script, """#!/bin/sh
state="$FAKE_TART_STATE"
case "$1" in
  list)
    echo "Source Name Disk Size SizeOnDisk State"
    if [ -f "$state" ]; then
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        n=$(echo "$line" | awk '{print $1}')
        s=$(echo "$line" | awk '{print $2}')
        [ -n "$s" ] || s=stopped
        echo "local $n 50 33 33 $s"
      done < "$state"
    fi
    ;;
  stop) : ;;
  delete)
    if [ -f "$state" ]; then
      grep -v "^$2 " "$state" > "$state.tmp" 2>/dev/null || true
      mv "$state.tmp" "$state" 2>/dev/null || true
    fi
    ;;
esac
""")
  inclFilePermissions(script, {fpUserExec})
  script

suite "prune: tart clones":
  test "reaps dead+old clones, keeps live ones, honors scope":
    when defined(posix):
      let root = createTempDir("gosti-prune-tart-", "")
      defer: removeDir(root)
      let stateFile = root / "vms.txt"
      let deadClone = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let liveClone = Prefix & "-" & $OldEpochMs & "-" & $getCurrentProcessId()
      let otherClone = "unrelated-vm-" & $OldEpochMs & "-" & $DeadPid
      writeFile(stateFile,
        deadClone & " stopped\n" &
        liveClone & " stopped\n" &
        otherClone & " stopped\n")

      let tart = writeFakeTart(root, stateFile)
      putEnv("GOSTI_TART_CMD", tart)
      putEnv("FAKE_TART_STATE", stateFile)
      defer:
        delEnv("GOSTI_TART_CMD")
        delEnv("FAKE_TART_STATE")

      let rep = runPrune(PruneScope(
        ephemeralPrefix: Prefix, olderThanSec: 3600, backend: "tart"))

      check deadClone in rep.removedTartClones
      check liveClone in rep.liveTartClones
      check otherClone notin rep.removedTartClones
      let remaining = readFile(stateFile)
      check deadClone notin remaining        # deleted via fake tart
      check liveClone in remaining           # preserved
      check otherClone in remaining          # out of scope
    else:
      skip()

  test "a RUNNING clone is spared even when its creator PID is dead and old":
    # The case PID + age alone cannot see. On m3 the creator PID in the name
    # is the supervising `gosti run`, which normally lives for the whole
    # job — but if it is SIGKILLed, the `tart run` it parented is reparented
    # and the guest keeps serving its job. The name's PID is then dead and the
    # age floor lapses, so only the run state `tart list` reports separates a
    # live VM from residue.
    when defined(posix):
      let root = createTempDir("gosti-prune-tart-running-", "")
      defer: removeDir(root)
      let stateFile = root / "vms.txt"
      let runningClone = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      let stoppedClone = Prefix & "-" & $(OldEpochMs + 1) & "-" & $DeadPid
      writeFile(stateFile,
        runningClone & " running\n" & stoppedClone & " stopped\n")

      let tart = writeFakeTart(root, stateFile)
      putEnv("GOSTI_TART_CMD", tart)
      putEnv("FAKE_TART_STATE", stateFile)
      defer:
        delEnv("GOSTI_TART_CMD")
        delEnv("FAKE_TART_STATE")

      let rep = runPrune(PruneScope(
        ephemeralPrefix: Prefix, olderThanSec: 3600, backend: "tart"))

      check runningClone in rep.liveTartClones
      check runningClone notin rep.removedTartClones
      check runningClone in readFile(stateFile)
      # The converse, so "spare running" cannot pass by sparing everything.
      check stoppedClone in rep.removedTartClones
      check stoppedClone notin readFile(stateFile)
    else:
      skip()

  test "an unreadable `tart list` reaps no clone at all":
    when defined(posix):
      let root = createTempDir("gosti-prune-tart-unreadable-", "")
      defer: removeDir(root)
      let stateFile = root / "vms.txt"
      let clone = Prefix & "-" & $OldEpochMs & "-" & $DeadPid
      writeFile(stateFile, clone & " stopped\n")
      let tart = writeFakeTart(root, stateFile)
      putEnv("GOSTI_TART_CMD", tart)
      # Point the fake at a state file that does not exist AND make the
      # command itself fail, which is what a missing/broken tart looks like.
      putEnv("FAKE_TART_STATE", root / "missing.txt")
      defer:
        delEnv("GOSTI_TART_CMD")
        delEnv("FAKE_TART_STATE")
      # A `tart` that is not on the host at all: the strongest form.
      putEnv("GOSTI_TART_CMD", root / "no-such-tart")

      let rep = runPrune(PruneScope(
        ephemeralPrefix: Prefix, olderThanSec: 3600, backend: "tart"))
      check rep.removedTartClones.len == 0
      check clone in readFile(stateFile)
    else:
      skip()
