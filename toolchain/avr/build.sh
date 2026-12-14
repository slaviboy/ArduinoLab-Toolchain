#!/usr/bin/env bash
# Reproducible build of the Electronics Lab on-device AVR toolchain.
#
#   host   : aarch64 Linux, musl, every executable linked fully statically
#   target : avr (binutils + GCC C/C++ + avr-libc)
#
# The executables run unmodified on Android arm64 (static ELF, no interpreter).
# The app ships them as lib*.so inside jniLibs/arm64-v8a so Android extracts
# them to the (executable) native library directory.
#
# Usage (from repository root):
#   docker build -t arduinolab-avr-toolchain toolchain/avr
#   docker run --rm -v "$PWD/toolchain/avr:/work" arduinolab-avr-toolchain
#
# Inputs are pinned in versions.lock (name, version, URL, SHA-256). A missing
# hash is recorded on first download (trust on first use) and verified on every
# later build; GNU tarballs are additionally verified with the GNU keyring.
set -euo pipefail

BINUTILS_VERSION=2.46.1
GCC_VERSION=14.4.0
AVRLIBC_VERSION=2.3.2
AVRLIBC_TAG=avr-libc-${AVRLIBC_VERSION//./_}-release

JOBS=${JOBS:-$(nproc)}
WORK=/work
CACHE=$WORK/.cache
LOCK=$WORK/versions.lock
PREFIX=/opt/avr
BUILD=/build
DIST=$WORK/dist
STAMP=$(date -u +%Y-%m-%dT%H:%M:%SZ)

# Multilibs kept in the shipped sysroot. They cover the supported boards:
#   avr5      ATmega328P (Uno, Nano), ATmega32U4 (Leonardo, Micro)
#   avr6      ATmega2560 (Mega 2560)
#   avrxmega3 ATmega4809 (Nano Every)
KEEP_MULTILIBS="avr5 avr6 avrxmega3"

export MAKEINFO=true
mkdir -p "$CACHE" "$BUILD" "$DIST"
touch "$LOCK"

log() { printf '\n==> %s\n' "$*"; }

lock_hash() { awk -v f="$1" '$2 == f { print $1 }' "$LOCK"; }

fetch() { # fetch URL -> $CACHE/<basename>, verify or record SHA-256
  local url=$1 name out want have
  name=$(basename "$url")
  out=$CACHE/$name
  if [ ! -s "$out" ]; then
    log "download $url"
    curl -fL --retry 5 --retry-delay 3 -o "$out.part" "$url"
    mv "$out.part" "$out"
  fi
  have=$(sha256sum "$out" | cut -d' ' -f1)
  want=$(lock_hash "$name")
  if [ -z "$want" ]; then
    printf '%s  %s  %s\n' "$have" "$name" "$url" >> "$LOCK"
    log "recorded sha256 for $name (first use)"
  elif [ "$want" != "$have" ]; then
    echo "SHA-256 mismatch for $name: expected $want, got $have" >&2
    exit 1
  fi
}

gnu_verify() { # gnu_verify <tarball> : verify detached .sig with the GNU keyring
  gpgv --keyring "$CACHE/gnu-keyring.gpg" "$CACHE/$1.sig" "$CACHE/$1"
}

# --------------------------------------------------------------------------
log "fetching sources"
fetch https://ftp.gnu.org/gnu/gnu-keyring.gpg
fetch https://ftp.gnu.org/gnu/binutils/binutils-$BINUTILS_VERSION.tar.xz
fetch https://ftp.gnu.org/gnu/binutils/binutils-$BINUTILS_VERSION.tar.xz.sig
fetch https://ftp.gnu.org/gnu/gcc/gcc-$GCC_VERSION/gcc-$GCC_VERSION.tar.xz
fetch https://ftp.gnu.org/gnu/gcc/gcc-$GCC_VERSION/gcc-$GCC_VERSION.tar.xz.sig
fetch https://github.com/avrdudes/avr-libc/releases/download/$AVRLIBC_TAG/avr-libc-$AVRLIBC_VERSION.tar.bz2
fetch https://github.com/avrdudes/avr-libc/releases/download/$AVRLIBC_TAG/avr-libc-$AVRLIBC_VERSION.tar.bz2.sig

log "verifying GNU signatures"
gnu_verify binutils-$BINUTILS_VERSION.tar.xz
gnu_verify gcc-$GCC_VERSION.tar.xz
# avr-libc is signed by its maintainers; their key is not in the GNU keyring.
# Try to fetch it; when that is impossible the pinned SHA-256 is the check.
if gpg --batch --quiet --keyserver hkps://keyserver.ubuntu.com \
     --recv-keys "$(gpg --batch --list-packets "$CACHE/avr-libc-$AVRLIBC_VERSION.tar.bz2.sig" 2>/dev/null \
                    | awk '/keyid/ { print $NF; exit }' | tr -d ')')" >/dev/null 2>&1 \
   && gpg --batch --verify "$CACHE/avr-libc-$AVRLIBC_VERSION.tar.bz2.sig" \
                           "$CACHE/avr-libc-$AVRLIBC_VERSION.tar.bz2" 2>/dev/null; then
  AVRLIBC_SIG="verified"
else
  AVRLIBC_SIG="not verified (maintainer key unavailable); SHA-256 pinned"
fi
log "avr-libc signature: $AVRLIBC_SIG"

# --------------------------------------------------------------------------
log "binutils $BINUTILS_VERSION"
rm -rf "$BUILD" && mkdir -p "$BUILD"
tar -xf "$CACHE/binutils-$BINUTILS_VERSION.tar.xz" -C "$BUILD"
mkdir -p "$BUILD/binutils-build" && cd "$BUILD/binutils-build"
# Static binutils, the crosstool-NG way: configure every host subdirectory
# first (so sub-configure link tests run with normal flags), then link with
# libtool's -all-static. Putting -static in CC does not work: libtool drops it.
"../binutils-$BINUTILS_VERSION/configure" \
  LDFLAGS="-static" \
  --target=avr --prefix="$PREFIX" \
  --disable-nls --disable-werror --disable-shared --enable-static \
  --disable-gdb --disable-gdbserver --disable-sim --disable-readline \
  --disable-libdecnumber --disable-gprofng --disable-plugins \
  --without-zstd --without-debuginfod --with-system-zlib=no \
  --enable-deterministic-archives
make -j"$JOBS" configure-host
# EMULATION_LIBPATH lists the emulations whose default linker scripts are compiled
# into ld (genscripts.sh sets COMPILE_IN for them); by default that is only avr2.
# Every other emulation would load ldscripts/<emulation>.x* from a folder found
# relative to the real path of ld (/proc/self/exe), which on Android is the
# read-only native library folder. Compiling them all in removes that dependency.
# configure writes the list straight into ld/Makefile's GENSCRIPTS command ("avr2"),
# and the top-level Makefile does not pass command-line variables down, so edit it there.
AVR_EMULATIONS="avr2 avr1 avr25 avr3 avr31 avr35 avr4 avr5 avr51 avr6 avrxmega1 avrxmega2 avrxmega2_flmap avrxmega3 avrxmega4 avrxmega4_flmap avrxmega5 avrxmega6 avrxmega7 avrtiny"
sed -i "s|\"\${LIB_PATH}\" \"avr2\"|\"\${LIB_PATH}\" \"$AVR_EMULATIONS\"|" ld/Makefile
grep -q "\"$AVR_EMULATIONS\"" ld/Makefile || { echo "could not set the compiled-in emulations" >&2; exit 1; }
make -j"$JOBS" LDFLAGS="-all-static"
make install
for emulation in avr5 avr6 avrxmega3; do
  # Capture first: grep -q under pipefail would turn ld's SIGPIPE into a failure.
  verbose=$("$PREFIX/bin/avr-ld" -m"$emulation" --verbose)
  case "$verbose" in
    *"using internal linker script"*) ;;
    *) echo "avr-ld has no built-in script for $emulation" >&2; exit 1 ;;
  esac
