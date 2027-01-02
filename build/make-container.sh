#!/usr/bin/env bash
# Packs finished packages into one file that GitHub builds packages in.
# Run it as root on a Sparrow system that has built every package:
#
#   bash make-container.sh
#
# It makes two files in /build/container and changes nothing else:
#   build-container.tar.zst       the container
#   build-container-sources.tar   the source files its programs were built from
# The licenses of GCC, Bash and others ask for the second when sharing the first.
set -euo pipefail
umask 022
# Some tools live in /usr/sbin, which a normal user does not search by default.
export PATH=/usr/bin:/usr/sbin
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=${WORK:-/build}
out=$work/container
root=$out/root
(( EUID == 0 )) || { echo "run as root" >&2; exit 1; }
[[ -f $work/repo/sparrow.db ]] || { echo "no packages in $work/repo: run build.sh first" >&2; exit 1; }
if findmnt -rn -o TARGET 2>/dev/null | grep -q "^$root"; then
  echo "something is still mounted under $root" >&2; exit 1
fi

# Everything except what only a real computer needs to start.
mapfile -t built < <(bsdtar -xOf "$work/repo/sparrow.db" '*/desc' | sed -n '/^%NAME%$/{n;p}')
missing=()
while read -r name _; do
  [[ " ${built[*]} " == *" $name "* ]] || missing+=("$name")
done < <(grep -v '^#' "$here/packages.list")
(( ! ${#missing[@]} )) || { echo "not built yet: ${missing[*]}" >&2; exit 1; }
pkgs=()
for p in "${built[@]}"; do
  case $p in linux|grub|sparrow-base) ;; *) pkgs+=("$p") ;; esac
done

echo "== installing ${#pkgs[@]} packages into an empty folder"
rm -rf --one-file-system "$root"
mkdir -p "$root"/var/{lib/pacman,cache/pacman/pkg,log} "$out"/none/{hooks,gnupg}
cat > "$out/pacman.conf" <<CONF
[options]
Architecture = x86_64
SigLevel = Never
[sparrow]
Server = file://$work/repo
CONF
pacman --root "$root" --dbpath "$root/var/lib/pacman" --cachedir "$work/repo" \
  --hookdir "$out/none/hooks" --gpgdir "$out/none/gnupg" --logfile "$out/install.log" \
  --config "$out/pacman.conf" --noconfirm -Sy "${pkgs[@]}" > "$out/pacman.out" 2>&1 ||
  { tail -25 "$out/pacman.out"; exit 1; }

echo "== settings"
# makepkg refuses to run as root, so packages are built by this user.
chroot "$root" /usr/sbin/groupadd -g 1000 builder
chroot "$root" /usr/sbin/useradd -u 1000 -g 1000 -m -s /bin/bash builder
echo "== checking"
# Find a broken container here, and not halfway through a build on GitHub.
in_it() { chroot "$root" /usr/bin/env -i PATH=/usr/bin:/usr/sbin HOME=/home/builder LC_ALL=C.UTF-8 "$@"; }
bad=0
while read -r f; do
  IFS= read -r line < "$f" 2>/dev/null || continue
  [[ $line == '#!'* ]] || continue
  read -r prog _ <<< "${line#'#!'}"
  # Links must be followed from inside the container.
  in_it /usr/bin/test -x "$prog" || { echo "${f#"$root"} needs $prog, which is missing"; bad=1; }
done < <(grep -rlIs -m1 '^#!' "$root"/usr/{bin,sbin})
warn=$(while read -r f; do
    in_it /usr/bin/ldd "$f" 2>&1 | grep -E 'not found|no version information' | sed "s|^|$f: |" || true
  done < <(cd "$root" && find usr/bin usr/sbin usr/lib -maxdepth 1 -type f \( -perm -100 -o -name '*.so*' \) -printf '/%p\n') | sort -u)
[[ -z $warn ]] || { grep 'not found' <<< "$warn" | head -20 || true; head -5 <<< "$warn"; bad=1; }
echo 'int main(void){return 0;}' > "$root/tmp/t.c"
in_it /bin/bash -ec 'gcc -o /tmp/t /tmp/t.c -lreadline -lncursesw -lcrypto -lz; /tmp/t
  g++ --version; makepkg --version; pip3 --version; meson --version; ninja --version; perl -v; pkgconf --version; fakeroot true' >/dev/null || bad=1
rm -f "$root"/tmp/t "$root"/tmp/t.c
(( ! bad )) || { echo "the container is broken, so it was not packed" >&2; exit 1; }
# Nothing that belongs to one machine may end up in the file.
[[ ! -e $root/etc/pacman.d/gnupg ]] || { echo "a pacman keyring is in the container" >&2; exit 1; }
rm -rf "$root"/var/lib/pacman/sync "$root"/var/cache/pacman/pkg
rm -f "$root"/etc/machine-id "$root"/etc/{passwd,group,shadow,gshadow,subuid,subgid}-

echo "== packing"
tar -C "$root" --sort=name --numeric-owner --acls --xattrs -cf - . |
  zstd -q -f -T0 -12 -o "$out/build-container.tar.zst"
# The sources of the kernel and GRUB are in here too. That does no harm.
bash "$here/build.sh" --urls all | cut -d' ' -f1 |
  tar -C "$work/src" -chf "$out/build-container-sources.tar" -T -
size=$(du -sm "$root" | cut -f1)
rm -rf --one-file-system "$root"
echo "$size MB unpacked, $(du -m "$out/build-container.tar.zst" | cut -f1) MB packed"
echo "Sources: $(du -m "$out/build-container-sources.tar" | cut -f1) MB"
echo "File:   $out/build-container.tar.zst"
echo "SHA256: $(sha256sum "$out/build-container.tar.zst" | cut -d' ' -f1)"
