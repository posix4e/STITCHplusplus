# syntax=docker/dockerfile:1.7
# STITCH++ Lean image (build context: languages/lean/ plus languages/cpp/runtime as cpp-runtime/,
# languages/swift/bridge as bridge/ and its C header as cstitch/, assembled by the CLI). Lean
# harnesses run on the C/C++ runtime through the C interface the Swift bridge implements.
#   target `toolchain`: clang 18 + elan with a default Lean + the Stitch package + the runtime library (reproducers)
#   target `base`     : toolchain + the engine library (fuzzing)
# A project whose lean-toolchain names another Lean gets it from elan when its Dockerfile builds
# the library: COPY --from=source . /src, RUN cd /src && lake build
ARG STITCH_ENGINE=stitch/engine:latest
FROM ${STITCH_ENGINE} AS engine

FROM ubuntu:24.04 AS toolchain
ARG LEAN_VERSION=v4.36.0
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
      clang-18 llvm-18 lld-18 libclang-rt-18-dev build-essential git ca-certificates curl python3 file \
    && rm -rf /var/lib/apt/lists/* \
    && for t in clang clang++ llvm-symbolizer llvm-ar llvm-nm llvm-cov llvm-profdata lld ld.lld; do \
         [ -e /usr/bin/$t-18 ] && ln -sf /usr/bin/$t-18 /usr/local/bin/$t; done
# elan in /opt/elan, usable by any user (containers run as the host user on Linux)
ENV ELAN_HOME=/opt/elan
RUN curl -sSfL https://raw.githubusercontent.com/leanprover/elan/master/elan-init.sh \
      | sh -s -- -y --no-modify-path --default-toolchain "leanprover/lean4:${LEAN_VERSION}" \
    && /opt/elan/bin/lean --version && chmod -R a+rwX /opt/elan
ENV STITCH_LANGUAGE=lean \
    STITCH_HOME=/stitch \
    ASAN_SYMBOLIZER_PATH=/usr/local/bin/llvm-symbolizer \
    PATH=/stitch/bin:/opt/elan/bin:$PATH
COPY cpp-runtime /stitch/cpp-runtime
COPY bridge /stitch/lean/bridge
COPY cstitch /stitch/lean/include
COPY glue /stitch/lean/glue
COPY runtime /stitch/lean/Stitch
COPY bin /stitch/bin
# the C/C++ runtime + bridge without coverage instrumentation, with ASan and without
RUN set -e; mkdir -p /stitch/lean/lib /tmp/rt && cd /tmp/rt \
    && for v in asan plain; do \
         F="-std=c++17 -O2 -g -fPIC -fno-omit-frame-pointer -I/stitch/cpp-runtime/include -I/stitch/lean/include"; \
         [ $v = asan ] && F="$F -fsanitize=address"; \
         clang++ $F -c /stitch/cpp-runtime/src/runtime.cpp -o runtime.o \
         && clang++ $F -Dmain=stitch_repro_main -c /stitch/cpp-runtime/src/main_repro.cpp -o main_repro.o \
         && clang++ $F -c /stitch/lean/bridge/bridge.cpp -o bridge.o \
         && ar rcs /stitch/lean/lib/libstitch_lean_rt$([ $v = plain ] && echo _plain).a runtime.o main_repro.o bridge.o \
         && rm -f *.o; \
       done \
    && rm -rf /tmp/rt /stitch/lean/Stitch/.lake && chmod +x /stitch/bin/*

FROM toolchain AS base
COPY --from=engine /stitch/lib/libstitch_engine.a /stitch/lib/libstitch_engine.a
