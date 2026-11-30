#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Metacraft Labs / Schelling Point Labs
# SPDX-License-Identifier: Apache-2.0
# build-runner-image.sh — build the `gosti-linux-runner` Incus image.
#
# The Linux analog of the Windows cloudbase-init golden: a small Debian
# system-container image with
#
#   * cloud-init present + enabled (so Incus's `cloud-init.user-data`
#     config key is consumed on first boot — this is the JIT-injection
#     seam the IM1 IncusBackend drives, proven by the IM2 gate),
#   * the GitHub Actions runner staged under /home/runner/actions-runner
#     (the path GARM's Linux install template treats as the CACHED runner:
#     `RUN_HOME="/home/$RunnerUsername/actions-runner"` — when that dir
#     already exists the bootstrap SKIPS the download+extract and uses the
#     baked-in copy) so the per-job bootstrap launches `run.sh --jitconfig`
#     with no gate-time GitHub download,
#   * an unprivileged `runner` user with passwordless sudo (the runner
#     refuses to run as root),
#   * the runner's .NET runtime deps (libicu/libssl/libkrb5/zlib) — the
#     `debian/12/cloud` base already ships them, so no apt is needed,
#   * `fuse3`, which ships the SETUID `/usr/bin/fusermount3` an unprivileged
#     process needs before libfuse can mount anything (see step 3b), PLUS a
#     boot-time `/run/wrappers/bin/fusermount3` symlink to it (step 3c) so
#     libfuse's absolute-path probe resolves and a Nix dev shell's own
#     non-setuid `fusermount3` cannot shadow it on PATH.
#
# Base image: a Debian *cloud* variant (has cloud-init). The default base
# alias is `im2-debian-cloud` (pulled during IM0/IM2 prep); if it is absent
# the script copies `images:debian/12/cloud` into it (needs host network —
# available; the CONTAINERS have no external network on this host because
# nixos-fw does not trust incusbr0, which is why the runner tarball is
# downloaded on the HOST and STREAMED in (cat|incus exec tar) rather than
# curled in-guest. It is streamed, NOT `incus file push`ed, because on this
# host `incus file push` corrupts large tarballs (blocker A).
#
# Reproducible + idempotent: safe to re-run. Uses ONLY a throwaway build
# container derived from the target alias (`gosti-bld-<alias>`, see
# GOSTI_BUILD_CONTAINER below) + that output alias — never touches unrelated host
# containers/images, and never collides with a concurrent build of a different
# alias.
#
# Usage:
#   ./build-runner-image.sh
#   GOSTI_INCUS_CMD="sudo -n incus" ./build-runner-image.sh
#   GOSTI_RUNNER_VERSION=2.337.0 ./build-runner-image.sh
#   GOSTI_RUNNER_VERSION=latest ./build-runner-image.sh   # resolve at build time
#   GOSTI_RUNNER_TARBALL=/path/to/actions-runner-linux-x64-X.tar.gz ./build-runner-image.sh
#   # FU3 (HR-BAKE): the prod nested-capability image (`incus-nested` class) —
#   # bake BOTH docker (HR1) + qemu/kvm (HR2) under a SIDE alias:
#   GOSTI_RUNNER_DOCKER=1 GOSTI_RUNNER_KVM=1 \
#     GOSTI_RUNNER_ALIAS=gosti-linux-runner-nested ./build-runner-image.sh
#
# Env:
#   GOSTI_INCUS_CMD       incus invocation        (default: incus)
#   GOSTI_RUNNER_ALIAS    output image alias       (default: gosti-linux-runner)
#   GOSTI_BUILD_CONTAINER throwaway build container (default: gosti-bld-<alias w/o
#                       name; MUST be unique per   the leading `gosti-`>, so a
#                       concurrent alias           per-alias build never clashes)
#   GOSTI_CLOUD_BASE      local cloud base alias   (default: im2-debian-cloud)
#   GOSTI_CLOUD_REMOTE    remote to copy if base
#                       absent                   (default: images:debian/12/cloud)
#   GOSTI_CLOUD_MAX_AGE_DAYS  refresh the cached cloud base once it is older than
#                       this many days, so its apt index does not go stale past a
#                       Debian point release (0 = never refresh) (default: 7)
#   GOSTI_RUNNER_VERSION  actions runner version   (default: 2.337.0; `latest`
#                       resolves the newest non-prerelease at build time)
#   GOSTI_RUNNER_SHA256   expected sha256 of the    (default: unchecked)
#                       runner tarball
#   GOSTI_RUNNER_STALENESS_CHECK  warn when the pin (default: 1; set =0 to skip,
#                       is >=2 minor releases     e.g. for offline builds)
#                       behind upstream latest
#   GOSTI_RUNNER_TARBALL  pre-downloaded tarball    (default: download to /tmp)
#   GOSTI_RUNNER_CACHE    in-image runner dir       (default: /home/<user>/actions-runner)
#   GOSTI_RUNNER_DOCKER   bake nested Docker (HR1)  (default: off; set =1)
#   GOSTI_RUNNER_KVM      bake nested KVM (HR2)     (default: off; set =1)
#   GOSTI_RUNNER_RECIPE_REVISION
#                       image recipe revision property (default: linux-x64-runner-v3)
#   GOSTI_RUNNER_REPRO    bake the `repro` CLI      (default: off; set =1 only
#                                                 under REPRO BAKE's conditions)
#   GOSTI_REPRO_PIN       reprobuild rev to build   (default: pins/reprobuild.json
#                       repro-portable from       at the metacraft-github-actions
#                                                 rev nixos-modules/flake.lock locks)
#   GOSTI_REPRO_BUNDLE    pre-built repro-portable  (default: nix-built on host
#                       self-extractor on host    from the pin)
#   GOSTI_NIXOS_MODULES_LOCK  nixos-modules         (default: ../../../nixos-modules
#                       flake.lock whose          /flake.lock relative to script)
#                       metacraft-github-actions
#                       node selects the pin
#
# REPRO BAKE (HR-REPRO): OFF BY DEFAULT. When enabled, the ephemeral Linux
# runner ships the pinned `repro` CLI pre-installed on PATH so CI jobs get it
# for free and reprobuild's idempotent `setup-reprobuild` action no-ops.
#
# Why it is off: every `repro-portable` up to and including the one 0.2.18
# shipped is broken on a host without /nix, in ways `repro --version` and
# `repro hooks protocol` cannot see. Its nix-user-chroot mirrored only a fixed
# list of host directories (no /bin, so every `/bin/sh` repro spawns fails with
# ENOENT and the managed git hooks break), started repro in `/` instead of the
# caller's directory, and emptied PATH. infra #2421 took repro off the
# gosti-linux-runner image for exactly that. Re-enable (GOSTI_RUNNER_REPRO=1)
# ONLY with a `repro-portable` built from a reprobuild revision whose
# `checks.x86_64-linux.repro-portable-host-root` passes -- that check runs the
# bundle on a host root without /nix and requires `/bin/sh`, the caller's cwd
# and a real `hooks ensure` + `git checkout` round trip, against the stock
# bundle as its negative control. A revision without that check does not carry
# the fix. Confirm the baked image afterwards with infra's
# `runner-image-repro-probe`. `repro` is distributed to
# NON-nix hosts (this Debian image has no /nix/store) as `repro-portable` — a
# ~234 MB self-extracting `toArx` bundle that, on FIRST run, extracts its whole
# nix closure (~364 MB) under $HOME/.cache and re-exposes it at /nix/store via
# nix-user-chroot (needs unprivileged user namespaces). A cold first run costs
# ~50 s of extraction; a warm run (extracted `dat` already present) is ~4 s and
# does NOT re-extract. Because these runners are EPHEMERAL (fresh image clone
# per job) we must NEVER pay that ~50 s per job, so this script PRE-WARMS the
# extraction AT BAKE TIME as the runner user: the extracted closure lands in
# /home/<user>/.cache/tmpx-<hash> and is baked into the published image, so
# every per-job first run hits the warm cache. The pin is the organisation's
# pins/reprobuild.json, at the metacraft-github-actions rev nixos-modules/
# flake.lock locks, so the runner image and the nix hosts install
# byte-identical `repro` from ONE source of truth.
#
# IM4 note: the cache path MUST match GARM's Linux install template, which
# looks for a cached runner at exactly `/home/<RunnerUsername>/actions-runner`
# (RunnerUsername defaults to `runner`). Staging elsewhere (the old
# /opt/actions-runner) made the template's `[ ! -d "$RUN_HOME" ]` test true, so
# GARM re-downloaded + re-extracted the ~200 MB runner into /home/runner every
# job. Baking it at the expected path lets the bootstrap take the cached branch.
set -euo pipefail

