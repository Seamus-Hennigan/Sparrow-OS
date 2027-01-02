#!/usr/bin/env bash
# Builds packages inside the Sparrow container. GitHub runs this, and anyone
# with Docker can run the same thing at home:
#
#   bash build/ci.sh all          every package, then the checks and a new container
#   bash build/ci.sh zlib xz      only these
#   bash build/ci.sh --changed OLD_COMMIT   what changed since that commit
#
# Downloads happen out here. The builds run in the container without a network,
# so a recipe can only use files that are listed in it with a checksum.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
out=${OUT:-$PWD/out}
source build/container.env
for tool in docker git curl zstd; do
  command -v "$tool" >/dev/null || { echo "$tool is not installed" >&2; exit 1; }
done
say() { echo; echo "== $*"; }

# ---- every recipe folder must be in the build order, or it would be skipped
listed=$(awk '!/^#/ && NF { print $1 }' build/packages.list | sort)
folders=$(for d in packages/*/; do basename "$d"; done | sort)
if [[ $listed != "$folders" ]]; then
  echo "packages/ and build/packages.list don't match (< list, > folders):" >&2
  diff <(echo "$listed") <(echo "$folders") >&2 || true
  exit 1
fi

# ---- choose packages
if [[ ${1:-} == --changed ]]; then
  old=${2:?which commit?}
  if ! git cat-file -e "$old^{commit}" 2>/dev/null; then
    echo "commit $old is not here, so everything gets built"; set -- all
  else
    files=$(git diff --name-only "$old" HEAD)
    # These affect every package.
    if grep -qxE 'build/(container\.env|makepkg\.conf|build\.sh|ci\.sh)' <<< "$files"; then
      set -- all
    else
      mapfile -t pkgs < <(sed -n 's#^packages/\([^/]*\)/.*#\1#p' <<< "$files" | sort -u |
        while read -r p; do [[ ! -d packages/$p ]] || echo "$p"; done)
      set -- "${pkgs[@]}"
    fi
  fi
fi
if (( ! $# )); then echo "No recipe changed, so there is nothing to build."; exit 0; fi
echo "Building: $*"

# ---- the container
mkdir -p "$out"/{sources,build}
say "container"
tarball=$out/build-container.tar.zst
[[ -f $tarball ]] || curl -fL --no-progress-meter --retry 5 -o "$tarball" "$CONTAINER_URL"
echo "$CONTAINER_SHA256  $tarball" | sha256sum -c -
image=sparrow-build:${CONTAINER_SHA256:0:12}
if ! docker image inspect "$image" >/dev/null 2>&1; then
  # Unpack first: a pipe that breaks halfway would leave a broken container behind.
  zstd -q -d -f "$tarball" -o "$out/container.tar"
  docker import --change 'ENV PATH=/usr/bin:/usr/sbin LC_ALL=C.UTF-8' "$out/container.tar" "$image" >/dev/null
  rm "$out/container.tar"
fi
# Without a network, and with the repo read-only.
inside() {
  docker run --rm --init --network none --hostname builder \
    --ulimit nofile=1024:${NOFILE_MAX:-4096} -e SOURCE_DATE_EPOCH -e PACKAGER -e MAKEFLAGS \
    -v "$PWD:/repo:ro" -v "$out/sources:/sources:ro" -v "$out/build:/build" \
    "$image" "$@"
}
# Files get the time of the commit, not the time of the build.
SOURCE_DATE_EPOCH=$(git log -1 --format=%ct)
export SOURCE_DATE_EPOCH
export PACKAGER="Sparrow OS Packages <191656493+Seamus-Hennigan@users.noreply.github.com>"
MAKEFLAGS=-j$(nproc)
export MAKEFLAGS

# ---- source files. makepkg checks their checksums inside the container.
say "source files"
inside bash /repo/build/build.sh --urls "$@" > "$out/urls"
while read -r file url; do
  [[ $file =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ && $url == https://* ]] ||
    { echo "refusing source: $file $url" >&2; exit 1; }
  [[ ! -f $out/sources/$file ]] || continue
  tries=("$url")
  # The GNU mirror link picks a random mirror, and some of them are broken.
  [[ $url != https://ftpmirror.gnu.org/* ]] ||
    tries+=("https://ftp.gnu.org/gnu/${url#https://ftpmirror.gnu.org/}")
  for u in "${tries[@]}"; do
    if curl -fsSL --proto '=https' --retry 4 --connect-timeout 30 -o "$out/sources/$file.part" "$u"; then
      mv "$out/sources/$file.part" "$out/sources/$file"; break
    fi
  done
  [[ -f $out/sources/$file ]] || { echo "could not download $file" >&2; exit 1; }
done < "$out/urls"
echo "$(wc -l < "$out/urls") files, $(du -sm "$out/sources" | cut -f1) MB"

# ---- build and check
say "build"
df -h --output=avail,target "$out"
inside bash /repo/build/build.sh "$@"
if [[ $* == all ]]; then
  say "check"
  inside bash /repo/build/test-root.sh
  say "next container"
  inside bash /repo/build/make-container.sh
fi
say "result"
( cd "$out/build/repo" && sha256sum ./*.pkg.tar.zst )
df -h --output=avail,target "$out"
