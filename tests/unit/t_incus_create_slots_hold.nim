# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
## t_incus_create_slots_hold — TF2b of the Terraform-lane fix
## (reprobuild-pm Sovereign-CI-Fleet F14.2).
##
## THE DEFECT (observed on high-mem-server, 2026-11-06). With
## GOSTI_INCUS_CREATE_CONCURRENCY=2, `acquireCreateSlot` waited for a slot for
## the init timeout (600 s) and then let the create run UNTHROTTLED. Under load
## every abandoned wait added one more `incus init` (5 of the same image ran at
## once), and incusd's create operation cannot be cancelled once past the image
## download, so 39 of them piled up inside incusd for up to 4 h.
##
## THE CONTRACT. A create that cannot get a slot in its wait is REFUSED with a
## distinct result, never started. The historical fail-open behaviour stays
## available (`failOpen = true`, the default) for callers that want it.
##
## No mocks: real lock files, as in t_incus_create_tuning.nim.
import std/[os, tempfiles, unittest]
import gosti/backends/incus

suite "create slots hold (TF2b)":
  test "a third create is refused, not started unthrottled":
    let dir = createTempDir("gosti-slots-hold-", "")
    defer: removeDir(dir)
    putEnv("GOSTI_INCUS_CREATE_LOCK_DIR", dir)
    defer: delEnv("GOSTI_INCUS_CREATE_LOCK_DIR")
    let base = "t-slots-hold-" & $getCurrentProcessId()
    let a = acquireCreateSlot(base, 2, 1)
    let b = acquireCreateSlot(base, 2, 1)
    check a >= 0
    check b >= 0
    check acquireCreateSlot(base, 2, 1, failOpen = false) == CreateSlotBusy
    # the legacy behaviour is unchanged for callers that ask for it
    check acquireCreateSlot(base, 2, 1) == -1
    releaseCreateSlot(a)
    let c = acquireCreateSlot(base, 2, 1, failOpen = false)
    check c >= 0
    releaseCreateSlot(b)
    releaseCreateSlot(c)

  test "unlimited concurrency is never refused":
    check acquireCreateSlot("img", 0, 1, failOpen = false) == -1
