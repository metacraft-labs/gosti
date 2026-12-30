# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
## The libvirt ephemeral clone's ``--no-network``, ``--data-iso`` and ``--data-disk-gb``, checked on
## the rendered domain XML and on the CLI parser. Pure functions: no libvirtd,
## no VM, no network, no subprocess.
##
##   * ``noNetwork`` leaves the domain with no ``<interface>`` on the firmware
##     and the direct-kernel path, and is refused with an SSH forward.
##   * ``dataDiskGB`` renders a fresh writable qcow2 disk at ``vdb``.
##   * ``dataIso`` attaches the caller's ISO read-only at ``sdc``, next to the
##     config drive (``sda``) and the NoCloud seed (``sdb``).
##   * ``checkedDataIsoPath`` refuses a path the XML cannot carry as it is,
##     and anything but an existing regular file.
##   * ``parseCliOpts`` accepts both flags only for
##     ``run --ephemeral --backend libvirt``.

import std/[os, strutils, tempfiles, unittest]
import gosti
import gosti/cli

const Overlay = "/storage/libvirt/t.overlay.qcow2"
const Serial = "/tmp/t.serial.log"

proc render(spec: EphemeralCloneSpec): string =
  newLibvirtBackend().buildEphemeralDomainXml(spec, Overlay, Serial)

proc cdromBlock(xml, source: string): string =
  ## The ``<disk>`` element whose source is ``source``.
  let at = xml.find("<source file='" & source & "'/>")
  doAssert at >= 0, "no disk with source " & source
  let start = xml.rfind("<disk ", last = at)
  doAssert start >= 0, "no <disk> before source " & source
  let stop = xml.find("</disk>", at)
  xml[start .. stop + "</disk>".len - 1]

suite "libvirt ephemeral clone: no network":
  test "a firmware-boot clone gets the NAT interface by default":
    # The control: without --no-network the firmware path has a NIC, so the
    # checks below can fail.
    let xml = render(EphemeralCloneSpec(name: "t", goldenImage: "/g.qcow2"))
    check "<interface type='network'>" in xml
    check "<source network='default'/>" in xml

  test "noNetwork leaves a firmware-boot clone with no interface":
    let xml = render(EphemeralCloneSpec(name: "t", goldenImage: "/g.qcow2",
                                        noNetwork: true))
    check "<interface" notin xml
    check "network=" notin xml
    # The rest of the domain is unchanged: disk and serial console stay.
    check ("<source file='" & Overlay & "'/>") in xml
    check ("<source path='" & Serial & "'/>") in xml

  test "noNetwork leaves a direct-kernel clone with no interface":
    let xml = render(EphemeralCloneSpec(name: "t", goldenImage: "/g.qcow2",
                                        kernel: "/k/bzImage", noNetwork: true))
    check "<interface" notin xml

  test "noNetwork is refused together with an SSH forward":
    expect ValueError:
      discard render(EphemeralCloneSpec(name: "t", goldenImage: "/g.qcow2",
                                        noNetwork: true, sshForwardPort: 40022))

suite "libvirt ephemeral clone: data ISO":
  test "the data ISO is a read-only cdrom at sdc":
    let iso = "/srv/kit/data.iso"
    let xml = render(EphemeralCloneSpec(name: "t", goldenImage: "/g.qcow2",
                                        dataIso: iso))
    let blk = cdromBlock(xml, iso)
    check "device='cdrom'" in blk
    check "<target dev='sdc' bus='sata'/>" in blk
    check "<readonly/>" in blk

  test "the data ISO sits beside the config drive and the NoCloud seed":
    let xml = render(EphemeralCloneSpec(name: "t", goldenImage: "/g.qcow2",
                                        configDriveIso: "/p/t.config-drive.iso",
                                        noCloudSeedIso: "/p/t.cidata.iso",
                                        dataIso: "/srv/kit/data.iso"))
    check "<target dev='sda' bus='sata'/>" in cdromBlock(xml, "/p/t.config-drive.iso")
    check "<target dev='sdb' bus='sata'/>" in cdromBlock(xml, "/p/t.cidata.iso")
    check "<target dev='sdc' bus='sata'/>" in cdromBlock(xml, "/srv/kit/data.iso")
    check xml.count("device='cdrom'") == 3

  test "without a data ISO no sdc cdrom is rendered":
    let xml = render(EphemeralCloneSpec(name: "t", goldenImage: "/g.qcow2"))
    check "dev='sdc'" notin xml

