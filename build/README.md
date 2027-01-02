# Building Sparrow packages

Every recipe is a folder in `packages/`. GitHub builds them inside a Sparrow container, on a fresh machine each time, and signs them only on `main`. The recipes are MIT licensed. The versions, patches and options come from the LFS 13.1 and BLFS 13.1 systemd books, except where noted below.

| File | What it does |
| --- | --- |
| `packages.list` | Build order, and whether each package is part of the base |
| `ci.sh` | What GitHub runs: downloads the sources, then builds inside the container |
| `container.env` | Address and checksum of the container |
| `make-container.sh` | Makes a container from finished packages |
| `build.sh` | Builds packages on a Sparrow system |
| `test-root.sh` | Installs the base into an empty folder and checks it |
| `install-disk.sh` | Installs the base onto an empty disk. Erases that disk |
| `makepkg.conf` | Compiler settings |

## What gets built

| When | What is built | Signed |
| --- | --- | --- |
| Pull request | The recipes it changes | No |
| Merge to `main` | The same recipes again | Yes |
| "Run workflow" button on `main` | What you type, or `all` | Yes |

A change to `container.env`, `makepkg.conf`, `build.sh` or `ci.sh` builds everything, because it can affect every package. A full build also runs `test-root.sh` and makes the next container.

## What protects the result

- Recipes can run any code, so the build job never gets the signing key. The signing job has the key and runs nothing from this repo.
- The container is checked against the checksum in `container.env` before it is used.
- Builds have no network. They can only use files that a recipe lists with a checksum.
- Each package records the exact packages it was built with, in `.BUILDINFO`. Each run keeps its logs for as long as GitHub stores them.

What it doesn't protect against: a bad change that gets merged, or someone taking over the GitHub account. The first container was made from packages built by hand in a virtual machine, so that step has to be taken on trust.

## Build the same thing at home

With Docker, Git, curl and zstd, on any x86-64 Linux:

```bash
bash build/ci.sh zlib xz
```

Results are in `out/build/repo`. They won't always match GitHub's files byte for byte. That hasn't been checked yet.

## Changing a library that others use

Packages are built against what is in the container, not against other packages from the same run. So when a library changes in a way that breaks programs using it:

1. Merge the library's new recipe, then run a full build.
2. Make its `next-container` the new container, as described below.
3. Raise `pkgrel` in the packages that use the library, and build those.

## Replacing the container

1. Download `next-container` from a full build on `main`.
2. Put both files in a new release, such as `build-container-2`.
3. Put the new address and checksum in `container.env` through a pull request.

Never replace the files of an old release. Older commits point to them.

## Programs in /usr/sbin

Like the books, Sparrow keeps `/usr/bin` and `/usr/sbin` apart. Arch has only `/usr/bin`, so recipes copied from Arch can point to the wrong folder. `test-root.sh` checks for that.

## What is in the base

Groups are in the third column of `packages.list`. To move a package, change `base` to `build` there and remove it from `depends` in `packages/sparrow-base/PKGBUILD`.

- **base:** what a system needs to start, log in, use the network, manage disks, read manual pages and install packages.
- **build:** compilers and tools that only matter when making packages, such as GCC, Python, Perl and Meson.
- **Left out:** Tcl, Expect and DejaGNU. They only run test suites.

## Differences from the books

| Package | Difference | Reason |
| --- | --- | --- |
| gmp | `--enable-fat`, not `--host=none-linux-gnu` | Also runs on any x86-64 PC, and picks faster code for the processor it finds |
| libffi | `--without-gcc-arch` | Runs on any x86-64 PC |
| glibc | Only the C and en_US languages | Smaller. More can be made with `localedef` |
| tzdata | Own package, without the `posix` and `right` copies | Smaller, and time zones change more often than glibc |
| ncurses | No version 5 libraries | Nothing in the base uses them |
| gcc | Split into `gcc-libs` and `gcc` | Programs need the libraries, not the compiler |
| util-linux | Split into `util-linux-libs` and `util-linux` | systemd and util-linux need each other |
| systemd | Split into `systemd-libs` and `systemd` | Programs such as util-linux need only the libraries |
| systemd | Every optional feature is set by name, and a preset turns off `nsresourced` and `userdbd` | The result doesn't depend on what is installed. Two fewer services |
| python | No `--enable-optimizations` | Much shorter build, and it only runs build scripts |
| gnupg | No SQLite, LDAP, GnuTLS or TPM parts | pacman doesn't use them |
| all | HTML documentation left out, debug data stripped | Smaller |

## Not done yet

- `test-root.sh` and `install-disk.sh` accept unsigned packages from `/build/repo` only, through their own settings file. There is no package repo to download from yet.
- The new system has no certificates until `make-ca -g` runs, so HTTPS downloads don't work in it.
- No firmware files and no processor microcode. Wi-Fi and most graphics cards need firmware.
- No initramfs, so the root disk can't be encrypted yet.
- pacman's signing keys aren't set up in the new system. Each system must make its own with `pacman-key --init`. Never copy `/etc/pacman.d/gnupg` into an image.
