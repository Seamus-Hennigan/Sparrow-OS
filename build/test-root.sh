#!/usr/bin/env bash
# Installs built packages into an empty folder with pacman, then checks them.
# Nothing outside that folder changes. Run as root:
#
#   bash test-root.sh                    every base package built so far
#   bash test-root.sh bash coreutils     only these and what they need
set -euo pipefail
umask 022
# Some tools live in /usr/sbin, which a normal user does not search by default.
export PATH=/usr/bin:/usr/sbin
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=${WORK:-/build}
root=$work/testroot
(( EUID == 0 )) || { echo "run as root" >&2; exit 1; }
[[ -f $work/repo/sparrow.db ]] || { echo "no packages yet: run build.sh first" >&2; exit 1; }
if findmnt -rn -o TARGET 2>/dev/null | grep -q "^$root"; then
  echo "something is still mounted under $root" >&2; exit 1
fi

pkgs=("$@")
if (( ! $# )); then
  mapfile -t built < <(bsdtar -xOf "$work/repo/sparrow.db" '*/desc' | sed -n '/^%NAME%$/{n;p}')
  while read -r name _ group; do
    [[ $group == base || $name == gcc ]] || continue
    [[ $name == gcc ]] && name=gcc-libs
    [[ " ${built[*]} " == *" $name "* ]] && pkgs+=("$name")
  done < <(grep -v '^#' "$here/packages.list")
fi

rm -rf --one-file-system "$root"
mkdir -p "$root"/var/{lib/pacman,cache/pacman/pkg,log}
mkdir -p "$work"/none/{hooks,gnupg}
# The packages were made a moment ago on this machine and are not signed yet,
# so this one settings file accepts them. /etc/pacman.conf is not touched.
cat > "$work/test-pacman.conf" <<CONF
[options]
Architecture = x86_64
SigLevel = Never
[sparrow]
Server = file://$work/repo
CONF
pac=(pacman --root "$root" --dbpath "$root/var/lib/pacman" --cachedir "$work/repo"
     --hookdir "$work/none/hooks" --gpgdir "$work/none/gnupg"
     --logfile "$root/var/log/pacman.log" --config "$work/test-pacman.conf" --noconfirm)
"${pac[@]}" -Sy "${pkgs[@]}" > "$work/log/test-root.log" 2>&1 || {
  echo "FAIL  pacman could not install them:"; tail -25 "$work/log/test-root.log"; exit 1; }

fail=0
ok()  { echo "ok    $*"; }
bad() { echo "FAIL  $*"; fail=1; }
ok "$("${pac[@]}" -Q | wc -l) packages installed, $(du -sm "$root" | cut -f1) MB"

n=$("${pac[@]}" -Qkk 2>&1 | grep -vc ', 0 altered files$' || true)
if (( n == 0 )); then ok "every file matches its package"
else bad "$n lines about changed files:"; "${pac[@]}" -Qkk 2>&1 | grep -v ', 0 altered files$' | head; fi

# Some libraries live in private folders, such as /usr/lib/systemd.
have=$(find "$root"/usr/{lib,libexec} -name '*.so*' -printf '%f\n' | sort -u)
lost=$(while read -r f; do
    readelf -d "$f" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' | while read -r lib; do
      grep -qxF -- "$lib" <<< "$have" || echo "${f#"$root"} needs $lib"; done || true
  done < <(find "$root"/usr/{bin,sbin,lib,libexec} -type f \( -perm -100 -o -name '*.so*' \)) | sort -u)
if [[ -z $lost ]]; then ok "every program finds its libraries"
else bad "missing libraries:"; head -20 <<< "$lost"; fi

# A program configured for /usr/bin/NAME fails later if NAME is in /usr/sbin.
wrong=$(python3 -I - "$root" <<'PY'
import os, re, sys
r = sys.argv[1]
have = {k: set(os.listdir(f'{r}/usr/{k}')) for k in ('bin', 'sbin')}
look = re.compile(rb'(?<![\w.])/usr/(s?bin)/([\w.+-]+)')
for top in ('usr/bin', 'usr/sbin', 'usr/lib', 'usr/libexec', 'usr/share/makepkg', 'etc'):
    for d, _, files in os.walk(f'{r}/{top}'):
        for f in files:
            p = os.path.join(d, f)
            if os.path.islink(p) or not os.path.isfile(p): continue
            found = {(k.decode(), n.decode()) for k, n in look.findall(open(p, 'rb').read())}
            for k, n in sorted(found):
                other = 'sbin' if k == 'bin' else 'bin'
                # A program that knows both places, such as a list of shells, is fine.
                if n not in have[k] and n in have[other] and (other, n) not in found:
                    print(f'{p[len(r):]} uses /usr/{k}/{n}, which is in /usr/{other}')
PY
) || bad "the program path check could not run"
if [[ -z $wrong ]]; then ok "no program path points to the wrong folder"
else bad "wrong program paths:"; head -20 <<< "$wrong"; fi

hits=$(grep -rlaF -e "$work/obj" "$root/usr" "$root/etc" 2>/dev/null || true)
if [[ -z $hits ]]; then ok "no build folder path left in any file"
else echo "note  build folder path found in:"; sed "s|$root|  |" <<< "$hits" | head -10; fi

if [[ -x $root/usr/bin/bash && -x $root/usr/bin/ls ]]; then
  if out=$(chroot "$root" /usr/bin/env -i PATH=/usr/bin:/usr/sbin HOME=/root LC_ALL=en_US.UTF-8 \
      /bin/bash -ec '. /etc/os-release; n=$(ls /usr/bin | wc -l); echo "$PRETTY_NAME, bash $BASH_VERSION, $n commands"' 2>&1)
  then ok "runs on its own: $out"; else bad "chroot: $out"; fi
fi
todo=0
if (( ! $# )); then
  while read -r name _ group; do
    [[ $group != base || " ${pkgs[*]} " == *" $name "* ]] || todo=$((todo+1))
  done < <(grep -v '^#' "$here/packages.list")
  if (( todo )); then echo "note  $todo base packages are not built yet, so this checks only part of the base"; fi
fi
if (( fail )); then echo "RESULT: PROBLEMS"; else echo "RESULT: GOOD"; fi
exit $fail
