# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
## Linux compatibility repair for concurrent Nim 2.2.4 process launches.
## config.nims redirects std/osproc here, preserving its API and Process type
## across all callers. Load the selected compiler's implementation instead of
## maintaining a second copy. Its unqualified pipe calls use this constructor;
## pipe2 makes close-on-exec atomic before any other thread can fork.
## Keep this file's basename osproc.nim: Nim derives the module qualifier from
## the replacement filename, so another basename breaks osproc.Process callers.
##
## Both stdio and the error-reporting pipe need this: another child's inherited
## writer can delay EOF and keep startProcess blocked for that child's lifetime.
## The library's dup2 calls still supply ordinary child descriptors 0/1/2.
##
## The fork launcher also leaks a zombie when the child's exec fails: it raises
## on the errno the child reports without waiting for that child, and the
## caller receives no Process to wait on. The source is patched below so that
## the launcher reaps the child before it raises.
import std/[compilesettings, linux, macros, os, posix, strutils]

when defined(gostiProcessPipeTest):
  type ProcessPipeHook* = proc(fds: array[0..1, cint]) {.nimcall, gcsafe, raises: [].}
  var processPipeCreatedHook*: ProcessPipeHook
    ## Test builds only: coordinate real concurrent forks after pipe creation.

proc pipe(fds: array[0..1, cint]): cint =
  # Match posix.pipe's array-by-value signature. A `var` parameter would only
  # replace stdio calls, leaving StartProcessData's immutable error pipe unsafe.
  result = linux.pipe2(fds, O_CLOEXEC)
  when defined(gostiProcessPipeTest):
    if result == 0 and processPipeCreatedHook != nil:
      processPipeCreatedHook(fds)

proc dup2(source, destination: cint): cint =
  result = posix.dup2(source, destination)
  if result >= 0 and source == destination:
    # A caller can have closed standard input. A new pipe then occupies fd 0;
    # dup2(0, 0) is a no-op and does NOT clear close-on-exec. Preserve the
    # standard library's child-stdio behavior in that case too.
    let flags = fcntl(destination, F_GETFD)
    if flags < 0 or fcntl(destination, F_SETFD, flags and not FD_CLOEXEC) < 0:
      result = -1

proc reapFailedLaunch(pid: Pid) {.raises: [], gcsafe.} =
  ## The child has reported its exec failure and is exiting. Wait for exactly
  ## this pid, never for any child: other launches own their own statuses.
  var status: cint
  while posix.waitpid(pid, status, 0) < 0 and errno == EINTR:
    discard

const
  failedExecReport = "      if sizeRead == sizeof(error):\n" &
    "        raiseOSError(OSErrorCode(error),\n"
  reapedFailedExecReport = "      if sizeRead == sizeof(error):\n" &
    "        reapFailedLaunch(pid)\n" &
    "        raiseOSError(OSErrorCode(error),\n"

macro loadSelectedOsproc(): untyped =
  let source = querySetting(SingleValueSetting.libPath) / "pure" / "osproc.nim"
  # readFile uses the actual toolchain path. staticRead/include also apply
  # module overrides and would load this replacement recursively.
  let text = readFile(source)
  # Refuse a toolchain whose launcher no longer has this shape, rather than
  # silently building it without the reap.
  if text.count(failedExecReport) != 1:
    error("the fork launcher's exec-failure report is not where " &
      "compat/osproc.nim expects it in " & source)
  result = parseStmt(text.replace(failedExecReport, reapedFailedExecReport),
                     filename = source)

loadSelectedOsproc()
