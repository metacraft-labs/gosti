# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
## Bounded POSIX process capture, draining both outputs while feeding stdin.
## Relies on Nim's default ignored SIGPIPE; embedders must not reset it to fatal.
## Timeout cleanup supervises the direct child only, not descendant lifetimes.
import std/tables
import ./types
when defined(posix):
  import std/[monotimes, os, osproc, streams, strtabs, times, posix]

proc captureCommand*(cmd: seq[string], cwd = "", timeoutSec = 0,
                     env = initTable[string, string](), stdinData = "",
                     mergeStderr = true): ExecResult =
  when defined(posix):
    if cmd.len == 0: raise newException(ValueError, "empty process argv")
    var childEnv = newStringTable(modeCaseSensitive)
    for k, v in envPairs(): childEnv[k] = v
    for k, v in env: childEnv[k] = v
    let started = epochTime()
    let p = startProcess(cmd[0], workingDir = cwd, args = cmd[1..^1],
      env = childEnv, options = {poUsePath})
    defer:
      if p.running:
        p.kill()
        discard p.waitForExit()
      p.close()
    let outFd = cint(p.outputHandle)
    let errFd = cint(p.errorHandle)
    let inFd = cint(p.inputHandle)
    for fd in [outFd, errFd, inFd]:
      let flags = fcntl(fd, F_GETFL)
      if flags < 0 or fcntl(fd, F_SETFL, flags or O_NONBLOCK) < 0:
        raiseOSError(osLastError())
    var sent = 0
    var inputClosed = false
    var outputClosed, errorClosed: bool
    proc drain(fd: cint, dest: var string, closed: var bool) =
      var bytes: array[8192, char]
      let n = posix.read(fd, addr bytes[0], bytes.len)
      if n > 0:
        for i in 0..<int(n): dest.add(bytes[i])
      elif n == 0: closed = true
      elif errno notin [EAGAIN, EINTR]: raiseOSError(osLastError())
    while true:
      if not outputClosed: drain(outFd, result.stdout, outputClosed)
      if not errorClosed:
        if mergeStderr: drain(errFd, result.stdout, errorClosed)
        else: drain(errFd, result.stderr, errorClosed)
      if not inputClosed:
        if sent < stdinData.len and p.running:
          let n = posix.write(inFd, unsafeAddr stdinData[sent],
                              min(8192, stdinData.len - sent))
          if n > 0: sent += int(n)
          elif n < 0 and errno notin [EAGAIN, EINTR, EPIPE]:
            raiseOSError(osLastError())
          elif n < 0 and errno == EPIPE: sent = stdinData.len
        if sent == stdinData.len or not p.running:
          # Close through the stream so osproc does not later close a reused fd.
          p.inputStream.close()
          inputClosed = true
      if outputClosed and errorClosed and not p.running: break
      if timeoutSec > 0 and epochTime() - started >= float(timeoutSec):
        p.kill()
        discard p.waitForExit()
        result.exitCode = 124
        result.stderr.add("gosti: process timed out\n")
        result.elapsedMs = int((epochTime() - started) * 1000)
        return
      sleep(5)
    result.exitCode = p.waitForExit()
    result.elapsedMs = int((epochTime() - started) * 1000)
  else:
    raise newException(BackendUnavailableError,
      "bounded process capture currently requires POSIX")

