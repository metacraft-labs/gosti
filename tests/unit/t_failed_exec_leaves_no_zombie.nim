# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
## A launch whose executable cannot be run must not leave a zombie behind.
##
## On Linux, Nim's fork launcher forks first and only then learns from the
## error pipe that `execve` failed. The stock launcher raises at that point
## without waiting for the child it forked, and the caller gets no `Process`
## to wait on. Every failed launch then stays a zombie child for the rest of
## the parent's life. A long-lived `gosti serve` probes every backend on each
## `/v1/info` and `/v1/manifest`, so a host without one of the probed
## binaries collected one zombie per request.
##
## The same failed launch must not leak descriptors either. startProcess
## creates the three stdio pipes before the fork, and nothing closed them when
## the launcher raised: six descriptors per failed launch, so a daemon that
## probes a missing binary on every request ran out of descriptors.
##
## No mocks. Real launches of real missing executables, and the zombie count
## is read from the kernel's process table. A positive control first proves
## that the scan does see a real zombie child of this process. Descriptors are
## counted in /proc/self/fd, with a positive control that a real pipe is seen.
##
## The second suite covers the qemu-boot, libvirt and incus availability
## probes: a missing binary must answer "unavailable" without launching
## anything. Launches are counted through the compat launcher's pipe hook,
## which fires for every pipe the launcher creates. Each has a positive
## control that launches a present stand-in script, so the controls depend on
## no host binary.
{.define: gostiProcessPipeTest.}
import std/[atomics, os, osproc, posix, strutils, tempfiles, unittest]
import vm_harness/backends/[incus, libvirt, qemu_boot]

when not declared(processPipeCreatedHook):
  {.error: "The Linux process-pipe compatibility module was not selected".}

proc zombieChildren(parent: int): seq[int] =
  ## Pids in state `Z` whose parent is `parent`, from `/proc/<pid>/stat`.
  ## Fields after the parenthesised `comm` (which may itself hold spaces or
  ## parentheses) are: state, ppid, ...
  for kind, path in walkDir("/proc"):
    if kind != pcDir:
      continue
    let name = path.extractFilename
    if name.len == 0 or not name.allCharsInSet(Digits):
      continue
    let stat = try: readFile(path / "stat") except IOError, OSError: continue
    let close = stat.rfind(')')
    if close < 0:
      continue
    let fields = stat[close + 1 .. ^1].splitWhitespace()
    if fields.len < 2:
      continue
    if fields[0] == "Z" and fields[1] == $parent:
      result.add(parseInt(name))

proc missingCommand(): string =
  "gosti-test-no-such-command-" & $getCurrentProcessId()

proc openDescriptors(): int =
  ## Entries of /proc/self/fd. The directory handle walkDir holds while it
  ## reads is counted on every call alike, so differences are exact.
  for _ in walkDir("/proc/self/fd"):
    inc result

proc writeScript(path, body: string) =
  writeFile(path, "#!/bin/sh\n" & body & "\n")
  setFilePermissions(path, {fpUserRead, fpUserExec})

proc fakeQemu(dir: string): string =
  ## A stand-in that answers the qemu-boot probe's `--version` like qemu.
  result = dir / "qemu-system-x86_64"
  writeScript(result, "echo 'QEMU emulator version 0.0.0'")

const Launches = 50

var launcherPipes: Atomic[int]

proc countPipe(fds: array[0..1, cint]) {.nimcall, gcsafe, raises: [].} =
  discard launcherPipes.fetchAdd(1)

