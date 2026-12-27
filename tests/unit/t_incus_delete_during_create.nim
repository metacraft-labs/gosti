# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
## t_incus_delete_during_create — TF1 of the Terraform-lane fix
## (reprobuild-pm Sovereign-CI-Fleet F14, milestone TF1).
##
## THE DEFECT (measured on high-mem-server, 2026-11-06). Central GARM gives a
## runner create a 20 minute deadline. On a host at load 180-260 the create
## (`gosti run --ephemeral`, i.e. `incus init` of the lane image) can outlive
## it. GARM then marks the instance `error` and calls DeleteInstance, which
## reaches `ephemeral-destroy`. incusd refuses to delete an instance whose
## create operation is still running:
##
##   Error: Failed deleting instance garm-x in project "default": Failed to
##   create instance delete operation: Instance is busy running a "create"
##   operation
##
## `destroyContainerVerified` retries that for its whole budget (240 s), fails,
## and GARM keeps the row in `error`/`deleting`, where it counts against the
## scale set's maximum. 878 of 1845 lane DeleteInstance calls failed this way
## on 2026-11-06. Retrying cannot win: the create operation is the blocker, and
## it does not end because we waited 240 s.
##
## THE CONTRACT THIS GATES, independent of how the fix works (wait for the
## operation, or cancel it): when the delete is refused because a create
## operation is in flight, the verified teardown must end with the container
## gone, within its own budget, instead of reporting a failure.
##
## MOCK JUSTIFICATION (required by the workspace test policy). `incus` is a
## small stateful shell script on the backend's own command seam
## (`VMH_INCUS_CMD`), the pattern of t_ephemeral_inventory.nim. Needed because
## the condition (a create operation that outlives a 20 minute deadline on a
## saturated host) cannot be produced on demand on a real host. The fake models
## what matters: a delete is refused while `<work>/op` exists; `operation
## list` shows it; `operation wait <id>` returns when it has finished and
## `operation delete <id>` cancels it — either way it is gone afterwards. The
## sleeper is injected, so no real time passes. Everything above `incus` is the
## real code.

import std/[os, strutils, tempfiles, unittest]
import vm_harness/ephemeral_inventory
import vm_harness/backends/incus

const OpId = "7b1c2d3e-0000-4000-8000-0123456789ab"
const BusyMsg = "Error: Failed deleting instance \"garm-x\" in project " &
  "\"default\": Failed to create instance delete operation: Instance is busy " &
  "running a \"create\" operation"