INCUS=(${GOSTI_INCUS_CMD:-incus})
ALIAS="${GOSTI_RUNNER_ALIAS:-gosti-linux-runner}"
CLOUD_BASE="${GOSTI_CLOUD_BASE:-im2-debian-cloud}"
CLOUD_REMOTE="${GOSTI_CLOUD_REMOTE:-images:debian/12/cloud}"
# RUNNER VERSION PIN. GitHub stops dispatching jobs to runner releases it has
# deprecated: the listener connects, prints "Listening for Jobs", then exits
# with "Runner version vX is deprecated and cannot receive messages". Because
# GARM takes the CACHED runner baked here (and runners are configured without
# self-update), a stale pin yields an image whose every runner dies right
# after registering. In practice a release is deprecated roughly a month after
# it falls two minor releases behind latest, so keep this default current, pass
# an explicit GOSTI_RUNNER_VERSION from the caller, or use `latest`.
RUNNER_VERSION_DEFAULT="2.337.0"
RUNNER_VERSION="${GOSTI_RUNNER_VERSION:-${RUNNER_VERSION_DEFAULT}}"
RUNNER_SHA256="${GOSTI_RUNNER_SHA256:-}"
RUNNER_STALENESS_CHECK="${GOSTI_RUNNER_STALENESS_CHECK:-1}"
RUNNER_USER="${GOSTI_RUNNER_USER:-runner}"
# Default to the GARM-expected cached path /home/<user>/actions-runner so the
# per-job bootstrap uses the baked runner instead of re-downloading it.
RUNNER_CACHE="${GOSTI_RUNNER_CACHE:-/home/${RUNNER_USER}/actions-runner}"
# Throwaway build container. DERIVED FROM THE TARGET ALIAS so that two
# invocations of this same recipe for DIFFERENT aliases (e.g. the plain
# `gosti-linux-runner` and the nested `gosti-linux-runner-nested`) never share one
# build container. They previously both hard-coded `im2-bld-runner`, so when
# both ran at once each recipe's opening `incus delete --force "$BLD"` destroyed
# the other's in-flight container and both builds failed (SIGKILL/137 on the
# next `incus exec`) and crash-looped, producing no image. Overridable for
# callers that need an explicit name.
BLD="${GOSTI_BUILD_CONTAINER:-gosti-bld-${ALIAS#gosti-}}"

# HR1 (nested Docker): when GOSTI_RUNNER_DOCKER is set (=1), bake docker/moby +
# fuse-overlayfs into the image so a per-job container launched with the
# provider's `incusSecurityNesting=true` (security.nesting + the
# mknod/setxattr syscall intercepts) can run an UNPRIVILEGED in-guest Docker
# daemon (`docker run` / `docker build`). Off by default ⇒ the live
# `gosti-linux-runner` image is byte-unchanged. Point GOSTI_RUNNER_ALIAS at a SIDE
# alias (eg gosti-linux-runner-docker) so the live image is never overwritten.
DOCKER="${GOSTI_RUNNER_DOCKER:-}"
DOCKER_VERSION="${GOSTI_DOCKER_VERSION:-27.5.1}"
# HR2 (nested KVM): when GOSTI_RUNNER_KVM is set (=1), bake the qemu/kvm
# USERSPACE (qemu-system-x86 + a guest kernel for the boot smoke) into the
# image so a per-job container launched with the provider's
# `incusNestedKvm=true` (security.nesting + a /dev/kvm unix-char device) can run
# `qemu-system-x86_64 -enable-kvm` with HARDWARE acceleration (the nested-VM
# path proven by the t_incus_nested_vm gate). Off by default ⇒ the live image is
# byte-unchanged. Point GOSTI_RUNNER_ALIAS at a SIDE alias (eg
# gosti-linux-runner-nested) so the live image is never overwritten. KVM shares
# the same egress + apt seam as HR1, so GOSTI_RUNNER_DOCKER=1 GOSTI_RUNNER_KVM=1
# bakes BOTH into one image (the `incus-nested` prod class needs both).
KVM="${GOSTI_RUNNER_KVM:-}"
RECIPE_REVISION="${GOSTI_RUNNER_RECIPE_REVISION:-linux-x64-runner-v3}"
# HR-REPRO (repro CLI bake): OFF by default -- see REPRO BAKE in the header for
# why, and for the check a bundle must pass before GOSTI_RUNNER_REPRO=1 is set.
# The pin is resolved through nixos-modules' flake.lock unless GOSTI_REPRO_PIN pins
# a reprobuild rev explicitly; a pre-built bundle can be supplied via
# GOSTI_REPRO_BUNDLE (host path) to skip the nix build. Any value other than 0
# (or empty) enables the bake.
REPRO="${GOSTI_RUNNER_REPRO:-0}"
REPRO_PIN="${GOSTI_REPRO_PIN:-}"
REPRO_BUNDLE="${GOSTI_REPRO_BUNDLE:-}"
# nixos-modules' lock selects the reprobuild pin (resolve_repro_pin). Default to
# the sibling checkout in this multi-repo workspace (…/infra and …/nixos-modules
# are siblings; this recipe lives at gosti/guest-recipes/linux-x64-runner).
_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NIXOS_MODULES_LOCK="${GOSTI_NIXOS_MODULES_LOCK:-${_SCRIPT_DIR}/../../../nixos-modules/flake.lock}"
# Where the self-extractor is installed on PATH inside the image, and the runner
# user's HOME whose .cache the pre-warmed extraction is baked under.
REPRO_BIN="/usr/local/bin/repro"
RUNNER_HOME="/home/${RUNNER_USER}"
# Pre-downloaded docker static bundle on the HOST (containers have egress only
# once a static IP + gateway are configured — see the egress step below); the
# static bundle is STREAMED in (cat|incus exec tar) rather than `incus file
# push`ed, working around blocker A (incus file push corrupts large tarballs).
DOCKER_TARBALL="${GOSTI_DOCKER_TARBALL:-}"
DOCKER_STORAGE_DRIVER="${GOSTI_DOCKER_STORAGE_DRIVER:-fuse-overlayfs}"
# incusbr0 DHCP does not lease on this host, so give the build container a
# STATIC egress IP for the docker apt step. Auto-detected from the bridge
# (gateway = the incusbr0 host address; build IP = same /24, host .249) but
# env-overridable.
BUILD_EGRESS_IP="${GOSTI_BUILD_EGRESS_IP:-}"
BUILD_EGRESS_GW="${GOSTI_BUILD_EGRESS_GW:-}"
BUILD_EGRESS_DNS="${GOSTI_BUILD_EGRESS_DNS:-1.1.1.1}"
INCUS_BRIDGE="${GOSTI_CLOUD_BRIDGE:-incusbr0}"

log() { echo "[build-runner-image] $*"; }
warn() { echo "[build-runner-image] WARNING: $*" >&2; }

# Newest non-prerelease actions/runner release (no leading `v`), or empty.
latest_runner_release() {
  curl --silent --show-error --fail --connect-timeout 10 --max-time 20 \
    --retry 3 --retry-delay 2 \
    -H 'Accept: application/vnd.github+json' \
    https://api.github.com/repos/actions/runner/releases/latest 2>/dev/null \
    | sed -n 's/^[[:space:]]*"tag_name":[[:space:]]*"v\{0,1\}\([0-9][0-9.]*\)".*/\1/p' \
    | head -1
}

# Minor-release distance: `runner_minor_lag 2.335.1 2.337.0` prints 2. Prints
# nothing for a major-version change or an unparsable version.
runner_minor_lag() {
  local pin_major pin_minor latest_major latest_minor
  IFS=. read -r pin_major pin_minor _ <<<"$1"
  IFS=. read -r latest_major latest_minor _ <<<"$2"
  case "$pin_major$pin_minor$latest_major$latest_minor" in
    '' | *[!0-9]*) return 0 ;;
  esac
  [ "$pin_major" = "$latest_major" ] || return 0
  echo $((latest_minor - pin_minor))
}

if [ "$RUNNER_VERSION" = "latest" ]; then
  RUNNER_VERSION="$(latest_runner_release || true)"
  if [ -z "$RUNNER_VERSION" ]; then
    echo "[build-runner-image] ERROR: GOSTI_RUNNER_VERSION=latest but the latest actions/runner release could not be resolved" >&2
    exit 1
  fi
  warn "GOSTI_RUNNER_VERSION=latest resolved to ${RUNNER_VERSION}; this build is NOT reproducible — pin GOSTI_RUNNER_VERSION for that"
  if [ -n "$RUNNER_SHA256" ]; then
    warn "GOSTI_RUNNER_SHA256 is ignored with GOSTI_RUNNER_VERSION=latest"
    RUNNER_SHA256=""
  fi
