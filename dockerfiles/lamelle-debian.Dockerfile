# syntax=docker/dockerfile:1.29

# The CI image of lamelle, a Rust whole-slide-image library benchmarked and
# pixel-checked against OpenSlide and fastslide. Both are built from their
# upstream sources, pinned by tag and commit, in the builder stages below; the
# base stage gets their shared libraries, the dev stage their headers and
# pkg-config files too.


# debian:trixie-slim
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS builder

# meson + ninja and the libraries OpenSlide links (libdicom is not in trixie:
# it comes from OpenSlide's meson subproject). fastslide builds its own codecs
# from its meson wraps; nasm is for its libjpeg-turbo.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    apt-get update -qq && \
    apt-get install -y --no-install-recommends \
    ca-certificates=20250419* build-essential=12.* cmake=3.* nasm=2.* \
    pkg-config=1.* git=1:2.* meson=1.* ninja-build=1.* \
    python3-dev=3.13.* python3-venv=3.13.* \
    libglib2.0-dev=2.84.* libcairo2-dev=1.18.* libjpeg-dev=1:2.1.* \
    libopenjp2-7-dev=2.5.* libpng-dev=1.6.* libtiff-dev=4.7.* \
    libxml2-dev=2.12.* libsqlite3-dev=3.46.* zlib1g-dev=1:1.3.* \
    libzstd-dev=1.5.*

# Each source build installs into /out, then splits it: /runtime holds the
# shared libraries (base stage), /devel the headers, pkg-config files, the
# unversioned .so links and the tools (dev stage).

FROM builder AS openslide

ARG OPENSLIDE_VERSION=4.0.1 \
    OPENSLIDE_COMMIT=fe79a9713bef2bfd64bbfefd15704060764b1274
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
RUN git clone --depth 1 --branch "v${OPENSLIDE_VERSION}" https://github.com/openslide/openslide /src/openslide && \
    test "$(git -C /src/openslide rev-parse HEAD)" = "$OPENSLIDE_COMMIT"
