# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
## The host RunQuota rendezvous as gosti names it: the daemon's shared
## endpoint, the per-class sockets beside it, and the session-group rule.
##
## Pure text rules with no I/O, shared by the Incus provider (which forwards
## a guest's rendezvous to one of these sockets), the CLI (which parses the
## options naming them) and ``gosti serve``'s exec policy (which bounds what
## a remote caller may name). Keeping one copy means the three can never
## disagree about which host socket a value names.
##
## RunQuota's conventions, as its public documentation states them
## (https://github.com/metacraft-labs/runquota, "Who may claim a class: its
## socket"):
##
## * a client finds the daemon at ``RUNQUOTA_SOCKET`` when set, else at the
##   provisioned rendezvous ``/run/runquota/runquotad.sock`` (Linux);
## * every reserved class ``<class>`` has its own socket, ``class-<class>.sock``
##   in the SAME directory as the daemon's endpoint (for ``RUNQUOTA_SOCKET=P``,
##   in ``P``'s directory), and the socket's file permissions decide who may
##   claim the class. A class name is 1 to 64 bytes of ASCII letters, digits,
##   ``_`` and ``-``, so it is always one safe path component;
## * a session group name is at most 128 bytes with no control characters.

import std/[os, strutils]
when defined(posix):
  import std/posix

const
  DefaultRunQuotaHostEndpoint* = "/run/runquota/runquotad.sock"
    ## The provisioned host rendezvous, used unless ``RUNQUOTA_SOCKET`` is set
    ## in this process's environment.
  RunQuotaSessionMaxBytes* = 128
    ## RunQuota's limit on a session group name.
  RunQuotaClassMaxBytes* = 64
    ## RunQuota's limit on a reservation class name.
  RunQuotaClassSocketPrefix* = "class-"
  RunQuotaClassSocketSuffix* = ".sock"
  UnixSocketPathMaxBytes* = 107
    ## ``sun_path`` holds 108 bytes on Linux, one of them the terminating NUL
    ## (unix(7)). A longer path cannot be bound or connected to at all.

proc hostRunQuotaEndpoint*(): string =
  ## The host endpoint a RunQuota client in this process would use
  ## (``RUNQUOTA_SOCKET``, else the provisioned path).
  let fromEnv = getEnv("RUNQUOTA_SOCKET")
  if fromEnv.len > 0: fromEnv else: DefaultRunQuotaHostEndpoint

proc runquotaSessionProblem*(name: string): string =
  ## Why ``name`` cannot be a RunQuota session group, or "" when it can. The
  ## same rule RunQuota's client applies to ``RUNQUOTA_SESSION``: at most
  ## 128 bytes and no control characters (an empty name means "no group").
  if name.len > RunQuotaSessionMaxBytes:
    return "a RunQuota session group is at most " & $RunQuotaSessionMaxBytes &
      " bytes, got " & $name.len
  for c in name:
    if ord(c) < 32 or ord(c) == 127:
      return "a RunQuota session group must not contain control characters"
  ""

proc runquotaClassProblem*(name: string): string =
  ## Why ``name`` cannot be a RunQuota reservation class, or "" when it can.
  if name.len == 0 or name.len > RunQuotaClassMaxBytes:
    return "a RunQuota class name is 1 to " & $RunQuotaClassMaxBytes &
      " bytes, got " & $name.len
  for c in name:
    if c notin Letters + Digits + {'_', '-'}:
      return "a RunQuota class name holds only ASCII letters, digits, '_' " &
        "and '-'"
  ""

proc rendezvousDir(endpoint: string): string =
  ## ``endpoint`` without its last component, as text (no normalisation):
  ## ``/run/runquota/runquotad.sock`` -> ``/run/runquota``.
  let i = endpoint.rfind('/')
  if i <= 0: "" else: endpoint[0 ..< i]

