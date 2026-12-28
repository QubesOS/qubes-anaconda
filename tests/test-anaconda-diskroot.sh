#!/bin/bash
# Run dracut/anaconda-diskroot against fake devices, before and after the
# patch "Check the install medium before using it".
#
# The scripts are the upstream ones from the source tarball plus this
# repository's patches. They run unmodified in a chroot; only the device
# tools and dracut's own library are stand-ins. Needs root (chroot, mknod)
# and the source tarball:
#
#   make get-sources FETCH_CMD='curl -fsSLo'
#   tests/test-anaconda-diskroot.sh [-v]     # -v prints each run's events
set -eu

top=$(cd "$(dirname "$0")/.." && pwd)
tarball=$top/anaconda-$(cat "$top/version").tar.bz2
if [ "$(id -u)" != 0 ] || [ ! -f "$tarball" ]; then
    echo "SKIP: needs root and $tarball" >&2
    exit 77
fi
verbose=${1:-}
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
R=$T/root
fail=0

# "before" is the patch queue without the patch under test, "after" has it.
# If the queue has no such patch, both are the whole queue and the "after:"
# checks fail.
save() { mkdir "$T/$1"; cp "$T"/src/dracut/{anaconda-diskroot,anaconda-lib.sh,fetch-updates-disk} "$T/$1"; }
mkdir "$T/src"
tar -xjf "$tarball" -C "$T/src" --strip-components=1
for p in "$top"/[0-9][0-9][0-9][0-9]-*.patch; do
    case $p in *-Check-the-install-medium-before-using-it.patch) save before ;; esac
    patch -s -p1 --fuzz=0 --no-backup-if-mismatch -d "$T/src" < "$p"
done
[ -d "$T/before" ] || save before
save after

# A chroot with bash as sh, stand-ins for the device tools and a minimal
# dracut library. Each device is a block node in /dev with a fixture in /fx.
mkdir -p "$R"/{bin,sbin,lib,etc,dev,tmp,proc,stub,fx}
: > "$R/proc/mounts"
for b in bash cat cp grep ln mkdir readlink rm rmdir; do
    cp -L "$(command -v "$b")" "$R/bin/"
    ldd "$R/bin/$b" | grep -o '/[^ ]*' | while read -r l; do cp --parents -L "$l" "$R"; done
done
ln -s bash "$R/bin/sh"
mknod -m 666 "$R/dev/null" c 1 3
cat > "$R/stub/m" <<'EOF'
#!/bin/sh
case ${0##*/} in
blkid)   cat "/fx/${5##*/}/fstype" ;;
mount)   echo "mount ${3##*/}" >> /log; cp -a "/fx/${3##*/}/tree/." "$4" ;;
umount)  rm -rf "${1:?}"/* ;;
udevadm) case $3 in path) echo "/devices/${5##*/}" ;; *) echo DEVTYPE=disk ;; esac ;;
sleep)   echo "sleep $1" >> /log ;;
plymouth) ;;
dmsquash-live-root) echo "stage2 $(cat "$1")" >> /log; ln -s null /dev/root ;;
systemctl)
    u=${4:-$2}; u=${u#checkisomd5@dev-}; u=${u%.service}; rc=$(cat "/fx/$u/rc")
    case $1$2 in
    start*) echo "checkisomd5 $u" >> /log ;;
    -pExecMainStatus) echo "ExecMainStatus=$rc" ;;
    *) [ "$rc" = 1 ] && echo ActiveState=failed || echo ActiveState=inactive ;;
    esac ;;
