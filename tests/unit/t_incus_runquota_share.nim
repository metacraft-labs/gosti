# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
## The Incus provider's host-RunQuota capability (``shareHostRunQuota``):
## the proxy device it adds, the credentials it gives the forwarder, the
## session group it hands the guest, and the order of the create.
##
## Mock justification: a native copy of this test stands in for the Incus
## executable and records its exact argv, so the device configuration and
## the order of every call can be asserted without an Incus daemon. It also
## answers the guest's ``getent`` lookups (no such entry unless a test
## configures one), so guests with and without a ``runquota`` group and
## account can be described without building an image for each. The
## backend, the environment, the filesystem and the subprocess boundary are
## real. The same capability against real Incus and a real ``runquotad`` is
## ``tests/e2e/t_incus_runquota_host_budget.nim``.

import std/[json, net, os, posix, strutils, tempfiles, unittest]
import gosti
import gosti/cli

const IncusFixtureName = "incus-fixture"

if getAppFilename().extractFilename == IncusFixtureName:
  let cfg = parseFile(getAppFilename() & ".json")
  let command = commandLineParams().join(" ")
  let log = open(cfg["log"].getStr(), fmAppend)
  log.writeLine(command)
  log.close()
  if cfg["fail"].getStr().len > 0 and command.startsWith(cfg["fail"].getStr()):
    quit(17)
  if command.startsWith("info "):
    quit(1)
  # `exec <c> -- getent <database> <key>`: the configured answer for the
  # database, else getent's "no such entry" (exit 2).
  const getentMark = " -- getent "
  let at = command.find(getentMark)
  if command.startsWith("exec ") and at >= 0:
    let database = command[at + getentMark.len .. ^1].split(' ')[0]
    let answers = cfg{"getent"}
    if answers != nil and answers.hasKey(database):
      stdout.write(answers[database]["out"].getStr())
      quit(answers[database]["code"].getInt())
    quit(2)
  # `exec <c> -- cat <file>`: the configured file, else an empty one.
  const catMark = " -- cat "
  let catAt = command.find(catMark)
  if command.startsWith("exec ") and catAt >= 0:
    let file = command[catAt + catMark.len .. ^1]
    let files = cfg{"files"}
    if files != nil and files.hasKey(file):
      stdout.write(files[file]["out"].getStr())
      quit(files[file]["code"].getInt())
    quit(0)
  # Like Incus, remember the owner and mode the rendezvous directory and the
  # proxy device's socket were given, and report them to `stat` -- unless
  # the test configures a different answer (a guest that did not honour
  # them).
  let statePath = getAppFilename() & ".state"
  var state = if fileExists(statePath): parseFile(statePath) else: newJObject()
  const dirMark = " gosti-runquota-dir /run/runquota "
  let dirAt = command.find(dirMark)
  if command.startsWith("exec ") and dirAt >= 0:
    let rest = command[dirAt + dirMark.len .. ^1].split(' ')
    state["dir"] = %(rest[0] & " " & rest[1].strip(trailing = false,
                                                  chars = {'0'}))
    writeFile(statePath, $state)
    quit(0)
  if command.startsWith("config device add ") and " proxy " in command:
    var uid, gid, mode = ""
    for word in command.split(' '):
      if word.startsWith("uid="): uid = word[4 .. ^1]
      elif word.startsWith("gid="): gid = word[4 .. ^1]
      elif word.startsWith("mode="):
        mode = word[5 .. ^1].strip(trailing = false, chars = {'0'})
    state["socket"] = %(uid & ":" & gid & " " & mode)
    writeFile(statePath, $state)
    quit(0)
  if command.startsWith("exec ") and " -- stat -c " in command:
    let forced = cfg{"stat"}
    if forced != nil and forced.kind == JObject:
      stdout.write(forced["out"].getStr())
      quit(forced["code"].getInt())
    stdout.write(state{"dir"}.getStr() & "\n" & state{"socket"}.getStr() &
                 "\n")
    quit(0)
  quit(0)

proc writeIncusShim(path, logPath: string; failPrefix = "";
                    getent = newJObject(); files = newJObject();
                    stat: JsonNode = newJNull()) =
  copyFileWithPermissions(getAppFilename(), path)
  writeFile(path & ".json", $(%*{"log": logPath, "fail": failPrefix,
                                 "getent": getent, "files": files,
                                 "stat": stat}))

proc lineIndex(lines: seq[string], wanted: string): int =
  for i, line in lines:
    if line == wanted:
      return i
  -1

template withEnv(key, value: string; body: untyped) =
  let hadIt = existsEnv(key)
  let previous = getEnv(key)
  if value.len > 0: putEnv(key, value) else: delEnv(key)
  try:
    body
  finally:
    if hadIt: putEnv(key, previous) else: delEnv(key)

proc newShimBackend(work: string; failPrefix = "";
                    getent = newJObject(); files = newJObject();
                    stat: JsonNode = newJNull()): (IncusBackend, string) =
  let logPath = work / "argv.log"
  let shim = work / IncusFixtureName
  writeIncusShim(shim, logPath, failPrefix, getent, files, stat)
  (newIncusBackend(incusCmd = @[shim], baseImage = "runner-base"), logPath)

proc expectedProxy(container, endpoint: string;
                   guestOwner = "uid=0 gid=0 mode=0600"): string =
  let creds = hostRunQuotaCredentials(endpoint)
  "config device add " & container & " runquota proxy connect=unix:" &
    endpoint & " listen=unix:/run/runquota/runquotad.sock bind=container " &
    guestOwner & " security.uid=" & $creds.uid & " security.gid=" &
    $creds.gid

proc expectedDir(container, owner, mode: string): string =
  ## The logged ``incus exec`` that creates the guest rendezvous directory.
  "exec " & container & " -- sh -c mkdir -p \"$1\" && chown \"$2\" \"$1\" " &
    "&& chmod \"$3\" \"$1\" gosti-runquota-dir /run/runquota " & owner & " " &
    mode