elif [ "$RUNNER_STALENESS_CHECK" != "0" ]; then
  # Best effort: an offline build must still succeed, so a failed lookup is
  # only noted.
  upstream_latest="$(latest_runner_release || true)"
  if [ -z "$upstream_latest" ]; then
    log "note: could not look up the latest actions/runner release; staleness of pin ${RUNNER_VERSION} unchecked"
  else
    lag="$(runner_minor_lag "$RUNNER_VERSION" "$upstream_latest")"
    if [ -n "$lag" ] && [ "$lag" -ge 2 ]; then
      warn "actions runner pin ${RUNNER_VERSION} is ${lag} minor releases behind latest ${upstream_latest}; GitHub deprecates such releases and they stop receiving jobs — bump GOSTI_RUNNER_VERSION"
    fi
  fi
fi

cleanup() { "${INCUS[@]}" delete --force "$BLD" >/dev/null 2>&1 || true; }
trap cleanup EXIT

# Build-time egress for the in-container apt steps (base git/xz install below +
# the opt-in HR1/HR2 nested-capability bakes). incusbr0 DHCP does not lease on
# this host, so give the build container a STATIC egress IP. Gateway defaults to
# the incusbr0 host address; the build IP defaults to host .249 of that /24. Both
# env-overridable. Idempotent: the resolved IP is cached in EGRESS_BIP so repeat
# callers are no-ops, and the address is torn down once at the end so the
# published image carries no stray static address (the provider injects the real
# per-job IP via cloud-init).
EGRESS_BIP=""
# The build replaces the container's /etc/resolv.conf with a single static
# resolver (BUILD_EGRESS_DNS), because the build container may have no DHCP
# lease and so no resolver of its own. That file must not ship: the cloud
# image's own /etc/resolv.conf is systemd-resolved's stub symlink, which per-job
# guests need so their DHCP/cloud-init-supplied resolver is used. A golden that
# kept the build file resolved every name through one public server and ignored
# the host's (agent-harbor run 39236373898 attempt 2, 2026-10-19: "Could not
# resolve host: cache.nixos.org" on garm-r6cr8xfuo68q). So the original is
# saved when the build resolver goes in and restored when egress is torn down.
# Both take the root to act on as $1 ("" inside the build container) so
# tests/unit/t_linux_runner_resolv_conf.nim can run them against a scratch tree.
RESOLV_SAVE_SH='set -eu
etc="$1/etc"
saved="$etc/.gosti-build-resolv.conf"
# Only the FIRST save counts: a second call must not save the build file.
if [ -e "$saved" ] || [ -L "$saved" ] || [ -e "$saved.absent" ]; then exit 0; fi
if [ -e "$etc/resolv.conf" ] || [ -L "$etc/resolv.conf" ]; then
  mv "$etc/resolv.conf" "$saved"
else
  : > "$saved.absent"
fi'
RESOLV_RESTORE_SH='set -eu
etc="$1/etc"
saved="$etc/.gosti-build-resolv.conf"
if [ -e "$saved" ] || [ -L "$saved" ]; then
  rm -f "$etc/resolv.conf"
  mv "$saved" "$etc/resolv.conf"
elif [ -e "$saved.absent" ]; then
  rm -f "$etc/resolv.conf" "$saved.absent"
fi'
ensure_build_egress() {
  [ -n "$EGRESS_BIP" ] && return 0
  local gw bip
  gw="$BUILD_EGRESS_GW"
  if [ -z "$gw" ]; then
    gw="$("${INCUS[@]}" network get "$INCUS_BRIDGE" ipv4.address 2>/dev/null | cut -d/ -f1)"
  fi
  bip="$BUILD_EGRESS_IP"
  if [ -z "$bip" ] && [ -n "$gw" ]; then
    bip="$(printf '%s' "$gw" | awk -F. '{printf "%s.%s.%s.249", $1,$2,$3}')"
  fi
  if [ -z "$gw" ] || [ -z "$bip" ]; then
    echo "[build-runner-image] could not derive build egress IP/gateway (set GOSTI_BUILD_EGRESS_IP / GOSTI_BUILD_EGRESS_GW)" >&2
    exit 1
  fi
  log "build-container egress ${bip} via ${gw} (dns ${BUILD_EGRESS_DNS})"
  "${INCUS[@]}" exec "$BLD" -- sh -c "$RESOLV_SAVE_SH" gosti-resolv-save ""
  "${INCUS[@]}" exec "$BLD" -- sh -c "
    set -e
    ip addr add ${bip}/24 dev eth0 2>/dev/null || true
    ip link set eth0 up
    ip route replace default via ${gw}
    rm -f /etc/resolv.conf
    printf 'nameserver %s\n' '${BUILD_EGRESS_DNS}' > /etc/resolv.conf
  "
  EGRESS_BIP="$bip"
}
teardown_build_egress() {
  [ -z "$EGRESS_BIP" ] && return 0
  "${INCUS[@]}" exec "$BLD" -- sh -c "ip addr del ${EGRESS_BIP}/24 dev eth0 2>/dev/null || true" || true
  # Not best-effort: an image that still carries the build resolver is the
  # defect this restores against, so a failed restore fails the build.
  "${INCUS[@]}" exec "$BLD" -- sh -c "$RESOLV_RESTORE_SH" gosti-resolv-restore ""
  if "${INCUS[@]}" exec "$BLD" -- sh -c "grep -qx 'nameserver ${BUILD_EGRESS_DNS}' /etc/resolv.conf 2>/dev/null && [ ! -L /etc/resolv.conf ]"; then
    echo "[build-runner-image] ERROR: /etc/resolv.conf still holds the build-time resolver ${BUILD_EGRESS_DNS} after teardown" >&2
    exit 1
  fi
  EGRESS_BIP=""
}

# HR-REPRO helpers ────────────────────────────────────────────────────────────
# Resolve the reprobuild rev to build `repro-portable` from: the organisation
# pin, `pins/reprobuild.json` in metacraft-github-actions, at the revision
# nixos-modules' flake.lock locks its `metacraft-github-actions` input to. That
# is the pin set nixos-modules itself builds Reprobuild from (its `pins` output);
# its lock has no `reprobuild` node. An explicit GOSTI_REPRO_PIN overrides it
# (e.g. to test an unlanded rev). We resolve a concrete rev — rather than build
# `github:…/reprobuild#repro-portable` at a floating branch — so the runner
# image and the nix fleet install byte-identical `repro` from the same commit.
# nixos-modules does NOT re-export repro-portable (its mcl-reprobuild module
# installs the NATIVE package for nix hosts only), so we build the
# `repro-portable` output straight from the reprobuild flake AT the pinned rev.
resolve_repro_pin() {
  if [ -n "$REPRO_PIN" ]; then
    log "HR-REPRO: using explicit reprobuild pin GOSTI_REPRO_PIN=${REPRO_PIN}"
    return 0
  fi
  if [ ! -f "$NIXOS_MODULES_LOCK" ]; then
    echo "[build-runner-image] HR-REPRO: nixos-modules flake.lock not found at ${NIXOS_MODULES_LOCK}" >&2
    echo "  (set GOSTI_NIXOS_MODULES_LOCK to its path, or GOSTI_REPRO_PIN to a reprobuild rev)" >&2
    exit 1
  fi
  if ! command -v nix >/dev/null 2>&1; then
    echo "[build-runner-image] HR-REPRO: nix not found on the host — cannot read the reprobuild pin." >&2
    echo "  Set GOSTI_REPRO_PIN to a reprobuild rev, or GOSTI_RUNNER_REPRO=0 to skip the repro bake." >&2
    exit 1
  fi
  # The lock's metacraft-github-actions node is a locked github ref (rev and
  # narHash), so reading its pin set is a pure fetch of that one small flake.
  local lock_abs
  lock_abs="$(cd "$(dirname "$NIXOS_MODULES_LOCK")" && pwd)/$(basename "$NIXOS_MODULES_LOCK")"
  REPRO_PIN="$(GOSTI_PIN_LOCK="$lock_abs" nix eval --raw --impure \
    --extra-experimental-features 'nix-command flakes' --expr '
      let
        lock = builtins.fromJSON (builtins.readFile (/. + builtins.getEnv "GOSTI_PIN_LOCK"));
        name = lock.nodes.${lock.root}.inputs."metacraft-github-actions";
        node = lock.nodes.${name}.locked;
        pins = (builtins.getFlake
          "github:${node.owner}/${node.repo}/${node.rev}?narHash=${node.narHash}").pins;
        pin = pins.reprobuild;
      in
      assert node.type == "github" && node.owner == "metacraft-labs"
        && node.repo == "metacraft-github-actions";
      assert pin.owner == "metacraft-labs" && pin.repo == "reprobuild";
      pin.rev')" || REPRO_PIN=""
  if [ -z "$REPRO_PIN" ]; then
    echo "[build-runner-image] HR-REPRO: could not resolve the reprobuild pin through ${NIXOS_MODULES_LOCK}" >&2
    exit 1
  fi
  log "HR-REPRO: resolved reprobuild pin ${REPRO_PIN} from pins/reprobuild.json (metacraft-github-actions, as locked by nixos-modules/flake.lock)"
}

