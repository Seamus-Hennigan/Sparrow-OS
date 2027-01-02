#!/usr/bin/env bash
# Installs the finished packages onto an empty disk that starts on BIOS and UEFI.
# ERASES THE DISK YOU NAME. Run as root:
#
#   bash install-disk.sh /dev/vdc
#
# Set TIMEZONE, NEWHOST or KERNEL_ARGS before the command to change those.
set -euo pipefail
umask 022
# Some tools live in /usr/sbin, which a normal user does not search by default.
export PATH=/usr/bin:/usr/sbin
work=${WORK:-/build}
disk=${1:?which disk? For example /dev/vdc}
m=$work/disk
tz=${TIMEZONE:-America/New_York}
name=${NEWHOST:-sparrow}
(( EUID == 0 )) || { echo "run as root" >&2; exit 1; }
[[ -b $disk ]] || { echo "$disk is not a disk" >&2; exit 1; }
[[ -f $work/repo/sparrow.db ]] || { echo "no packages in $work/repo" >&2; exit 1; }

# Refuse any disk that is in use, has partitions, or holds a filesystem.
sys=/sys/class/block/$(basename "$(readlink -f "$disk")")
[[ -e $sys && ! -e $sys/partition ]] || { echo "$disk is not a whole disk" >&2; exit 1; }
if compgen -G "$sys/*/partition" >/dev/null || [[ -n $(wipefs -n "$disk") ]] ||
   grep -q "^$disk" /proc/mounts; then
  echo "$disk already has something on it, so nothing was changed." >&2
  echo "This script only uses empty disks." >&2; exit 1
fi
size=$(( $(cat "$sys/size") / 2097152 ))
(( size >= 6 )) || { echo "$disk is smaller than 6 GB" >&2; exit 1; }
read -rp "Everything on $disk ($size GB) will be erased. Type $disk to go on: " answer
[[ $answer == "$disk" ]] || { echo "Stopped. Nothing was changed."; exit 1; }

cleanup() { umount -R "$m" 2>/dev/null || true; }
trap cleanup EXIT

echo "== partitions"
sfdisk -q --label gpt "$disk" <<'P'
size=1M, type=21686148-6449-6E6F-744E-656564454649, name=bios
size=512M, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name=efi
type=4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709, name=sparrow
P
udevadm settle 2>/dev/null || sleep 2
partx -u "$disk" 2>/dev/null || true      # in case the kernel did not notice
p=$disk; [[ $disk == *[0-9] ]] && p=${disk}p
for _ in 1 2 3 4 5; do [[ -b ${p}3 ]] && break; sleep 1; done
[[ -b ${p}3 ]] || { echo "the new partitions did not appear in /dev" >&2; exit 1; }
mkfs.ext4 -q -L sparrow -O ^metadata_csum_seed "${p}3"
mkdir -p "$m"; mount "${p}3" "$m"

echo "== packages"
mkdir -p "$m"/var/{lib/pacman,cache/pacman/pkg,log}
mkdir -p "$work"/none/{hooks,gnupg}
cat > "$work/install-pacman.conf" <<CONF
[options]
Architecture = x86_64
SigLevel = Never
[sparrow]
Server = file://$work/repo
CONF
pacman --root "$m" --dbpath "$m/var/lib/pacman" --cachedir "$work/repo" \
  --hookdir "$work/none/hooks" --gpgdir "$work/none/gnupg" \
  --logfile "$m/var/log/pacman.log" --config "$work/install-pacman.conf" \
  --noconfirm -Sy sparrow-base sparrow-release > "$work/log/install-disk.log" 2>&1 ||
  { tail -25 "$work/log/install-disk.log"; exit 1; }

# From here on, only the new system's own programs are used.
for d in dev proc sys; do mount --rbind "/$d" "$m/$d"; mount --make-rslave "$m/$d"; done
mount -t tmpfs tmpfs "$m/run"
in_new() { chroot "$m" /usr/bin/env -i PATH=/usr/bin:/usr/sbin HOME=/root TERM="${TERM:-linux}" "$@"; }

echo "== settings"
in_new mkfs.fat -F32 -n EFI "${p}2" >/dev/null
mkdir -p "$m/boot/efi"; mount "${p}2" "$m/boot/efi"
# Asked from the disk itself: there is no udev in here to keep a list.
root_uuid=$(blkid -p -s UUID -o value "${p}3")
efi_uuid=$(blkid -p -s UUID -o value "${p}2")
root_part=$(sfdisk --part-uuid "$disk" 3 | tr 'A-Z' 'a-z')
cat > "$m/etc/fstab" <<F
UUID=$root_uuid  /          ext4  defaults                                  0 1
UUID=$efi_uuid                             /boot/efi  vfat  defaults,umask=0077,codepage=437,iocharset=iso8859-1  0 2
F
echo "$name" > "$m/etc/hostname"
echo LANG=en_US.UTF-8 > "$m/etc/locale.conf"
echo FONT=Lat2-Terminus16 > "$m/etc/vconsole.conf"
ln -sf "/usr/share/zoneinfo/$tz" "$m/etc/localtime"
ln -sf /run/systemd/resolve/stub-resolv.conf "$m/etc/resolv.conf"
: > "$m/etc/machine-id"        # an empty one is filled in at the first start
in_new systemctl preset-all >/dev/null 2>&1

echo "== bootloader"
in_new grub-install --target=i386-pc "$disk" 2>&1 | tail -1
in_new grub-install --target=x86_64-efi --efi-directory=/boot/efi --removable --no-nvram 2>&1 | tail -1
in_new grub-install --target=i386-efi --efi-directory=/boot/efi --removable --no-nvram 2>&1 | tail -1
cat > "$m/boot/grub/grub.cfg" <<G
set default=0
set timeout=3
insmod part_gpt
insmod ext2
insmod all_video
search --no-floppy --fs-uuid --set=root $root_uuid
menuentry "Sparrow OS" {
  linux /boot/vmlinuz-sparrow root=PARTUUID=$root_part ro ${KERNEL_ARGS:-}
}
G

if [[ -n ${ROOT_PASSWORD_HASH:-} ]]; then
  in_new usermod -p "$ROOT_PASSWORD_HASH" root
else
  echo "== choose the root password for the new system"
  in_new passwd root
fi
sync
echo "$(df -h --output=used "$m" | tail -1 | tr -d ' ') used. $disk is ready: shut down and start from it."
