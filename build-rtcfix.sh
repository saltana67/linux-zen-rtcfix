#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# build-rtcfix.sh - build a locally-patched linux-zen kernel package.
#
# Clones the current Arch `linux-zen` packaging repo, applies one or more local
# patches on top of the zen patch, and builds it as `linux-zen-rtcfix` so it
# installs SIDE-BY-SIDE with the stock kernel. Designed to be re-run on every
# kernel bump: it FAILS LOUDLY (never silently ships an unpatched kernel) if a
# patch stops applying because upstream moved.
#
# Patch-agnostic: drop any .patch into ./patches/ (or pass -p) and rebuild - so
# you can iterate on the fix and spin a fresh test kernel cheaply.
#
# Build and install are SEPARABLE: build unattended (no sudo), then install
# later with -U so the sudo password prompt lands while you are at the keyboard.
#
# USAGE
#   ./build-rtcfix.sh [-p FILE]... [-b installed|latest|TAG] [-s SUFFIX] [-d] [-n] [-i] [-w DIR] [-c DIR] [-o DIR]
#   ./build-rtcfix.sh -l [-s SUFFIX] [-o DIR]            # list cached built packages, then exit
#   ./build-rtcfix.sh -U [FILE] [-s SUFFIX] [-o DIR]     # install a cached package (no build), then exit
#
#   -p FILE   Patch to apply (repeatable). Default: ./patches/*.patch
#   -b WHAT   Base: 'installed' (default; match the running linux-zen),
#             'latest' (upstream HEAD), or an exact tag e.g. 7.0.10.zen1-1
#   -s SUFFIX pkgbase suffix (default: rtcfix -> linux-zen-rtcfix)
#   -d        Dev mode: append a timestamp to pkgrel so every rebuild of the
#             SAME kernel is a distinct, upgradeable version (for iterating on
#             the patch). Default (no -d) MIRRORS stock's pkgrel exactly, so
#             linux-zen-rtcfix 7.0.11.zen1-1 parallels linux-zen 7.0.11.zen1-1.
#   -n        Check only: extract + apply patches, do NOT compile (fast gate)
#   -i        Build, THEN install the built main package with `sudo pacman -U`.
#             The package is written to the output dir BEFORE the install runs,
#             so a missed/declined/timed-out sudo prompt never loses the build -
#             just finish it later with -U.
#   -l        List cached built packages in the output dir (newest first), exit.
#   -U [FILE] Install a cached package with `sudo pacman -U`, no build, then exit.
#             Installs FILE if given, else the NEWEST cached main package (and
#             prints which one it chose). This is the "install later" half of a
#             decoupled build: run plain build now, walk away, `-U` when back.
#   -w DIR    Work dir              (default ./.build)    - safe to delete
#   -c DIR    Source cache/SRCDEST  (default ./.srccache) - keeps the kernel tarball
#   -o DIR    Output dir            (default ./out)
#
# Run as a NORMAL user (makepkg refuses root). Needs: devtools, base-devel,
# pacman-contrib. Builds with -j$(nproc) regardless of makepkg.conf.
#
set -euo pipefail

PKG="linux-zen"
PATCHES=(); BASE="installed"; SUFFIX="rtcfix"
CHECK=0; INSTALL=0; DEV=0; LIST=0; UONLY=0
WORKDIR="$PWD/.build"; SRCDEST_DIR="$PWD/.srccache"; OUTDIR="$PWD/out"

while getopts "p:b:s:dnilUw:c:o:h" o; do case "$o" in
  p) PATCHES+=("$OPTARG");;
  b) BASE="$OPTARG";;
  s) SUFFIX="$OPTARG";;
  d) DEV=1;;
  n) CHECK=1;;
  i) INSTALL=1;;
  l) LIST=1;;
  U) UONLY=1;;
  w) WORKDIR="$OPTARG";;
  c) SRCDEST_DIR="$OPTARG";;
  o) OUTDIR="$OPTARG";;
  h) sed -n '/^# USAGE/,/^set -/p' "$0" | sed '/^set -/d; s/^# \{0,1\}//'; exit 0;;
  *) echo "try -h" >&2; exit 2;;
