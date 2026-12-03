# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0

import std/[os, strutils, tables, tempfiles, unittest]
import gosti/cli
import gosti/backends/incus

suite "CLI Incus lifecycle":
  test "Incus profiles retain administrator order and reject other routes":
    let opts = parseCliOpts(@[
      "run", "--ephemeral", "--backend", "incus",
      "--incus-profile", "default", "--incus-profile", "ci-store",
      "--baseline", "runner-profiles", "--", "true",
    ])
    check opts.incusProfiles == @["default", "ci-store"]
    let defaults = parseCliOpts(@[
      "run", "--ephemeral", "--backend", "incus", "--baseline", "plain",
    ])
    check defaults.incusProfiles.len == 0
    for invalid in [
      @["run", "--backend", "incus", "--incus-profile", "ci-store"],
      @["run", "--ephemeral", "--backend", "libvirt",
        "--incus-profile", "ci-store"],
      @["run", "--ephemeral", "--backend", "auto",
        "--incus-profile", "ci-store"],
      @["provision", "--backend", "incus", "--incus-profile", "ci-store"],
      @["run", "--ephemeral", "--backend", "incus", "--incus-profile"],
      @["run", "--ephemeral", "--backend", "incus", "--incus-profile", ""],
    ]:
      expect ValueError:
        discard parseCliOpts(invalid)

  test "the reprobuild guest path is a POSIX path on every host":
    # It names a directory inside a Linux container, so a Windows host must
    # not rewrite it with its own separators (CI on self-hosted-windows-x64
    # once saw path=\\srv\\repro-store reach `incus config device add`).
    # The host-side store path is a path on the host gosti runs on, and keeps
    # that host's semantics (checkedAbsoluteDir).
    check checkedGuestAbsoluteDir("g", "/srv//repro-store/") == "/srv/repro-store"
    check checkedGuestAbsoluteDir("g", "/") == "/"
    for bad in ["", "srv", "/srv/../etc", "C:\\srv", "/srv\\x", "/srv\0"]:
      expect ValueError:
        discard checkedGuestAbsoluteDir("g", bad)

  test "nested capability flags parse only for ephemeral Incus runs":
    let both = parseCliOpts(@[
      "run", "--ephemeral", "--backend", "incus",
      "--incus-security-nesting", "--incus-nested-kvm",
      "--baseline", "runner-1", "--", "true",
    ])
    check both.incusSecurityNesting
    check both.incusNestedKvm

    let kvmOnly = parseCliOpts(@[
      "run", "--ephemeral", "--backend", "incus",
      "--incus-nested-kvm", "--baseline", "runner-2", "--", "true",
    ])
    check not kvmOnly.incusSecurityNesting
    check kvmOnly.incusNestedKvm

    for invalid in [
      @["run", "--backend", "incus", "--incus-nested-kvm"],
      @["run", "--ephemeral", "--backend", "libvirt",
        "--incus-nested-kvm"],
      @["provision", "--backend", "incus", "--incus-security-nesting"],
      @["run", "--ephemeral", "--backend", "auto",
        "--incus-security-nesting"],
    ]:
      expect ValueError:
        discard parseCliOpts(invalid)

  test "shared-store flags parse only for ephemeral Incus runs":
    let o = parseCliOpts(@[
      "run", "--ephemeral", "--backend", "incus",
      "--incus-share-host-nix-store",
      "--incus-reprobuild-store", "/var/lib/reprobuild//shared-store/",
      "--incus-reprobuild-store-guest-path", "/srv/repro-store",
      "--baseline", "runner-store", "--", "true",
    ])
    check o.incusShareHostNixStore
    # Normalized, so the serve allowlist and the device argv see one spelling.
    # (with the host's own separators: it is a path on the host gosti runs on)
    check o.incusReprobuildStore == "/var/lib/reprobuild/shared-store".normalizedPath
    check o.incusReprobuildStoreGuestPath == "/srv/repro-store"
    let none = parseCliOpts(@["run", "--ephemeral", "--backend", "incus",
                              "--baseline", "plain", "--", "true"])
    check not none.incusShareHostNixStore
    check none.incusReprobuildStore.len == 0

    for invalid in [
      @["run", "--backend", "incus", "--incus-share-host-nix-store"],
      @["run", "--ephemeral", "--backend", "libvirt",
        "--incus-share-host-nix-store"],
      @["provision", "--backend", "incus", "--incus-reprobuild-store",
        "/var/lib/reprobuild/shared-store"],
      @["run", "--ephemeral", "--backend", "incus",
        "--incus-reprobuild-store", "relative/store"],
      @["run", "--ephemeral", "--backend", "incus",
        "--incus-reprobuild-store", "/var/lib/../etc"],
      @["run", "--ephemeral", "--backend", "incus",
        "--incus-reprobuild-store"],
      @["run", "--ephemeral", "--backend", "incus",
        "--incus-reprobuild-store-guest-path", "/srv/repro-store"],
      @["run", "--ephemeral", "--backend", "incus",
        "--incus-reprobuild-store", "/var/lib/reprobuild/shared-store",
        "--incus-reprobuild-store-guest-path", "srv"],
    ]:
      expect ValueError:
        discard parseCliOpts(invalid)

  test "--cpus/--memory-mb map to Incus resource limits":
    let opts = parseCliOpts(@[
      "run", "--ephemeral", "--backend", "incus",
      "--cpus", "6", "--memory-mb", "16384",
      "--baseline", "runner-limits", "--", "true",
    ])
    let limits = incusEphemeralLimits(opts.cpus, opts.memoryMB)
    check limits.len == 2
    check limits["limits.cpu"] == "6"
    check limits["limits.memory"] == "16384MiB"

    let gb = parseCliOpts(@[
      "run", "--ephemeral", "--backend", "incus",
      "--memory-gb", "8", "--baseline", "runner-gb", "--", "true",
    ])
    let gbLimits = incusEphemeralLimits(gb.cpus, gb.memoryMB)
    check gbLimits.len == 1
    check gbLimits["limits.memory"] == "8192MiB"

    let bare = parseCliOpts(@[
      "run", "--ephemeral", "--backend", "incus",
      "--baseline", "runner-bare", "--", "true",
    ])
    check incusEphemeralLimits(bare.cpus, bare.memoryMB).len == 0

  test "--incus-cpu-idle/--incus-memory-low-mb map to cgroup2 raw.lxc lines":
    let opts = parseCliOpts(@[
      "run", "--ephemeral", "--backend", "incus",
      "--cpus", "6", "--memory-mb", "24576",
      "--incus-cpu-idle", "--incus-memory-low-mb", "12288",
      "--baseline", "runner-prio", "--", "true",
    ])
    check opts.incusCpuIdle
    check opts.incusMemoryLowMB == 12288
    let limits = incusEphemeralLimits(opts.cpus, opts.memoryMB,
                                      opts.incusCpuIdle, opts.incusMemoryLowMB)
    check limits.len == 3
    check limits["raw.lxc"] ==
      "lxc.cgroup2.cpu.idle = 1\nlxc.cgroup2.memory.low = 12884901888"
    # Each alone renders only its own line; neither ⇒ no raw.lxc key at all.
    check incusEphemeralLimits(0, 0, true, 0)["raw.lxc"] ==
      "lxc.cgroup2.cpu.idle = 1"
    check incusEphemeralLimits(0, 0, false, 64)["raw.lxc"] ==
      "lxc.cgroup2.memory.low = 67108864"
    check not incusEphemeralLimits(6, 24576).hasKey("raw.lxc")

  test "--incus-cpu-idle/--incus-memory-low-mb are refused where they cannot apply":
    for invalid in [
      @["provision", "--backend", "incus", "--incus-cpu-idle",
        "--baseline", "b"],
      @["run", "--ephemeral", "--backend", "libvirt", "--incus-cpu-idle",
        "--baseline", "b", "--", "true"],
      @["run", "--ephemeral", "--backend", "incus", "--incus-vm",
        "--incus-memory-low-mb", "1024", "--baseline", "b", "--", "true"],
      @["run", "--ephemeral", "--backend", "incus", "--memory-mb", "1024",
        "--incus-memory-low-mb", "2048", "--baseline", "b", "--", "true"],
      @["run", "--ephemeral", "--backend", "incus",
        "--incus-memory-low-mb", "-1", "--baseline", "b", "--", "true"],
    ]:
      expect ValueError:
        discard parseCliOpts(invalid)

  test "CLI applies --cpus/--memory-mb as limits before the container starts":
    when defined(linux):
      let work = createTempDir("gosti-cli-incus-limits", "")
      defer: removeDir(work)
      let logPath = work / "incus.log"
      let fakeIncus = work / "incus"
      writeFile(fakeIncus,
        "#!/bin/sh\n" &
        "printf '%s\\n' \"$*\" >> '" & logPath & "'\n" &
        "case \"$*\" in\n" &
        "  'info runner-lim') exit 1 ;;\n" &
        "esac\n")
      setFilePermissions(fakeIncus, {fpUserRead, fpUserWrite, fpUserExec})

      let previous = getEnv("GOSTI_INCUS_CMD")
      putEnv("GOSTI_INCUS_CMD", fakeIncus)
      defer: putEnv("GOSTI_INCUS_CMD", previous)

      check runCli(@[
        "run", "--ephemeral", "--backend", "incus",
        "--baseline", "runner-lim", "--base-image", "runner-base",
        "--incus-security-nesting", "--cpus", "6", "--memory-mb", "16384",
        "--keep",
      ]) == 0
      let lines = readFile(logPath).splitLines()
      let startPos = lines.find("start runner-lim")
      check "init runner-base runner-lim" in lines
      check startPos >= 0
      check lines.find("config set runner-lim limits.cpu 6") in 0 ..< startPos
      check lines.find("config set runner-lim limits.memory 16384MiB") in
        0 ..< startPos
    else:
      skip()

  test "privileged Incus CLI path keeps the configured container running":
    when defined(linux):
      let work = createTempDir("gosti-cli-incus-capability", "")
      defer: removeDir(work)
      let logPath = work / "incus.log"
      let fakeIncus = work / "incus"
      writeFile(fakeIncus,
        "#!/bin/sh\n" &
        "printf '%s\\n' \"$*\" >> '" & logPath & "'\n" &
        "case \"$*\" in\n" &
        "  'info runner-cap') exit 1 ;;\n" &
        "  'exec runner-cap -- stat -c %a /dev/kvm') printf '666\\n' ;;\n" &
        "esac\n")
      setFilePermissions(fakeIncus, {fpUserRead, fpUserWrite, fpUserExec})

      let previous = getEnv("GOSTI_INCUS_CMD")
      putEnv("GOSTI_INCUS_CMD", fakeIncus)
      defer: putEnv("GOSTI_INCUS_CMD", previous)

      check runCli(@[
        "run", "--ephemeral", "--backend", "incus",
        "--baseline", "runner-cap", "--base-image", "runner-base",
        "--incus-security-nesting", "--incus-nested-kvm", "--keep",
      ]) == 0
      let lines = readFile(logPath).splitLines()
      check "init runner-base runner-cap" in lines
      check "launch runner-base runner-cap" notin lines
      check "start runner-cap" in lines
      check "exec runner-cap -- chmod 0666 /dev/kvm" in lines
      check "exec runner-cap -- stat -c %a /dev/kvm" in lines
      check "exec runner-cap -- sh -c exec 3<>/dev/kvm" in lines
      check "delete --force runner-cap" notin lines
    else:
      skip()

  test "ephemeral-destroy delegates only the named container to Incus":
    when defined(linux):
      let work = createTempDir("gosti-cli-incus", "")
      defer: removeDir(work)
      let logPath = work / "incus.log"
      let fakeIncus = work / "incus"
      # Stateful: ephemeral-destroy now re-lists to PROVE the container is
      # gone (see t_ephemeral_inventory), so the fake must model existence.
      let rowsPath = work / "rows"
      writeFile(rowsPath, "reproos-only-this,RUNNING\nreproos-other,RUNNING\n")
      writeFile(fakeIncus,
        "#!/bin/sh\n" &
        "printf '%s\\n' \"$*\" >> '" & logPath & "'\n" &
        "case \"$1\" in\n" &
        "  list) cat '" & rowsPath & "' ;;\n" &
        "  delete) grep -v \"^$3,\" '" & rowsPath & "' > '" & rowsPath &
          ".t'; mv '" & rowsPath & ".t' '" & rowsPath & "' ;;\n" &
        "esac\n")
      setFilePermissions(fakeIncus, {fpUserRead, fpUserWrite, fpUserExec})

      let previous = getEnv("GOSTI_INCUS_CMD")
      putEnv("GOSTI_INCUS_CMD", fakeIncus)
      defer: putEnv("GOSTI_INCUS_CMD", previous)

      check runCli(@[
        "ephemeral-destroy",
        "--backend", "incus",
        "--baseline", "reproos-only-this",
      ]) == 0
      var deletes: seq[string]
      for l in readFile(logPath).splitLines():
        if l.startsWith("delete"): deletes.add(l)
      check deletes == @["delete --force reproos-only-this"]
      check readFile(rowsPath) == "reproos-other,RUNNING\n"
    else:
      skip()

  test "instance operations use typed Incus backend methods":
    when defined(linux):
      let work = createTempDir("gosti-cli-incus-instance", "")
      defer: removeDir(work)
      let logPath = work / "incus.log"
      let statePath = work / "state"
      let fakeIncus = work / "incus"
      let sourcePath = work / "source.txt"
      let pulledPath = work / "pulled.txt"
      writeFile(statePath, "STOPPED\n")
      writeFile(sourcePath, "payload\n")
      writeFile(fakeIncus,
        "#!/bin/sh\n" &
        "printf '%s\\n' \"$*\" >> '" & logPath & "'\n" &
        "case \"$*\" in\n" &
        "  'list reproos-instance --format csv -c s') cat '" & statePath & "' ;;\n" &
        "  'start reproos-instance') printf 'RUNNING\\n' > '" & statePath & "' ;;\n" &
        "  'stop --force reproos-instance') printf 'STOPPED\\n' > '" & statePath & "' ;;\n" &
        "  'exec reproos-instance -- /bin/echo contract') printf 'contract\\n' ;;\n" &
        "esac\n")
      setFilePermissions(fakeIncus, {fpUserRead, fpUserWrite, fpUserExec})

      let previous = getEnv("GOSTI_INCUS_CMD")
      putEnv("GOSTI_INCUS_CMD", fakeIncus)
      defer: putEnv("GOSTI_INCUS_CMD", previous)

      check runCli(@["instance", "start", "--backend", "incus",
                     "reproos-instance"]) == 0
      check runCli(@["instance", "wait", "--backend", "incus",
                     "reproos-instance"]) == 0
      check runCli(@["instance", "exec", "--backend", "incus",
                     "reproos-instance", "--", "/bin/echo", "contract"]) == 0
      check runCli(@["instance", "copy-to", "--backend", "incus",
                     "reproos-instance", sourcePath, "/tmp/source.txt"]) == 0
      check runCli(@["instance", "copy-from", "--backend", "incus",
                     "reproos-instance", "/tmp/result.txt", pulledPath]) == 0
      check runCli(@["instance", "stop", "--backend", "incus",
                     "reproos-instance"]) == 0

      let lines = readFile(logPath).splitLines()
      for expected in [
        "start reproos-instance",
        "exec reproos-instance -- true",
        "exec reproos-instance -- /bin/echo contract",
        "file push " & sourcePath & " reproos-instance/tmp/source.txt",
        "file pull -r reproos-instance/tmp/result.txt " & pulledPath,
        "stop --force reproos-instance",
      ]:
        check expected in lines
    else:
      skip()