done
for tool in as ld ar objcopy size; do
  desc=$(file -b "$PREFIX/bin/avr-$tool")
  case "$desc" in
    *"statically linked"*|*"static-pie linked"*) ;;
    *) echo "binutils avr-$tool is not static: $desc" >&2; exit 1 ;;
  esac
done

# --------------------------------------------------------------------------
log "gcc $GCC_VERSION"
tar -xf "$CACHE/gcc-$GCC_VERSION.tar.xz" -C "$BUILD"
GCC_SRC=$BUILD/gcc-$GCC_VERSION
# In-tree GMP/MPFR/MPC (versions and SHA-512 come from GCC's own contrib files).
for lib in gmp mpfr mpc; do
  file=$(sed -n "s/^${lib}='\(.*\)'$/\1/p" "$GCC_SRC/contrib/download_prerequisites")
  fetch "https://gcc.gnu.org/pub/gcc/infrastructure/$file"
  (cd "$CACHE" && grep " $file\$" "$GCC_SRC/contrib/prerequisites.sha512" | sha512sum -c -)
  tar -xf "$CACHE/$file" -C "$GCC_SRC"
  ln -sfn "$(basename "$file" | sed 's/\.tar\..*$//')" "$GCC_SRC/$lib"
done
mkdir -p "$BUILD/gcc-build" && cd "$BUILD/gcc-build"
"$GCC_SRC/configure" \
  --target=avr --prefix="$PREFIX" \
  --enable-languages=c,c++ \
  --disable-nls --disable-libssp --disable-libada --disable-libquadmath \
  --disable-shared --disable-threads --disable-plugin --disable-lto \
  --disable-libstdcxx --disable-host-shared --without-isl --without-zstd \
  --with-dwarf2 --with-gnu-as --with-gnu-ld --enable-checking=release \
  LDFLAGS=-static