# Build the self-extracting `repro-portable` bundle on the HOST (the build
# CONTAINER has no reliable egress and no nix). Sets REPRO_BUNDLE to the built
# path unless one was supplied. The bundle is the reprobuild flake's
# `packages.<system>.repro-portable` (a ~234 MB toArx executable).
build_repro_bundle() {
  if [ -n "$REPRO_BUNDLE" ] && [ -f "$REPRO_BUNDLE" ]; then
    log "HR-REPRO: using pre-built repro-portable bundle: $REPRO_BUNDLE"
    return 0
  fi
  if ! command -v nix >/dev/null 2>&1; then
    echo "[build-runner-image] HR-REPRO: nix not found on the host — cannot build repro-portable." >&2
    echo "  Supply a pre-built bundle via GOSTI_REPRO_BUNDLE=/path/to/repro-portable, or set" >&2
    echo "  GOSTI_RUNNER_REPRO=0 to skip the repro bake." >&2
    exit 1
  fi
  local flakeref="github:metacraft-labs/reprobuild/${REPRO_PIN}#repro-portable"
  log "HR-REPRO: building ${flakeref} on the host (this is the ~234 MB toArx bundle; slow on a cold cache)"
  REPRO_BUNDLE="$(nix build --no-link --print-out-paths \
    --extra-experimental-features 'nix-command flakes' \
    "$flakeref")"
  if [ -z "$REPRO_BUNDLE" ] || [ ! -f "$REPRO_BUNDLE" ]; then
    echo "[build-runner-image] HR-REPRO: nix build did not produce a bundle file (got: '${REPRO_BUNDLE}')" >&2
    exit 1
  fi
  log "HR-REPRO: built repro-portable at $REPRO_BUNDLE ($(du -h "$REPRO_BUNDLE" | cut -f1))"
}

# 0. Ensure a local cloud base image exists (cloud-init present) AND is not
#    stale. The base is cached across builds, but a cached image whose apt index
#    predates a Debian point release makes the in-container `apt-get` below fail:
#    once the pool rotates, the exact package versions the stale index pins are
#    removed and `apt-get install` 404s (e.g. `libcurl3-gnutls …deb12u14 404`).
#    So refresh the cache once it is older than GOSTI_CLOUD_MAX_AGE_DAYS (default 7;
#    set 0 to disable the age check and always reuse an existing cache). If not
#    present (or just deleted for age), copy it from the remote (host has network).
CLOUD_MAX_AGE_DAYS="${GOSTI_CLOUD_MAX_AGE_DAYS:-7}"
if [ "$CLOUD_MAX_AGE_DAYS" -gt 0 ] && "${INCUS[@]}" image info "$CLOUD_BASE" >/dev/null 2>&1; then
  uploaded="$("${INCUS[@]}" image info "$CLOUD_BASE" 2>/dev/null | sed -n 's/.*Uploaded: //p' | head -1)"
  up_epoch="$(date -d "$uploaded" +%s 2>/dev/null || echo 0)"
  if [ "$up_epoch" -gt 0 ] && \
     [ $(( $(date +%s) - up_epoch )) -gt $(( CLOUD_MAX_AGE_DAYS * 86400 )) ]; then
    log "cloud base '$CLOUD_BASE' is older than ${CLOUD_MAX_AGE_DAYS}d (uploaded ${uploaded}); refreshing to avoid a stale apt index"
    "${INCUS[@]}" image delete "$CLOUD_BASE" >/dev/null 2>&1 || true
  fi
fi
if ! "${INCUS[@]}" image info "$CLOUD_BASE" >/dev/null 2>&1; then
  log "cloud base '$CLOUD_BASE' absent; copying $CLOUD_REMOTE -> local:$CLOUD_BASE"
  "${INCUS[@]}" image copy "$CLOUD_REMOTE" local: --alias "$CLOUD_BASE"
fi

# 1. Obtain the runner tarball on the HOST (containers have no egress here).
if [ -n "${GOSTI_RUNNER_TARBALL:-}" ] && [ -f "${GOSTI_RUNNER_TARBALL}" ]; then
  TARBALL="${GOSTI_RUNNER_TARBALL}"
  log "using pre-downloaded runner tarball: $TARBALL"
else
  TARBALL="/tmp/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz"
  if [ ! -f "$TARBALL" ]; then
    URL="https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz"
    log "downloading runner ${RUNNER_VERSION} on the host: $URL"
    curl --retry 5 --retry-delay 3 --retry-connrefused -fL -o "$TARBALL" "$URL"
  fi
  log "runner tarball: $TARBALL"
fi
if [ -n "$RUNNER_SHA256" ]; then
  actual_sha256="$(sha256sum "$TARBALL" | awk '{print $1}')"
  if [ "$actual_sha256" != "$RUNNER_SHA256" ]; then
    echo "[build-runner-image] ERROR: runner tarball $TARBALL has sha256 $actual_sha256, expected $RUNNER_SHA256" >&2
    exit 1
  fi
  log "runner tarball sha256 verified: $actual_sha256"
fi

# 2. Launch a throwaway build container off the cloud base.
log "launching throwaway build container '$BLD' from $CLOUD_BASE"
"${INCUS[@]}" delete --force "$BLD" >/dev/null 2>&1 || true
"${INCUS[@]}" launch "$CLOUD_BASE" "$BLD"

# Wait for the container to be exec-ready.
for _ in $(seq 1 60); do
  if "${INCUS[@]}" exec "$BLD" -- true 2>/dev/null; then break; fi
  sleep 1
done

# 3. Verify the .NET runtime deps the runner needs are present in the base
#    (the cloud image ships them). liblttng-ust1 is optional (LTTng tracing).
log "checking runner runtime dependencies in the base image"
"${INCUS[@]}" exec "$BLD" -- sh -c '
  miss=""
  for p in libicu72 libssl3 zlib1g libkrb5-3; do
    dpkg -s "$p" >/dev/null 2>&1 || miss="$miss $p"
  done
  if [ -n "$miss" ]; then
    echo "[build-runner-image] MISSING runtime deps:$miss" >&2
    echo "  (the runner may fail to start; base image needs these preinstalled)" >&2
    exit 1
  fi
  echo "[build-runner-image] runtime deps present (libicu72 libssl3 zlib1g libkrb5-3)"
'

