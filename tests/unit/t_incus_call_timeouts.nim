# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
## t_incus_call_timeouts — an `incus` call ends at its limit, whatever the
## child does.
##
## THE DEFECT (measured 2026-12-28). The limit was looked at only after a
## blocking read had returned, so it never held for a child that prints
## nothing: a silent 6 s child under a 1 s limit ran to its end. Two hung
## `incus init` calls therefore held both create slots of an image for as long
## as they hung. And a child that finished AFTER its limit was sometimes
## reported as `exit -1, timed out` although nothing had been killed, because
## end of output becomes visible a moment before the exit does.
##
## No mocks of vm-harness: real child processes on the backend's own command seam
## (`VMH_INCUS_CMD`'s constructor argument).

import std/[os, osproc, posix, strutils, tempfiles, times, unittest]
import vm_harness/[process_capture, types]
import vm_harness/backends/incus

proc backendRunning(work, script: string): IncusBackend =
  let exe = work / "incus"
  writeFile(exe, "#!/bin/sh\necho $$ > '" & work & "/pid'\n" & script & "\n")
  setFilePermissions(exe, {fpUserRead, fpUserWrite, fpUserExec})
  IncusBackend(newIncusBackend(@[exe]))

proc childIsGone(work: string): bool =
  ## Neither running nor a zombie: signal 0 still reaches a zombie.
  let pid = parseInt(readFile(work / "pid").strip())
  doAssert pid > 1
  posix.kill(Pid(pid), 0) != 0 and errno == ESRCH

template inWorkDir(body: untyped) =
  block:
    let work {.inject.} = createTempDir("gosti-call-timeouts", "")
    try: body
    finally: removeDir(work)

suite "incus call limits":
  test "a silent child is ended at the limit and reaped":
    inWorkDir:
      let b = backendRunning(work, "exec sleep 20")
      let t0 = epochTime()
      let r = b.runIncus(["init"], timeoutSec = 2)
      check epochTime() - t0 < 10.0
      check r.exitCode == -1
      check "timed out after 2s" in r.stderr
      check "timed out after 2s" in r.stdout   # what callers put in errors
      check childIsGone(work)

  test "a child that keeps printing is ended at the limit too":
    inWorkDir:
      let b = backendRunning(work, "while :; do echo tick; sleep 0.1; done")
      let t0 = epochTime()
      let r = b.runIncus(["init"], timeoutSec = 2)
      check epochTime() - t0 < 10.0
      check r.exitCode == -1
      check r.stdout.startsWith("tick\n")
      check childIsGone(work)

  test "a child that ignores SIGTERM is killed and reaped":
    inWorkDir:
      let b = backendRunning(work,
        "trap '' TERM; while :; do sleep 0.2; done")
      let t0 = epochTime()
      let r = b.runIncus(["init"], timeoutSec = 2)
      check epochTime() - t0 < 17.0
      check r.exitCode == -1
      check childIsGone(work)

  test "a descendant holding the pipe does not hold the caller":
    inWorkDir:
      let b = backendRunning(work, "echo done; sleep 12 & exit 3")
      let t0 = epochTime()
      let r = b.runIncus(["init"], timeoutSec = 11)
      check epochTime() - t0 < 9.0
      check r.exitCode == 3          # its own exit code, not a timeout
      check r.stdout == "done\n"
      check childIsGone(work)

  test "a descendant holding the pipe does not hold a timed-out call":
    inWorkDir:
      let b = backendRunning(work, "sleep 12 & exec sleep 20")
      let t0 = epochTime()
      let r = b.runIncus(["init"], timeoutSec = 2)
      check epochTime() - t0 < 10.0
      check r.exitCode == -1
      check childIsGone(work)

  test "a child that never reads a large stdin is ended at the limit":
    inWorkDir:
      let b = backendRunning(work, "exec sleep 20")
      let t0 = epochTime()
      let r = b.runIncus(["exec"], timeoutSec = 2,
                         stdinData = repeat('x', 1024 * 1024))
      check epochTime() - t0 < 10.0
      check r.exitCode == -1
      check childIsGone(work)

  test "a child that exits without reading its stdin keeps its exit code":
    inWorkDir:
      let b = backendRunning(work, "exit 4")
      let r = b.runIncus(["exec"], timeoutSec = 10,
                         stdinData = repeat('x', 1024 * 1024))
      check r.exitCode == 4

  test "large input and output pass through complete, limit or no limit":
    inWorkDir:
      let b = backendRunning(work, "cat; echo end >&2")
      let payload = repeat("0123456789abcdef", 128 * 1024)   # 2 MiB
      for limit in [0, 30]:
        let r = b.runIncus(["exec"], timeoutSec = limit, stdinData = payload)
        check r.exitCode == 0
        check r.stdout.len == payload.len + 4
        check r.stdout == payload & "end\n"

  test "output of a child that has already exited is not lost":
    let p = startProcess("/bin/sh", args = ["-c", "echo last words; exit 5"],
                         options = {poStdErrToStdOut})
    defer: p.close()
    while p.running: sleep(10)
    let r = superviseChild(p, timeoutSec = 5)
    check r.exitCode == 5
    check r.stdout == "last words\n"

  test "a slow call without a limit is not cut short":
    inWorkDir:
      let b = backendRunning(work, "sleep 1.5; echo ok")
      let r = b.runIncus(["exec"], timeoutSec = 0)
      check r.exitCode == 0
      check r.stdout == "ok\n"

  test "an unanswered `info` is not read as an absent container":
    inWorkDir:
      let b = backendRunning(work, "exec sleep 20")
      expect VmHarnessError:
        discard b.containerExists("garm-x", timeoutSec = 2)
    inWorkDir:
      let b = backendRunning(work, "exit 1")
      check not b.containerExists("garm-x")