make -j"$JOBS" all-gcc all-target-libgcc
make install-gcc install-target-libgcc

export PATH=$PREFIX/bin:$PATH

# --------------------------------------------------------------------------
log "avr-libc $AVRLIBC_VERSION"
tar -xf "$CACHE/avr-libc-$AVRLIBC_VERSION.tar.bz2" -C "$BUILD"
cd "$BUILD/avr-libc-$AVRLIBC_VERSION"
./configure --host=avr --build="$(./config.guess)" --prefix="$PREFIX"
make -j"$JOBS"
make install

# --------------------------------------------------------------------------
log "sanity checks inside the build container"
cd /tmp
cat > blink.c <<'C'
#include <avr/io.h>
#include <util/delay.h>
int main(void) { DDRB |= _BV(PB5); for (;;) { PORTB ^= _BV(PB5); _delay_ms(500); } }
C
cat > ctor.cpp <<'C'
struct Counter { volatile int n; Counter() : n(1) {} void tick() { n++; } };
Counter counter;
int main() { for (;;) counter.tick(); }
C
avr-gcc -mmcu=atmega328p -DF_CPU=16000000UL -Os blink.c -o blink.elf
avr-objcopy -O ihex -R .eeprom blink.elf blink.hex
avr-size blink.elf
avr-g++ -mmcu=atmega328p -Os ctor.cpp -o ctor.elf
avr-gcc -mmcu=atmega2560 -Os blink.c -DF_CPU=16000000UL -o blink2560.elf
avr-gcc -mmcu=atmega4809 -Os blink.c -DF_CPU=16000000UL -o blink4809.elf 2>/dev/null \
  || echo "note: atmega4809 plain-AVR blink does not build (PORTB absent); checked below"
printf '#include <avr/io.h>\nint main(void){ PORTA.DIRSET = PIN0_bm; for(;;) PORTA.OUTTGL = PIN0_bm; }\n' > x3.c
avr-gcc -mmcu=atmega4809 -Os x3.c -o x3.elf

# --------------------------------------------------------------------------
log "staging dist/"
rm -rf "$DIST" && mkdir -p "$DIST/bin" "$DIST/sysroot"
LIBEXEC=$PREFIX/libexec/gcc/avr/$GCC_VERSION
# Flat executable set. On the device each becomes jniLibs/arm64-v8a/libtc_<name>.so
# and a symlink farm restores the layout GCC expects.
for tool in avr-gcc avr-g++ avr-as avr-ld avr-ar avr-ranlib avr-objcopy avr-objdump \
            avr-size avr-nm avr-addr2line avr-readelf avr-strings; do
  cp "$PREFIX/bin/$tool" "$DIST/bin/$tool"
done
for tool in cc1 cc1plus collect2; do
  cp "$LIBEXEC/$tool" "$DIST/bin/$tool"
done
strip --strip-unneeded "$DIST"/bin/*

# Minimal static test program for the first rung of the on-device feasibility ladder.
printf '#include <stdio.h>\nint main(int c, char **v){ printf("arduinolab-static-ok %%d\\n", c); return 0; }\n' > hello.c
gcc -static -O2 hello.c -o "$DIST/bin/hello-static"
strip "$DIST/bin/hello-static"

for f in "$DIST"/bin/*; do
  desc=$(file -b "$f")
  case "$desc" in
    *"statically linked"*|*"static-pie linked"*) ;;
    *) echo "NOT STATIC: $f -> $desc" >&2; exit 1 ;;
  esac
done

# Data tree (everything except executables).
SYS=$DIST/sysroot
mkdir -p "$SYS/lib/gcc/avr/$GCC_VERSION" "$SYS/avr"
cp -a "$PREFIX/lib/gcc/avr/$GCC_VERSION/." "$SYS/lib/gcc/avr/$GCC_VERSION/"
cp -a "$PREFIX/avr/include" "$SYS/avr/include"
mkdir -p "$SYS/avr/lib"
cp -a "$PREFIX/avr/lib/ldscripts" "$SYS/avr/lib/ldscripts"
# Top-level (default multilib) files of avr-libc are small; keep them.
find "$PREFIX/avr/lib" -maxdepth 1 -type f -exec cp -a {} "$SYS/avr/lib/" \;
for m in $KEEP_MULTILIBS; do
  cp -a "$PREFIX/avr/lib/$m" "$SYS/avr/lib/$m"
done
# Prune libgcc multilibs that no supported board needs.
for d in "$SYS/lib/gcc/avr/$GCC_VERSION"/*/; do
  name=$(basename "$d")
  case "$name" in
    include|include-fixed|device-specs|install-tools|plugin) continue ;;
  esac
  keep=0
  for m in $KEEP_MULTILIBS; do [ "$name" = "$m" ] && keep=1; done
  [ $keep -eq 1 ] || rm -rf "$d"
