#!/bin/bash
#
# Examples:
#         env BUILD_TARGET=mips ./scripts/cross-build.sh
#         env BUILD_TARGET=loongarch64 ./scripts/cross-build.sh
#
# Toolchain selection:
#   - If <target>-gcc is already in PATH, it is used as-is (no download).
#   - Otherwise TOOLCHAIN_URL can point to a toolchain tarball; use
#     TOOLCHAIN_STRIP_COMPONENTS to control extraction depth.
#   - loongarch64 defaults to the prebuilt musl toolchain from loong64/cross-tools.
#
set -eo pipefail

CROSS_ROOT="${CROSS_ROOT:-/opt/cross}"
STAGE_ROOT="${STAGE_ROOT:-/opt/stage}"
BUILD_ROOT="${BUILD_ROOT:-/opt/build}"
BUILD_TARGET="${BUILD_TARGET:-x86_64}"
TOOLCHAIN_URL="${TOOLCHAIN_URL:-}"
TOOLCHAIN_STRIP_COMPONENTS="${TOOLCHAIN_STRIP_COMPONENTS:-}"

ZLIB_VERSION="${ZLIB_VERSION:-1.3.2}"
JSON_C_VERSION="${JSON_C_VERSION:-0.18}"
OPENSSL_VERSION="${OPENSSL_VERSION:-3.6.1}"
LIBUV_VERSION="${LIBUV_VERSION:-1.52.1}"
LIBWEBSOCKETS_VERSION="${LIBWEBSOCKETS_VERSION:-4.5.7}"

build_zlib() {
    echo "=== Building zlib-${ZLIB_VERSION} (${TARGET})..."
    # zlib.net only keeps the newest release at the site root; older versions
    # are archived under /fossils/. Some CDN edges answer 200 with an HTML
    # error page, so validate the payload is a real gzip before accepting it.
    local url tarball="${BUILD_DIR}/zlib-${ZLIB_VERSION}.tar.gz"
    for url in \
        "https://zlib.net/zlib-${ZLIB_VERSION}.tar.gz" \
        "https://zlib.net/fossils/zlib-${ZLIB_VERSION}.tar.gz" \
        "https://github.com/madler/zlib/releases/download/v${ZLIB_VERSION}/zlib-${ZLIB_VERSION}.tar.gz"; do
        if curl -fSsL "$url" -o "$tarball" 2>/dev/null && gzip -t "$tarball" 2>/dev/null; then
            echo "=== zlib downloaded from $url"
            break
        fi
        echo "=== zlib not available at $url, trying next mirror..."
        rm -f "$tarball"
    done
    tar xzf "$tarball" -C "${BUILD_DIR}"
    pushd "${BUILD_DIR}"/zlib-"${ZLIB_VERSION}"
        # CHOST alone is not enough: zlib's configure falls back to the host cc
        # for toolchains it does not know about (e.g. loongarch64).
        env CC="${TARGET}-gcc" CHOST="${TARGET}" ./configure --static --archs="-fPIC" --prefix="${STAGE_DIR}" --disable-crcvx
        make -j"$(nproc)" install
    popd
}

build_json-c() {
    echo "=== Building json-c-${JSON_C_VERSION} (${TARGET})..."
    curl -fSsLo- "https://s3.amazonaws.com/json-c_releases/releases/json-c-${JSON_C_VERSION}.tar.gz" | tar xz -C "${BUILD_DIR}"
    pushd "${BUILD_DIR}/json-c-${JSON_C_VERSION}"
        rm -rf build && mkdir -p build && cd build
        cmake -DCMAKE_TOOLCHAIN_FILE="${BUILD_DIR}/cross-${TARGET}.cmake" \
            -DCMAKE_BUILD_TYPE=RELEASE \
            -DCMAKE_INSTALL_PREFIX="${STAGE_DIR}" \
            -DBUILD_SHARED_LIBS=OFF \
            -DBUILD_TESTING=OFF \
            -DDISABLE_THREAD_LOCAL_STORAGE=ON \
            ..
        make -j"$(nproc)" install
    popd
}

map_openssl_target() {
    case $1 in
        i686) echo linux-generic32 ;;
        x86_64) echo linux-x86_64 ;;
        arm|armhf|armv7l) echo linux-armv4 ;;
        aarch64) echo linux-aarch64 ;;
        loongarch64) echo linux64-loongarch64 ;;
        mips|mipsel) echo linux-mips32 ;;
        mips64|mips64el) echo linux64-mips64 ;;
        powerpc64) echo linux-ppc64 ;;
        powerpc64le) echo linux-ppc64le ;;
        s390x) echo linux64-s390x ;;
        win32) echo mingw64 ;;
        *) echo "unknown openssl target: $1" && exit 1
    esac
}