proc runquotaClassSocket*(endpoint, className: string): string =
  ## The socket of class ``className`` for a daemon serving ``endpoint``:
  ## the endpoint's last component replaced by ``class-<class>.sock``.
  rendezvousDir(endpoint) & "/" & RunQuotaClassSocketPrefix & className &
    RunQuotaClassSocketSuffix

proc runquotaHostSocketProblem*(path, endpoint: string): string =
  ## Why the host-side socket ``path`` may not be what a container's
  ## rendezvous forwards to, or "" when it may. ``endpoint`` is the daemon's
  ## shared endpoint (``hostRunQuotaEndpoint()``).
  ##
  ## ``path`` must be, verbatim, either ``endpoint`` itself or one of its
  ## class sockets (``runquotaClassSocket(endpoint, <class>)`` for a valid
  ## class name). Nothing is normalised or resolved: the text checked is the
  ## text the forwarder connects to, and since a class name is one path
  ## component without ``.`` or ``/``, an admitted path can only name a file
  ## directly in the rendezvous directory. That directory is the daemon's
  ## (only its account can create files there), so no other user can have
  ## put a socket at an admitted path. So a caller cannot point the
  ## forwarder at any other socket on the host (a container runtime's
  ## control socket, say) through this option.
  if path.len == 0:
    return "the host RunQuota socket is empty"
  if '\0' in path:
    return "the host RunQuota socket contains a NUL byte"
  if not path.startsWith("/"):
    return "the host RunQuota socket '" & path & "' is not an absolute path"
  if path.len > UnixSocketPathMaxBytes:
    return "the host RunQuota socket '" & path & "' is " & $path.len &
      " bytes, longer than a Unix socket path can be (" &
      $UnixSocketPathMaxBytes & ")"
  if path == endpoint:
    return ""
  let dir = rendezvousDir(endpoint)
  let prefix = dir & "/" & RunQuotaClassSocketPrefix
  if dir.len == 0 or not path.startsWith(prefix) or
      not path.endsWith(RunQuotaClassSocketSuffix) or
      path.len <= prefix.len + RunQuotaClassSocketSuffix.len:
    return "the host RunQuota socket '" & path & "' is neither the daemon's " &
      "endpoint '" & endpoint & "' nor a class socket beside it ('" & prefix &
      "<class>" & RunQuotaClassSocketSuffix & "')"
  let className = path[prefix.len ..< path.len - RunQuotaClassSocketSuffix.len]
  let classProblem = runquotaClassProblem(className)
  if classProblem.len > 0:
    return "the host RunQuota socket '" & path & "' names class '" &
      className & "': " & classProblem
  ""

proc runquotaClassOfSocket*(path, endpoint: string): string =
  ## The class a host socket admitted by ``runquotaHostSocketProblem``
  ## names, or "" for the endpoint itself.
  if path == endpoint: return ""
  let prefix = rendezvousDir(endpoint) & "/" & RunQuotaClassSocketPrefix
  if path.startsWith(prefix) and path.endsWith(RunQuotaClassSocketSuffix) and
      path.len > prefix.len + RunQuotaClassSocketSuffix.len:
    path[prefix.len ..< path.len - RunQuotaClassSocketSuffix.len]
  else: ""

# ---------------------------------------------------------------------------
# Trusting the rendezvous directory. The text rule above confines a host
# socket to the rendezvous directory, which is only a confinement if nobody
# but the RunQuota daemon can put entries there. RunQuota itself checks this
# on every daemon start and client attach rather than assuming it, and gosti
# follows the same rule before it points a forwarder at a socket a caller
# named: the directory, looked at with ``lstat`` (a symlinked directory is
# not followed), must be a directory owned by root or by the account RunQuota
# would expect to own it, and must not be group- or world-writable; and the
# socket's own path, if something is there, must be a socket, not a symlink
# planted to redirect the forwarder.
# ---------------------------------------------------------------------------

const RunQuotaDaemonAccount* = "runquota"
  ## The account a provisioned host's daemon runs as.

