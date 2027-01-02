#!/usr/bin/env bash
# Builds Sparrow packages in order and puts them in a local pacman repo.
#
#   bash build.sh --check batch1   list missing source files, build nothing
#   bash build.sh batch1           build one batch
#   bash build.sh all              build everything
#   bash build.sh zlib xz          build only these
#   bash build.sh --urls zlib xz   print the source files they need, build nothing
#
# Finished packages are skipped, so after a failure run the same command again.
# Add --force to rebuild them, or --tests to run each package's own tests.
# Run it as root: it switches to the user "builder", because makepkg refuses root.
set -euo pipefail
umask 022
# Some tools live in /usr/sbin, which a normal user does not search by default.
export PATH=/usr/bin:/usr/sbin
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=${WORK:-/build}
sources=${SOURCES:-/sources}
user=${BUILD_USER:-builder}
# The recipes are in ../packages in the Git repo, and in recipes/ in the older archive.
recipes=$here/recipes
[[ -d $recipes ]] || recipes=$(cd "$here/../packages" && pwd)

check=0 urls=0 force=0 tests=0 want=()
for a in "$@"; do
  case $a in
    --check) check=1 ;;
    --urls) urls=1 ;;
    --force) force=1 ;;
    --tests) tests=1 ;;
    -*) echo "unknown option: $a" >&2; exit 2 ;;
    *) want+=("$a") ;;
  esac
done
(( ${#want[@]} )) || { sed -n '2,13s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 2; }

if (( EUID == 0 )); then
  id "$user" >/dev/null 2>&1 || { echo "there is no user called $user" >&2; exit 1; }
  install -d -o "$user" "$work" "$work"/{src,obj,log,repo}
  printf -v cmd '%q ' env "WORK=$work" "SOURCES=$sources" bash "$here/build.sh" "$@"
  exec su "$user" -c "$cmd"
fi

# ---- choose packages, always in build order
names=()
while read -r name batch group; do
  [[ -z $name || $name == \#* ]] && continue
  for w in "${want[@]}"; do
    if [[ $w == all || $w == "batch$batch" || $w == "$group" || $w == "$name" ]]; then
      names+=("$name"); break
    fi
  done
done < "$here/packages.list"
for w in "${want[@]}"; do
  [[ $w =~ ^(all|base|build|batch[0-9]+)$ ]] && continue
  [[ -f $recipes/$w/PKGBUILD ]] || { echo "no recipe called $w" >&2; exit 2; }
done
(( ${#names[@]} )) || { echo "nothing matches: ${want[*]}" >&2; exit 2; }

# ---- print what has to be downloaded, one "file address" pair per line
if (( urls )); then
  for n in "${names[@]}"; do
    while read -r s; do
      file=${s%%::*} url=${s#*::}
      [[ $s == *::* ]] || file=${s##*/}
      [[ $url != *://* ]] || echo "$file $url"
    done < <(cd "$recipes/$n"; source ./PKGBUILD; printf '%s\n' "${source[@]}")
  done | sort -u
  exit 0
fi

# ---- find the source files that were downloaded earlier
shopt -s nullglob
for f in "$sources"/*.{tar.*,tgz,patch,zip} "$sources"/m3/*.{tar.*,tgz,patch}; do
  ln -sf "$f" "$work/src/"
done
shopt -u nullglob
missing=()
for n in "${names[@]}"; do
  while read -r s; do
    file=${s%%::*} url=${s#*::}
    [[ $s == *::* ]] || file=${s##*/}
    [[ $url == *://* ]] || continue
    [[ -e $work/src/$file ]] || missing+=("$file $url")
  done < <(cd "$recipes/$n"; source ./PKGBUILD; printf '%s\n' "${source[@]}")
done
if (( ${#missing[@]} )); then
  printf 'wget -nc -O %s %s\n' $(printf '%s\n' "${missing[@]}" | sort -u) > "$work/get-missing.sh"
  echo "${#missing[@]} source files are missing:"
  printf '  %s\n' "${missing[@]%% *}"
  echo "Their download commands are in $work/get-missing.sh"
  exit 1
fi
echo "${#names[@]} packages, all source files present"
(( check )) && exit 0

# ---- build
export PKGDEST=$work/repo SRCDEST=$work/src BUILDDIR=$work/obj LOGDEST=$work/log
opts=(--config "$here/makepkg.conf" --nodeps --force --clean --noconfirm)
(( tests )) && opts+=(--check) || opts+=(--nocheck)
i=0 built=0 begin=$SECONDS
for n in "${names[@]}"; do
  i=$((i+1))
  cd "$recipes/$n"
  # Same names makepkg gives its files, worked out here because it is much faster.
  mapfile -t out < <(source ./PKGBUILD
    for p in "${pkgname[@]}"; do
      echo "$work/repo/$p-$pkgver-$pkgrel-${arch[0]}.pkg.tar.zst"; done)
  done_=1
  for p in "${out[@]}"; do [[ -f $p ]] || done_=0; done
  if (( done_ && ! force )); then
    printf '[%d/%d] %-18s already built\n' $i ${#names[@]} "$n"; continue
  fi
  printf '[%d/%d] %-18s ' $i ${#names[@]} "$n"
  t=$SECONDS
  # makepkg writes into the recipe folder, so build from a copy.
  rm -rf "$work/obj/$n" "$work/obj/recipe-$n"
  cp -r "$recipes/$n" "$work/obj/recipe-$n"
  cd "$work/obj/recipe-$n"
  if ! makepkg "${opts[@]}" > "$work/log/$n.log" 2>&1 < /dev/null; then
    echo "FAILED after $((SECONDS-t))s"
    echo "---- lines that look like the cause"
    grep -nE '\*\*\*|: error:|Error [0-9]|No such file|not found|FAILED' "$work/log/$n.log" | tail -8 | cut -c1-300 || true
    echo "---- last 25 lines of $work/log/$n.log"
    tail -25 "$work/log/$n.log"
    exit 1
  fi
  cd "$work"; rm -rf "$work/obj/$n" "$work/obj/recipe-$n"
  # When the same version is already listed, repo-add -R deletes the new file, so
  # take it off the list first.
  db=$work/repo/sparrow.db.tar.gz
  for p in "${out[@]}"; do
    e=$(basename "$p"); e=${e%-*}
    [[ ! -f $db ]] || ! bsdtar -tf "$db" | grep -xF "$e/" >/dev/null ||
      repo-remove -q "$db" "${e%-*-*}" >> "$work/log/$n.log" 2>&1
  done
  repo-add -q -R "$db" "${out[@]}" >> "$work/log/$n.log" 2>&1
  built=$((built+1))
  echo "ok, $((SECONDS-t))s"
done
echo "Built $built, $(( (SECONDS-begin)/60 )) min. Packages are in $work/repo"
