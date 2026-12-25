#!/usr/bin/env bash
# Build or link the comparison peers and the bgzip BGZF oracle into ignored tools/.local/installs
# and tools/bin. C and host CLIs stay native programs; Zig and Rust adapters use the path CLI.
# Host gzip and pigz are not copied. Source builds use a zipir-tools.* work directory under $TMPDIR
# (default /var/tmp) and never a global prefix; native engines must not link Fedora libdeflate, ISA-L,
# or zlib.

set -euo pipefail
# shellcheck source=tools/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
TOOL_JOBS="${TOOL_JOBS:-2}"
REBUILD=0
STAGE=""
ORACLES=(bgzip)
# Peers of a later tier that corpus.sh and qualify.sh decode with, so every set needs them.
REFERENCES=(zstd-cli lz4-cli snzip)
ALL_TARGETS=("${PEER_TOOLS[@]}" "${ORACLES[@]}")
# Every C and C++ program is built with GCC, but for the peers that Clang makes faster: over their lanes, writing and
# reading together. TOOL_COMPILER=gcc or TOOL_COMPILER=clang builds them all with one, to compare the two.
C_PEERS=(zlib-ng zlib-ng-zlib zlib-ng-deflate igzip libdeflate-gzip libdeflate-zlib libdeflate-deflate system-zlib
    system-deflate bgzip-libdeflate bgzip-zlib-ng libzstd liblz4 aocl-lz4 google-snappy)
CLANG_BUILT=(igzip libdeflate-gzip libdeflate-zlib libdeflate-deflate bgzip-libdeflate bgzip-zlib-ng libzstd aocl-lz4
    google-snappy)
CC=gcc CXX=g++

usage() {
    printf '%s\n' \
        'usage: tools/install.sh [--rebuild | --check] [NAME|prime|extended|all]' \
        '       tools/install.sh --list' \
        '' \
        "names: ${ALL_TARGETS[*]}" \
        'prime and extended are the tools/peers.tsv tiers plus the oracles, and prime also has the peers that' \
        'make and decode the corpus; all is every target.' \
        '' \
        'Linux x86_64 only. Host gzip and pigz stay at /usr/bin. libdeflate, igzip, and zlib-ng' \
        'are native CLIs under ignored tools/.local/. TOOL_JOBS defaults to 2; KEEP_TOOL_WORK=1' \
        'keeps the work directory. TOOL_COMPILER=gcc or clang builds every C and C++ peer with that compiler.'
}

cleanup_extra() {
    # Never deleted recursively: a failed install leaves its stage for the user to inspect.
    if [[ -n "$STAGE" && -d "$STAGE" ]]; then printf 'left: %s\n' "$STAGE" >&2; fi
}

require_zig() {
    require_command zig
    [[ "$(zig version)" == "$ZIG_VERSION" ]] ||
        die "adapters require Zig $ZIG_VERSION (got $(zig version) from $(command -v zig))"
}

expand_target() {
    case "$1" in
        all | peers) printf '%s\n' "${ALL_TARGETS[@]}" ;;
        prime | extended)
            PEER_SET="$1" selected_tools
            printf '%s\n' "${ORACLES[@]}"
            [[ "$1" == extended ]] || printf '%s\n' "${REFERENCES[@]}"
            ;;
        *)
            [[ " ${ALL_TARGETS[*]} " == *" $1 "* ]] || usage_error "unknown target: $1"
            printf '%s\n' "$1"
            ;;
    esac
}

# fetch_source URL SHA256 DEST: the archive must match the SHA-256 pinned in common.sh before it is unpacked.
fetch_source() {
    local url="$1" sha256="$2" dest="$3" archive="$3.archive"
    [[ -d "$dest" ]] && return 0
    require_command curl sha256sum
    mkdir -p "$dest.part"
    printf 'download: %s\n' "$url"
    curl --fail --location --retry 3 --show-error --silent "$url" --output "$archive"
    printf '%s  %s\n' "$sha256" "$archive" | sha256sum -c --status || die "sha256 mismatch: $url"
    tar -xf "$archive" -C "$dest.part" --strip-components=1
    mv -- "$dest.part" "$dest"
}

# cmake_install SOURCE BUILD PREFIX ARGS...: Release build installed into PREFIX.
cmake_install() {
    local source="$1" build="$2" prefix="$3"
    shift 3
    require_command cmake
    cmake -S "$source" -B "$build" -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$prefix" \
        -DCMAKE_INSTALL_MESSAGE=NEVER "$@"
    cmake --build "$build" -j"$TOOL_JOBS"
    cmake --install "$build"
}

# Newest mtime (seconds) of the sources a Zig adapter is built from. No digest: an adapter is
# stale when any of these files is newer than the build that the receipt records.
zig_source_mtime() {
    local sources=("$TOOLS_DIR/build.zig" "$TOOLS_DIR/build.zig.zon" "$TOOLS_DIR/zig")
    [[ "$1" != zipir-* ]] || sources+=("$ROOT_DIR/src" "$ROOT_DIR/build.zig" "$ROOT_DIR/build.zig.zon")
    find "${sources[@]}" -type f -printf '%T@\n' | sort -n | tail -1 | cut -d. -f1
}

