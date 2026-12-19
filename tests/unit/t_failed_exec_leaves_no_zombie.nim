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
## No mocks. Real launches of real missing executables, and the zombie count
## is read from the kernel's process table. A positive control first proves
## that the scan does see a real zombie child of this process.
##
## The second suite covers the qemu-boot availability probe: a missing
## binary must answer "unavailable" without launching anything. Launches are
## counted through the compat launcher's pipe hook, which fires for every
## pipe the launcher creates.
{.define: gostiProcessPipeTest.}
import std/[atomics, os, osproc, posix, strutils, tempfiles, unittest]
import vm_harness/backends/qemu_boot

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

  test "the raised error still names the command and the OS error":
    try:
      discard startProcess(missingCommand(), options = {poUsePath})
      check false
    except OSError as e:
      check missingCommand() in e.msg
      check e.errorCode == ENOENT

suite "qemu-boot availability probe":
  test "positive control: a probe of a present binary is counted":
    launcherPipes.store(0)
    processPipeCreatedHook = countPipe
    defer: processPipeCreatedHook = nil
    # `true --version` exits 0 without saying "qemu", so the probe answers
    # false, but only after it has launched the binary.
    let b = newQemuBootBackend(qemuCmd = findExe("true"), probeTimeoutSec = 5)
    check not b.probeAvailability()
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
    let fake = qemu / "qemu-system-x86_64"
    writeFile(fake, "#!/bin/sh\necho 'QEMU emulator version 0.0.0'\n")
    setFilePermissions(fake, {fpUserRead, fpUserExec})
    launcherPipes.store(0)
    processPipeCreatedHook = countPipe
    defer: processPipeCreatedHook = nil
    let present = newQemuBootBackend(qemuCmd = fake, qemuImgCmd = fake,
                                     probeTimeoutSec = 5)
    check present.probeAvailability()
    check launcherPipes.load() > 0
    launcherPipes.store(0)
    let b = newQemuBootBackend(qemuCmd = fake, qemuImgCmd = missingCommand(),
                               probeTimeoutSec = 5)
    check not b.probeAvailability()
    check launcherPipes.load() == 0