# 3b. Bake the CI baseline tools every job needs regardless of flavor. The
#     Debian cloud base ships neither `git` nor `xz`, but:
#       * the shared `setup-dev-env` action clones cross-repo siblings with
#         `git` BEFORE any per-flavor toolchain (nix / reprobuild) is installed
#         — a missing `git` makes that clone-siblings step exit 127 (the whole
#         reason the CIP-5 incus jobs went red);
#       * `xz` is needed to unpack the Nix installer's `.xz` payload for the
#         `nix` flavor;
#       * `ca-certificates` keeps the authenticated github HTTPS clones valid;
#       * `fuse3` ships the SETUID `/usr/bin/fusermount3`, without which NO
#         FUSE filesystem can be mounted by an unprivileged process in the
#         guest. `tup` — codetracer's frontend build tool — tracks
#         dependencies by mounting FUSE on `.tup/mnt`, and libfuse3 does not
#         mount it itself: it spawns `fusermount3` (first at the absolute path
#         baked into the library, then by BARE NAME through PATH) and receives
#         the `/dev/fuse` descriptor back over a socket. Both resolutions
#         ultimately need Debian's setuid helper to EXIST — this step installs
#         it; step 3c then makes the absolute path resolve to it too, which is
#         what keeps a Nix dev shell from shadowing it. Without the package,
#         every tup build dies with
#             posix_spawn(p)() for fusermount3 failed: No such file or directory
#             tup error: Unable to mount FUSE on .tup/mnt
#         which reads as "tup is broken" rather than "the image is missing a
#         package". A Nix dev shell CANNOT substitute for this: it can put a
#         `fusermount3` on PATH, but nothing in a Nix store is setuid.
#
#         `/dev/fuse` itself needs NO container-side configuration: Incus/LXC
#         bind-mounts it into every container from the host's static device
#         set, unprivileged and idmapped included, so the device is already
#         there (verified `crw-rw-rw- 1 nobody nogroup 10, 229 /dev/fuse` on a
#         live `eph-linux-x64` job container). FUSE mounts from inside a user
#         namespace have been permitted since Linux 4.18, so no
#         `security.privileged` / `security.nesting` / extra `unix-char`
#         device is required — only this package.
#       * `git-lfs` is `git`'s natural peer: `actions/checkout` with `lfs: true`
#         shells out to the `git-lfs` binary and fails BEFORE it fetches
#         anything with "This repository is configured for Git LFS but
#         'git-lfs' was not found" when it is not on PATH. Baked here for the
#         same pre-nix reason `git` is — the clone/checkout runs before any
#         per-flavor toolchain exists. Concrete blocker for the RC4 repo-label
#         migration.
#       * `gawk` provides `awk`, which the shared `setup-nix` / `setup-dev-env`
#         action's `write-netrc.sh` invokes; without it that step dies with
#         `awk: command not found` (exit 127). The infra static-runner baseline
#         (`services/github-runners/common.nix`) already carries gawk for
#         exactly this reason — the ephemeral golden is a DIFFERENT code path
#         and never got it.
#       * `jq` is used pervasively by workflows and is part of the intended
#         static-runner baseline.
#       * `gh` (the GitHub CLI) is part of the static-runner baseline
#         (`common.nix`) and is invoked directly by workflows. It is NOT in
#         Debian `main`, so it is installed from GitHub's official apt
#         repository in a separate sub-step below.
#       * `gcc` + `libc6-dev` (a C compiler that can link against libc) are
#         BASELINE because reprobuild needs the system C compiler on a Linux
#         host without Nix: it compiles each `repro.nim` recipe with it, and
#         this image has no /nix/store. The `setup-reprobuild` action's release
#         bundle, run by `repro exec` on a host with neither Nix nor `cc`, dies
#         with "could not provision the C compiler that compiles the recipe".
#         With `gcc libc6-dev` it gets further and then needs `curl` to fetch
#         the Nim source archive (a `.tar.xz`, hence `xz` too); both of those
#         are already listed above. Measured 2026-11-11 with the v0.2.20
#         release bundle in a stock debian:12 container that had `git`,
#         `ca-certificates` and `xz-utils` installed: `repro exec` fails
#         without `gcc libc6-dev`, fails with them but without `curl`, and
#         succeeds with all of them. CI jobs failed exactly this way on
#         `garm-*` runners and passed on bare-metal runners that have `cc` or
#         Nix. `gcc` alone is not enough: without `libc6-dev` there are no
#         libc headers or crt objects, so the first `#include` of a libc
#         header fails.
#     apt needs egress, which incusbr0 does not lease; bring up the shared
#     static build IP for the install (idempotent — the HR1/HR2 bakes reuse it).
log "installing CI baseline tools (git, git-lfs, xz-utils, ca-certificates, curl, gcc, libc6-dev, fuse3, gawk, jq, gh, dbus)"
ensure_build_egress
"${INCUS[@]}" exec "$BLD" -- sh -c "
  set -e
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends git git-lfs xz-utils ca-certificates curl gcc libc6-dev fuse3 gawk jq dbus
  # curl is BASELINE: CI workflow steps call the GitHub REST API with it (the
  # lint job's rate-limit probe fails with curl is not on this runner image
  # on any image built without it, 2026-11-03).
  command -v curl
  command -v git
  command -v git-lfs
  command -v gawk
  command -v jq
  command -v xz
  # gcc and libc6-dev are BASELINE: reprobuild compiles every recipe with the
  # system C compiler when the host has no Nix, which this image does not.
  # Compile AND link a program, not just look for cc on PATH: gcc without
  # libc6-dev passes command -v and still fails on the first libc header.
  command -v cc
  printf '%s\\n' '#include <stdio.h>' 'int main(void) { return puts(__FILE__) < 0; }' > /tmp/cc-probe.c
  cc -o /tmp/cc-probe /tmp/cc-probe.c
  /tmp/cc-probe
  rm -f /tmp/cc-probe /tmp/cc-probe.c
  # NO backticks or double quotes in these comments: this whole script is a
  # double-quoted host string, so the HOST shell would expand them before the
  # guest sees anything (t_guest_recipe_sh_c_quoting).
  # dbus is BASELINE, not a docker dependency. It used to be installed only in
  # the HR1 docker bake, which left a non-docker image unable to start a
  # session bus at all. Anything that needs a private bus needs it here:
  # agent-harbor's Computer-Use substrate runs 'dbus-daemon --session' with its
  # own --address to drive a headless desktop, and that is unrelated to docker.
  command -v dbus-daemon
  # ...and '--session' needs its CONFIG, which Debian 12 ships in a different
  # binary package from the daemon (dbus-session-bus-common, not dbus-daemon).
  # Installing the 'dbus' metapackage above pulls both; asserting the file here
  # is what makes a future slimming of that package list fail the BUILD instead
  # of a CI job a week later.
  #
  # This is the measured failure mode. Run by hand with no session config
  # present, dbus-daemon dies exactly the way the ephemeral runners do:
  #   $ dbus-daemon --session --nofork --address=unix:path=/tmp/x
  #   Failed to start message bus: Failed to open '.../session.conf': No such file
  #   exit 1
  # which matches 'managed child exited before publishing its socket: exit
  # status: 1' in ~50 ms, on every 'garm-*' guest and on none of the persistent
  # runners. See agent-harbor
  # issues/2026-10-10-ephemeral-garm-runners-cannot-start-a-private-dbus.md.
  #
  # A machine id is NOT the cause, though it is the folklore answer. Verified by
  # supplying a config file on a host with neither /etc/machine-id nor
  # /var/lib/dbus/machine-id: dbus-daemon starts and keeps running. So no
  # 'dbus-uuidgen' here -- systemd still mints a per-instance id at boot, and
  # baking one into the image would make every cloned guest share an identity.
  test -f /usr/share/dbus-1/session.conf
  # Assert the helper is present AND setuid — an installed-but-not-setuid
  # fusermount3 fails later, at build time, with the far less obvious
  # 'fusermount3: mount failed: Operation not permitted'.
  command -v fusermount3
  test -u \"\$(command -v fusermount3)\" || {
    echo '[build-runner-image] fusermount3 is not setuid — unprivileged FUSE mounts will fail' >&2
    exit 1
  }
"

# 3b-gh. Install the GitHub CLI (`gh`) from GitHub's OFFICIAL apt repository.
#        `gh` is not packaged in Debian `main`, so it cannot ride along with the
#        install above. This follows the canonical, currently-documented method:
#        fetch the archive keyring, register the `stable main` component signed
#        by it, then install. Build egress is already up (ensure_build_egress
#        ran before 3b), so this reuses it — no job-time network is available.
log "installing GitHub CLI (gh) from cli.github.com apt repository"
"${INCUS[@]}" exec "$BLD" -- sh -c "
  set -e
  export DEBIAN_FRONTEND=noninteractive
  curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
    -o /usr/share/keyrings/githubcli-archive-keyring.gpg
  chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg
  echo 'deb [arch=amd64 signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main' \
    > /etc/apt/sources.list.d/github-cli.list
  apt-get update -qq
  apt-get install -y -qq gh
  command -v gh
"

# 3c. Publish the setuid helper at the ABSOLUTE path libfuse tries FIRST.
#
#     Installing fuse3 (3b) is necessary but NOT sufficient, and the gap is
#     easy to miss because it only opens once a job enters a Nix dev shell.
#     libfuse resolves its mount helper in two steps:
#
#       1. posix_spawn("/run/wrappers/bin/fusermount3", …) — an ABSOLUTE path
#          nixpkgs patches in, no PATH search;
#       2. posix_spawnp("fusermount3", …) — a BARE name, so PATH *is* searched.
#
#     On a Debian guest step 1 misses (/run/wrappers does not exist), so
#     everything rides on step 2 — and step 2 finds whatever is FIRST on PATH.
#     CI jobs build inside a Nix dev shell that deliberately lists `fuse3`
#     (codetracer's nix/shells/ci-base.nix explains why: it is what satisfies
#     step 2 on hosts that have no wrapper). That store copy is EARLIER on PATH
#     than /usr/bin and is NOT setuid — nothing in a Nix store can be — so the
#     mount is attempted by an unprivileged helper and dies with
#         fusermount3: mount failed: Operation not permitted
#         tup error: Unable to mount FUSE on .tup/mnt
#     i.e. the same build failure, one step further along, on an image that
#     looks correctly provisioned. Verified by reproducing exactly this in a
#     container that HAD fuse3 installed.
#
#     Making step 1 resolve removes the dependency on PATH ordering entirely.
#     A SYMLINK is enough: the kernel applies the setuid bit of the RESOLVED
#     inode, so /run/wrappers/bin/fusermount3 -> /usr/bin/fusermount3 executes
#     with the same privilege as the target. /run is a tmpfs, so the link
#     cannot be baked into the image directly — it is recreated on every boot
#     by systemd-tmpfiles, which is exactly what tmpfiles.d is for.
log "publishing /run/wrappers/bin/fusermount3 (absolute path libfuse tries first)"
"${INCUS[@]}" exec "$BLD" -- sh -c "
  set -e
  cat > /etc/tmpfiles.d/fuse-mount-helper.conf <<'TMPFILES'
