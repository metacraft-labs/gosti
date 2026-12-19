# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
## t_gosti_serve_probe_leaves_no_zombie: a long-lived `gosti serve` must not
## collect zombie children from its backend probes.
##
## Every authenticated `/v1/info` and `/v1/manifest` probes every registered
## backend. On a host that lacks a probed binary (qemu-system, virsh, incus),
## the probe's launch fails at exec, and the fork launcher used to leave the
## forked child unreaped: one zombie per missing binary per request.
##
## The daemon runs with a PATH that holds none of the backend binaries, so on
## Linux the qemu-boot, libvirt and incus probes all find their binary
## missing. The test makes repeated authenticated requests and then reads the
## kernel's process table for zombie children of the daemon.
##
## The same failed launch used to leak the six ends of its three stdio pipes,
## so the test also counts the daemon's open descriptors in /proc/<pid>/fd
## before and after the requests. The probes no longer launch a missing
## binary at all; the descriptor count also guards the launcher's cleanup if
## a probe ever launches one again.
##
## Mock policy: no hypervisor is involved. The daemon, the TCP transport, the
## bearer auth, the probes and the process launches are real. Topology is the
## self-exec one of the other serve gates: this binary re-execs itself as the
## daemon (`__serve`).

import std/[json, os, osproc, strtabs, strutils, tempfiles, times, unittest]
import vm_harness

const TestToken = "probe-zombie-bearer-71c4"
const TestSecret = "probe-zombie-enrollment-secret-5be0"
const Requests = 20

when isMainModule:
  let params = commandLineParams()
  if params.len >= 4 and params[0] == "__serve":
    let cfg = ServeConfig(
      listenHost: "127.0.0.1",
      listenPort: 0,
      token: readFile(params[1]).strip(),
      enrollSecretFile: params[3],
      identityTtlSec: 3600,
      hostId: "test-host",
      workerExe: getAppFilename(),
      workerArgPrefix: @["__work"],
      portFile: params[2],
      quiet: true)
    runServe(cfg)
    quit(0)
  elif params.len >= 1 and params[0] == "__work":
    quit(0)

proc waitForPort(portFile: string, timeoutSec = 10.0): int =
  let deadline = epochTime() + timeoutSec
  while epochTime() < deadline:
    if fileExists(portFile):
      let raw = readFile(portFile).strip()
      if raw.len > 0:
        try: return parseInt(raw)
        except ValueError: discard
    sleep(50)
  raise newException(IOError, "daemon did not report a port within timeout")

proc openDescriptors(pid: int): seq[string] =
  ## `fd -> target` for each descriptor the process holds, except sockets.
  ## A worker can still be closing the connection of a request the client has
  ## already read, so the socket count is not stable at any instant. Launcher
  ## pipes, which are what a failed launch leaks, are not sockets.
  for _, path in walkDir("/proc" / $pid / "fd"):
    let target = try: expandSymlink(path) except OSError: "?"
    if not target.startsWith("socket:"):
      result.add(path.extractFilename & " -> " & target)

proc zombieChildren(parent: int): seq[int] =
  ## Pids in state `Z` whose parent is `parent`, from `/proc/<pid>/stat`.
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
    if fields.len >= 2 and fields[0] == "Z" and fields[1] == $parent:
      result.add(parseInt(name))

suite "t_gosti_serve_probe_leaves_no_zombie":
  test "authenticated probes on a host without backend binaries leave no zombie":
    when not defined(linux):
      skip()
    else:
      let work = createTempDir("gosti-probe-zombie-", "")
      defer: removeDir(work)
      let tokenFile = work / "token"
      let portFile = work / "port"
      let secretFile = work / "secret"
      let emptyBin = work / "bin"
      createDir(emptyBin)
      writeFile(tokenFile, TestToken)
      writeFile(secretFile, TestSecret)
      let env = newStringTable({"PATH": emptyBin, "HOME": work},
                               modeCaseSensitive)
      let daemon = startProcess(getAppFilename(),
        args = @["__serve", tokenFile, portFile, secretFile],
        env = env, options = {poParentStreams})
      defer:
        try:
          daemon.terminate()
          discard daemon.waitForExit(timeout = 10000)
          daemon.close()
        except CatchableError:
          discard
      let port = waitForPort(portFile)
      let client = newServeClient("127.0.0.1:" & $port, TestToken)
      # One warm-up pair, so that descriptors the daemon opens once are in
      # the baseline.
      discard client.info()
      discard client.manifest()
      let fdsBefore = openDescriptors(daemon.processID)

      var probed = 0
      for i in 0 ..< Requests:
        let info = client.info()
        if i == 0:
          # The PATH really lacks the binaries: each probe answered false.
          for b in info["backends"]:
            if b["id"].getStr in ["qemu-boot", "libvirt", "incus"]:
              check not b["available"].getBool
              inc probed
        discard client.manifest()
      check probed == 3
      let fdsAfter = openDescriptors(daemon.processID)
      check fdsAfter.len == fdsBefore.len
      if fdsAfter.len != fdsBefore.len:
        echo "daemon descriptors before: ", fdsBefore.len, ", after: ", fdsAfter.len
        var added: seq[string]
        for fd in fdsAfter:
          if fd notin fdsBefore and added.len < 10:
            added.add(fd)
        echo "first new descriptors: ", added
      let zombies = zombieChildren(daemon.processID)
      check zombies.len == 0
      if zombies.len > 0:
        echo "zombie children of the daemon: ", zombies.len