done
rm -rf "$SYS/lib/gcc/avr/$GCC_VERSION/install-tools" "$SYS/lib/gcc/avr/$GCC_VERSION/plugin"

# --------------------------------------------------------------------------
log "relocation check: the layout the Android app creates"
# Executables live in one folder under other names (the app's native library folder),
# the data tree elsewhere, linked together with symlinks; the build prefix is moved
# away so nothing can silently depend on it.
R=/tmp/reloc
rm -rf "$R" && mkdir -p "$R/exe" "$R/root"
cp -a "$SYS/." "$R/root/"
rm -rf "$R/root/avr/lib/ldscripts"
for f in "$DIST"/bin/*; do cp "$f" "$R/exe/libtc_$(basename "$f").so"; done
mkdir -p "$R/root/bin" "$R/root/avr/bin" "$R/root/libexec/gcc/avr/$GCC_VERSION"
for t in avr-gcc avr-g++ avr-ar avr-objcopy avr-size; do ln -s "$R/exe/libtc_$t.so" "$R/root/bin/$t"; done
for t in cc1 cc1plus collect2; do ln -s "$R/exe/libtc_$t.so" "$R/root/libexec/gcc/avr/$GCC_VERSION/$t"; done
for t in as ld ar objcopy nm objdump; do ln -s "$R/exe/libtc_avr-$t.so" "$R/root/avr/bin/$t"; done
mv "$PREFIX" "$PREFIX.moved"
(
  export GCC_EXEC_PREFIX="$R/root/lib/gcc/" PATH="/usr/bin:/bin"
  cd /tmp
  "$R/root/bin/avr-gcc" -mmcu=atmega328p -DF_CPU=16000000UL -Os blink.c -o reloc-blink.elf
  "$R/root/bin/avr-objcopy" -O ihex -R .eeprom reloc-blink.elf reloc-blink.hex
  cmp reloc-blink.hex blink.hex
  "$R/root/bin/avr-g++" -mmcu=atmega328p -Os ctor.cpp -o reloc-ctor.elf
  "$R/root/bin/avr-gcc" -mmcu=atmega2560 -DF_CPU=16000000UL -Os blink.c -o reloc-2560.elf
  "$R/root/bin/avr-gcc" -mmcu=atmega32u4 -DF_CPU=16000000UL -Os blink.c -o reloc-32u4.elf
  "$R/root/bin/avr-gcc" -mmcu=atmega4809 -Os x3.c -o reloc-4809.elf
  "$R/root/bin/avr-size" reloc-blink.elf reloc-ctor.elf reloc-2560.elf reloc-32u4.elf reloc-4809.elf
) || { mv "$PREFIX.moved" "$PREFIX"; echo "relocated toolchain does not work" >&2; exit 1; }
mv "$PREFIX.moved" "$PREFIX"
rm -rf "$R"

# Reference outputs used by the on-device byte-identity check.
mkdir -p "$DIST/reference"
cp /tmp/blink.hex "$DIST/reference/blink-avrlibc-atmega328p.hex"
cp /tmp/blink.c "$DIST/reference/blink-avrlibc.c"

# Manifest with versions and per-file hashes.
{
  echo "{"
  echo "  \"buildTime\": \"$STAMP\","
  echo "  \"host\": \"aarch64-linux-musl (static)\","
  echo "  \"target\": \"avr\","
  echo "  \"binutils\": \"$BINUTILS_VERSION\","
  echo "  \"gcc\": \"$GCC_VERSION\","
  echo "  \"avrLibc\": \"$AVRLIBC_VERSION\","
  echo "  \"avrLibcSignature\": \"$AVRLIBC_SIG\","
  echo "  \"multilibs\": \"$KEEP_MULTILIBS\","
  echo "  \"lto\": false,"
  echo "  \"executables\": {"
  first=1
  for f in "$DIST"/bin/*; do
    [ $first -eq 1 ] || echo ","
    first=0
    printf '    "%s": "%s"' "$(basename "$f")" "$(sha256sum "$f" | cut -d' ' -f1)"
  done
  echo ""
  echo "  }"
  echo "}"
} > "$DIST/toolchain-manifest.json"

(cd "$SYS" && find . -type f | LC_ALL=C sort | xargs sha256sum) > "$DIST/sysroot.sha256"

log "done"
du -sh "$DIST/bin" "$DIST/sysroot"
ls -la "$DIST/bin"
cat "$DIST/toolchain-manifest.json"