esac
EOF
chmod +x "$R/stub/m"
for n in blkid mount umount udevadm sleep systemctl; do ln -s m "$R/stub/$n"; done
ln -s /stub/m "$R/sbin/dmsquash-live-root"
ln -s /stub/m "$R/bin/plymouth"
touch "$R/lib/img-lib.sh" "$R/lib/url-lib.sh"
cat > "$R/lib/dracut-lib.sh" <<'EOF'
info() { echo "info $*" >> /log; }
warn() { echo "warn $*" >> /log; }
die() { echo "die $*" >> /log; exit 1; }
getarg() { local t; for t in $(cat /etc/cmdline); do case $t in "$1"*) echo "${t#"$1"}"; return 0 ;; esac; done; return 1; }
getargbool() { getarg "$2" > /dev/null; }
splitsep() { local IFS=$1; read -r "${@:3}" <<< "$2"; }
str_starts() { [ "${1#"$2"}" != "$1" ]; }
dev_unit_name() { local d=${1#/}; echo "${d//\//-}"; }
mkuniqdir() { mkdir -p "$1/$2.1"; echo "$1/$2.1"; }
unpack_img() { mkdir -p "$2"; cp "$1" "$2"; }
EOF
cat > "$R/jobs" <<'EOF'
export PATH=/stub:/bin hookdir=/hooks NEWROOT=/sysroot DRACUT_SYSTEMD=1
if [ "$1" = updates ]; then shift; /sbin/fetch-updates-disk "$@"; exit; fi
for d; do /sbin/anaconda-diskroot "/dev/$d" ""; echo "rc $d $?" >> /log; done
EOF

# dev NAME FSTYPE MEDIA-CHECK-RESULT STAGE2-TEXT. The ISO label is 19 bytes,
# too long for an ext4, xfs or vfat label.
n=0
dev() {
    mknod "$R/dev/$1" b 7 $((n++))
    mkdir -p "$R/fx/$1/tree/images"
    echo "$2" > "$R/fx/$1/fstype"; echo "$3" > "$R/fx/$1/rc"; echo "$4" > "$R/fx/$1/tree/images/install.img"
}
dev partition btrfs   0 STRAY
dev medium    iso9660 0 REAL
dev corrupt   iso9660 1 CORRUPT
mkdir "$R/fx/partition/tree/images/RHupdates"
touch "$R/fx/partition/tree/images"/{RHupdates/x,updates.img,product.img}

# run ARM CMDLINE DEVICE...: one anaconda-diskroot job per device, in order
run() {
    local arm=$1; shift
    rm -rf "$R"/{updates,run,hooks}; rm -f "$R/dev/root"
    mkdir -p "$R"/{updates,run/install/repo,hooks/mount}
    echo "inst.repo=hd:LABEL=QUBES-R4-3-2-X86-64 $1" > "$R/etc/cmdline"; shift
    : > "$R/log"
    cp "$T/$arm"/{anaconda-diskroot,fetch-updates-disk} "$R/sbin/"; cp "$T/$arm/anaconda-lib.sh" "$R/lib/"
    chroot "$R" /bin/bash /jobs "$@"
    if [ "$verbose" = -v ]; then sed 's/^/        /' "$R/log"; fi
}
has() { grep -qx -- "$1" "$R/log"; }
line() { grep -nxm1 -- "$1" "$R/log" | cut -d: -f1; }
not() { ! "$@"; }
unpacked() { [ -e "$R/updates/x" ] && [ -e "$R/updates/updates.img" ] && [ -e "$R/updates/product.img" ]; }
nothing_unpacked() { [ -z "$(ls -A "$R/updates")" ]; }
t() { local msg=$1; shift; if "$@"; then echo "  ok    $msg"; else echo "  FAIL  $msg"; fail=1; fi; }

echo "btrfs partition with the ISO label probed first, rd.live.check"
run before rd.live.check partition medium
t "before: its stage2 and updates are used"        has "stage2 STRAY"
t "before: no media check"                         not has "checkisomd5 partition"
t "before: updates unpacked"                       unpacked
t "before: the install medium is turned away"      not has "mount medium"
run after rd.live.check partition medium
t "after:  the partition is not mounted"           not has "mount partition"
t "after:  nothing is unpacked from it"            nothing_unpacked
t "after:  the boot error report says why"        grep -q "Ignoring /dev/partition: ." "$R/run/anaconda/initrd_errors.txt"
t "after:  the install medium is used"             has "stage2 REAL"
t "after:  after its media check"                  test "$(line "checkisomd5 medium")" -lt "$(line "mount medium")"

echo "medium that fails the media check, rd.live.check"
run after rd.live.check corrupt
t "after:  the check starts"                       has "checkisomd5 corrupt"
t "after:  and fails"                              has "die Media check failed!"
t "after:  before anything is mounted"             not has "mount corrupt"

echo "same partition probed first, no rd.live.check"
run before "" partition medium
t "before: updates unpacked"                       unpacked
run after "" partition medium
t "after:  the partition is still used"            has "stage2 STRAY"
t "after:  but nothing is unpacked from it"        nothing_unpacked

echo "explicit disk fetch (fetch-updates-disk) is unchanged"
for arm in before after; do
    run $arm "" updates /dev/partition /images/updates.img
    t "$arm: the named updates.img is unpacked"    test -e "$R/updates/updates.img"
done

[ "$fail" = 0 ] && echo "all passed"
exit "$fail"