# Sets CC and CXX for NAME; cmake, make and configure read them from the environment.
use_compiler() {
    local choice=gcc
    if [[ " ${C_PEERS[*]} " == *" $1 "* ]]; then
        [[ " ${CLANG_BUILT[*]} " != *" $1 "* ]] || choice=clang
        choice="${TOOL_COMPILER:-$choice}"
    fi
    case "$choice" in
        gcc) export CC=gcc CXX=g++ ;;
        clang) export CC=clang CXX=clang++ ;;
        *) die "TOOL_COMPILER must be gcc or clang" ;;
    esac
}

cc_version() {
    printf '%s %s\n' "$CC" "$("$CC" "$([[ "$CC" == gcc ]] && printf -- -dumpfullversion || printf -- -dumpversion)")"
}

# Points tools/bin/NAME at TARGET; an empty TARGET removes the link.
link_bin() {
    local link="$BIN_DIR/$1" target="$2"
    mkdir -p "$BIN_DIR"
    [[ ! -e "$link" || -L "$link" ]] || die "installer will not replace non-link path: $link"
    if [[ -z "$target" ]]; then
        rm -f -- "$link"
    else
        ln -s "$target" "$link.tmp.$$"
        mv -Tf -- "$link.tmp.$$" "$link"
    fi
}

bin_target() {
    case "$1" in
        gnu-gzip) printf '%s\n' "$GNU_GZIP_BIN" ;;
        pigz) ;; # invoked as /usr/bin/pigz -p1; never published under tools/bin
        *) printf '../.local/installs/%s/%s/bin/%s\n' "$1" "$(version_for "$1")" "$1" ;;
    esac
}