suite "failed launches are reaped":
  test "positive control: the scan sees a real zombie child":
    let pid = fork()
    check pid >= 0
    if pid == 0:
      exitnow(0)
    var seen: seq[int]
    for _ in 0 ..< 200:
      seen = zombieChildren(getCurrentProcessId())
      if pid.int in seen:
        break
      sleep(5)
    check pid.int in seen
    var status: cint
    while waitpid(pid, status, 0) < 0 and errno == EINTR:
      discard
    check pid.int notin zombieChildren(getCurrentProcessId())

  test "a command missing from PATH leaves no zombie":
    check zombieChildren(getCurrentProcessId()).len == 0
    for _ in 0 ..< Launches:
      expect OSError:
        discard startProcess(missingCommand(), options = {poUsePath})
    check zombieChildren(getCurrentProcessId()).len == 0

  test "a missing absolute path leaves no zombie, with any stdio option":
    let work = createTempDir("gosti-no-exe-", "")
    defer: removeDir(work)
    for options in [{poParentStreams}, {poStdErrToStdOut}, {}]:
      for _ in 0 ..< Launches:
        expect OSError:
          discard startProcess(work / "absent-executable", options = options)
    check zombieChildren(getCurrentProcessId()).len == 0

  test "positive control: the descriptor count sees a real pipe":
    let before = openDescriptors()
    var fds: array[0..1, cint]
    check posix.pipe(fds) == 0
    check openDescriptors() == before + 2
    discard posix.close(fds[0])
    discard posix.close(fds[1])
    check openDescriptors() == before

  test "failed launches leave no descriptor open":
    let work = createTempDir("gosti-no-exe-fd-", "")
    defer: removeDir(work)
    let before = openDescriptors()
    # Every option set that creates stdio pipes, plus poParentStreams, which
    # creates none and must not close the parent's own descriptors 0..2.
    for options in [{poUsePath}, {poUsePath, poStdErrToStdOut},
                    {poStdErrToStdOut}, {}, {poParentStreams}]:
      for _ in 0 ..< Launches:
        expect OSError:
          discard startProcess(
            if poUsePath in options: missingCommand()
            else: work / "absent-executable",
            options = options)
    let after = openDescriptors()
    check after == before
    if after != before:
      echo "descriptors before: ", before, ", after: ", after
    # The parent's standard descriptors are still open.
    for fd in 0.cint .. 2.cint:
      check fcntl(fd, F_GETFD) >= 0

  test "the raised error still names the command and the OS error":
    try:
      discard startProcess(missingCommand(), options = {poUsePath})
      check false
    except OSError as e:
      check missingCommand() in e.msg
      check e.errorCode == ENOENT

suite "backend availability probes":
  test "positive control: a probe of a present binary is counted":
    let dir = createTempDir("gosti-fake-qemu-", "")
    defer: removeDir(dir)
    let fake = fakeQemu(dir)
    launcherPipes.store(0)
    processPipeCreatedHook = countPipe
    defer: processPipeCreatedHook = nil
    let b = newQemuBootBackend(qemuCmd = fake, qemuImgCmd = fake,
                               probeTimeoutSec = 5)
    check b.probeAvailability()
    check launcherPipes.load() > 0

  test "a missing qemu binary is unavailable without a launch":
    launcherPipes.store(0)
    processPipeCreatedHook = countPipe
    defer: processPipeCreatedHook = nil
    for cmd in [missingCommand(), "/nonexistent/" & missingCommand()]:
      let b = newQemuBootBackend(qemuCmd = cmd, probeTimeoutSec = 5)
      for _ in 0 ..< Launches:
        check not b.probeAvailability()
    check launcherPipes.load() == 0
    check zombieChildren(getCurrentProcessId()).len == 0

  test "a missing qemu-img binary is unavailable without a launch":
    # The qemu binary is present here; only qemu-img is missing.
    let qemu = createTempDir("gosti-fake-qemu-", "")
    defer: removeDir(qemu)
    let fake = fakeQemu(qemu)
    launcherPipes.store(0)
    processPipeCreatedHook = countPipe
    defer: processPipeCreatedHook = nil
    let b = newQemuBootBackend(qemuCmd = fake, qemuImgCmd = missingCommand(),
                               probeTimeoutSec = 5)
    check not b.probeAvailability()
    check launcherPipes.load() == 0

  test "positive control: present virsh and incus stand-ins are launched":
    # Both stand-ins exit 1, so each probe answers false after a launch.
    let dir = createTempDir("gosti-fake-clients-", "")
    defer: removeDir(dir)
    writeScript(dir / "virsh", "exit 1")
    writeScript(dir / "incus", "exit 1")
    processPipeCreatedHook = countPipe
    defer: processPipeCreatedHook = nil
    launcherPipes.store(0)
    check not newLibvirtBackend(virshCmd = dir / "virsh").probeAvailability()
    check launcherPipes.load() > 0
    launcherPipes.store(0)
    check not newIncusBackend(incusCmd = @[dir / "incus"]).probeAvailability()
    check launcherPipes.load() > 0

  test "a missing virsh is unavailable without a launch":
    launcherPipes.store(0)
    processPipeCreatedHook = countPipe
    defer: processPipeCreatedHook = nil
    for cmd in [missingCommand(), "/nonexistent/" & missingCommand()]:
      let b = newLibvirtBackend(virshCmd = cmd)
      for _ in 0 ..< Launches:
        check not b.probeAvailability()
    check launcherPipes.load() == 0

  test "a missing incus client is unavailable without a launch":
    launcherPipes.store(0)
    processPipeCreatedHook = countPipe
    defer: processPipeCreatedHook = nil
    for cmd in [missingCommand(), "/nonexistent/" & missingCommand()]:
      let b = newIncusBackend(incusCmd = @[cmd])
      for _ in 0 ..< Launches:
        check not b.probeAvailability()
    check launcherPipes.load() == 0