# Give libfuse the absolute mount-helper path it probes BEFORE searching PATH
# (nixpkgs patches /run/wrappers/bin/fusermount3 into libfuse and into tup).
# Without this, a Nix dev shell's non-setuid fusermount3 shadows Debian's
# setuid /usr/bin/fusermount3 and every FUSE mount fails with
# 'mount failed: Operation not permitted'. A symlink suffices: setuid is a
# property of the resolved inode.
d /run/wrappers 0755 root root -
d /run/wrappers/bin 0755 root root -
L+ /run/wrappers/bin/fusermount3 - - - - /usr/bin/fusermount3
TMPFILES
  # Apply now too, so the BUILD container matches what guests will boot into
  # and the assertion below tests the real thing rather than the config text.
  systemd-tmpfiles --create /etc/tmpfiles.d/fuse-mount-helper.conf
  test -x /run/wrappers/bin/fusermount3
  test -u /run/wrappers/bin/fusermount3
"

# 3d. Keep the runner service up when the kernel OOM-kills one of its jobs.
#
#     Every per-job container runs under a memory cap (incus limits.memory,
#     10-24 GiB depending on the host). When a job exceeds it, the kernel kills
#     the largest process in the container, normally the job's own build (the
#     runner gives job processes oom_score_adj 500 and itself 0). systemd's
#     default OOMPolicy=stop then STOPS the whole runner unit, because the
#     killed process belonged to it. The runner reads the SIGTERM as a host
#     shutdown, so the job fails with
#         The runner has received a shutdown signal. This can happen when the
#         runner service is stopped, or a manually started runner is canceled.
#     instead of the step failing with exit 137 and the log saying why.
#     Measured on nixos-ci-bare-004, 2026-11-06 03:56:15Z: nix (10 GiB anon)
#     OOM-killed in the 10 GiB container garm-ow19qzf1pdyi, and the runner
#     reported the shutdown signal in the same second.
#
#     DefaultOOMPolicy=continue makes the OOM kill fail only the step that
#     caused it. The runner then finishes the job and uploads its log. The
#     guest runs nothing but the runner and its job, so the manager default is
#     the right scope. It also covers dockerd, which should not be stopped
#     because one container in it ran out of memory.
log "installing DefaultOOMPolicy=continue (an OOM-killed job step must not stop the runner unit)"
"${INCUS[@]}" exec "$BLD" -- sh -c "
  set -e
  mkdir -p /etc/systemd/system.conf.d
  cat > /etc/systemd/system.conf.d/50-gosti-oom-policy.conf <<'OOMPOLICY'
# gosti linux-x64-runner: an OOM kill inside a CI job fails that job step only.
# The systemd default, stop, would stop the runner service and the job would
# report a runner shutdown instead of the out-of-memory kill.
[Manager]
DefaultOOMPolicy=continue
OOMPOLICY
  systemd-analyze cat-config systemd/system.conf | grep -qx 'DefaultOOMPolicy=continue'
"

# 4. Create the unprivileged runner user with passwordless sudo, and the
#    `runquota` system group and account, with the runner user in the group.
#
#    WHY THE RUNQUOTA GROUP AND ACCOUNT. A per-job container made with gosti's
#    `--incus-share-host-runquota` reaches the host's RunQuota daemon through
#    a socket gosti creates at /run/runquota/runquotad.sock in the guest. Jobs
#    run as '${RUNNER_USER}', not root. A RunQuota client lets a non-root user
#    connect only through the shared rendezvous: a group named `runquota` that
#    the user is in, and a /run/runquota owned by the `runquota` account. So
#    the image carries both, and gosti, seeing them in the guest, makes the
#    directory runquota:runquota 0750 and the socket runquota:runquota 0660.
#    Without them only root could lease, and a job's builds would run
#    unbounded. The account is a system account with no home and no login
#    shell; it owns the rendezvous and runs nothing. Ids are left to the
#    system (gosti resolves them in each guest), so nothing here has to agree
#    with the host. Each line is a no-op on a rebuild from a base that
#    already has it.
log "creating '${RUNNER_USER}' user with passwordless sudo, and the runquota group"
"${INCUS[@]}" exec "$BLD" -- sh -c "
  set -e
  id ${RUNNER_USER} >/dev/null 2>&1 || useradd -m -s /bin/bash ${RUNNER_USER}
  echo '${RUNNER_USER} ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/90-${RUNNER_USER}
  chmod 440 /etc/sudoers.d/90-${RUNNER_USER}
  getent group runquota >/dev/null 2>&1 || groupadd --system runquota
  getent passwd runquota >/dev/null 2>&1 || useradd --system --no-create-home \
    --home-dir /nonexistent --gid runquota --shell /usr/sbin/nologin runquota
  usermod -aG runquota ${RUNNER_USER}
  id -nG ${RUNNER_USER} | tr ' ' '\\n' | grep -qx runquota
"

# 5. Stage the actions-runner into the image cache. The tarball is STREAMED in
#    (cat|incus exec tar) rather than `incus file push`ed: on this host
#    `incus file push` corrupts large (~200 MB) locally-built tarballs (blocker
#    A — the same failure mode the HR1 docker bundle hits below), so the runner
#    tree would extract truncated/garbled and the apphost would fail to load.
#    Streaming through `incus exec` is byte-exact.
log "staging actions runner ${RUNNER_VERSION} into ${RUNNER_CACHE} (streamed; blocker-A workaround)"
"${INCUS[@]}" exec "$BLD" -- sh -c "rm -rf '${RUNNER_CACHE}'; mkdir -p '${RUNNER_CACHE}'"
cat "$TARBALL" | "${INCUS[@]}" exec "$BLD" -- sh -c "
  set -e
  cat > /tmp/runner.tar.gz
  tar xzf /tmp/runner.tar.gz -C '${RUNNER_CACHE}'
  rm -f /tmp/runner.tar.gz
  chown -R ${RUNNER_USER}:${RUNNER_USER} '${RUNNER_CACHE}'
  test -x '${RUNNER_CACHE}/run.sh'
  test -x '${RUNNER_CACHE}/config.sh'
"
# Sanity: the runner binary must load with the base deps.
# The staged binary must also BE the pinned version: a GOSTI_RUNNER_TARBALL for a
# different release would otherwise publish an image whose label lies about
# the runner it carries.
log "smoke: Runner.Listener --version"
staged_version="$("${INCUS[@]}" exec "$BLD" -- sh -c "
  cd '${RUNNER_CACHE}' && DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 ./bin/Runner.Listener --version
" | tr -d '\r' | tail -1)"
log "staged runner reports version: ${staged_version}"
if [ "$staged_version" != "$RUNNER_VERSION" ]; then
  echo "[build-runner-image] ERROR: staged runner reports version '${staged_version}', expected '${RUNNER_VERSION}'" >&2
  exit 1
fi

# IM4 CRITICAL: the runner SERVICE runs as the unprivileged '${RUNNER_USER}'
# user, and GARM's cached-runner bootstrap path does NOT chown the runner dir
# (unlike the download path — it assumes a cached tree is already runner-owned).
# The smoke test above ran as ROOT and created a root:root '_diag' log dir; a
# runner-user listener then fails with "Access to the path .../_diag/…' is
# denied" and NEVER picks up jobs. Remove the root-owned runtime dirs and
# re-assert runner ownership so the baked tree is 100% writable by the service.
log "clearing root-owned runtime dirs + re-asserting ${RUNNER_USER} ownership"
"${INCUS[@]}" exec "$BLD" -- sh -c "
  set -e
  rm -rf '${RUNNER_CACHE}/_diag' '${RUNNER_CACHE}/_work'
  chown -R ${RUNNER_USER}:${RUNNER_USER} '${RUNNER_CACHE}'
"