# publish NAME BINARY SOURCE COMPILER PROFILE: installs BINARY (empty for host tools) with a receipt.
publish() {
    local name="$1" binary="$2" source="$3" compiler="$4" profile="$5" version backend dest
    version="$(version_for "$name")"
    backend="$(backend_for "$name")"
    dest="$INSTALLS_DIR/$name/$version"
    mkdir -p "$LOCAL_DIR/stage" "$INSTALLS_DIR/$name"
    STAGE="$(mktemp -d "$LOCAL_DIR/stage/$name.XXXXXX")"
    if [[ -n "$binary" ]]; then
        install -D -m 755 "$binary" "$STAGE/bin/$name"
        strip --strip-unneeded "$STAGE/bin/$name" 2>/dev/null || true
    fi
    {
        printf 'schema\tzipir-tool-receipt-v1\n'
        printf 'name\t%s\nversion\t%s\nsource\t%s\n' "$name" "$version" "$source"
        [[ -z "$backend" ]] || printf 'backend\t%s\n' "$backend"
        printf 'compiler\t%s\njobs\t%s\nbuild_profile\t%s\n' "$compiler" "$TOOL_JOBS" "$profile"
        git_state | sed 's/^commit/suite_commit/; s/^dirty/suite_dirty/'
        if [[ "$name" =~ ^(std|zipir)- ]]; then printf 'source_mtime\t%s\n' "$(zig_source_mtime "$name")"; fi
    } >"$STAGE/receipt.tsv"
    [[ "$dest" == "$INSTALLS_DIR"/*/* ]] || die "invalid install path: $dest"
    # A reinstall renames the previous install aside instead of deleting it.
    if [[ -e "$dest" ]]; then
        mkdir -p "$INSTALLS_DIR/$name/replaced"
        mv -- "$dest" "$INSTALLS_DIR/$name/replaced/$version.$(date +%Y%m%dT%H%M%S)"
    fi
    mv "$STAGE" "$dest"
    STAGE=""
    link_bin "$name" "$(bin_target "$name")"
    printf 'installed: %s %s\n' "$name" "$version"
}

assert_links() {
    local binary="$1" forbidden="$2" deps
    deps="$(ldd "$binary" 2>/dev/null || true)"
    if [[ -n "$forbidden" ]] && grep -Eq "$forbidden" <<<"$deps"; then
        printf 'error: %s links a forbidden library (%s):\n%s\n' "$binary" "$forbidden" "$deps" >&2
        return 1
    fi
}

check_target() {
    local name="$1" version backend path forbidden=""
    version="$(version_for "$name")"
    backend="$(backend_for "$name")"
    path="$INSTALLS_DIR/$name/$version/bin/$name"
    [[ -f "$INSTALLS_DIR/$name/$version/receipt.tsv" ]] || {
        printf 'missing: %s %s\n' "$name" "$version" >&2
        return 1
    }
    grep -Fqx $'schema\tzipir-tool-receipt-v1' "$INSTALLS_DIR/$name/$version/receipt.tsv" || return 1
    grep -Fqx "version"$'\t'"$version" "$INSTALLS_DIR/$name/$version/receipt.tsv" || return 1
    [[ -z "$backend" ]] || grep -Fqx "backend"$'\t'"$backend" "$INSTALLS_DIR/$name/$version/receipt.tsv" ||
        { printf 'stale: %s was not built with %s; run tools/install.sh %s\n' "$name" "$backend" "$name" >&2 && return 1; }
    use_compiler "$name"
    [[ " ${C_PEERS[*]} " != *" $name "* ]] || grep -q "^compiler"$'\t'"$CC " "$INSTALLS_DIR/$name/$version/receipt.tsv" ||
        { printf 'stale: %s was not built with %s; run tools/install.sh %s\n' "$name" "$CC" "$name" >&2 && return 1; }
    case "$name" in
        gnu-gzip | pigz)
            path="$(tool_path "$name")"
            [[ -x "$path" ]] || { printf 'error: host %s missing: %s\n' "$name" "$path" >&2 && return 1; }
            [[ "$(tool_version_text "$name")" == "$version" ]] ||
                { printf 'error: host %s is %s, pin is %s\n' "$name" "$(tool_version_text "$name")" "$version" >&2 && return 1; }
            if [[ "$name" == gnu-gzip ]]; then
                [[ "$(readlink -f "$BIN_DIR/gnu-gzip")" == "$(readlink -f "$GNU_GZIP_BIN")" ]] ||
                    { printf 'error: %s must link to %s\n' "$BIN_DIR/gnu-gzip" "$GNU_GZIP_BIN" >&2 && return 1; }
            elif [[ -e "$BIN_DIR/pigz" ]]; then
                printf 'error: pigz runs as %s -p1; remove %s\n' "$PIGZ_BIN" "$BIN_DIR/pigz" >&2
                return 1
            fi
            printf 'ok: %s %s\n' "$name" "$version"
            return
            ;;
    esac
    [[ -x "$path" ]] || { printf 'missing: %s %s\n' "$name" "$version" >&2 && return 1; }
    if [[ "$name" =~ ^(std|zipir)- ]]; then
        local built
        built="$(awk -F'\t' '$1 == "source_mtime" { print $2 }' "$INSTALLS_DIR/$name/$version/receipt.tsv")"
        [[ -n "$built" && "$built" -ge "$(zig_source_mtime "$name")" ]] ||
            { printf 'stale: %s was built before its sources last changed; run tools/install.sh %s\n' "$name" "$name" >&2 && return 1; }
    fi
    case "$name" in
        libdeflate-gzip | igzip | zlib-ng)
            ! file -b "$path" | grep -q 'statically linked' ||
                { printf 'error: %s is a Zig wrapper, not the native CLI\n' "$path" >&2 && return 1; }
            ;;
    esac
    case "$name" in
        libdeflate-gzip) "$path" -V | grep -Fq "$version" ;;
        igzip) "$path" --version | grep -Fq 'unknown version' ;;
        zlib-ng) "$path" --help | grep -Fq 'Usage: minigzip' ;;
        bgzip | bgzip-*) [[ "$("$path" --version | awk 'NR==1{print $3}')" == "$version" ]] ;;
        snzip) [[ "$(tool_version_text snzip)" == "$version" ]] ;;
        *) "$path" --version | grep -Fq "$version" ;;
    esac || { printf 'error: %s does not report version %s\n' "$path" "$version" >&2 && return 1; }
    case "$name" in
        libdeflate-gzip | igzip) forbidden='libdeflate|libisal|libigzip' ;;
        libdeflate-zlib | libdeflate-deflate) forbidden='libz\.so|libdeflate|libisal|libigzip' ;;
        flate2-miniz | flate2-zlib-rs) forbidden='libz\.so|libminiz|libdeflate' ;;
        zflate-zlib | zflate-bgzf) forbidden='libz\.so|libdeflate' ;;
        zlib-ng | zlib-ng-zlib | zlib-ng-deflate) forbidden='libz\.so|libdeflate|libisal' ;;
        bgzip) forbidden='libdeflate|libisal|libhts\.so' ;;
        bgzip-libdeflate) forbidden='libdeflate\.so|libisal|libhts\.so' ;;
        bgzip-zlib-ng) forbidden='libz\.so|libdeflate|libisal|libhts\.so' ;;
        zstd-cli) forbidden='libz\.so|liblzma|liblz4|libzstd\.so' ;;
        libzstd) forbidden='libzstd\.so|libz\.so' ;;
        lz4-cli | liblz4) forbidden='liblz4\.so' ;;
        aocl-lz4) forbidden='liblz4\.so|libaocl_compression\.so' ;;
        snzip | google-snappy) forbidden='libsnappy\.so' ;;
        system-zlib | system-deflate)
            ldd "$path" 2>/dev/null | grep -Eq 'libz\.so' ||
                { printf 'error: %s is not using the host libz\n' "$path" >&2 && return 1; }
            ;;
    esac
    assert_links "$path" "$forbidden" || return 1
    printf 'ok: %s %s\n' "$name" "$version"
}

build_zig_adapter() {
    local name="$1" work="$WORK/$1" source
    require_zig
    mkdir -p "$work/prefix"
    printf 'build: %s Zig adapter\n' "$name"
    # The configured zig owns cache selection: no task-specific cache directories.
    zig build --build-file "$TOOLS_DIR/build.zig" -Dadapter="$name" \
        -Doptimize=ReleaseFast -Dstrip=true -Dcpu=native --prefix "$work/prefix" -j"$TOOL_JOBS"
    case "$name" in
        std-*) source="Zig ${ZIG_VERSION} standard library" ;;
        *) source="local zipir src/root.zig ${name#zipir-} adapter" ;;
    esac
    publish "$name" "$work/prefix/bin/$name" "$source" "$(zig version)" \
        "ReleaseFast;strip;single_threaded;cpu=native;x86_64-linux"
}

build_flate2() {
    local name="$1" work="$WORK/$1" backend
    require_command cargo rustc
    mkdir -p "$work/cargo-home" "$work/target"
    backend="$([[ "$name" == flate2-miniz ]] && printf 'rust_backend' || printf 'zlib-rs %s' "$ZLIB_RS_VERSION")"
    printf 'build: %s %s\n' "$name" "$backend"
    CARGO_HOME="$work/cargo-home" CARGO_TARGET_DIR="$work/target" RUSTFLAGS='-C target-cpu=native' \
        cargo build --locked --release --manifest-path "$TOOLS_DIR/rust/$name/Cargo.toml" -j "$TOOL_JOBS"
    publish "$name" "$work/target/release/$name" "crates.io flate2 $backend via tracked Cargo.lock" \
        "$(rustc --version)" "cargo-release;${backend%% *};target-cpu=native;ST"
}

# One zflate adapter binary serves both formats; it picks zlib or BGZF from the name it runs as.
build_zflate() {
    local name="$1" work="$WORK/zflate"
    require_command cargo rustc
    if [[ ! -x "$work/target/release/zflate-peer" ]]; then
        mkdir -p "$work/cargo-home" "$work/target"
        printf 'build: zflate %s\n' "$ZFLATE_VERSION"
        CARGO_HOME="$work/cargo-home" CARGO_TARGET_DIR="$work/target" RUSTFLAGS='-C target-cpu=native' \
            cargo build --locked --release --manifest-path "$TOOLS_DIR/rust/zflate/Cargo.toml" -j "$TOOL_JOBS"
    fi
    publish "$name" "$work/target/release/zflate-peer" "crates.io zflate $ZFLATE_VERSION via tracked Cargo.lock" \
        "$(rustc --version)" "cargo-release;full-buffer;target-cpu=native;ST"
}

# build_rust_package PACKAGE NAME [SOURCE]: the peers of a format share a cargo package, rust/zstd, rust/lz4 or
# rust/snappy; each binary of a package is published under its own name. SOURCE is where the crate comes from.
build_rust_package() {
    local package="$1" name="$2" crate="${3:-crates.io $2}" build="$LOCAL_DIR/build/$1-rust"
    require_command cargo rustc
    # cargo is incremental: an up-to-date build costs one check, and each name publishes from the same tree.
    mkdir -p "$build/cargo-home" "$build/target"
    printf 'build: %s Rust peers\n' "$package"
    CARGO_HOME="$build/cargo-home" CARGO_TARGET_DIR="$build/target" RUSTFLAGS='-C target-cpu=native' \
        cargo build --locked --release --bins --manifest-path "$TOOLS_DIR/rust/$package/Cargo.toml" -j "$TOOL_JOBS"
    publish "$name" "$build/target/release/$name" "$crate $(version_for "$name") via tracked Cargo.lock" \
        "$(rustc --version)" "cargo-release;streaming;target-cpu=native;ST"
}

# The Go toolchain pinned in common.sh, unpacked under tools/.local/toolchains (kept between runs). Sets GO_ROOT.
ensure_go_toolchain() {
    local archive
    GO_ROOT="$LOCAL_DIR/toolchains/go$GO_VERSION"
    [[ -x "$GO_ROOT/bin/go" ]] && return 0
    require_command curl sha256sum tar
    make_work tools
    archive="$WORK/go$GO_VERSION.tar.gz"
    mkdir -p "$LOCAL_DIR/toolchains"
    printf 'download: %s\n' "$GO_URL"
    curl --fail --location --retry 3 --show-error --silent "$GO_URL" --output "$archive"
    printf '%s  %s\n' "$GO_SHA256" "$archive" | sha256sum -c --status || die "sha256 mismatch: $GO_URL"
    mkdir -p "$GO_ROOT.part"
    tar -xf "$archive" -C "$GO_ROOT.part" --strip-components=1
    mv -- "$GO_ROOT.part" "$GO_ROOT"
    rm -f -- "$archive"
}

# build_go NAME MODULE: the Go peer in go/NAME over MODULE, built by the pinned Go toolchain with GOAMD64=v3. Module and
# build caches stay under tools/.local/go.
build_go() {
    local name="$1" module="$2" work="$WORK/$1"
    ensure_go_toolchain
    mkdir -p "$work" "$LOCAL_DIR/go/mod" "$LOCAL_DIR/go/cache" "$LOCAL_DIR/go/path"
    printf 'build: %s %s (Go %s)\n' "$module" "$(version_for "$name")" "$GO_VERSION"
    (
        cd "$TOOLS_DIR/go/$name" || exit 1
        GOTOOLCHAIN=local GOROOT="$GO_ROOT" PATH="$GO_ROOT/bin:$PATH" GOMAXPROCS=2 GOAMD64=v3 \
            GOMODCACHE="$LOCAL_DIR/go/mod" GOCACHE="$LOCAL_DIR/go/cache" GOPATH="$LOCAL_DIR/go/path" \
            go build -p 2 -trimpath -o "$work/$name" .
    )
    publish "$name" "$work/$name" "$module $(version_for "$name") via tracked go.sum" \
        "go $GO_VERSION" "go-build;trimpath;GOAMD64=v3;streaming;ST"
}

# libzstd's command-line tool: the zstd-cli peer, and the zstd reference of the corpus and of qualify.
# Built without zlib, lzma, and lz4, so it links no host compression library.
build_zstd_cli() {
    local source="$LOCAL_DIR/build/zstd-$ZSTD_VERSION/source"
    require_command make "$CC"
    fetch_source "$ZSTD_URL" "$ZSTD_SHA256" "$source"
    printf 'build: libzstd %s CLI (no zlib, lzma, or lz4)\n' "$ZSTD_VERSION"
    make -B -C "$source/programs" -j"$TOOL_JOBS" zstd HAVE_ZLIB=0 HAVE_LZMA=0 HAVE_LZ4=0 \
        CFLAGS="-O3 -march=native" >/dev/null
    publish zstd-cli "$source/programs/zstd" "$ZSTD_URL" "$(cc_version)" \
        'Release;static-libzstd;no-zlib;no-lzma;no-lz4;march=native;streaming;ST'
}

# libzstd through its C API: the adapter links the static library built from the same source tree.
build_libzstd_api() {
    local source="$LOCAL_DIR/build/zstd-$ZSTD_VERSION/source" build="$LOCAL_DIR/build/zstd-$ZSTD_VERSION/api"
    require_command make "$CC"
    fetch_source "$ZSTD_URL" "$ZSTD_SHA256" "$source"
    mkdir -p "$build"
    printf 'build: libzstd %s static library and API adapter\n' "$ZSTD_VERSION"
    make -B -C "$source/lib" -j"$TOOL_JOBS" libzstd.a CFLAGS="-O3 -march=native" >/dev/null
    "$CC" -O3 -march=native -std=c11 -I"$source/lib" "$TOOLS_DIR/c/libzstd_adapter.c" \
        "$source/lib/libzstd.a" -o "$build/libzstd"
    publish libzstd "$build/libzstd" "$ZSTD_URL" "$(cc_version)" \
        'Release;static;libzstd-api;streaming;march=native;ST;content-checksum'
}

# liblz4's command-line tool: the lz4-cli peer, and the LZ4 reference of the corpus and of qualify.
build_lz4_cli() {
    local source="$LOCAL_DIR/build/lz4-$LZ4_VERSION/source"
    require_command make "$CC"
    fetch_source "$LZ4_URL" "$LZ4_SHA256" "$source"
    printf 'build: liblz4 %s CLI (one thread)\n' "$LZ4_VERSION"
    make -B -C "$source/programs" -j"$TOOL_JOBS" lz4 HAVE_MULTITHREAD=0 CFLAGS="-O3 -march=native" >/dev/null
    publish lz4-cli "$source/programs/lz4" "$LZ4_URL" "$(cc_version)" \
        'Release;static-liblz4;march=native;streaming;ST'
}

# liblz4 through its frame API: the adapter links the static library built from the same source tree.
build_liblz4_api() {
    local source="$LOCAL_DIR/build/lz4-$LZ4_VERSION/source" build="$LOCAL_DIR/build/lz4-$LZ4_VERSION/api"
    require_command make "$CC"
    fetch_source "$LZ4_URL" "$LZ4_SHA256" "$source"
    mkdir -p "$build"
    printf 'build: liblz4 %s static library and API adapter\n' "$LZ4_VERSION"
    make -B -C "$source/lib" -j"$TOOL_JOBS" liblz4.a CFLAGS="-O3 -march=native" >/dev/null
    "$CC" -O3 -march=native -std=c11 -I"$source/lib" "$TOOLS_DIR/c/liblz4_adapter.c" \
        "$source/lib/liblz4.a" -o "$build/liblz4"
    publish liblz4 "$build/liblz4" "$LZ4_URL" "$(cc_version)" \
        'Release;static;liblz4-frame-api;streaming;march=native;ST;content-checksum'
}

# AMD's copy of liblz4 in AOCL-Compression, through the same frame API and adapter as liblz4. Built without the library's
# other codecs. Its frame functions exclude AMD's changes to the slow levels, which then run liblz4's code.
build_aocl_lz4() {
    local work="$WORK/$CC/aocl" option options=(-DLZ4_FRAME_FORMAT_SUPPORT=ON -DBUILD_STATIC_LIBS=ON -DENABLE_STRICT_WARNINGS=OFF)
    require_command "$CC" "$CXX"
    for option in BZIP2 LZMA SNAPPY ZLIB ZSTD; do options+=("-DAOCL_EXCLUDE_$option=ON"); done
    fetch_source "$AOCL_URL" "$AOCL_SHA256" "$work/source"
    printf 'build: AOCL-Compression %s, LZ4 only, and API adapter\n' "$AOCL_VERSION"
    cmake_install "$work/source" "$work/build" "$work/prefix" -DCMAKE_C_FLAGS=-march=native \
        -DCMAKE_CXX_FLAGS=-march=native "${options[@]}"
    "$CC" -O3 -march=native -std=c11 -DZIPIR_AOCL -I"$work/prefix/include" "$TOOLS_DIR/c/liblz4_adapter.c" \
        "$work/prefix/lib/libaocl_compression.a" -o "$work/aocl-lz4"
    publish aocl-lz4 "$work/aocl-lz4" "$AOCL_URL" "$(cc_version)" \
        'Release;static;liblz4-frame-api;streaming;march=native;ST;content-checksum;no-threads'
}

# Google's snappy as a static library, built once per run.
build_snappy() {
    local work="$WORK/$CC/snappy"
    [[ -f "$work/prefix/lib/libsnappy.a" ]] && return 0
    require_command "$CXX"
    fetch_source "$SNAPPY_URL" "$SNAPPY_SHA256" "$work/source"
    printf 'build: snappy %s static library\n' "$SNAPPY_VERSION"
    cmake_install "$work/source" "$work/build" "$work/prefix" -DCMAKE_CXX_FLAGS=-march=native \
        -DCMAKE_INSTALL_LIBDIR=lib -DBUILD_SHARED_LIBS=OFF -DSNAPPY_BUILD_TESTS=OFF -DSNAPPY_BUILD_BENCHMARKS=OFF
}

# Google's snappy through its own API. It has no framing, so the adapter writes and reads that.
build_google_snappy() {
    local work="$WORK/$CC/snappy"
    build_snappy
    printf 'build: snappy %s API adapter\n' "$SNAPPY_VERSION"
    "$CXX" -O3 -march=native -std=c++17 -I"$work/prefix/include" "$TOOLS_DIR/c/google_snappy_adapter.cc" \
        "$work/prefix/lib/libsnappy.a" -o "$work/google-snappy"
    publish google-snappy "$work/google-snappy" "$SNAPPY_URL" "$(cc_version)" \
        'Release;static;snappy-api;framed-by-adapter;streaming;march=native;ST'
}

# snzip over Google's snappy, which has no framing of its own: the snzip peer, and the Snappy reference of the corpus
# and of qualify. The library is linked statically, and built without run-time type information, as its own CMake does.
build_snzip() {
    local work="$WORK/$CC/snzip"
    require_command make "$CC" "$CXX"
    build_snappy
    fetch_source "$SNZIP_URL" "$SNZIP_SHA256" "$work/source"
    printf 'build: snzip %s over snappy %s\n' "$SNZIP_VERSION" "$SNAPPY_VERSION"
    (
        cd "$work/source"
        ./configure --with-snappy="$WORK/$CC/snappy/prefix" --with-static-snappy CFLAGS="-O3 -march=native" \
            CXXFLAGS="-O3 -march=native -fno-rtti" >/dev/null
        make -j"$TOOL_JOBS" >/dev/null
    )
    publish snzip "$work/source/snzip" "$SNZIP_URL" "$(cc_version)" \
        'configure;static-snappy;march=native;streaming;ST;framing2'
}

# libdeflate static library plus its gzip CLI, built once per run.
build_libdeflate() {
    local work="$WORK/$CC/libdeflate"
    [[ -x "$work/prefix/bin/libdeflate-gzip" ]] && return 0
    fetch_source "$LIBDEFLATE_URL" "$LIBDEFLATE_SHA256" "$work/source"
    printf 'build: libdeflate %s static library and gzip CLI\n' "$LIBDEFLATE_VERSION"
    cmake_install "$work/source" "$work/build" "$work/prefix" \
        -DCMAKE_C_FLAGS_RELEASE="-O3 -DNDEBUG -march=native" -DLIBDEFLATE_BUILD_SHARED_LIB=OFF \
        -DLIBDEFLATE_BUILD_STATIC_LIB=ON -DLIBDEFLATE_BUILD_GZIP=ON -DLIBDEFLATE_USE_SHARED_LIB=OFF \
        -DLIBDEFLATE_BUILD_TESTS=OFF
}

# zlib-ng configured for its minigzip CLI (cli), its native zlib API (api), or zlib compatibility (compat).
build_zlib_ng_prefix() {
    local kind="$1" work="$WORK/$CC/zlib-ng"
    fetch_source "$ZLIB_NG_URL" "$ZLIB_NG_SHA256" "$work/source"
    printf 'build: zlib-ng %s (%s)\n' "$ZLIB_NG_VERSION" "$kind"
    if [[ "$kind" == compat ]]; then
        # zlib-compatible static libz.a for htslib, with the same native instructions as the other zlib-ng peers.
        cmake_install "$work/source" "$work/build-compat" "$work/prefix-compat" -DBUILD_SHARED_LIBS=OFF \
            -DZLIB_COMPAT=ON -DWITH_GTEST=OFF -DWITH_FUZZERS=OFF -DWITH_BENCHMARKS=OFF \
            -DBUILD_TESTING=OFF -DINSTALL_UTILS=OFF -DWITH_NATIVE_INSTRUCTIONS=ON
    elif [[ "$kind" == cli ]]; then
        cmake_install "$work/source" "$work/build-cli" "$work/prefix-cli" -DBUILD_SHARED_LIBS=OFF \
            -DZLIB_COMPAT=OFF -DWITH_GTEST=OFF -DWITH_FUZZERS=OFF -DWITH_BENCHMARKS=OFF \
            -DBUILD_TESTING=ON -DINSTALL_UTILS=ON -DWITH_NATIVE_INSTRUCTIONS=ON
    else
        # Library defaults (new strategies, runtime CPU detection) as zlib-ng users get them, the same
        # level behavior as the minigzip peer; native instructions like every other native peer.
        cmake_install "$work/source" "$work/build-api" "$work/prefix-api" -DBUILD_SHARED_LIBS=OFF \
            -DZLIB_COMPAT=OFF -DWITH_GTEST=OFF -DWITH_FUZZERS=OFF -DWITH_BENCHMARKS=OFF \
            -DBUILD_TESTING=OFF -DINSTALL_UTILS=OFF -DWITH_NATIVE_INSTRUCTIONS=ON
    fi
}

build_target() {
    local name="$1" lib work raw=()
    # One C adapter source per API serves both formats; -DZIPIR_RAW selects raw DEFLATE.
    [[ "$name" != *-deflate ]] || raw=(-DZIPIR_RAW)
    case "$name" in
        std-gzip | std-zlib | std-zstd | zipir-*) build_zig_adapter "$name" ;;
        flate2-miniz | flate2-zlib-rs) build_flate2 "$name" ;;
        zflate-zlib | zflate-bgzf) build_zflate "$name" ;;
        rust-zstd | zefiro | structured-zstd | zrip) build_rust_package zstd "$name" ;;
        lz4rip | lz4_flex) build_rust_package lz4 "$name" ;;
        klauspost-zstd) build_go "$name" github.com/klauspost/compress ;;
        fastcompress-lz4) build_go "$name" github.com/vahid-sohrabloo/fastcompress ;;
        pierrec-lz4) build_go "$name" github.com/pierrec/lz4/v4 ;;
        zstd-cli) build_zstd_cli ;;
        libzstd) build_libzstd_api ;;
        lz4-cli) build_lz4_cli ;;
        liblz4) build_liblz4_api ;;
        aocl-lz4) build_aocl_lz4 ;;
        snzip) build_snzip ;;
        google-snappy) build_google_snappy ;;
        klauspost-snappy) build_go "$name" github.com/klauspost/compress ;;
        golang-snappy) build_go "$name" github.com/golang/snappy ;;
        snap | snipsnap)
            # Both are built together, and cargo looks for the source of snipsnap in this place.
            fetch_source "$SNIPSNAP_URL" "$SNIPSNAP_SHA256" "$LOCAL_DIR/build/snipsnap-$SNIPSNAP_VERSION/source"
            if [[ "$name" == snap ]]; then build_rust_package snappy snap; else build_rust_package snappy snipsnap "$SNIPSNAP_URL"; fi
            ;;
        gnu-gzip | pigz)
            [[ "$(tool_version_text "$name")" == "$(version_for "$name")" ]] ||
                die "host $name is $(tool_version_text "$name"), pin is $(version_for "$name")"
            publish "$name" "" "host $(tool_path "$name")" "host $name $(tool_version_text "$name")" \
                "host-native;ST;$([[ "$name" == pigz ]] && printf -- '-p1;')-n"
            ;;
        system-zlib | system-deflate)
            require_command "$CC"
            mkdir -p "$WORK/$name"
            "$CC" -O3 -DNDEBUG -march=native -std=c11 "${raw[@]}" \
                "$TOOLS_DIR/c/zlib_adapter.c" -lz -o "$WORK/$name/$name"
            publish "$name" "$WORK/$name/$name" 'host system libz' "$(cc_version)" \
                "Release;dynamic;zlib-api;${name#system-};ST;march=native"
            ;;
        libdeflate-gzip)
            build_libdeflate
            publish "$name" "$WORK/$CC/libdeflate/prefix/bin/libdeflate-gzip" "$LIBDEFLATE_URL" \
                "$(cc_version)" 'Release;static;gzip-cli;ST;march=native;native-cli'
            ;;
        libdeflate-zlib | libdeflate-deflate)
            require_command "$CC"
            build_libdeflate
            work="$WORK/$CC/libdeflate"
            lib="$(find "$work/prefix" -type f -name 'libdeflate.a' -print -quit)"
            [[ -n "$lib" ]] || die "libdeflate static library missing after install"
            "$CC" -O3 -DNDEBUG -march=native -std=c11 -I"$work/prefix/include" "${raw[@]}" \
                "$TOOLS_DIR/c/libdeflate_zlib_adapter.c" "$lib" -o "$work/$name"
            publish "$name" "$work/$name" "$LIBDEFLATE_URL" "$(cc_version)" \
                "Release;static;$name;full-buffer;known-output-size;ST;march=native"
            ;;
        igzip)
            require_command nasm
            work="$WORK/$CC/isal"
            fetch_source "$ISAL_URL" "$ISAL_SHA256" "$work/source"
            printf 'build: ISA-L %s igzip CLI (static, no shim, no -T)\n' "$ISAL_VERSION"
            cmake_install "$work/source" "$work/build" "$work/prefix" \
                -DCMAKE_C_FLAGS_RELEASE="-O3 -DNDEBUG -march=native" -DCMAKE_ASM_NASM_COMPILER="$(command -v nasm)" \
                -DBUILD_SHARED_LIBS=OFF -DISAL_BUILD_TESTS=OFF -DISAL_BUILD_PERF_TESTS=OFF \
                -DISAL_BUILD_FUZZ_TESTS=OFF -DISAL_BUILD_ISAL_SHIM=OFF -DISAL_BUILD_IGZIP_CLI=ON
            publish "$name" "$work/prefix/bin/igzip" "$ISAL_URL" \
                "$(cc_version); nasm $(nasm -v | awk '{print $3}')" \
                'Release;static;igzip-cli;ST;no-shim;march=native;native-cli'
            ;;
        zlib-ng)
            build_zlib_ng_prefix cli
            publish "$name" "$WORK/$CC/zlib-ng/prefix-cli/bin/minigzip" "$ZLIB_NG_URL" \
                "$(cc_version)" 'Release;static;minigzip;ST;WITH_NATIVE_INSTRUCTIONS;native-cli'
            ;;
        zlib-ng-zlib | zlib-ng-deflate)
            require_command "$CC"
            build_zlib_ng_prefix api
            work="$WORK/$CC/zlib-ng"
            lib="$(find "$work/prefix-api" -type f \( -name 'libz-ng.a' -o -name 'libz.a' \) -print -quit)"
            [[ -n "$lib" ]] || die "zlib-ng native static library missing after install"
            "$CC" -O3 -DNDEBUG -march=native -std=c11 -DZIPIR_ZLIB_NG_NATIVE "${raw[@]}" \
                -I"$work/prefix-api/include" "$TOOLS_DIR/c/zlib_adapter.c" "$lib" -o "$work/$name"
            publish "$name" "$work/$name" "$ZLIB_NG_URL" "$(cc_version)" \
                'Release;static;zlib-ng-native-api;WITH_NATIVE_INSTRUCTIONS;default-strategies;ST;march=native'
            ;;
        bgzip)
            require_command make "$CC"
            work="$WORK/$CC/htslib"
            fetch_source "$HTSLIB_URL" "$HTSLIB_SHA256" "$work/source"
            printf 'build: htslib %s bgzip (static libhts, host libz, no libdeflate)\n' "$HTSLIB_VERSION"
            # configure links libdeflate whenever its headers are installed; that would make
            # bgzip output depend on the host, so it is always disabled.
            (
                cd "$work/source"
                ./configure --disable-bz2 --disable-lzma --disable-libcurl --without-libdeflate >/dev/null
                make -j"$TOOL_JOBS" bgzip >/dev/null
            )
            publish "$name" "$work/source/bgzip" "$HTSLIB_URL" "$(cc_version)" \
                'configure;static-libhts;host-libz;no-libdeflate;no-bz2;no-lzma;no-libcurl;ST'
            ;;
        bgzip-libdeflate | bgzip-zlib-ng)
            require_command make "$CC"
            local backend cppflags ldflags configure_lib
            if [[ "$name" == bgzip-libdeflate ]]; then
                build_libdeflate
                backend="$WORK/$CC/libdeflate/prefix" configure_lib=--with-libdeflate
            else
                build_zlib_ng_prefix compat
                backend="$WORK/$CC/zlib-ng/prefix-compat" configure_lib=--without-libdeflate
            fi
            # Only static archives are installed in the backend prefix, so the linker takes them.
            cppflags="-I$backend/include" ldflags="-L$backend/lib -L$backend/lib64"
            work="$WORK/$name"
            fetch_source "$HTSLIB_URL" "$HTSLIB_SHA256" "$work/source"
            printf 'build: htslib %s bgzip timed peer (%s)\n' "$HTSLIB_VERSION" "${name#bgzip-}"
            (
                cd "$work/source"
                ./configure --disable-bz2 --disable-lzma --disable-libcurl "$configure_lib" \
                    CPPFLAGS="$cppflags" LDFLAGS="$ldflags" >/dev/null
                make -j"$TOOL_JOBS" bgzip >/dev/null
            )
            publish "$name" "$work/source/bgzip" "$HTSLIB_URL" "$(cc_version)" \
                "configure;static-libhts;static-${name#bgzip-};htslib-default-cflags;no-bz2;no-lzma;no-libcurl;ST;-@1"
            ;;
        *) usage_error "unknown target: $name" ;;
    esac
}

install_target() {
    local name="$1"
    if [[ "$REBUILD" != 1 ]] && check_target "$name" >/dev/null 2>&1; then
        link_bin "$name" "$(bin_target "$name")"
    else
        make_work tools
        use_compiler "$name"
        build_target "$name"
    fi
    check_target "$name"
}

main() {
    local mode=install name targets
    case "${1:-}" in
        -h | --help)
            usage
            return
            ;;
        --list)
            for name in "${ALL_TARGETS[@]}"; do
                printf '%-16s %-12s %s\n' "$name" "$(version_for "$name")" \
                    "$(check_target "$name" >/dev/null 2>&1 && printf installed || printf missing)"
            done
            return
            ;;
        --rebuild) REBUILD=1 && shift ;;
        --check) mode=check && shift ;;
    esac
    [[ $# -le 1 ]] || usage_error "one target at a time; see --help"
    require_linux_x64
    [[ "$TOOL_JOBS" =~ ^[1-9][0-9]*$ ]] || die "TOOL_JOBS must be a positive integer"
    [[ "$KEEP_TOOL_WORK" =~ ^[01]$ ]] || die "KEEP_TOOL_WORK must be 0 or 1"
    targets="$(expand_target "${1:-all}")"
    for name in $targets; do
        if [[ "$mode" == check ]]; then check_target "$name"; else install_target "$name"; fi
    done
}

main "$@"