WORKDIR /src/openslide
RUN meson setup build --buildtype=release --prefix=/usr/local --libdir=lib \
      -Dtest=disabled -Ddoc=disabled && \
    meson compile -C build && \
    DESTDIR=/out meson install -C build && \
    mkdir -p /runtime/usr/local/lib /devel/usr/local/lib /runtime/usr/local/share/doc/openslide && \
    cp -a /out/usr/local/lib/*.so.* /runtime/usr/local/lib/ && \
    cp COPYING.LESSER /runtime/usr/local/share/doc/openslide/ && \
    cp -a /out/usr/local/lib/*.so /out/usr/local/lib/pkgconfig /devel/usr/local/lib/ && \
    cp -a /out/usr/local/include /out/usr/local/bin /devel/usr/local/

FROM builder AS fastslide-source

ARG FASTSLIDE_VERSION=0.8.6 \
    FASTSLIDE_COMMIT=004355421e0ff4683ca7f381f6c56f03c2012ef5
RUN git clone --depth 1 --branch "$FASTSLIDE_VERSION" https://github.com/NKI-AI/fastslide /src/fastslide && \
    test "$(git -C /src/fastslide rev-parse HEAD)" = "$FASTSLIDE_COMMIT"
# C flags for fastslide's wraps: jxrlib passes mismatched pointer types, an
# error since GCC 14 (fastslide's releases build with GCC 13); the static
# libjpeg-turbo builds its SIMD dispatcher without -fPIC, which a shared
# library (the C API, the Python extension) cannot link
ENV FASTSLIDE_CFLAGS="-fPIC -Wno-error=incompatible-pointer-types"
# Linker flags for the shared libraries: the codecs linked in statically stay
# private. Without --exclude-libs the bundled libjpeg-turbo's jpeg_* functions
# are exported, and in a process that also loads OpenSlide (libjpeg.so.62)
# the dynamic linker binds one library's libjpeg calls to the other's copy:
# OpenSlide fails with "Wrong JPEG library version: library is 80, caller
# expects 62".
ENV FASTSLIDE_LDFLAGS="-Wl,--exclude-libs,ALL"

# The C API as one self-contained shared library, libfastslide_c.so (its
# codecs linked in statically and kept private: only its C symbols exported,
# checked), as fastslide's release builds it. It goes to <prefix>/lib/fastslide, where lamelle's bench
# looks for it (FASTSLIDE_PREFIX).
FROM fastslide-source AS fastslide

ARG FASTSLIDE_VERSION
WORKDIR /src/fastslide
RUN CFLAGS="$FASTSLIDE_CFLAGS" LDFLAGS="$FASTSLIDE_LDFLAGS" meson setup build --wrap-mode=forcefallback --buildtype=release \
      -Ddefault_library=static -Dbuild_c_api=true -Dshared_c_api=true \
      -Dbuild_python=false -Dbuild_tests=false -Dbuild_tool=false \
      -Dsimpletiff:default_library=static -Dsimpletiff:build_tests=false \
      -Dhighway:test_standalone=true -Dpugixml:tests=false -Dlibdicom:tests=false && \
    meson compile -C build fastslide_c && \
    test "$(nm -D --defined-only build/libfastslide_c.so | grep -c ' jpeg_')" = 0 && \
    install -D -m 0755 build/libfastslide_c.so /runtime/usr/local/lib/fastslide/libfastslide_c.so && \
    install -D -m 0644 LICENSE /runtime/usr/local/share/doc/fastslide/LICENSE && \
    mkdir -p /runtime/etc/ld.so.conf.d /devel/usr/local/include/fastslide /devel/usr/local/lib/pkgconfig && \
    echo /usr/local/lib/fastslide > /runtime/etc/ld.so.conf.d/fastslide.conf && \
    cp -a include/fastslide/c /devel/usr/local/include/fastslide/ && \
    printf '%s\n' \
      'prefix=/usr/local' \
      'libdir=${prefix}/lib/fastslide' \
      'includedir=${prefix}/include' \
      '' \
      'Name: fastslide_c' \
      'Description: C API of fastslide, a whole-slide image reader' \
      "Version: ${FASTSLIDE_VERSION}" \
      'Libs: -L${libdir} -lfastslide_c' \
      'Cflags: -I${includedir}' \
      > /devel/usr/local/lib/pkgconfig/fastslide_c.pc

# The Python package, as a wheel for the dev stage's python3 (3.13). The
# build tools are pinned here; meson-python reads fastslide's own setup
# options from its pyproject.toml.
FROM fastslide-source AS fastslide-wheel

COPY --link --from=ghcr.io/astral-sh/uv:0.13.12@sha256:9a080616fc96583cc7014041433121eec66b0e00d255a25b4d9ba81397716fbb /uv /usr/local/bin/
RUN --mount=type=cache,mode=0755,target=/root/.cache/uv \
    uv venv --python /usr/bin/python3 /venv && \
    uv pip install --python /venv/bin/python --no-build \
      meson-python==0.22.1 meson==1.12.1 ninja==1.13.2 nanobind==3.1.0 && \
    CFLAGS="$FASTSLIDE_CFLAGS" LDFLAGS="$FASTSLIDE_LDFLAGS" PATH=/venv/bin:$PATH uv build --wheel --no-build-isolation --python /venv/bin/python \
      --out-dir /wheels /src/fastslide


# debian:trixie-slim
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS base

COPY --link --from=openslide /runtime/ /
COPY --link --from=fastslide /runtime/ /

ARG TARGETARCH
# The libraries OpenSlide links; fastslide's C API only needs libstdc++
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    apt-get update -qq && \
    apt-get upgrade -y && \
    apt-get install -y --no-install-recommends \
    ca-certificates=20250419* \
    libglib2.0-0t64=2.84.* libcairo2=1.18.* libjpeg62-turbo=1:2.1.* \
    libopenjp2-7=2.5.* libpng16-16t64=1.6.* libtiff6=4.7.* \
    libxml2=2.12.* libsqlite3-0=3.46.* zlib1g=1:1.3.* libzstd1=1.5.* && \
    ldconfig && \
    apt-get autoremove -y && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/* /tmp/*

# lamelle's bench links FASTSLIDE_PREFIX/lib/fastslide/libfastslide_c.so
ENV FASTSLIDE_PREFIX=/usr/local

ENV USERNAME=app \
    UID=1001 \
    GID=1001

RUN groupadd --gid "$GID" "$USERNAME" && \
    useradd --uid "$UID" --gid "$GID" --create-home "$USERNAME" && \
    # Chown may duplicate files if called in another layer \
    mkdir -p /opt/app /data && \
    chown -R "$USERNAME" /opt/app /data

USER $USERNAME

FROM base AS dev

# base ends as the app user; installing needs root, the end of this stage
# switches back
USER root

# uv comes from its official image, pinned by digest
COPY --link --from=ghcr.io/astral-sh/uv:0.13.12@sha256:9a080616fc96583cc7014041433121eec66b0e00d255a25b4d9ba81397716fbb /uv /uvx /usr/local/bin/
# OpenSlide and fastslide headers, pkg-config files and OpenSlide's tools
COPY --link --from=openslide /devel/ /
COPY --link --from=fastslide /devel/ /
COPY --link --from=fastslide-wheel /wheels/ /usr/local/share/fastslide/wheels/

ARG TARGETARCH
# Downloads are checked against these sha256 sums before they are used.
# Renovate bumps the versions; the sums must be updated in the same PR (build
# fails until they are):
#   rustup:  https://static.rust-lang.org/rustup/archive/<v>/<triple>/rustup-init.sha256
#   binstall: sha256sum of cargo-binstall-<arch>-unknown-linux-musl.tgz
#   node: https://nodejs.org/dist/v<v>/SHASUMS256.txt (linux-x64, linux-arm64 .tar.xz)
#   geckodriver: the digest of geckodriver-v<v>-linux64 / -linux-aarch64 .tar.gz
#     on its GitHub release
ARG RUSTUP_VERSION=1.29.3 \
    RUSTUP_SHA256_AMD64=b1c8cb14e30889e7e2999e6b69e62d9e9b9ffc0f4df8180564d306d9680e6c55 \
    RUSTUP_SHA256_ARM64=9f608c142e0e38a78957d0661ba1dfaf0b6fb37184cfaa4b9a0aa57af6184282 \
    BINSTALL_VERSION=1.27.0 \
    BINSTALL_SHA256_AMD64=b2e4b70fcddc5bd6fd90c5cf8dc17b4cf0ea54a3db16c65ee0307f42c9bd3187 \
    BINSTALL_SHA256_ARM64=84f2afefd325e52c92702a1f2a396902301ccdafd7614270cbbf46b9cff3accf \
    NODE_VERSION=24.23.0 \
    NODE_SHA256_AMD64=2fc22187ff0f84142061112bb34fa8e1f5161172f0735b8aa98ba45917fa2369 \
    NODE_SHA256_ARM64=2887a787e600588c0bac69748f8544b5627aff1e6957634225e6f59940297d7b \
    GECKODRIVER_VERSION=0.37.1 \
    GECKODRIVER_SHA256_AMD64=e815130ea95983e162ae91843b48d3a3ce991735635fce83a647afde21e09f7e \
    GECKODRIVER_SHA256_ARM64=8fd90b951422fbad5b56539fb344dff66eb3f986d615d8d6fde9f1f62dad610c
# Three toolchains: RUST_VERSION (default, stable), RUST_MSRV_VERSION (lamelle's
# MSRV, its rust-toolchain.toml) and RUST_NIGHTLY (Miri, cargo-fuzz,
# sanitizers). Invoke the pinned nightly as `cargo +"$RUST_NIGHTLY"`. The MSRV
# and the nightly are bumped by hand.
ENV RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    GITHUB_WORKDIR=/__w \
    PATH=/usr/local/cargo/bin:$PATH \
    RUST_VERSION=1.100.1 \
    RUST_MSRV_VERSION=1.99.0 \
    RUST_NIGHTLY=nightly-2026-12-01 \
    MIRI_SYSROOT=/usr/local/miri-sysroot

SHELL ["/bin/bash", "-o", "pipefail", "-c"]
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,mode=0755,target=/root/.cache/uv \
    --mount=type=secret,id=git-credentials,env=GITHUB_TOKEN \
    case "$TARGETARCH" in \
      amd64) arch=x86_64; node_arch=x64; gecko_arch=linux64; multilib="gcc-multilib=4:14.* g++-multilib=4:14.*"; \
        rustup_sha="$RUSTUP_SHA256_AMD64"; binstall_sha="$BINSTALL_SHA256_AMD64"; \
        node_sha="$NODE_SHA256_AMD64"; gecko_sha="$GECKODRIVER_SHA256_AMD64" ;; \
      arm64) arch=aarch64; node_arch=arm64; gecko_arch=linux-aarch64; multilib=""; \
        rustup_sha="$RUSTUP_SHA256_ARM64"; binstall_sha="$BINSTALL_SHA256_ARM64"; \
        node_sha="$NODE_SHA256_ARM64"; gecko_sha="$GECKODRIVER_SHA256_ARM64" ;; \
      *) echo "Unsupported TARGETARCH ${TARGETARCH}" >&2; exit 1 ;; \
    esac && \
    # APT (gcc-multilib and g++-multilib, for the i686 target, are amd64 only);
    # the -dev libraries are those OpenSlide's pkg-config file requires
    apt-get update -qq && \
    # shellcheck disable=SC2086
    apt-get install -y --no-install-recommends \
    build-essential=12.* clang=1:19.* libclang-rt-19-dev=1:19.* make=4.* pkg-config=1.* \
    cmake=3.* nasm=2.* \
    valgrind=1:3.* git=1:2.* git-lfs=3.* curl=8.* xz-utils=5.* jq=1.* gh=2.* \
    python3-dev=3.13.* python3-pip=25.* python3-venv=3.13.* python3-numpy=1:2.* \
    firefox-esr=153.* \
    libglib2.0-dev=2.84.* libcairo2-dev=1.18.* libjpeg-dev=1:2.1.* \
    libopenjp2-7-dev=2.5.* libpng-dev=1.6.* libtiff-dev=4.7.* \
    libxml2-dev=2.12.* libsqlite3-dev=3.46.* zlib1g-dev=1:1.3.* \
    libzstd-dev=1.5.* $multilib && \
    # Node.js
    curl -fsSL --proto '=https' --tlsv1.2 -o /tmp/node.tar.xz \
      "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-${node_arch}.tar.xz" && \
    echo "${node_sha}  /tmp/node.tar.xz" | sha256sum -c - && \
    tar -xJf /tmp/node.tar.xz -C /usr/local --strip-components=1 --no-same-owner \
      "node-v${NODE_VERSION}-linux-${node_arch}/bin" \
      "node-v${NODE_VERSION}-linux-${node_arch}/include" \
      "node-v${NODE_VERSION}-linux-${node_arch}/lib" && \
    # geckodriver, for Firefox ESR
    curl -fsSL --proto '=https' --tlsv1.2 -o /tmp/geckodriver.tgz \
      "https://github.com/mozilla/geckodriver/releases/download/v${GECKODRIVER_VERSION}/geckodriver-v${GECKODRIVER_VERSION}-${gecko_arch}.tar.gz" && \
    echo "${gecko_sha}  /tmp/geckodriver.tgz" | sha256sum -c - && \
    tar -xzf /tmp/geckodriver.tgz -C /usr/local/bin --no-same-owner geckodriver && \
    # Rust toolchains
    curl -fsSL --proto '=https' --tlsv1.2 -o /tmp/rustup-init \
      "https://static.rust-lang.org/rustup/archive/${RUSTUP_VERSION}/${arch}-unknown-linux-gnu/rustup-init" && \
    echo "${rustup_sha}  /tmp/rustup-init" | sha256sum -c - && \
    chmod +x /tmp/rustup-init && \
    /tmp/rustup-init -y --default-toolchain "$RUST_VERSION" --no-modify-path --profile minimal \
      --component llvm-tools-preview,rustfmt,clippy \
      --target wasm32-unknown-unknown,i686-unknown-linux-gnu && \
    rustup toolchain install "$RUST_MSRV_VERSION" --profile minimal \
      --component llvm-tools-preview,rustfmt,clippy \
      --target wasm32-unknown-unknown,i686-unknown-linux-gnu && \
    rustup toolchain install "$RUST_NIGHTLY" --profile minimal \
      --component rust-src,miri,llvm-tools-preview,rustfmt,clippy && \
    cargo +"$RUST_NIGHTLY" miri setup && \
    # Rust packages (wasm-bindgen-cli: the wasm-bindgen of lamelle's Cargo.lock)
    curl -fsSL --proto '=https' --tlsv1.2 -o /tmp/cargo-binstall.tgz \
      "https://github.com/cargo-bins/cargo-binstall/releases/download/v${BINSTALL_VERSION}/cargo-binstall-${arch}-unknown-linux-musl.tgz" && \
    echo "${binstall_sha}  /tmp/cargo-binstall.tgz" | sha256sum -c - && \
    tar -xzf /tmp/cargo-binstall.tgz -C "$CARGO_HOME/bin" cargo-binstall && \
    cargo binstall cargo-llvm-cov@0.9.2 cargo-nextest@0.9.152 cargo-hack@0.6.47 \
      cargo-semver-checks@0.52.0 maturin@1.16.0 cargo-about@0.9.3 \
      wasm-bindgen-cli@0.2.130 --no-confirm --locked && \
    # cargo-fuzz builds for the target it was built for: the glibc build, not
    # the static musl one binstall prefers, where the sanitizers cannot link
    cargo binstall cargo-fuzz@0.13.2 --targets "${arch}-unknown-linux-gnu" \
      --disable-strategies compile --no-confirm --locked && \
    # Python packages, from wheels only: no setup script runs at build time.
    # fastslide's numpy is python3-numpy.
    uv pip install --system --break-system-packages --no-build awscli==1.46.3 && \
    uv pip install --system --break-system-packages --no-build --no-deps /usr/local/share/fastslide/wheels/fastslide-*.whl && \
    # Clean
    apt-get autoremove -y && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/* /tmp/* && \
    # Create directories needed for github actions
    mkdir "$GITHUB_WORKDIR" && \
    # Chown may duplicate files if called in another layer
    chown -R "$USERNAME" "$RUSTUP_HOME" "$CARGO_HOME" "$MIRI_SYSROOT" "$GITHUB_WORKDIR"

USER $USERNAME