suite "libvirt ephemeral clone: writable data disk":
  test "a data disk is a writable virtio disk at vdb, named after the domain":
    let b = newLibvirtBackend()
    let xml = b.buildEphemeralDomainXml(
      EphemeralCloneSpec(name: "t", goldenImage: "/g.qcow2", dataDiskGB: 40),
      Overlay, Serial)
    let path = b.dataDiskPathFor("t")
    check path.endsWith("t.data.qcow2")
    let at = xml.find("<source file='" & path & "'/>")
    check at >= 0
    let blk = xml[xml.rfind("<disk ", last = at) .. xml.find("</disk>", at) + 6]
    check "device='disk'" in blk
    check "type='qcow2'" in blk
    check "<target dev='vdb' bus='virtio'/>" in blk
    check "<readonly/>" notin blk

  test "without a data disk no vdb is rendered":
    check "dev='vdb'" notin render(EphemeralCloneSpec(name: "t", goldenImage: "/g.qcow2"))

suite "libvirt ephemeral clone: the data ISO path":
  let dir = createTempDir("gosti-data-iso-", "")
  let good = dir / "data.iso"
  writeFile(good, "iso")

  test "an existing regular file is accepted as an absolute path":
    check checkedDataIsoPath(good) == good
    let cwd = getCurrentDir()
    setCurrentDir(dir)
    try: check checkedDataIsoPath("data.iso") == good
    finally: setCurrentDir(cwd)

  test "a path the XML cannot carry as it is, is refused":
    # The files EXIST, so only the character check can refuse them.
    for bad in [dir / "a'b.iso", dir / "a\"b.iso", dir / "a<b.iso",
                dir / "a>b.iso", dir / "a&b.iso", dir / "a\nb.iso",
                dir / "a\tb.iso"]:
      writeFile(bad, "iso")
      try:
        discard checkedDataIsoPath(bad)
        check false
      except ValueError as e:
        check "must not contain" in e.msg

  test "a relative path is checked with the current directory it lands in":
    let odd = dir / "o&x"
    createDir(odd)
    writeFile(odd / "data.iso", "iso")
    let cwd = getCurrentDir()
    setCurrentDir(odd)
    try:
      discard checkedDataIsoPath("data.iso")
      check false
    except ValueError as e:
      check "must not contain" in e.msg
    finally:
      setCurrentDir(cwd)

  test "a missing file, a directory and a symbolic link are refused":
    expect ValueError: discard checkedDataIsoPath(dir / "missing.iso")
    expect ValueError: discard checkedDataIsoPath(dir)
    createSymlink(good, dir / "link.iso")
    expect ValueError: discard checkedDataIsoPath(dir / "link.iso")
    expect ValueError: discard checkedDataIsoPath("")

  test "the CLI takes both flags for run --ephemeral --backend libvirt":
    let o = parseCliOpts(@["run", "--backend", "libvirt", "--ephemeral",
                           "--baseline", "t", "--golden-image", "/g.qcow2",
                           "--no-network", "--data-iso", good,
                           "--data-disk-gb", "40"])
    check o.noNetwork
    check o.dataIso == good
    check o.dataDiskGB == 40

  test "the CLI refuses both flags anywhere else":
    expect ValueError:
      discard parseCliOpts(@["run", "--backend", "incus", "--ephemeral",
                             "--baseline", "t", "--no-network"])
    expect ValueError:
      discard parseCliOpts(@["run", "--backend", "libvirt", "--baseline", "t",
                             "--data-iso", good])
    expect ValueError:
      discard parseCliOpts(@["boot", "--backend", "libvirt", "--no-network"])
    expect ValueError:
      discard parseCliOpts(@["run", "--backend", "incus", "--ephemeral",
                             "--baseline", "t", "--data-disk-gb", "40"])
    for bad in ["0", "-1", "x", "5000"]:
      expect ValueError:
        discard parseCliOpts(@["run", "--backend", "libvirt", "--ephemeral",
                               "--baseline", "t", "--data-disk-gb", bad])
    expect ValueError:
      discard parseCliOpts(@["run", "--backend", "libvirt", "--ephemeral",
                             "--baseline", "t", "--no-network",
                             "--ssh-forward-port", "40022"])
    expect ValueError:
      discard parseCliOpts(@["run", "--backend", "libvirt", "--ephemeral",
                             "--baseline", "t", "--data-iso", dir / "missing.iso"])

  removeDir(dir)