when defined(posix):
  const
    ChildTermGraceSec = 5.0
      ## SIGTERM to SIGKILL: time for the child to end in order.
    ChildKillGraceSec = 5.0
      ## How long to wait for the exit after SIGKILL. A child stuck in
      ## uninterruptible I/O cannot die yet, and must not hang its supervisor.
    MaxTrailingBytes = 1024 * 1024
      ## Read limit once the child is gone, so a descendant that keeps
      ## writing to the inherited pipe cannot keep the reader here.

  proc superviseChild*(p: Process, stdinData = "",
                       timeoutSec = 0): ExecResult =
    ## Feed ``stdinData`` to ``p``, collect its output, and reap it, within
    ## ``timeoutSec`` (0 = no limit). ``p`` must have been started with
    ## ``poStdErrToStdOut`` and is still the caller's to ``close``.
    ##
    ## The limit holds for a child that prints nothing: no read or write here
    ## can block. A child that has exited is reported with ITS exit code, also
    ## when it needed longer than the limit. End of output is not what ends
    ## the wait, the child's exit is: a descendant that inherited the pipe may
    ## hold it open for as long as it likes.
    ##
    ## On timeout: SIGTERM, then SIGKILL, then reap; exit code -1, with the
    ## reason in ``stderr`` and as the last line of ``stdout``, which is the
    ## text most callers put in their error. Only the child is signalled. One
    ## that this user may not signal (``sudo -n incus``) or that is stuck in the
    ## kernel is left running, and the text says so.
    let started = getMonoTime()
    proc elapsed(): float =
      (getMonoTime() - started).inMilliseconds.float / 1000.0
    let outFd = cint(p.outputHandle)
    let inFd = cint(p.inputHandle)
    for fd in [outFd, inFd]:
      let flags = fcntl(fd, F_GETFL)
      if flags < 0 or fcntl(fd, F_SETFL, flags or O_NONBLOCK) < 0:
        raiseOSError(osLastError())
    var output = ""
    var outputOpen = true
    var inputOpen = true
    var sent = 0

    proc closeInput() =
      # Through the stream, so osproc does not close a reused descriptor later.
      inputOpen = false
      try: p.inputStream.close()
      except CatchableError: discard

    proc drain(limit: int) =
      ## Everything readable now, up to ``limit`` bytes; never waits.
      var taken = 0
      var bytes: array[8192, char]
      while outputOpen and taken < limit:
        let n = posix.read(outFd, addr bytes[0], bytes.len)
        if n > 0:
          let old = output.len
          output.setLen(old + int(n))
          copyMem(addr output[old], addr bytes[0], int(n))
          taken += int(n)
        elif n == 0: outputOpen = false
        elif errno == EINTR: continue
        elif errno == EAGAIN: return
        else: raiseOSError(osLastError())

    proc pump(maxWaitMs: int) =
      ## One round of I/O, waiting at most ``maxWaitMs`` for something to do.
      if inputOpen and sent >= stdinData.len: closeInput()
      var fds: array[2, TPollfd]
      # poll ignores negative descriptors
      fds[0] = TPollfd(fd: (if outputOpen: outFd else: -1), events: POLLIN)
      fds[1] = TPollfd(fd: (if inputOpen: inFd else: -1), events: POLLOUT)
      let ready = posix.poll(addr fds[0], 2, cint(maxWaitMs))
      if ready <= 0: return
      if fds[0].revents != 0: drain(MaxTrailingBytes)
      if inputOpen and fds[1].revents != 0:
        let n = posix.write(inFd, unsafeAddr stdinData[sent],
                            min(8192, stdinData.len - sent))
        if n > 0: sent += int(n)
        elif n < 0 and errno notin [EAGAIN, EINTR]:
          closeInput()   # the child closed its stdin: not our failure

    proc exitedWithin(seconds: float): bool =
      let until = elapsed() + seconds
      while p.running:
        let left = until - elapsed()
        if left <= 0: return false
        # The exit itself wakes nothing when a descendant holds the pipe, so
        # look again regularly; right after end of output, look often.
        pump(max(1, int(min(left, if outputOpen: 0.05 else: 0.005) * 1000)))
      true

    let inTime =
      if timeoutSec > 0: exitedWithin(float(timeoutSec))
      else: exitedWithin(Inf)
    var reaped = inTime
    if not inTime:
      proc signalled(send: proc (p: Process) {.nimcall.}): bool =
        try: send(p); true
        except OSError: false     # not ours to signal
      if signalled(proc (p: Process) {.nimcall.} = p.terminate()):
        reaped = exitedWithin(ChildTermGraceSec)
      if not reaped and signalled(proc (p: Process) {.nimcall.} = p.kill()):
        reaped = exitedWithin(ChildKillGraceSec)
    # What the child wrote is in the pipe by the time its exit is visible.
    drain(MaxTrailingBytes)
    if inputOpen: closeInput()
    result.stdout = output
    if inTime:
      result.exitCode = p.waitForExit()
    else:
      let note = "gosti: process timed out after " & $timeoutSec & "s" &
        (if reaped: "" else: " and could not be ended, it is still running")
      result.exitCode = -1
      result.stderr = note
      if result.stdout.len > 0 and result.stdout[^1] != '\n':
        result.stdout.add('\n')
      result.stdout.add(note)
    result.elapsedMs = int(elapsed() * 1000)