esac; done
shift $((OPTIND-1))          # leftover positional (if any) = optional FILE for -U

NEWBASE="${PKG}-${SUFFIX}"

# main packages in OUTDIR, newest first (excludes -headers/-docs). Own subshell
# so disabling pipefail for the head/grep pipe stays local.
mains_newest_first() { ( set +o pipefail
  ls -t "$OUTDIR/$NEWBASE"-*.pkg.tar.zst 2>/dev/null | grep -vE -- '-(headers|docs)-'
); }

# install one package: $1 explicit file, else newest cached. Shared by -i and -U.
install_pkg() {
  local main="${1:-}"
  if [ -z "$main" ]; then
    mapfile -t _m < <(mains_newest_first)
    main="${_m[0]:-}"
  fi
  if [ -z "$main" ] || [ ! -f "$main" ]; then
    echo "ERROR: no package to install in $OUTDIR (build one first: ./build-rtcfix.sh)." >&2
    exit 2
  fi
  echo "==> installing: $(basename "$main")  ($(du -h "$main" | cut -f1))"
  if ! sudo pacman -U "$main"; then
    {
      echo
      echo "!! pacman install did not complete (wrong password, timeout, or declined)."
      echo "!! The built package is SAFE in $OUTDIR -- nothing was lost."
      echo "!! Finish the install when ready with:   ./build-rtcfix.sh -U"
    } >&2
    exit 1
  fi
  echo "==> installed. Reboot, pick the '$NEWBASE' entry, then verify with: uname -r"
}

# ---- terminal actions: only read ./out, no clone, no build ----
if [ "$LIST" -eq 1 ]; then
  mapfile -t mains < <(mains_newest_first)
  if [ "${#mains[@]}" -eq 0 ]; then
    echo "==> no cached $NEWBASE packages in $OUTDIR  (build one first: ./build-rtcfix.sh)"
    exit 0
  fi
  echo "==> cached $NEWBASE packages in $OUTDIR (newest first):"
  for f in "${mains[@]}"; do
    mark="  "; [ "$f" = "${mains[0]}" ] && mark="* "
    printf "%s%s  %6s  %s\n" "$mark" "$(date -r "$f" '+%Y-%m-%d %H:%M')" "$(du -h "$f" | cut -f1)" "$(basename "$f")"
  done
  echo "  (* = newest; install it with: ./build-rtcfix.sh -U)"
  exit 0
fi

if [ "$UONLY" -eq 1 ]; then
  install_pkg "${1:-}"       # $1 = optional explicit FILE; empty -> newest cached
  exit 0
fi

# everything below BUILDS, and makepkg refuses to run as root.
[ "$(id -u)" -ne 0 ] || { echo "ERROR: run as a normal user, not root." >&2; exit 2; }

# default patch set: ./patches/*.patch
if [ "${#PATCHES[@]}" -eq 0 ]; then
  shopt -s nullglob; PATCHES=( "$PWD"/patches/*.patch ); shopt -u nullglob
fi
[ "${#PATCHES[@]}" -gt 0 ] || { echo "ERROR: no patches (use -p, or put them in ./patches/)." >&2; exit 2; }

# absolutise patch paths before we cd away
ABS=(); for p in "${PATCHES[@]}"; do
  [ -f "$p" ] || { echo "ERROR: no such patch: $p" >&2; exit 2; }
  ABS+=( "$(readlink -f "$p")" )
done

mkdir -p "$WORKDIR" "$SRCDEST_DIR" "$OUTDIR"
# These env vars steer makepkg without editing makepkg.conf, so the script is
# portable to a clean container too. MAKEFLAGS guarantees parallelism even if
# /etc/makepkg.conf leaves it commented out.
export SRCDEST="$SRCDEST_DIR" PKGDEST="$OUTDIR" MAKEFLAGS="-j$(nproc)"

echo "==> base=$BASE  pkgbase=$NEWBASE  patches=( ${ABS[*]##*/} )"