# 5a-REPRO. HR-REPRO — bake the pinned `repro` CLI onto PATH + PRE-WARM its
#     extraction so per-job first-run is fast. Default-OFF; enabled only by an
#     explicit GOSTI_RUNNER_REPRO=1, under the conditions in the header's
#     REPRO BAKE section. See the header for the full rationale (ephemeral runners must not pay the ~50 s cold
#     extraction per job).
if [ "$REPRO" != "0" ]; then
  resolve_repro_pin
  build_repro_bundle

  # (a0) The toArx self-extractor decompresses its embedded closure with bzip2
  #     (the `dat` payload is BZh/bzip2 — verified on the built bundle) plus tar.
  #     `tar` + `gzip` ship in the Debian cloud base but `bzip2` does NOT, so the
  #     FIRST run would die with "tar (grandchild): bzip2: Cannot exec". Install
  #     it (tiny). Egress is already up from step 3b's baseline install;
  #     ensure_build_egress is idempotent so this is a no-op then.
  log "HR-REPRO: installing bzip2 (the toArx extractor's decompressor)"
  ensure_build_egress
  "${INCUS[@]}" exec "$BLD" -- sh -c "
    set -e
    export DEBIAN_FRONTEND=noninteractive
    command -v bzip2 >/dev/null 2>&1 || {
      apt-get update -qq
      apt-get install -y -qq --no-install-recommends bzip2
    }
    command -v bzip2
  "

  # (a) Enable unprivileged user namespaces in the image. The toArx bundle runs
  #     nix-user-chroot, which needs unprivileged userns to map the extracted
  #     store to /nix/store. Debian 12 enables this by default, but the legacy
  #     `kernel.unprivileged_userns_clone` knob (present on Debian/Ubuntu
  #     kernels) can be flipped off by hardening; assert it =1 via a sysctl
  #     drop-in so the image is robust regardless of host defaults. The
  #     mainline `user.max_user_namespaces` is also raised in case it was
  #     zeroed. `sysctl -p` is best-effort: on a kernel WITHOUT the legacy knob
  #     (e.g. this is a container whose /proc lacks it) writing it errors
  #     harmlessly and the mainline default already permits userns.
  log "HR-REPRO: enabling unprivileged user namespaces (sysctl drop-in) for nix-user-chroot"
  "${INCUS[@]}" exec "$BLD" -- sh -c "
    set -e
    cat > /etc/sysctl.d/99-repro-userns.conf <<'EOF'