# A guest whose image carries a `runquota` system group (gid 102, with
# `runner` in it) and a `runquota` system account (uid 101), as Alpine's
# `addgroup -S` / `adduser -S` print them.
let guestWithRunQuota = %*{
  "group": {"code": 0, "out": "runquota:x:102:runquota,runner\n"},
  "passwd": {"code": 0,
             "out": "runquota:x:101:102::/home/runquota:/sbin/nologin\n"}}

# The create judges the host socket's directory as RunQuota judges its own
# rendezvous, so every create here forwards to an endpoint in a directory
# this test owns and nobody else can write (RunQuota's private scope).
let rqHome = createTempDir("grqh-", "", "/tmp")
doAssert chmod(rqHome.cstring, Mode(0o700)) == 0
let rqHomeEndpoint = rqHome / "d.sock"
putEnv("RUNQUOTA_SOCKET", rqHomeEndpoint)

proc captureStderr(body: proc ()): string =
  ## What ``body`` writes to file descriptor 2 (gosti's warnings), read
  ## back from a temporary file the descriptor is pointed at meanwhile.
  let path = rqHome / "stderr.txt"
  flushFile(stderr)
  let saved = dup(2)
  let fd = posix.open(path.cstring, O_WRONLY or O_CREAT or O_TRUNC, 0o600)
  doAssert saved >= 0 and fd >= 0
  doAssert dup2(fd, 2) >= 0
  discard posix.close(fd)
  try:
    body()
  finally:
    flushFile(stderr)
    discard dup2(saved, 2)
    discard posix.close(saved)
  result = readFile(path)
  removeFile(path)