proc runquotaTrustedOwners*(): seq[int64] =
  ## The uids a rendezvous directory may be owned by: root; RunQuota's own
  ## resolution of the daemon's account (``RUNQUOTA_ENDPOINT_OWNER_UID``
  ## when set, the ``runquota`` account when the host has one); and this
  ## process's effective uid, which is the owner under RunQuota's private
  ## (single-user) scope.
  result = @[0'i64]
  when defined(posix):
    let euid = int64(geteuid())
    if euid notin result: result.add(euid)
    let configured = getEnv("RUNQUOTA_ENDPOINT_OWNER_UID")
    if configured.len > 0:
      try:
        let uid = int64(parseBiggestInt(configured))
        if uid >= 0 and uid notin result: result.add(uid)
      except ValueError:
        discard
    let pw = getpwnam(RunQuotaDaemonAccount.cstring)
    if pw != nil and int64(pw.pw_uid) notin result:
      result.add(int64(pw.pw_uid))

proc rendezvousDirProblem*(dir: string; isDir, isLink: bool; mode: int;
                           ownerUid: int64;
                           trustedOwners: openArray[int64]): string =
  ## The judgement on an inspected rendezvous directory, apart from the
  ## inspection so it can be tested for owners no test can create. Ownership
  ## is judged before mode, as RunQuota does, so a foreign directory is
  ## reported for its owner even when its mode is also wrong.
  if isLink:
    return "the RunQuota rendezvous directory '" & dir & "' is a symlink"
  if not isDir:
    return "the RunQuota rendezvous '" & dir & "' is not a directory"
  if ownerUid notin trustedOwners:
    return "the RunQuota rendezvous directory '" & dir & "' is owned by uid " &
      $ownerUid & ", not by root or the RunQuota daemon's account " &
      $trustedOwners & "; whoever owns it controls what its sockets are"
  if (mode and 0o022) != 0:
    return "the RunQuota rendezvous directory '" & dir & "' has mode " &
      toOct(mode and 0o7777, 4) & ": it is group- or world-writable, so " &
      "another user can put anything at a socket's path"
  ""

proc runquotaHostSocketTrustProblem*(path: string): string =
  ## Why the host socket ``path`` (already admitted by
  ## ``runquotaHostSocketProblem``) cannot be trusted, or "". Reads the
  ## filesystem: see the section comment above.
  when defined(posix):
    let dir = rendezvousDir(path)
    var st: Stat
    if dir.len == 0 or lstat(dir.cstring, st) != 0:
      return "the RunQuota rendezvous directory '" & dir &
        "' cannot be inspected (errno " & $errno & ")"
    let dirProblem = rendezvousDirProblem(dir, S_ISDIR(st.st_mode),
      S_ISLNK(st.st_mode), int(st.st_mode), int64(st.st_uid),
      runquotaTrustedOwners())
    if dirProblem.len > 0:
      return dirProblem
    if lstat(path.cstring, st) != 0:
      if errno == ENOENT:
        # Nothing there yet: the forwarder's connect fails, as any RunQuota
        # client's would, and nobody else can create it in this directory.
        return ""
      return "the host RunQuota socket '" & path &
        "' cannot be inspected (errno " & $errno & ")"
    if S_ISLNK(st.st_mode):
      return "the host RunQuota socket '" & path & "' is a symlink"
    if not S_ISSOCK(st.st_mode):
      return "the host RunQuota socket '" & path & "' is not a socket"
    ""
  else:
    "sharing the host RunQuota daemon needs a POSIX host"

proc runquotaHostSocketMissing*(path: string): bool =
  ## Whether nothing at all is at ``path`` (``lstat`` reports ``ENOENT``).
  ## Any other outcome, including an unreadable path, is not "missing":
  ## ``runquotaHostSocketTrustProblem`` judges those.
  when defined(posix):
    var st: Stat
    lstat(path.cstring, st) != 0 and errno == ENOENT
  else:
    false