# repro-portable (toArx / nix-user-chroot) needs unprivileged user namespaces.
kernel.unprivileged_userns_clone = 1
user.max_user_namespaces = 28633
EOF
    sysctl -p /etc/sysctl.d/99-repro-userns.conf >/dev/null 2>&1 || true
  "

  # (b) Install the self-extractor on PATH. STREAMED in (cat|incus exec) rather
  #     than `incus file push`ed — the same blocker-A workaround the ~200 MB
  #     runner tarball uses (incus file push corrupts large files on this host).
  log "HR-REPRO: installing repro-portable to ${REPRO_BIN} (streamed; blocker-A workaround)"
  cat "$REPRO_BUNDLE" | "${INCUS[@]}" exec "$BLD" -- sh -c "
    set -e
    cat > '${REPRO_BIN}'
    chmod 0755 '${REPRO_BIN}'
    test -x '${REPRO_BIN}'
  "

  # (c) PRE-WARM the extraction AS THE RUNNER USER so the extracted closure is
  #     baked under /home/<user>/.cache/tmpx-<hash> — the deterministic shared
  #     dir the toArx launcher reuses (shared=true ⇒ it re-uses an existing
  #     `dat` and NEVER re-extracts). Running as the runner user (not root) is
  #     essential: the launcher keys the cache dir off $HOME, and the per-job
  #     runner runs as this user, so the warm cache must live in THIS user's
  #     HOME. `sudo -u` gives a clean login-ish env; we set HOME explicitly so
  #     the cache lands in the right place even under a minimal env. A first
  #     invocation extracts (~50 s); we assert it prints the version.
  log "HR-REPRO: pre-warming repro extraction as '${RUNNER_USER}' (baking the ~364 MB closure into the image)"
  "${INCUS[@]}" exec "$BLD" -- sh -c "
    set -e
    install -d -o '${RUNNER_USER}' -g '${RUNNER_USER}' '${RUNNER_HOME}/.cache'
    sudo -u '${RUNNER_USER}' -H env HOME='${RUNNER_HOME}' '${REPRO_BIN}' --version
  "

  # (d) VERIFY the warm cache persists AND is reused (no re-extraction) by a
  #     second run: capture the extracted `dat` mtime, run again, assert the
  #     mtime is unchanged (⇒ the closure was not re-unpacked). This is the
  #     property that makes per-job first-run fast.
  log "HR-REPRO: verifying warm-cache reuse (second run must not re-extract)"
  "${INCUS[@]}" exec "$BLD" -- sh -c "
    set -e
    cache_dat=\$(find '${RUNNER_HOME}/.cache' -maxdepth 2 -type d -name dat 2>/dev/null | head -1)
    if [ -z \"\$cache_dat\" ]; then
      echo '[build-runner-image] HR-REPRO: extracted cache dir not found after pre-warm' >&2
      exit 1
    fi
    before=\$(stat -c %Y \"\$cache_dat\")
    sudo -u '${RUNNER_USER}' -H env HOME='${RUNNER_HOME}' '${REPRO_BIN}' --version >/dev/null
    after=\$(stat -c %Y \"\$cache_dat\")
    if [ \"\$before\" != \"\$after\" ]; then
      echo \"[build-runner-image] HR-REPRO: cache dat mtime changed (\$before -> \$after) — re-extraction happened, pre-warm did NOT persist\" >&2
      exit 1
    fi
    # Belt-and-braces: the whole tree must be runner-owned (pre-warm ran as the
    # runner user, but assert it so a per-job listener never hits a perm error).
    chown -R '${RUNNER_USER}:${RUNNER_USER}' '${RUNNER_HOME}/.cache'
    echo \"[build-runner-image] HR-REPRO: warm cache reused (dat mtime stable at \$after); repro is fast per-job\"
  "
fi

# 5b. HR1/HR2 — build-time egress for the nested-capability apt steps (opt-in).
#     Both the HR1 docker bake and the HR2 kvm bake below need Debian packages
#     from the network. The base git/xz install (step 3b) already brought up the
#     shared static egress IP; `ensure_build_egress` is idempotent so this is a
#     no-op then and a first-time setup only if 3b somehow did not run.
if [ -n "$DOCKER" ] || [ -n "$KVM" ]; then
  ensure_build_egress
  bip="$EGRESS_BIP"
fi

# 5c. HR1 — bake docker/moby + fuse-overlayfs for NESTED Docker (opt-in). The
#     per-job container must be launched with the provider's
#     `incusSecurityNesting=true` (security.nesting + mknod/setxattr intercepts)
#     for the daemon to actually run; the storage driver is fuse-overlayfs so an
#     UNPRIVILEGED nested container (which cannot use the kernel overlay2 driver)
#     can still build layered images. `docker run` / `docker build` then work
#     inside the ephemeral runner (proven by the t_incus_nested_docker gate).
if [ -n "$DOCKER" ]; then
  log "HR1: baking docker ${DOCKER_VERSION} + fuse-overlayfs (nested Docker)"

  # (b) Runtime deps from Debian (small): iptables (docker bridge NAT), uidmap
  #     (rootless helpers), dbus, and fuse-overlayfs (the unprivileged storage
  #     driver + its /dev/fuse mount helper).
  log "HR1: apt-get install docker runtime deps"
  "${INCUS[@]}" exec "$BLD" -- sh -c "
    set -e
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq iptables uidmap dbus fuse-overlayfs
  "

  # (c) Docker static binaries. STREAMED in (cat|incus exec tar), NOT `incus
  #     file push`ed — the latter corrupts large locally-built tarballs on this
  #     host (blocker A). Downloaded on the HOST if not pre-supplied.
  if [ -z "$DOCKER_TARBALL" ] || [ ! -f "$DOCKER_TARBALL" ]; then
    DOCKER_TARBALL="/tmp/docker-${DOCKER_VERSION}.tgz"
    if [ ! -f "$DOCKER_TARBALL" ]; then
      durl="https://download.docker.com/linux/static/stable/x86_64/docker-${DOCKER_VERSION}.tgz"
      log "HR1: downloading docker static bundle on the host: $durl"
      curl --retry 5 --retry-delay 3 --retry-connrefused -fL -o "$DOCKER_TARBALL" "$durl"
    fi
  fi
  log "HR1: streaming docker static bundle into /usr/local/bin (blocker-A workaround)"
  cat "$DOCKER_TARBALL" | "${INCUS[@]}" exec "$BLD" -- sh -c "
    set -e
    cat > /tmp/docker.tgz
    tar xzf /tmp/docker.tgz -C /usr/local/bin --strip-components=1
    rm -f /tmp/docker.tgz
    test -x /usr/local/bin/dockerd && test -x /usr/local/bin/docker
  "

  # (d) daemon.json (fuse-overlayfs driver) + a docker group the runner joins +
  #     a systemd service/socket so dockerd is up on first boot of a per-job
  #     container. The socket is group-owned by `docker` so the runner user can
  #     reach it without sudo (GitHub Actions' docker steps expect this).
  log "HR1: writing daemon.json (${DOCKER_STORAGE_DRIVER}) + docker.service/socket + docker group"
  "${INCUS[@]}" exec "$BLD" -- sh -c "
    set -e
    getent group docker >/dev/null 2>&1 || groupadd docker
    usermod -aG docker '${RUNNER_USER}'
    mkdir -p /etc/docker
    cat > /etc/docker/daemon.json <<EOF
{
  \"storage-driver\": \"${DOCKER_STORAGE_DRIVER}\",
  \"iptables\": true
}
EOF
    cat > /etc/systemd/system/docker.socket <<EOF
[Unit]
Description=Docker Socket for the API
[Socket]
ListenStream=/run/docker.sock
SocketMode=0660
SocketUser=root
SocketGroup=docker
[Install]
WantedBy=sockets.target
EOF
    cat > /etc/systemd/system/docker.service <<EOF
[Unit]
Description=Docker Application Container Engine (static, HR1 nested)
After=network-online.target docker.socket
Wants=network-online.target
Requires=docker.socket
[Service]
Type=notify
ExecStart=/usr/local/bin/dockerd --containerd=/run/containerd/containerd.sock
ExecReload=/bin/kill -s HUP \\\$MAINPID
LimitNOFILE=1048576
Delegate=yes
KillMode=process
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF
    cat > /etc/systemd/system/containerd.service <<EOF
[Unit]
Description=containerd container runtime (static, HR1 nested)
After=network.target
[Service]
ExecStart=/usr/local/bin/containerd
Restart=always
Delegate=yes
KillMode=process
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
EOF
    systemctl enable containerd.service docker.socket docker.service >/dev/null 2>&1 || true
  "

  # (e) Smoke: dockerd starts + selects the expected storage driver (offline —
  #     no image pull here; the gate does the online docker run/build).
  log "HR1: smoke — dockerd starts with ${DOCKER_STORAGE_DRIVER}"
  "${INCUS[@]}" exec "$BLD" -- sh -c "
    set -e
    /usr/local/bin/containerd >/var/log/containerd.log 2>&1 &
    /usr/local/bin/dockerd >/var/log/dockerd.log 2>&1 &
    for i in \$(seq 1 30); do docker info >/dev/null 2>&1 && break; sleep 1; done
    sd=\$(docker info 2>/dev/null | sed -n 's/^ Storage Driver: //p')
    echo \"[build-runner-image] HR1 dockerd storage driver: \$sd\"
    test \"\$sd\" = \"${DOCKER_STORAGE_DRIVER}\"
    kill %1 %2 2>/dev/null || true
  "
fi

# 5d. HR2 — bake the qemu/kvm USERSPACE for NESTED KVM (opt-in). The per-job
#     container must be launched with the provider's `incusNestedKvm=true`
#     (security.nesting + a /dev/kvm unix-char device) for acceleration to be
#     available; this step installs `qemu-system-x86` + a guest kernel so an
#     in-guest `qemu-system-x86_64 -enable-kvm` boots a HW-accelerated VM (proven
#     by the t_incus_nested_vm gate). Pure apt — no static bundle, no systemd
#     unit (qemu is invoked ad hoc by the job, not a daemon). The host must
#     itself expose /dev/kvm with nested virt enabled (kvm_intel/amd.nested=Y).
if [ -n "$KVM" ]; then
  log "HR2: baking qemu-system-x86 + guest kernel (nested KVM)"

  # (a) qemu-system-x86 (the -enable-kvm accelerator) + linux-image-cloud-amd64
  #     (a tiny guest kernel for the boot smoke / the gate's boot proof) +
  #     python3 (the gate probes /dev/kvm via a python ioctl; harmless to bake).
  log "HR2: apt-get install qemu-system-x86 + guest kernel"
  "${INCUS[@]}" exec "$BLD" -- sh -c "
    set -e
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends qemu-system-x86 linux-image-cloud-amd64 python3
    getent group kvm >/dev/null 2>&1 || groupadd kvm
    usermod -aG kvm '${RUNNER_USER}'
    # Keep /dev/kvm world read/write for the container's lifetime. Debian
    # resets it to 0660 root:kvm in two places: 50-udev-default.rules (on every
    # systemd-udevd start) and tmpfiles.d/static-nodes-permissions.conf (on
    # every unprefixed systemd-tmpfiles --create). The runner user is in kvm,
    # but the Nix build sandbox runs as a build uid with no supplementary
    # groups, so a nixosTest could not open /dev/kvm and fell back to TCG.
    # 0666 is the NixOS default for this node.
    printf '%s\n' 'KERNEL==\"kvm\", GROUP=\"kvm\", MODE=\"0666\", OPTIONS+=\"static_node=kvm\"' \
      > /etc/udev/rules.d/99-gosti-nested-kvm.rules
    # Same file name in /etc masks the packaged one; only the kvm line changes.
    sed 's#^z /dev/kvm .*#z /dev/kvm 0666 - kvm -#' \
      /usr/lib/tmpfiles.d/static-nodes-permissions.conf \
      > /etc/tmpfiles.d/static-nodes-permissions.conf
    grep -qx 'z /dev/kvm 0666 - kvm -' /etc/tmpfiles.d/static-nodes-permissions.conf
  "

  # (b) Smoke: qemu is present + reports a version (offline — the actual
  #     -enable-kvm boot needs /dev/kvm, which the BUILD container does not have;
  #     the t_incus_nested_vm gate does the real accelerated boot in a per-job
  #     container that the provider attaches /dev/kvm to).
  log "HR2: smoke — qemu-system-x86_64 --version + guest kernel present"
  "${INCUS[@]}" exec "$BLD" -- sh -c "
    set -e
    qemu-system-x86_64 --version | head -1
    ls -1 /boot/vmlinuz-* >/dev/null 2>&1 || { echo '[build-runner-image] HR2: no guest kernel staged in /boot' >&2; exit 1; }
  "
fi

# 5e. Undo the shared build-time egress IP and resolver so the published image
#     carries no stray static address and keeps its own /etc/resolv.conf (the
#     provider injects the real per-job IP via cloud-init). Always runs now —
#     step 3b's baseline git/xz install brings egress up on every build, not
#     just the nested-capability bakes.
teardown_build_egress

# 6. Record the image provenance.
REPRO_PROV=""
if [ "$REPRO" != "0" ]; then
  REPRO_PROV=" + repro-portable [HR-REPRO pin ${REPRO_PIN}]"
fi
"${INCUS[@]}" exec "$BLD" -- sh -c "
  printf 'gosti-linux-runner: %s (cloud) + actions-runner %s + cloud-init%s%s%s\n' \
    '${CLOUD_BASE}' '${RUNNER_VERSION}' \"${DOCKER:+ + docker ${DOCKER_VERSION} (${DOCKER_STORAGE_DRIVER}) [HR1 nested]}\" \"${KVM:+ + qemu-system-x86 [HR2 nested-kvm]}\" \"${REPRO_PROV}\" > /etc/gosti-linux-runner-release
"

# 7. Stop + publish, then move the runner image alias onto the new image.
#    Publish first WITHOUT the alias and swap the alias afterwards: the old
#    order (delete the aliased image, then publish under the alias) failed for
#    good whenever the delete did not go through (on ZFS a previous image's
#    dataset can stay busy while containers cloned from it run), because the
#    alias still existed and `publish --alias` refused it ("Aliases already
#    exists"). Only the alias moves now, so a busy old image cannot block the
#    new one, and launches find the alias for all but the instant of the swap.
log "stopping container + publishing image alias '$ALIAS'"
"${INCUS[@]}" stop "$BLD"
OLD_FP="$("${INCUS[@]}" image info "$ALIAS" 2>/dev/null | awk '/^Fingerprint:/ {print $2; exit}' || true)"
PUBLISH_OUT="$("${INCUS[@]}" publish "$BLD" \
  --public=false \
  description="gosti linux runner: ${CLOUD_BASE} + actions-runner ${RUNNER_VERSION} + cloud-init" 2>&1)" || {
  printf '%s\n' "$PUBLISH_OUT" >&2
  log "ERROR: incus publish of '$BLD' failed" >&2
  exit 1
}
NEW_FP="$(printf '%s\n' "$PUBLISH_OUT" | grep -oE '[0-9a-f]{64}' | tail -1)"
if [ -z "$NEW_FP" ]; then
  log "ERROR: could not read the published image fingerprint from: $PUBLISH_OUT" >&2
  exit 1
fi
"${INCUS[@]}" image set-property "$NEW_FP" gosti.recipe_revision "$RECIPE_REVISION"
# Machine-readable runner version, so fleet checks can compare what an image
# actually carries against upstream without parsing the description.
"${INCUS[@]}" image set-property "$NEW_FP" gosti.runner_version "$RUNNER_VERSION"
"${INCUS[@]}" image alias delete "$ALIAS" >/dev/null 2>&1 || true
"${INCUS[@]}" image alias create "$ALIAS" "$NEW_FP"
if [ -n "$OLD_FP" ] && [ "$OLD_FP" != "$NEW_FP" ]; then
  "${INCUS[@]}" image delete "$OLD_FP" >/dev/null 2>&1 \
    || log "WARNING: could not delete the previous image ${OLD_FP:0:12} (busy?); it stays unaliased"
fi

log "done: image '$ALIAS' built"
"${INCUS[@]}" image list "$ALIAS"