suite "host RunQuota in an Incus container: device and credentials":
  test "the proxy device listens in the guest and connects as the given ids":
    check runquotaProxyDeviceArgs("c1", "/run/runquota/runquotad.sock",
                                  1000, 953) == @[
      "config", "device", "add", "c1", "runquota", "proxy",
      "connect=unix:/run/runquota/runquotad.sock",
      "listen=unix:/run/runquota/runquotad.sock",
      "bind=container", "uid=0", "gid=0", "mode=0600",
      "security.uid=1000", "security.gid=953"]

  test "the forwarder's gid is the rendezvous group only when the caller holds it":
    # A provisioned host: the directory's group is `runquota`, the caller a
    # member -> that group, since the forwarder holds no supplementary groups.
    check runquotaProxyGid(953, 1000, [1000'i64, 953, 998]) == 953
    # The caller's own primary group owns it.
    check runquotaProxyGid(1000, 1000, [998'i64]) == 1000
    # Not a member: never a group the caller does not hold.
    check runquotaProxyGid(953, 1000, [1000'i64, 998]) == 1000
    # The directory could not be inspected.
    check runquotaProxyGid(-1, 1000, [953'i64]) == 1000

  test "the forwarder runs as this process, never a caller-chosen uid":
    let creds = hostRunQuotaCredentials("/nonexistent-dir/runquotad.sock")
    check creds.uid == int64(geteuid())
    check creds.gid == int64(getegid())

  test "the host endpoint is RUNQUOTA_SOCKET, else the provisioned path":
    withEnv("RUNQUOTA_SOCKET", ""):
      check hostRunQuotaEndpoint() == "/run/runquota/runquotad.sock"
    withEnv("RUNQUOTA_SOCKET", "/tmp/x/d.sock"):
      check hostRunQuotaEndpoint() == "/tmp/x/d.sock"

  test "a session group follows RunQuota's naming rule":
    check runquotaSessionProblem("") == ""
    check runquotaSessionProblem("ci-job-42") == ""
    check runquotaSessionProblem('a'.repeat(128)) == ""
    check runquotaSessionProblem('a'.repeat(129)).len > 0
    check runquotaSessionProblem("bad\nname").len > 0
    check runquotaSessionProblem("bad\x7fname").len > 0

  test "the group is the spec's, else the creating process's session":
    withEnv("RUNQUOTA_SESSION", "agent-7"):
      check effectiveRunQuotaSession(EphemeralIncusSpec(
        shareHostRunQuota: true)) == "agent-7"
      check effectiveRunQuotaSession(EphemeralIncusSpec(
        shareHostRunQuota: true, runquotaSession: "job-9")) == "job-9"
    withEnv("RUNQUOTA_SESSION", ""):
      check effectiveRunQuotaSession(EphemeralIncusSpec(
        shareHostRunQuota: true)) == ""

suite "host RunQuota in an Incus container: who may connect in the guest":
  test "getent's answer is read strictly":
    # No such entry.
    let none = parseGetentAnswer("group", "runquota", 2, "")
    check not none.found
    check none.problem == ""
    # One well-formed entry, with unrelated stderr lines around it.
    let g = parseGetentAnswer("group", "runquota", 0,
      "warning: something\nrunquota:x:102:runquota,runner\n")
    check g.found
    check g.id == 102
    check g.problem == ""
    let empty = parseGetentAnswer("group", "runquota", 0, "runquota:x:0:\r\n")
    check empty.found and empty.id == 0
    let p = parseGetentAnswer("passwd", "runquota", 0,
      "runquota:x:101:102::/home/runquota:/sbin/nologin\n")
    check p.found
    check p.id == 101
    # The uid field, not the gid: an account whose gid differs.
    check parseGetentAnswer("passwd", "runquota", 0,
      "runquota:x:999:5::/:/bin/false").id == 999
    # A longer name with the same prefix is not this entry.
    check parseGetentAnswer("group", "runquota", 0,
      "runquotas:x:7:\n").problem.len > 0
    # Refused, never read as "absent".
    for (exitCode, output) in [
        (127, "sh: getent: not found"),   # no getent in the guest
        (1, "Unknown database"),          # getent's own usage error
        (-1, ""),                         # incus exec timed out
        (0, ""),                          # success with nothing printed
        (0, "runquota:x:102\n"),          # too few fields
        (0, "runquota:x:102:a:b\n"),      # too many fields
        (0, "runquota:x::\n"),            # empty id
        (0, "runquota:x:-1:\n"),          # negative
        (0, "runquota:x:+5:\n"),          # signed
        (0, "runquota:x: 5:\n"),          # padded
        (0, "runquota:x:0x10:\n"),        # not decimal
        (0, "runquota:x:4294967295:\n"),  # (gid_t)-1
        (0, "runquota:x:99999999999:\n"), # overflows a gid
        (0, "runquota:x:5:\nrunquota:x:6:\n")]: # ambiguous
      let r = parseGetentAnswer("group", "runquota", exitCode, output)
      checkpoint($exitCode & " " & output)
      check not r.found
      check r.problem.len > 0
    check parseGetentAnswer("group", "runquota", 0,
      "runquota:x:4294967294:\n").id == 4294967294'i64
    for bad in ["runquota:x:101:102::/home", "runquota:x:abc:102::/:/bin/sh"]:
      checkpoint(bad)
      check parseGetentAnswer("passwd", "runquota", 0, bad).problem.len > 0

  test "a guest without getent is recognised, and its files read strictly":
    check getentMissing(127, "")
    check getentMissing(126, "exec: \"getent\": executable file not found in $PATH")
    check getentMissing(1, "sh: getent: not found")
    check not getentMissing(0, "runquota:x:1:")
    check not getentMissing(2, "")
    check not getentMissing(1, "Unknown database")
    check not getentMissing(-1, "")
    let g = parseAccountFile("group", "runquota", 0,
      "root:x:0:\nrunquota:x:102:runner\nrunquotas:x:9:\n")
    check g.found and g.id == 102 and g.problem == ""
    let p = parseAccountFile("passwd", "runquota", 0,
      "root:x:0:0:root:/root:/bin/sh\nrunquota:x:101:102::/:/sbin/nologin\n")
    check p.found and p.id == 101
    # No line for the name in a readable file: absent.
    let none = parseAccountFile("group", "runquota", 0, "root:x:0:\n")
    check not none.found and none.problem == ""
    check not parseAccountFile("group", "runquota", 0, "").found
    # Refused: unreadable, duplicated, malformed, bad id.
    for (exitCode, output) in [
        (1, "cat: can't open '/etc/group': No such file or directory"),
        (0, "runquota:x:5:\nrunquota:x:6:\n"),
        (0, "runquota:x:5\n"),
        (0, "runquota:x:-5:\n")]:
      checkpoint($exitCode & " " & output)
      let r = parseAccountFile("group", "runquota", exitCode, output)
      check not r.found
      check r.problem.len > 0
    check accountFile("group") == "/etc/group"
    check accountFile("passwd") == "/etc/passwd"

  test "the rendezvous read back from the guest must match the layout":
    let shared = RunQuotaGuestLayout(
      dirUid: 101, dirGid: 102, dirMode: 0o750,
      socketUid: 101, socketGid: 102, socketMode: 0o660)
    check runquotaRendezvousProblem(shared, 0, "101:102 750\n101:102 660\n") == ""
    check runquotaRendezvousProblem(RunQuotaSingleUserGuestLayout, 0,
      "0:0 700\n0:0 600\n") == ""
    check "expected 101:102 0750" in runquotaRendezvousProblem(shared, 0,
      "0:0 750\n101:102 660\n")
    check "expected 101:102 0660" in runquotaRendezvousProblem(shared, 0,
      "101:102 750\n101:102 666\n")
    for bad in ["", "101:102 750\n", "101:102 750\n101:102 660\nx\n",
                "101:102 75x\n101:102 660\n", "101 750\n101:102 660\n",
                "101:102\n101:102 660\n"]:
      checkpoint(bad)
      check runquotaRendezvousProblem(shared, 0, bad).len > 0
    check "exited 1" in runquotaRendezvousProblem(shared, 1, "no such file")
    check runquotaRendezvousStatArgs("c1") == @["exec", "c1", "--", "stat",
      "-c", "%u:%g %a", "--", "/run/runquota", "/run/runquota/runquotad.sock"]

  test "account-file entries may be indented, and errors omit the file":
    # glibc's nss_files skips leading blanks before an entry.
    let g = parseAccountFile("group", "runquota", 0,
      "root:x:0:\n  \trunquota:x:102:runner\n")
    check g.found and g.id == 102
    let dup = parseAccountFile("passwd", "runquota", 0,
      "secret-user:x:5:5::/:/bin/sh\nrunquota:x:1:1::/:/x\n runquota:x:2:2::/:/x\n")
    check "reading /etc/passwd for runquota printed 2 entries for " &
      "'runquota', expected 1" == dup.problem
    check "secret-user" notin dup.problem

  test "the layout follows the guest's group and account":
    let absent = GuestIdLookup(found: false, id: -1)
    let group = GuestIdLookup(found: true, id: 102)
    let account = GuestIdLookup(found: true, id: 101)
    # Neither: root only, as before.
    let single = runquotaGuestLayout(absent, absent)
    check single.problem == ""
    check single.layout == RunQuotaSingleUserGuestLayout
    check single.layout.dirMode == 0o700
    check single.layout.socketMode == 0o600
    check single.layout.dirUid == 0 and single.layout.socketGid == 0
    # Both: owned by the account, in the group, group-accessible.
    let shared = runquotaGuestLayout(group, account)
    check shared.problem == ""
    check shared.layout == RunQuotaGuestLayout(
      dirUid: 101, dirGid: 102, dirMode: 0o750,
      socketUid: 101, socketGid: 102, socketMode: 0o660)
    # One without the other: refused.
    check "but no 'runquota' account" in runquotaGuestLayout(group, absent).problem
    check "but no 'runquota' group" in runquotaGuestLayout(absent, account).problem
    # A lookup that failed is refused whatever the other said.
    let failed = GuestIdLookup(found: false, id: -1, problem: "getent exited 127")
    check runquotaGuestLayout(failed, account).problem == "getent exited 127"
    check runquotaGuestLayout(group, failed).problem == "getent exited 127"
    check runquotaGuestLayout(failed, absent).problem == "getent exited 127"

  test "the directory and the device carry the layout":
    let shared = RunQuotaGuestLayout(
      dirUid: 101, dirGid: 102, dirMode: 0o750,
      socketUid: 101, socketGid: 102, socketMode: 0o660)
    check runquotaGuestDirArgs("c1", shared) == @[
      "exec", "c1", "--", "sh", "-c",
      "mkdir -p \"$1\" && chown \"$2\" \"$1\" && chmod \"$3\" \"$1\"",
      "gosti-runquota-dir", "/run/runquota", "101:102", "0750"]
    check runquotaGuestDirArgs("c1", RunQuotaSingleUserGuestLayout)[^2 .. ^1] ==
      @["0:0", "0700"]
    # The guest side changes; the host forwarder's credentials do not.
    check runquotaProxyDeviceArgs("c1", "/run/runquota/runquotad.sock",
                                  1000, 953, shared) == @[
      "config", "device", "add", "c1", "runquota", "proxy",
      "connect=unix:/run/runquota/runquotad.sock",
      "listen=unix:/run/runquota/runquotad.sock",
      "bind=container", "uid=101", "gid=102", "mode=0660",
      "security.uid=1000", "security.gid=953"]
    check modeOctal(0o600) == "0600"
    check modeOctal(0o750) == "0750"

suite "host RunQuota in an Incus container: the host socket":
  test "the rendezvous directory is trusted like RunQuota trusts it":
    let rv = createTempDir("grqt-", "", "/tmp")
    defer: removeDir(rv)
    for mode in [0o700, 0o750, 0o755]:
      doAssert chmod(rv.cstring, Mode(mode)) == 0
      check runquotaHostSocketTrustProblem(rv / "class-ci.sock") == ""
    for mode in [0o777, 0o770, 0o757, 0o1777]:
      doAssert chmod(rv.cstring, Mode(mode)) == 0
      check "group- or world-writable" in
        runquotaHostSocketTrustProblem(rv / "class-ci.sock")
    doAssert chmod(rv.cstring, Mode(0o700)) == 0
    createSymlink("/var/run/docker.sock", rv / "class-x.sock")
    check "is a symlink" in runquotaHostSocketTrustProblem(rv / "class-x.sock")
    writeFile(rv / "class-f.sock", "")
    check "is not a socket" in
      runquotaHostSocketTrustProblem(rv / "class-f.sock")
    check "cannot be inspected" in
      runquotaHostSocketTrustProblem(rv / "missing" / "class-ci.sock")
    # The owners trusted besides root and this user: the RunQuota daemon's
    # account, as RunQuota resolves it.
    check int64(geteuid()) in runquotaTrustedOwners()
    check 0'i64 in runquotaTrustedOwners()
    withEnv("RUNQUOTA_ENDPOINT_OWNER_UID", "4242"):
      check 4242'i64 in runquotaTrustedOwners()
    # A directory another user owns is refused for its owner, even with a
    # mode that would otherwise pass (no test can chown one, so the
    # judgement is checked on its own).
    check "owned by uid 4242" in rendezvousDirProblem("/srv/rq", true, false,
      0o755, 4242, [0'i64, 1000])
    check "owned by uid 4242" in rendezvousDirProblem("/srv/rq", true, false,
      0o777, 4242, [0'i64, 1000])
    check rendezvousDirProblem("/run/runquota", true, false, 0o750, 972,
                               [0'i64, 1000, 972]) == ""

  test "a class socket replaces the endpoint's last component":
    check runquotaClassSocket("/run/runquota/runquotad.sock", "ci") ==
      "/run/runquota/class-ci.sock"
    check runquotaClassSocket("/tmp/x/d.sock", "ci") == "/tmp/x/class-ci.sock"

  test "only the endpoint or a class socket beside it is a host socket":
    const ep = "/run/runquota/runquotad.sock"
    check runquotaHostSocketProblem(ep, ep) == ""
    check runquotaHostSocketProblem("/run/runquota/class-ci.sock", ep) == ""
    check runquotaHostSocketProblem("/run/runquota/class-A_b-9.sock", ep) == ""
    for bad in ["", "relative/class-ci.sock", "/var/run/docker.sock",
                "/run/runquota/class-.sock", "/run/runquota/class-a.b.sock",
                "/run/runquota/class-../x.sock", "/run/runquota//class-ci.sock",
                "/run/runquota/sub/class-ci.sock", "/run/runquota/x.sock",
                "/run/runquota/class-ci.sock\0",
                "/run/runquota/class-" & 'c'.repeat(65) & ".sock"]:
      checkpoint(bad)
      check runquotaHostSocketProblem(bad, ep).len > 0

suite "host RunQuota in an Incus container: the create":
  test "session before first start, device after it, then the socket is proved":
    let work = createTempDir("gosti-incus-rq", "")
    defer: removeDir(work)
    let (b, logPath) = newShimBackend(work)
    withEnv("RUNQUOTA_SOCKET", rqHomeEndpoint):
      withEnv("RUNQUOTA_SESSION", "agent-session-1"):
        discard b.provisionEphemeralClone(EphemeralIncusSpec(
          name: "rq", shareHostRunQuota: true))
    let lines = readFile(logPath).strip().splitLines()
    let initPos = lines.lineIndex("init runner-base rq")
    let envPos = lines.lineIndex(
      "config set -- rq environment.RUNQUOTA_SESSION=agent-session-1")
    let startPos = lines.lineIndex("start rq")
    let readyPos = lines.lineIndex("exec rq -- true")
    let groupPos = lines.lineIndex("exec rq -- getent group runquota")
    let accountPos = lines.lineIndex("exec rq -- getent passwd runquota")
    let dirPos = lines.lineIndex(expectedDir("rq", "0:0", "0700"))
    let devicePos = lines.lineIndex(expectedProxy("rq", rqHomeEndpoint))
    let probePos = lines.lineIndex(
      "exec rq -- test -S /run/runquota/runquotad.sock")
    let statPos = lines.lineIndex("exec rq -- stat -c %u:%g %a -- " &
      "/run/runquota /run/runquota/runquotad.sock")
    checkpoint(lines.join("\n"))
    check initPos >= 0
    check initPos < envPos
    check envPos < startPos
    check startPos < readyPos
    check readyPos < groupPos
    check readyPos < accountPos
    check groupPos < dirPos
    check accountPos < dirPos
    check dirPos < devicePos
    check devicePos < probePos
    check probePos < statPos
    check lines.join("\n").find("launch runner-base rq") < 0

  test "an explicit group wins over the creating process's":
    let work = createTempDir("gosti-incus-rq-group", "")
    defer: removeDir(work)
    let (b, logPath) = newShimBackend(work)
    withEnv("RUNQUOTA_SESSION", "agent-session-1"):
      discard b.provisionEphemeralClone(EphemeralIncusSpec(
        name: "rqg", shareHostRunQuota: true, runquotaSession: "ci-job-42"))
    let joined = readFile(logPath)
    check "config set -- rqg environment.RUNQUOTA_SESSION=ci-job-42" in joined
    check "agent-session-1" notin joined
    check expectedProxy("rqg", rqHomeEndpoint) in joined

  test "no session anywhere sets no group key":
    let work = createTempDir("gosti-incus-rq-nogroup", "")
    defer: removeDir(work)
    let (b, logPath) = newShimBackend(work)
    withEnv("RUNQUOTA_SESSION", ""):
      discard b.provisionEphemeralClone(EphemeralIncusSpec(
        name: "rqn", shareHostRunQuota: true))
    let joined = readFile(logPath)
    check "RUNQUOTA_SESSION" notin joined
    check "config device add rqn runquota proxy" in joined

  test "the default create never adds the device":
    let work = createTempDir("gosti-incus-rq-off", "")
    defer: removeDir(work)
    let (b, logPath) = newShimBackend(work)
    withEnv("RUNQUOTA_SESSION", "agent-session-1"):
      discard b.provisionEphemeralClone(EphemeralIncusSpec(name: "plain"))
    check readFile(logPath).strip().splitLines() == @[
      "info plain", "launch runner-base plain"]

  test "a session without the capability is refused before anything is made":
    let work = createTempDir("gosti-incus-rq-bad", "")
    defer: removeDir(work)
    let (b, logPath) = newShimBackend(work)
    expect InvalidSpecError:
      discard b.provisionEphemeralClone(EphemeralIncusSpec(
        name: "rqb", runquotaSession: "job"))
    check readFile(logPath).strip().splitLines() == @["info rqb"]

  test "an unusable group or endpoint is refused before anything is made":
    let work = createTempDir("gosti-incus-rq-bad2", "")
    defer: removeDir(work)
    let (b, logPath) = newShimBackend(work)
    withEnv("RUNQUOTA_SESSION", "bad\x01group"):
      expect InvalidSpecError:
        discard b.provisionEphemeralClone(EphemeralIncusSpec(
          name: "rqc", shareHostRunQuota: true))
    withEnv("RUNQUOTA_SOCKET", "relative/d.sock"):
      expect InvalidSpecError:
        discard b.provisionEphemeralClone(EphemeralIncusSpec(
          name: "rqd", shareHostRunQuota: true))
    check readFile(logPath).strip().splitLines() == @["info rqc", "info rqd"]

  test "the device forwards to the class socket the spec names":
    let work = createTempDir("gosti-incus-rq-class", "")
    defer: removeDir(work)
    let (b, logPath) = newShimBackend(work)
    # A rendezvous directory this user owns and nobody else can write, as
    # RunQuota's private scope makes one.
    let rv = createTempDir("grqk-", "", "/tmp")
    defer: removeDir(rv)
    doAssert chmod(rv.cstring, Mode(0o755)) == 0
    withEnv("RUNQUOTA_SOCKET", rv / "d.sock"):
      withEnv("RUNQUOTA_SESSION", ""):
        discard b.provisionEphemeralClone(EphemeralIncusSpec(
          name: "rqk", shareHostRunQuota: true,
          runquotaSession: "ci/o/r/1.1/j",
          runquotaHostSocket: rv / "class-ci.sock"))
    let lines = readFile(logPath).strip().splitLines()
    checkpoint(lines.join("\n"))
    # The guest side is the standard rendezvous either way.
    check lines.lineIndex(expectedProxy("rqk", rv / "class-ci.sock")) >= 0
    check lines.lineIndex(expectedProxy("rqk", rv / "d.sock")) < 0
    check lines.lineIndex(
      "config set -- rqk environment.RUNQUOTA_SESSION=ci/o/r/1.1/j") >= 0

  test "a host socket the daemon does not serve is refused before anything is made":
    let work = createTempDir("gosti-incus-rq-badsock", "")
    defer: removeDir(work)
    let (b, logPath) = newShimBackend(work)
    withEnv("RUNQUOTA_SOCKET", ""):
      expect InvalidSpecError:
        discard b.provisionEphemeralClone(EphemeralIncusSpec(
          name: "rqs", shareHostRunQuota: true,
          runquotaHostSocket: "/var/run/docker.sock"))
      # The class socket of ANOTHER endpoint.
      expect InvalidSpecError:
        discard b.provisionEphemeralClone(EphemeralIncusSpec(
          name: "rqt", shareHostRunQuota: true,
          runquotaHostSocket: "/tmp/rq-host/class-ci.sock"))
      # A host socket without the capability.
      expect InvalidSpecError:
        discard b.provisionEphemeralClone(EphemeralIncusSpec(
          name: "rqu", runquotaHostSocket: "/run/runquota/class-ci.sock"))
    check readFile(logPath).strip().splitLines() ==
      @["info rqs", "info rqt", "info rqu"]

  test "a host socket in a directory others can write is refused before anything is made":
    let work = createTempDir("gosti-incus-rq-trust", "")
    defer: removeDir(work)
    let (b, logPath) = newShimBackend(work)
    let open = createTempDir("grqo-", "", "/tmp")
    defer: removeDir(open)
    doAssert chmod(open.cstring, Mode(0o777)) == 0
    withEnv("RUNQUOTA_SOCKET", open / "d.sock"):
      expect InvalidSpecError:
        discard b.provisionEphemeralClone(EphemeralIncusSpec(
          name: "rqo", shareHostRunQuota: true,
          runquotaHostSocket: open / "class-ci.sock"))
    # A symlink planted at the class socket's path, in a trusted directory.
    let rv = createTempDir("grqs-", "", "/tmp")
    defer: removeDir(rv)
    doAssert chmod(rv.cstring, Mode(0o700)) == 0
    createSymlink("/var/run/docker.sock", rv / "class-ci.sock")
    withEnv("RUNQUOTA_SOCKET", rv / "d.sock"):
      expect InvalidSpecError:
        discard b.provisionEphemeralClone(EphemeralIncusSpec(
          name: "rql", shareHostRunQuota: true,
          runquotaHostSocket: rv / "class-ci.sock"))
    check readFile(logPath).strip().splitLines() == @["info rqo", "info rql"]

  test "the default endpoint is judged like an explicit one":
    let work = createTempDir("gosti-incus-rq-default-trust", "")
    defer: removeDir(work)
    let (b, logPath) = newShimBackend(work)
    let open = createTempDir("grqd-", "", "/tmp")
    defer: removeDir(open)
    doAssert chmod(open.cstring, Mode(0o777)) == 0
    withEnv("RUNQUOTA_SOCKET", open / "d.sock"):
      # No host socket named: the endpoint itself, in a writable directory.
      try:
        discard b.provisionEphemeralClone(EphemeralIncusSpec(
          name: "rqe", shareHostRunQuota: true))
        check false
      except InvalidSpecError as e:
        check "group- or world-writable" in e.msg
      # The same endpoint named explicitly: the same refusal.
      try:
        discard b.provisionEphemeralClone(EphemeralIncusSpec(
          name: "rqf", shareHostRunQuota: true,
          runquotaHostSocket: open / "d.sock"))
        check false
      except InvalidSpecError as e:
        check "group- or world-writable" in e.msg
    check readFile(logPath).strip().splitLines() == @["info rqe", "info rqf"]
    # Both forms are accepted in a trusted directory.
    discard b.provisionEphemeralClone(EphemeralIncusSpec(
      name: "rqg2", shareHostRunQuota: true))
    discard b.provisionEphemeralClone(EphemeralIncusSpec(
      name: "rqh", shareHostRunQuota: true,
      runquotaHostSocket: rqHomeEndpoint))
    let joined = readFile(logPath)
    check expectedProxy("rqg2", rqHomeEndpoint) in joined
    check expectedProxy("rqh", rqHomeEndpoint) in joined

  test "a host socket that does not exist yet is accepted with a warning":
    # Emitted through the CLI's log, so it follows --log-format: a serve
    # caller reading the JSON stream gets a JSON event, not a stray line.
    let work = createTempDir("gosti-incus-rq-warn", "")
    defer: removeDir(work)
    let logPath = work / "argv.log"
    let shim = work / IncusFixtureName
    writeIncusShim(shim, logPath)
    let classSocket = runquotaClassSocket(rqHomeEndpoint, "ci")
    check not fileExists(classSocket)
    withEnv("GOSTI_INCUS_CMD", shim):
      proc runIt(name, format: string): (int, string) =
        var code = -1
        let err = captureStderr(proc () =
          code = runCli(@["run", "--ephemeral", "--backend", "incus",
            "--baseline", name, "--incus-share-host-runquota",
            "--incus-runquota-host-socket", classSocket, "--keep",
            "--log-format", format]))
        (code, err)
      let (humanCode, human) = runIt("rqw", "human")
      checkpoint(human)
      check humanCode == 0
      check "[WRN] the host RunQuota socket " & classSocket &
        " does not exist" in human
      let (jsonCode, json) = runIt("rqj", "json")
      checkpoint(json)
      check jsonCode == 0
      var found = false
      for line in json.splitLines():
        if line.strip.len == 0: continue
        let ev = parseJson(line)      # every stderr line is a JSON event
        if ev{"level"}.getStr == "warn" and
            ev{"runquota_socket"}.getStr == classSocket:
          check "does not exist" in ev["msg"].getStr
          found = true
      check found
    # The container is made either way, forwarding to the missing socket.
    check expectedProxy("rqj", classSocket) in readFile(logPath)
    # With a daemon listening there, no warning.
    let listener = newSocket(Domain.AF_UNIX, SockType.SOCK_STREAM,
                             Protocol.IPPROTO_IP)
    defer:
      listener.close()
      removeFile(classSocket)
    listener.bindUnix(classSocket)
    listener.listen()
    check runquotaHostSocketWarning(EphemeralIncusSpec(
      shareHostRunQuota: true, runquotaHostSocket: classSocket)) == ""
    withEnv("GOSTI_INCUS_CMD", shim):
      let quiet = captureStderr(proc () =
        discard runCli(@["run", "--ephemeral", "--backend", "incus",
          "--baseline", "rqq", "--incus-share-host-runquota",
          "--incus-runquota-host-socket", classSocket, "--keep",
          "--log-format", "json"]))
      check "\"warn\"" notin quiet
    # Without the capability there is nothing to warn about.
    check runquotaHostSocketWarning(EphemeralIncusSpec(
      runquotaHostSocket: classSocket)) == ""

  test "a session starting with '-' reaches incus after '--', as a value":
    # The CLI is the operator's own authority and admits such a name; incus
    # must still read it as the value, not as one of its options.
    let work = createTempDir("gosti-incus-rq-dash", "")
    defer: removeDir(work)
    let (b, logPath) = newShimBackend(work)
    discard b.provisionEphemeralClone(EphemeralIncusSpec(
      name: "rqd", shareHostRunQuota: true, runquotaSession: "-x"))
    check "config set -- rqd environment.RUNQUOTA_SESSION=-x" in
      readFile(logPath).strip().splitLines()

  test "a device that cannot be added removes the container":
    let work = createTempDir("gosti-incus-rq-fail", "")
    defer: removeDir(work)
    let (b, logPath) = newShimBackend(work,
      failPrefix = "config device add rqf runquota proxy")
    expect GostiError:
      discard b.provisionEphemeralClone(EphemeralIncusSpec(
        name: "rqf", shareHostRunQuota: true))
    let lines = readFile(logPath).strip().splitLines()
    check lines[^1] == "delete --force rqf"
    check lines.join("\n").find("test -S") < 0

  test "a guest with a runquota group and account gets a rendezvous for the group":
    # A CI job runs as an unprivileged guest user in the group. RunQuota's
    # client there demands an 0750 directory owned by the runquota account
    # in group runquota, and connects through a 0660 socket in that group.
    let work = createTempDir("gosti-incus-rq-group", "")
    defer: removeDir(work)
    let (b, logPath) = newShimBackend(work, getent = guestWithRunQuota)
    withEnv("RUNQUOTA_SOCKET", rqHomeEndpoint):
      discard b.provisionEphemeralClone(EphemeralIncusSpec(
        name: "rqs", shareHostRunQuota: true))
    let lines = readFile(logPath).strip().splitLines()
    checkpoint(lines.join("\n"))
    let dirPos = lines.lineIndex(expectedDir("rqs", "101:102", "0750"))
    let devicePos = lines.lineIndex(expectedProxy("rqs", rqHomeEndpoint,
      "uid=101 gid=102 mode=0660"))
    let probePos = lines.lineIndex(
      "exec rqs -- test -S /run/runquota/runquotad.sock")
    check dirPos >= 0
    check dirPos < devicePos
    check devicePos < probePos
    # Never the root-only layout as well.
    check lines.lineIndex(expectedDir("rqs", "0:0", "0700")) < 0
    check lines.lineIndex(expectedProxy("rqs", rqHomeEndpoint)) < 0

  test "a guest with only one of the group and the account fails the create":
    for (label, answers) in [
        ("group only", %*{"group": guestWithRunQuota["group"]}),
        ("account only", %*{"passwd": guestWithRunQuota["passwd"]})]:
      checkpoint(label)
      let work = createTempDir("gosti-incus-rq-half", "")
      defer: removeDir(work)
      let (b, logPath) = newShimBackend(work, getent = answers)
      var message = ""
      try:
        withEnv("RUNQUOTA_SOCKET", rqHomeEndpoint):
          discard b.provisionEphemeralClone(EphemeralIncusSpec(
            name: "rqh1", shareHostRunQuota: true))
      except GostiError as e:
        message = e.msg
      checkpoint(message)
      check "would each expect a different owner" in message
      let lines = readFile(logPath).strip().splitLines()
      check lines[^1] == "delete --force rqh1"
      check lines.join("\n").find("mkdir -p") < 0
      check lines.join("\n").find("config device add rqh1 runquota") < 0

  test "a guest lookup that cannot be read fails the create":
    for (label, answers, wanted) in [
        ("getent fails for another reason", %*{"group": {"code": 1,
          "out": "Unknown database\n"}}, "exited 1"),
        ("a non-numeric gid", %*{"group": {"code": 0,
          "out": "runquota:x:abc:\n"}, "passwd":
          guestWithRunQuota["passwd"]}, "not a decimal"),
        ("two entries", %*{"group": guestWithRunQuota["group"], "passwd":
          {"code": 0, "out": "runquota:x:101:102::/:/sbin/nologin\n" &
            "runquota:x:0:0::/:/bin/sh\n"}}, "2 entries")]:
      checkpoint(label)
      let work = createTempDir("gosti-incus-rq-bad", "")
      defer: removeDir(work)
      let (b, logPath) = newShimBackend(work, getent = answers)
      var message = ""
      try:
        withEnv("RUNQUOTA_SOCKET", rqHomeEndpoint):
          discard b.provisionEphemeralClone(EphemeralIncusSpec(
            name: "rqb1", shareHostRunQuota: true))
      except GostiError as e:
        message = e.msg
      checkpoint(message)
      check wanted in message
      let lines = readFile(logPath).strip().splitLines()
      check lines[^1] == "delete --force rqb1"
      check lines.join("\n").find("config device add rqb1 runquota") < 0

  test "a rendezvous the guest did not lay out as created fails the create":
    for (label, getent, statOut, wanted) in [
        ("a root-owned socket in a group guest", guestWithRunQuota,
         "101:102 750\n0:0 600\n",
         "/run/runquota/runquotad.sock is 0:0 600, expected 101:102 0660"),
        ("a world-readable directory in a root-only guest", newJObject(),
         "0:0 755\n0:0 600\n", "/run/runquota is 0:0 755, expected 0:0 0700"),
        ("a stat that prints one line", newJObject(), "0:0 700\n",
         "printed 1 lines, expected 2")]:
      checkpoint(label)
      let work = createTempDir("gosti-incus-rq-stat", "")
      defer: removeDir(work)
      let (b, logPath) = newShimBackend(work, getent = getent,
        stat = %*{"code": 0, "out": statOut})
      var message = ""
      try:
        withEnv("RUNQUOTA_SOCKET", rqHomeEndpoint):
          discard b.provisionEphemeralClone(EphemeralIncusSpec(
            name: "rqst", shareHostRunQuota: true))
      except GostiError as e:
        message = e.msg
      checkpoint(message)
      check "is not laid out as created" in message
      check wanted in message
      check readFile(logPath).strip().splitLines()[^1] ==
        "delete --force rqst"

  test "a guest without getent is answered from its account files":
    let noGetent = %*{
      "group": {"code": 127, "out": "exec: getent: not found\n"},
      "passwd": {"code": 127, "out": "exec: getent: not found\n"}}
    # Both entries in the files: the group's layout.
    block:
      let work = createTempDir("gosti-incus-rq-nogetent", "")
      defer: removeDir(work)
      let (b, logPath) = newShimBackend(work, getent = noGetent, files = %*{
        "/etc/group": {"code": 0, "out": "root:x:0:\nrunquota:x:102:runner\n" &
          "runner:x:1000:\n"},
        "/etc/passwd": {"code": 0, "out": "root:x:0:0:root:/root:/bin/sh\n" &
          "runquota:x:101:102::/home/runquota:/sbin/nologin\n"}})
      withEnv("RUNQUOTA_SOCKET", rqHomeEndpoint):
        discard b.provisionEphemeralClone(EphemeralIncusSpec(
          name: "rqn1", shareHostRunQuota: true))
      let lines = readFile(logPath).strip().splitLines()
      checkpoint(lines.join("\n"))
      check lines.lineIndex("exec rqn1 -- cat /etc/group") >= 0
      check lines.lineIndex("exec rqn1 -- cat /etc/passwd") >= 0
      check lines.lineIndex(expectedDir("rqn1", "101:102", "0750")) >= 0
      check lines.lineIndex(expectedProxy("rqn1", rqHomeEndpoint,
        "uid=101 gid=102 mode=0660")) >= 0
    # Neither entry: the root-only layout, as before the lookup existed.
    block:
      let work = createTempDir("gosti-incus-rq-nogetent0", "")
      defer: removeDir(work)
      let (b, logPath) = newShimBackend(work, getent = noGetent, files = %*{
        "/etc/group": {"code": 0, "out": "root:x:0:\n"},
        "/etc/passwd": {"code": 0, "out": "root:x:0:0:root:/root:/bin/sh\n"}})
      withEnv("RUNQUOTA_SOCKET", rqHomeEndpoint):
        discard b.provisionEphemeralClone(EphemeralIncusSpec(
          name: "rqn0", shareHostRunQuota: true))
      let lines = readFile(logPath).strip().splitLines()
      checkpoint(lines.join("\n"))
      check lines.lineIndex("exec rqn0 -- cat /etc/group") >= 0
      check lines.lineIndex(expectedDir("rqn0", "0:0", "0700")) >= 0
      check lines.lineIndex(expectedProxy("rqn0", rqHomeEndpoint)) >= 0
    # Only one entry, or a file that cannot be read: the create fails.
    for (label, files, wanted) in [
        ("group only", %*{"/etc/group": {"code": 0,
          "out": "runquota:x:102:\n"}}, "would each expect a different owner"),
        ("unreadable passwd", %*{"/etc/passwd": {"code": 1,
          "out": "cat: can't open '/etc/passwd': Permission denied\n"}},
          "reading /etc/passwd for runquota exited 1")]:
      checkpoint(label)
      let work = createTempDir("gosti-incus-rq-nogetentx", "")
      defer: removeDir(work)
      let (b, logPath) = newShimBackend(work, getent = noGetent, files = files)
      var message = ""
      try:
        withEnv("RUNQUOTA_SOCKET", rqHomeEndpoint):
          discard b.provisionEphemeralClone(EphemeralIncusSpec(
            name: "rqnx", shareHostRunQuota: true))
      except GostiError as e:
        message = e.msg
      checkpoint(message)
      check wanted in message
      let lines = readFile(logPath).strip().splitLines()
      check lines[^1] == "delete --force rqnx"
      check lines.join("\n").find("config device add rqnx runquota") < 0

suite "host RunQuota in an Incus container: the CLI":
  test "the flags reach the spec only for run --ephemeral --backend incus":
    let opts = parseCliOpts(@["run", "--ephemeral", "--backend", "incus",
      "--baseline", "c", "--incus-share-host-runquota",
      "--incus-runquota-session", "job-1"])
    check opts.incusShareHostRunQuota
    check opts.incusRunQuotaSession == "job-1"
    expect ValueError:
      discard parseCliOpts(@["run", "--ephemeral", "--backend", "noop",
        "--baseline", "c", "--incus-share-host-runquota"])
    expect ValueError:
      discard parseCliOpts(@["run", "--ephemeral", "--backend", "incus",
        "--baseline", "c", "--incus-runquota-session", "job-1"])
    expect ValueError:
      discard parseCliOpts(@["run", "--ephemeral", "--backend", "incus",
        "--baseline", "c", "--incus-share-host-runquota",
        "--incus-runquota-session", "bad\x01"])

  test "the host socket flag takes the endpoint's class sockets only":
    withEnv("RUNQUOTA_SOCKET", ""):
      let opts = parseCliOpts(@["run", "--ephemeral", "--backend", "incus",
        "--baseline", "c", "--incus-share-host-runquota",
        "--incus-runquota-host-socket", "/run/runquota/class-ci.sock"])
      check opts.incusRunQuotaHostSocket == "/run/runquota/class-ci.sock"
      expect ValueError:
        discard parseCliOpts(@["run", "--ephemeral", "--backend", "incus",
          "--baseline", "c", "--incus-runquota-host-socket",
          "/run/runquota/class-ci.sock"])
      expect ValueError:
        discard parseCliOpts(@["run", "--ephemeral", "--backend", "incus",
          "--baseline", "c", "--incus-share-host-runquota",
          "--incus-runquota-host-socket", "/var/run/docker.sock"])
      expect ValueError:
        discard parseCliOpts(@["run", "--ephemeral", "--backend", "noop",
          "--baseline", "c", "--incus-runquota-host-socket",
          "/run/runquota/class-ci.sock"])

removeDir(rqHome)
