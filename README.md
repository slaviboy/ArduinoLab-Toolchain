# ArduinoLab-Toolchain

The complete source of the AVR compiler inside the Android app **Electronics Lab**
(`com.slaviboy.arduinolab`, named Arduino Lab until December 2026). The compiler is GCC, GNU
binutils, GMP, MPFR, MPC and avr-libc. This repository has the exact source archives the app's copy
was built from, and the scripts that built it. It is published to meet the GNU GPL and LGPL.

The app's own code is not here, and is not covered by these licences: the app runs the compiler as
a separate program.

## The compiler in the app

| Part | Version | Licence |
|---|---|---|
| GCC (avr-gcc, C and C++) | 14.4.0 | GPL-3.0-or-later (`COPYING`); libgcc also has the GCC Runtime Library Exception |
| GNU binutils | 2.46.1 | GPL-3.0-or-later (`COPYING`) |
| GMP, MPFR, MPC | 6.2.1, 4.1.0, 1.2.1 | LGPL-3.0-or-later (`COPYING.LESSER`); built into GCC |
| avr-libc | 2.3.2 | Modified BSD (`LICENSE` in its archive) |
| ArduinoCore-avr | 1.8.8 | LGPL-2.1-or-later; shipped as source in the app |
| musl libc | 1.2.6 (Alpine 3.24) | MIT; linked statically into the executables, source at <https://musl.libc.org/> |

The app's toolchain is `avr-gcc-14.4.0-core-1.8.8-87f2ade373c6`. Each release here is named after
the toolchain it builds. A version of the app with a different toolchain gets a new release.

## The source archives

The release
[`avr-gcc-14.4.0-core-1.8.8-87f2ade373c6`](https://github.com/slaviboy/ArduinoLab-Toolchain/releases/tag/avr-gcc-14.4.0-core-1.8.8-87f2ade373c6)
holds these files, unchanged from their projects. Their SHA-256 sums are pinned in
`toolchain/avr/versions.lock` and listed in the release's `SHA256SUMS`.

| File | From | SHA-256 |
|---|---|---|
| `gcc-14.4.0.tar.xz` and `.sig` | <https://ftp.gnu.org/gnu/gcc/gcc-14.4.0/> | `752b6f567beac83159c77a7680b1316bdd784738bff9a9d070112c09da90f6d9` |
| `binutils-2.46.1.tar.xz` and `.sig` | <https://ftp.gnu.org/gnu/binutils/> | `e127a709cba24c76de8936cb7083dd768f28cd37eb010492e2f19b71eb1294e4` |
| `avr-libc-2.3.2.tar.bz2` and `.sig` | <https://github.com/avrdudes/avr-libc/releases> | `92eb253d30cec94f2861a82d40d0b17ad79c0d95fce32b74ffccc26a70afb150` |
| `gmp-6.2.1.tar.bz2` | <https://gcc.gnu.org/pub/gcc/infrastructure/> | `eae9326beb4158c386e39a356818031bd28f3124cf915f8c5b1dc4c7a36b4d7c` |
| `mpfr-4.1.0.tar.bz2` | <https://gcc.gnu.org/pub/gcc/infrastructure/> | `feced2d430dd5a97805fa289fed3fc8ff2b094c02d05287fd6133e7f1f0ec926` |
| `mpc-1.2.1.tar.gz` | <https://gcc.gnu.org/pub/gcc/infrastructure/> | `17503d2c395dfcf106b622dc142683c1199431d095367c6aacba6eec30340459` |
| `gnu-keyring.gpg` | <https://ftp.gnu.org/gnu/> | `4ca09b53f83528ed6b73d2e212f03f659fedc7e16da6369f0ae7b6da5c0acf82` |
| `ArduinoCore-avr-1.8.8.tar.gz` | <https://github.com/arduino/ArduinoCore-avr/archive/refs/tags/1.8.8.tar.gz> | `e37de8a50ccf3a6a43aee2d482c066519ec05fb7fff63f57fd9daf0fd238b808` |

No patches are applied. The build configures each part with the options in `build.sh`.

## Rebuilding

The executables are built for aarch64 Linux, linked fully statically against musl, so they run
unchanged on Android arm64. The build runs in an Alpine container: native on an arm64 machine,
emulated (and much slower) on others.

```sh
git clone https://github.com/slaviboy/ArduinoLab-Toolchain
cd ArduinoLab-Toolchain
mkdir -p toolchain/avr/.cache
gh release download avr-gcc-14.4.0-core-1.8.8-87f2ade373c6 -D toolchain/avr/.cache

# Builds binutils, GCC and avr-libc into toolchain/avr/dist (bin, sysroot, manifest).
docker build --platform linux/arm64 -t arduinolab-avr-toolchain toolchain/avr
docker run --rm --platform linux/arm64 -v "$PWD/toolchain/avr:/work" arduinolab-avr-toolchain

# Packages them as the app ships them: toolchain/avr/dist/android.
python3 toolchain/avr/package_android.py --core toolchain/avr/.cache/ArduinoCore-avr-1.8.8.tar.gz
```

`build.sh` uses the archives in `toolchain/avr/.cache` and downloads any that are missing. It checks
each one against `versions.lock`, and checks the GNU archives' signatures with the GNU keyring.

`package_android.py` renames each executable to `lib*.so`, because Android only runs programs from
an app's native library folder, and only under those names. It also packs a pruned sysroot and
ArduinoCore-avr into a zip, and writes `manifest.json` with the SHA-256 of every file.

## The files here

- `toolchain/avr/build.sh`: the build, run inside the container.
- `toolchain/avr/Dockerfile`: the container (Alpine 3.24 and its build tools).
- `toolchain/avr/package_android.py`: the packaging for the app.
- `toolchain/avr/versions.lock`: the archives' names, SHA-256 sums and addresses.
- `COPYING` and `COPYING.LESSER`: the GNU GPL and LGPL version 3, from GCC's archive.

These four build files are the same files that built the app's compiler. They are part of its
corresponding source and are shared with it under the GNU GPL version 3 or later.
