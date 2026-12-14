# Build environment for the Electronics Lab on-device AVR toolchain.
#
# Alpine (musl) on arm64 lets us link every host program fully statically, so
# the resulting executables run on Android arm64 devices without any dynamic
# loader (Android's bionic linker is never involved). See build.sh.
FROM alpine:3.24
RUN apk add --no-cache \
      build-base bash curl xz bzip2 tar perl gawk flex bison file gnupg \
      patch diffutils findutils coreutils grep sed zip
WORKDIR /work
ENTRYPOINT ["/bin/bash", "/work/build.sh"]