# ---- fresh clone of the Arch packaging repo ----
( cd "$WORKDIR" && rm -rf "$PKG" && pkgctl repo clone --protocol=https "$PKG" >/dev/null )
cd "$WORKDIR/$PKG"

# ---- pin the base version ----
case "$BASE" in
  installed)
    inst="$(pacman -Q "$PKG" | awk '{print $2}')" \
      || { echo "ERROR: $PKG not installed; use -b latest or -b TAG." >&2; exit 2; }
    echo "==> matching installed $PKG = $inst"
    git checkout -q "$inst" 2>/dev/null \
      || { echo "ERROR: tag '$inst' not in $PKG repo (pruned?). Try -b latest." >&2; exit 2; }
    ;;
  latest) echo "==> building upstream HEAD (main)";;
  *) git checkout -q "$BASE" \
       || { echo "ERROR: cannot checkout '$BASE'." >&2; exit 2; }
     echo "==> checked out $BASE";;
esac

# ---- import the source-signing keys (idempotent; shipped in the repo) ----
gpg --quiet --import keys/pgp/*.asc 2>/dev/null || true

# ---- transforms (the manual steps, automated) ----
up_pkgrel="$(grep -Po '^pkgrel=\K.*' PKGBUILD)"
if [ "$DEV" -eq 1 ]; then
  newrel="${up_pkgrel}.$(date +%m%d%H%M)"   # dev: unique per build -> distinct uname, each rebuild upgrades
else
  newrel="${up_pkgrel}"                       # mirror stock pkgrel exactly (clean parallel of linux-zen)
fi
sed -i "s/^pkgbase=.*/pkgbase=${NEWBASE}/" PKGBUILD
sed -i "s/^pkgrel=.*/pkgrel=${newrel}/"    PKGBUILD

# copy patches in, then inject their filenames into source=() before its ')'
bns=(); for p in "${ABS[@]}"; do cp "$p" .; bns+=( "$(basename "$p")" ); done
awk -v list="$(printf '%s\n' "${bns[@]}")" '
  /^source=\(/ { print; insrc=1; next }
  insrc && /^[[:space:]]*\)/ {
    n = split(list, A, "\n")
    for (i = 1; i <= n; i++) if (A[i] != "") print "  " A[i]
    insrc = 0
  }
  { print }
' PKGBUILD > PKGBUILD.tmp && mv PKGBUILD.tmp PKGBUILD

echo "==> regenerating checksums (updpkgsums) ..."
updpkgsums

echo "==> PKGBUILD now:"; grep -nE '^(pkgbase|pkgver|pkgrel)=' PKGBUILD
echo "==> source[] patch lines:"; grep -nE "$(printf '%s|' "${bns[@]}")XXX_NONE" PKGBUILD || true
echo

run_make() {
  if ! makepkg "$@"; then
    {
      echo
      echo "!! makepkg FAILED."
      echo "!! If it died in prepare() with 'Hunk FAILED' / patch errors, the"
      echo "!! kernel moved and a patch no longer applies to this version."
      echo "!! Rebase the patch against the new source and retry."
    } >&2
    exit 1
  fi
}

if [ "$CHECK" -eq 1 ]; then
  echo "==> CHECK ONLY: download + extract + apply patches, no compile ..."
  run_make -o          # -o/--nobuild runs prepare() (where patches apply), then stops
  echo "==> OK: all patches apply cleanly."
  exit 0
fi

echo "==> building $NEWBASE $newrel  (the ~30-45 min part) ..."
run_make -s

echo "==> packages in $OUTDIR:"
ls -1 "$OUTDIR/$NEWBASE"-*.pkg.tar.zst

# Build is done and the package is on disk. Only now do we touch sudo, so an
# unattended build never blocks on a password prompt you would miss; -i just
# chains straight into the shared installer (which fails safe, pointing at -U).
if [ "$INSTALL" -eq 1 ]; then
  install_pkg
else
  echo "==> not installed (no -i). Install when ready with: ./build-rtcfix.sh -U"
fi