build_openssl() {
    openssl_target=$(map_openssl_target "${BUILD_TARGET}")
    echo "=== Building openssl-${OPENSSL_VERSION} (${openssl_target})..."
    curl -fSsLo- "https://www.openssl.org/source/openssl-${OPENSSL_VERSION}.tar.gz" | tar xz -C "${BUILD_DIR}"
    pushd "${BUILD_DIR}/openssl-${OPENSSL_VERSION}"
        openssl_cflags="-fPIC -latomic"
        case ${BUILD_TARGET} in
            s390x) openssl_cflags="${openssl_cflags} -march=z10" ;;
            win32)
                curl -sLo- https://github.com/openssl/openssl/pull/29826.patch | patch -p1
                ;;
        esac
        env CC=gcc CROSS_COMPILE="${TARGET}-" CFLAGS="${openssl_cflags}" \
            ./Configure "${openssl_target}" no-ssl3 no-err -DOPENSSL_SMALL_FOOTPRINT --prefix="${STAGE_DIR}" \
        && make -j"$(nproc)" all > /dev/null && make install_sw
    popd
}

build_libuv() {
    echo "=== Building libuv-${LIBUV_VERSION} (${TARGET})..."
    curl -fSsLo- "https://dist.libuv.org/dist/v${LIBUV_VERSION}/libuv-v${LIBUV_VERSION}.tar.gz" | tar xz -C "${BUILD_DIR}"
    pushd "${BUILD_DIR}/libuv-v${LIBUV_VERSION}"
        ./autogen.sh
        env CFLAGS=-fPIC ./configure --disable-shared --enable-static --prefix="${STAGE_DIR}" --host="${TARGET}"
        make -j"$(nproc)" install
    popd
}

install_cmake_cross_file() {
    cat << EOF > "${BUILD_DIR}/cross-${TARGET}.cmake"
SET(CMAKE_SYSTEM_NAME $1)

set(CMAKE_C_COMPILER "${TARGET}-gcc")
set(CMAKE_CXX_COMPILER "${TARGET}-g++")

set(CMAKE_FIND_ROOT_PATH "${STAGE_DIR}")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)

set(OPENSSL_USE_STATIC_LIBS TRUE)
EOF
}

build_libwebsockets() {
    echo "=== Building libwebsockets-${LIBWEBSOCKETS_VERSION} (${TARGET})..."
    curl -fSsLo- "https://github.com/warmcat/libwebsockets/archive/v${LIBWEBSOCKETS_VERSION}.tar.gz" | tar xz -C "${BUILD_DIR}"
    pushd "${BUILD_DIR}/libwebsockets-${LIBWEBSOCKETS_VERSION}"
        sed -i 's/ websockets_shared//g' cmake/libwebsockets-config.cmake.in
        rm -rf build && mkdir -p build && cd build
        cmake -DCMAKE_TOOLCHAIN_FILE="${BUILD_DIR}/cross-${TARGET}.cmake" \
            -DCMAKE_BUILD_TYPE=RELEASE \
            -DCMAKE_INSTALL_PREFIX="${STAGE_DIR}" \
            -DCMAKE_FIND_LIBRARY_SUFFIXES=".a" \
            -DCMAKE_EXE_LINKER_FLAGS="-static" \
            -DLWS_WITHOUT_TESTAPPS=ON \
            -DLWS_WITH_SSL=ON \
            -DLWS_WITH_LIBUV=ON \
            -DLWS_STATIC_PIC=ON \
            -DLWS_WITH_SHARED=OFF \
            -DLWS_UNIX_SOCK=ON \
            -DLWS_IPV6=ON \
            -DLWS_ROLE_RAW_FILE=OFF \
            -DLWS_WITH_HTTP2=ON \
            -DLWS_WITH_HTTP_BASIC_AUTH=OFF \
            -DLWS_WITH_HTTP_STREAM_COMPRESSION=ON \
            -DLWS_WITH_UDP=OFF \
            -DLWS_WITHOUT_CLIENT=ON \
            -DLWS_WITHOUT_EXTENSIONS=OFF \
            -DLWS_WITH_LEJP=OFF \
            -DLWS_WITH_LEJP_CONF=OFF \
            -DLWS_WITH_LWSAC=OFF \
            -DLWS_WITH_SEQUENCER=OFF \
            -DLWS_WITH_UPNG=OFF \
            -DLWS_WITH_JPEG=OFF \
            -DLWS_WITH_DLO=OFF \
            -DLWS_WITH_SYS_STATE=OFF \
            -DLWS_WITH_SYS_SMD=OFF \
            -DLWS_WITH_SECURE_STREAMS=OFF \
            -DLWS_CTEST_INTERNET_AVAILABLE=OFF \
            ..
        make -j"$(nproc)" install
    popd
}

build_ttyd() {
    echo "=== Building ttyd (${TARGET})..."
    rm -rf build && mkdir -p build && cd build
    cmake -DCMAKE_TOOLCHAIN_FILE="${BUILD_DIR}/cross-${TARGET}.cmake" \
        -DCMAKE_INSTALL_PREFIX="${STAGE_DIR}" \
        -DCMAKE_FIND_LIBRARY_SUFFIXES=".a" \
        -DCMAKE_C_FLAGS="-Os -ffunction-sections -fdata-sections -fno-unwind-tables -fno-asynchronous-unwind-tables -flto" \
        -DCMAKE_EXE_LINKER_FLAGS="-static -no-pie -Wl,-s -Wl,-Bsymbolic -Wl,--gc-sections" \
        -DCMAKE_BUILD_TYPE=RELEASE \
        ..
    make install
}