proc writeExe(path, body: string) =
  writeFile(path, body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc fakeIncus(work: string; createOpEndsAfterWaits = 0): string =
  ## `<work>/containers` holds `name,STATE`. `<work>/op` exists while the
  ## container's create operation is in flight.
  let exe = work / "incus"
  writeExe(exe, "#!/bin/sh\n" &
    "W='" & work & "'\n" &
    "echo \"$*\" >> \"$W/log\"\n" &
    "case \"$1\" in\n" &
    "  list)\n" &
    "    if [ \"$2\" = '--format' ]; then t=''; else t=$2; fi\n" &
    "    for a in \"$@\"; do col=$a; done\n" &
    "    if [ -n \"$t\" ]; then rows=$(grep \"^$t,\" \"$W/containers\"); " &
    "else rows=$(cat \"$W/containers\"); fi\n" &
    "    case \"$col\" in\n" &
    "      s) printf '%s\\n' \"$rows\" | cut -d, -f2 ;;\n" &
    "      n) printf '%s\\n' \"$rows\" | cut -d, -f1 ;;\n" &
    "      *) printf '%s\\n' \"$rows\" ;;\n" &
    "    esac\n" &
    "    exit 0 ;;\n" &
    "  stop)\n" &
    "    t=$2; [ \"$t\" = '--force' ] && t=$3\n" &
    "    sed \"s/^$t,.*/$t,STOPPED/\" \"$W/containers\" > \"$W/c.tmp\"\n" &
    "    mv \"$W/c.tmp\" \"$W/containers\"; exit 0 ;;\n" &
    "  operation)\n" &
    "    case \"$2\" in\n" &
    "      list) [ -e \"$W/op\" ] && echo '" & OpId &
    ",task,Creating instance,RUNNING,NO,2026/11/06 07:24 EET'; exit 0 ;;\n" &
    "      show) [ -e \"$W/op\" ] && printf 'id: %s\\nresources:\\n  instances:\\n    - /1.0/instances/%s\\nmay_cancel: false\\n' \"$3\" \"$(cat \"$W/op\")\"; exit 0 ;;\n" &
    "      delete) echo 'Error: This operation can'\\''t be cancelled' >&2; exit 1 ;;\n" &
    "    esac; exit 0 ;;\n" &
    "  query)\n" &
    "    rm -f \"$W/op\"; echo 'Error: not found' >&2; exit 1 ;;\n" &
    "  delete)\n" &
    "    t=$2; [ \"$t\" = '--force' ] && t=$3\n" &
    "    if [ -e \"$W/op\" ] || [ \"$(cat \"$W/refuse\" 2>/dev/null)\" = \"$t\" ]; then\n" &
    "      echo 'Error: Failed deleting instance \"'$t'\" in project \"default\": " &
    "Failed to create instance delete operation: Instance is busy running a " &
    "\"create\" operation' >&2\n" &
    "      exit 1\n" &
    "    fi\n" &
    "    grep -v \"^$t,\" \"$W/containers\" > \"$W/c.tmp\"; " &
    "mv \"$W/c.tmp\" \"$W/containers\"; exit 0 ;;\n" &
    "esac\n" &
    "exit 0\n")
  exe

suite "incus teardown while the create operation is still running (TF1)":
  test "the incusd refusal is recognised as an in-flight create":
    check isTransientIncusDeleteError(BusyMsg)

  test "a delete refused by an in-flight create ends with the container gone":
    let work = createTempDir("vmh-delete-during-create", "")
    defer: removeDir(work)
    writeFile(work / "containers", "garm-x,RUNNING\ngarm-other,RUNNING\n")
    writeFile(work / "op", "garm-x")
    var slept = 0
    let ib = IncusBackend(newIncusBackend(@[fakeIncus(work)]))
    # RED today: the loop retries `delete` until the (virtual) 240 s budget
    # is spent and RAISES, leaving the row for GARM to fail on again.
    ib.destroyContainerVerified("garm-x", budgetSec = 240,
      sleeper = proc (ms: int) = slept += ms)
    check readFile(work / "containers") == "garm-other,RUNNING\n"
    check slept <= 240_000

  test "an unrelated container's operation is not touched":
    let work = createTempDir("vmh-delete-during-create-other", "")
    defer: removeDir(work)
    writeFile(work / "containers", "garm-x,STOPPED\n")
    # no op: a plain delete works and no `operation` verb is needed
    let ib = IncusBackend(newIncusBackend(@[fakeIncus(work)]))
    ib.destroyContainerVerified("garm-x", budgetSec = 240,
      sleeper = proc (ms: int) = discard)
    check readFile(work / "containers") == ""
    check "operation" notin readFile(work / "log")

  test "another instance's create operation (name prefix) is not waited on":
    let work = createTempDir("vmh-delete-during-create-prefix", "")
    defer: removeDir(work)
    writeFile(work / "containers", "garm-ab,RUNNING\ngarm-abc,RUNNING\n")
    writeFile(work / "op", "garm-abc")      # the running create is garm-abc's
    writeFile(work / "refuse", "garm-ab")   # garm-ab is refused as busy
    let ib = IncusBackend(newIncusBackend(@[fakeIncus(work)]))
    expect CatchableError:
      ib.destroyContainerVerified("garm-ab", budgetSec = 5,
        sleeper = proc (ms: int) = discard)
    check "query" notin readFile(work / "log")