build() {
    TARGET="$1"
    ALIAS="$2"
    STAGE_DIR="${STAGE_ROOT}/${TARGET}"
    BUILD_DIR="${BUILD_ROOT}/${TARGET}"
    MUSL_CC_URL="https://github.com/tsl0922/musl-toolchains/releases/download/2021-11-23"
    SYSTEM="Linux"

    if [ "$ALIAS" = "win32" ]; then
        SYSTEM="Windows"
    fi

    mkdir -p "${CROSS_ROOT}"
    export PATH="${CROSS_ROOT}/bin:${PATH}"

    if command -v "${TARGET}-gcc" >/dev/null 2>&1; then
        echo "=== Using toolchain already installed: $(command -v "${TARGET}-gcc")"
    else
        if [ -n "${TOOLCHAIN_URL}" ]; then
            toolchain_url="${TOOLCHAIN_URL}"
        elif [ "${TARGET}" = "loongarch64-unknown-linux-musl" ]; then
            # loong64/cross-tools stable: GCC 14.4.0 + musl 1.2.5.
            # Release tarballs contain one top-level target directory.
            toolchain_url="https://github.com/loong64/cross-tools/releases/download/20261124/x86_64-cross-tools-loongarch64-unknown-linux-musl-stable.tar.xz"
        else
            toolchain_url="${MUSL_CC_URL}/${TARGET}-cross.tgz"
        fi

        echo "=== Installing toolchain ${ALIAS} (${TARGET}) from ${toolchain_url}..."
        # Extract into a scratch dir and locate the real bin/<triplet>-gcc
        # instead of assuming a fixed top-level layout (strip-components).
        toolchain_tmp="$(mktemp -d)"
        case "${toolchain_url}" in
            *.tar.xz|*.txz)
                curl -fSsL "${toolchain_url}" | tar -xJ -C "${toolchain_tmp}"
                ;;
            *)
                curl -fSsL "${toolchain_url}" | tar -xz -C "${toolchain_tmp}"
                ;;
        esac

        gcc_path="$(find "${toolchain_tmp}" -name "${TARGET}-gcc" | head -n1 || true)"
        if [ -z "${gcc_path}" ]; then
            echo "=== ERROR: cannot find ${TARGET}-gcc inside ${toolchain_url}" >&2
            find "${toolchain_tmp}" -maxdepth 3 -type d >&2
            rm -rf "${toolchain_tmp}"
            exit 1
        fi
        toolchain_root="$(dirname "$(dirname "${gcc_path}")")"
        echo "=== Toolchain root: ${toolchain_root}"
        cp -a "${toolchain_root}/." "${CROSS_ROOT}/"
        rm -rf "${toolchain_tmp}"
        hash -r
    fi

    echo "=== Building target ${ALIAS} (${TARGET})..."

    rm -rf "${STAGE_DIR}" "${BUILD_DIR}"
    mkdir -p "${STAGE_DIR}" "${BUILD_DIR}"
    export PKG_CONFIG_PATH="${STAGE_DIR}/lib/pkgconfig"

    install_cmake_cross_file ${SYSTEM}

    build_zlib
    build_json-c
    build_libuv
    build_openssl
    build_libwebsockets
    build_ttyd
}

case ${BUILD_TARGET} in
    amd64) BUILD_TARGET="x86_64" ;;
    arm64) BUILD_TARGET="aarch64" ;;
    armv7) BUILD_TARGET="armv7l" ;;
    ppc64) BUILD_TARGET="powerpc64" ;;
    ppc64le) BUILD_TARGET="powerpc64le" ;;
    loong64) BUILD_TARGET="loongarch64" ;;
esac

case ${BUILD_TARGET} in
    i686|x86_64|aarch64|mips|mipsel|mips64|mips64el|powerpc64|powerpc64le|s390x)
        build "${BUILD_TARGET}-linux-musl" "${BUILD_TARGET}"
        ;;
    loongarch64)
        # loong64/cross-tools ships its binaries as loongarch64-unknown-linux-musl-*,
        # so TARGET must match that triplet (not the shorter *-linux-musl form).
        build loongarch64-unknown-linux-musl "${BUILD_TARGET}"
        ;;
    arm)
        build "${BUILD_TARGET}-linux-musleabi" "${BUILD_TARGET}"
        ;;
    armhf)
        build arm-linux-musleabihf "${BUILD_TARGET}"
        ;;
    armv7l)
        build armv7l-linux-musleabihf "${BUILD_TARGET}"
        ;;
    win32)
        build x86_64-w64-mingw32 "${BUILD_TARGET}"
        ;;
    *)
        echo "unknown cross target: ${BUILD_TARGET}" && exit 1
esac
