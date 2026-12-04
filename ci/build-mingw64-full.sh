#!/usr/bin/env bash
#
# Self-contained mpv win64 build using the llvm-mingw toolchain
# (mstorsjo/llvm-mingw release, installed by the workflow into ./llvm).
#
# Unlike the upstream mpv ci/build-mingw64-full.sh, this script builds EVERY
# mpv dependency from git master itself, and it does NOT use the FFmpeg-Builds
# container image at all. Package recipes follow Kosm8/mpv-winbuild (rm) where
# they are llvm-mingw-proven, BtbN/FFmpeg-Builds and shinchiro/mpv-winbuild
# otherwise.
#
# Run from the mpv source tree (llvm-mingw unpacked next to it as ./llvm):
#
#   ./ci/build-mingw64-full.sh               # 全部阶段，产物进 artifact/
#   ./ci/build-mingw64-full.sh luajit mpv    # 只跑指定阶段（按下方 STAGES 顺序执行）
#
# A single static mpv.exe/mpv.com ends up in artifact/ (no libmpv).
#
# Version policy: everything tracks git master. The only pinned things are
# libiconv (GNU release tarball: the savannah git needs a gnulib bootstrap
# whose Makefile.devel pins versioned autotools), the cppwinrt/windows-rs
# versions inherited from the upstream mpv CI script (bump them together
# with upstream), and shaderc's glslang/spirv-* submodules which follow the
# known-good pointers of the shaderc repo itself.
#
# ffmpeg encoders are disabled except what mpv screenshots/spdif need
# (libjxl/png/ac3/dca/eac3/truehd). Features intentionally disabled:
# javascript(mujs), libsixel, subrandr, vapoursynth, libcurl, rubberband,
# dvdnav, cuda-hwaccel, cdda, openal, sdl2, pulse, egl-angle, amf.
#
# 文件结构：
#   1. config       所有可调项（路径 / 编译 flag / 固定版本）只出现在这里
#   2. helpers      日志、取源、构建后端、.pc 修补、工具链文件
#   3. components   每个库一个 build_<name>()，按依赖拓扑排序
#   4. main         由 STAGES 表驱动；命令行参数可只选部分阶段
set -Eeuo pipefail

# ===========================1. config=========================================

readonly TARGET=x86_64-w64-mingw32
readonly ROOT="$PWD"
readonly LLVM_DIR="$ROOT/llvm"
readonly PREFIX="$LLVM_DIR/$TARGET"
readonly CROSS_FILE="$ROOT/meson-cross.txt"
readonly TOOLCHAIN_FILE="$ROOT/toolchain.cmake"
readonly THINLTO_CACHE_DIR="$ROOT/thinlto-cache"
readonly ARTIFACT_DIR="$ROOT/artifact"
readonly JOBS="$(nproc)"

# mpv -Dgpl 开关，集中在一处便于切换
readonly GPL=true

# -O3 baseline, Zen 3+ only (znver3 code needs AVX2+VAES+GFNI: it does NOT
# run on Zen1/Zen2 or pre-Ice-Lake Intel).
# -ffunction-sections/-fdata-sections: let the final link drop dead code with
#   --gc-sections (without them gc-sections can only drop whole object files).
# -flto=thin: dependencies are archived as bitcode, so the final mpv link can
#   inline across library boundaries instead of only inside mpv itself.
readonly BASE_CFLAGS="-O3 -pipe -march=znver3 -mtune=znver3 -ffunction-sections -fdata-sections -flto=thin"

# Link-time optimisation + size trimming. These only take real effect on the
# final executable link, but exporting them is harmless for the per-package
# configure probes and keeps autotools/cmake packages consistent.
#   --gc-sections  : needs -ffunction/-fdata-sections above to do anything
#   --icf=all      : folds identical code (use --icf=safe if the link errors)
#   --lto-O3/CGO3  : run the LTO backend at O3 too, not just the frontend
#   --thinlto-cache-dir: repeat/local builds get much faster instead of
#   re-running codegen from scratch every time.
# PE: drop the relocation section (mpv-win's mstorsjo toolchain uses it).
# Kept OFF here: --extra-ldflags is also used by FFmpeg's configure probes,
# and some Kosm8/llvm-mingw lld builds reject -Xlink, which would surface as
# "compiler cannot create executables" before FFmpeg even starts compiling.
# Re-enable only after verifying your lld accepts it:
#   -Wl,-Xlink=-release
readonly BASE_LDFLAGS="-Wl,--gc-sections -Wl,--icf=all -Wl,-O3 -Wl,--lto-O3 -Wl,--lto-CGO3 -Wl,--thinlto-cache-dir=$THINLTO_CACHE_DIR"

# Pinned versions（见头部 Version policy）
readonly LIBICONV_VER=1.19
readonly LIBICONV_SHA256=88dd96a8c0464eca144fc791ae60cd31cd8ee78321e67397e25fc095c4a19aa6
readonly LIBICONV_URL="https://www.mirrorservice.org/sites/ftp.gnu.org/gnu/libiconv/libiconv-$LIBICONV_VER.tar.gz"
# cppwinrt / windows-rs 跟随 upstream mpv CI，两者一起升
readonly CPPWINRT_VER=2.0.250303.1
readonly WINDOWS_RS_VER=73

# ===========================2. helpers========================================

# ---- 日志 -------------------------------------------------------------------
# GitHub Actions：折叠分组 + error annotation；本地运行退化为横幅。
group() {
    if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
        echo "::group::$*"
    else
        echo; echo "=== $* ==="
    fi
}
endgroup() {
    if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
        echo "::endgroup::"
    fi
}
die() { echo "error: $*" >&2; exit 1; }
on_error() {
    # $1 = 出错行号  $2 = 出错命令
    if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
        echo "::error::failed at line $1: $2"
    else
        echo "error: failed at line $1: $2" >&2
    fi
}
# set -E 让 ERR trap 在函数和子 shell 内也生效
trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR

# ---- 取源 -------------------------------------------------------------------
# git_clone <url> [branch]：浅克隆 + 浅子模块
git_clone() {
    local url="$1" branch="${2:-}"
    if [[ -n "$branch" ]]; then
        git clone --depth=1 --recursive --shallow-submodules -b "$branch" "$url"
    else
        git clone --depth=1 --recursive --shallow-submodules "$url"
    fi
}

# download_and_verify <url> <sha256> <output-file>
download_and_verify() {
    curl -sL "$1" -o "$3"
    echo "$2  $3" | sha256sum -c -
}

# ---- 构建后端（路径相对 $ROOT；均不改变调用者的 cwd）-------------------------
# meson_build <src-dir> [meson options…]
#   static/prefix/buildtype come from the cross file.
meson_build() {
    local src="$1"; shift
    meson setup "$src/build" "$src" --cross-file="$CROSS_FILE" "$@"
    meson compile -C "$src/build" -j "$JOBS"
    meson install -C "$src/build"
}

# cmake_build_at <build-dir> <source-dir> [cmake options…]
cmake_build_at() {
    local bdir="$1" sdir="$2"; shift 2
    cmake -S "$sdir" -B "$bdir" -GNinja \
        -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN_FILE" \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$PREFIX" "$@"
    cmake --build "$bdir" -j "$JOBS"
    cmake --install "$bdir"
}

# cmake_build <src-dir> [cmake options…]      （build dir = <src-dir>/build）
cmake_build() {
    local src="$1"; shift
    cmake_build_at "$src/build" "$src" "$@"
}

# autotools_build <src-dir> [extra configure args…]
#   configure --host/--prefix/--disable-shared → make → make install。
#   autogen / 源码补丁因包而异，由调用方在调用前自行处理。
autotools_build() {
    local src="$1"; shift
    pushd "$src" >/dev/null
    ./configure --host="$TARGET" --prefix="$PREFIX" --disable-shared "$@"
    make -j"$JOBS"
    make install
    popd >/dev/null
}

# ---- pkg-config 修补 -----------------------------------------------------------
# pc_add_libs_private <file.pc> <-lfoo> [<-lbar> …]
#   把库并入该文件的 Libs.private 行（没有则新建）。幂等：重复调用不会叠加
#   重复行。先解析符号链接，给别名 .pc 打补丁时改的是真实文件（与 `>>` 行为一致）。
pc_add_libs_private() {
    local pc lib line found=0 tmp
    pc="$(readlink -f "$1")"; shift
    tmp="$pc.tmp"
    : > "$tmp"
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" == Libs.private:* ]]; then
            found=1
            for lib in "$@"; do
                [[ " $line " == *" $lib "* ]] || line+=" $lib"
            done
        fi
        printf '%s\n' "$line" >> "$tmp"
    done < "$pc"
    if (( ! found )); then
        printf 'Libs.private: %s\n' "$*" >> "$tmp"
    fi
    mv "$tmp" "$pc"
}

# ---- 工具链 / 环境 ---------------------------------------------------------------
check_toolchain() {
    [[ -x "$LLVM_DIR/bin/clang" ]] \
        || die "llvm-mingw not found in $LLVM_DIR (workflow should unpack it there)"
}

setup_environment() {
    export PATH="$LLVM_DIR/bin:$PATH"
    export CC="$TARGET-gcc"
    export CXX="$TARGET-g++"
    export AS="$TARGET-gcc"
    export AR="$TARGET-ar"
    export RANLIB="$TARGET-ranlib"
    export NM="$TARGET-nm"
    export CFLAGS="$BASE_CFLAGS"
    export CXXFLAGS="$BASE_CFLAGS"
    export LDFLAGS="$BASE_LDFLAGS"
    mkdir -p "$THINLTO_CACHE_DIR"
    export PKG_CONFIG=pkg-config
    export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig:$PREFIX/share/pkgconfig"
}

# meson cross file. prefer_static/wrap_mode=nofallback here apply to every
# meson package including mpv: no leftover libs, no meson wraps.
# （heredoc 正文必须顶格，所以下面不缩进）
write_meson_cross_file() {
    cat > "$CROSS_FILE" <<EOF
[binaries]
c = '$TARGET-gcc'
cpp = '$TARGET-g++'
as = '$TARGET-gcc'
ar = '$TARGET-ar'
strip = '$TARGET-strip'
windres = '$TARGET-windres'
dlltool = '$TARGET-dlltool'
pkg-config = 'pkg-config'
nasm = 'nasm'

[host_machine]
system = 'windows'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'

[built-in options]
prefix = '$PREFIX'
libdir = '$PREFIX/lib'
buildtype = 'release'
default_library = 'static'
prefer_static = true
wrap_mode = 'nofallback'
EOF
}

# cmake toolchain file
write_cmake_toolchain_file() {
    cat > "$TOOLCHAIN_FILE" <<EOF
SET(CMAKE_SYSTEM_NAME Windows)
SET(CMAKE_SYSTEM_PROCESSOR x86_64)

SET(CMAKE_C_COMPILER $TARGET-gcc)
SET(CMAKE_CXX_COMPILER $TARGET-g++)
SET(CMAKE_ASM_COMPILER $TARGET-gcc)
SET(CMAKE_RC_COMPILER_INIT $TARGET-windres)

SET(CMAKE_FIND_ROOT_PATH $PREFIX)
SET(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
SET(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
SET(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
EOF
}

# ===========================3. components======================================
# 顺序 = 依赖拓扑，与 main() 的 STAGES 表一致。
# 每个 build_<name>() 自包含：取源 → 构建 → 该组件专属修补。

# ---- 基础链 ---------------------------------------------------------------------

build_zlib() {
    git_clone https://github.com/madler/zlib.git
    pushd zlib >/dev/null
    ./configure --prefix="$PREFIX" --static
    make -j"$JOBS"
    make install
    popd >/dev/null
}

build_libiconv() {
    # GNU release tarball ships a pre-generated configure: no savannah git, no
    # gnulib bootstrap (its Makefile.devel pins versioned autotools like
    # aclocal-1.18, which the runner lacks). Recipe from Kosm8/rm
    # packages/libiconv.cmake; hash verified against the aliyun GNU mirror.
    local tarball="libiconv-$LIBICONV_VER.tar.gz"
    download_and_verify "$LIBICONV_URL" "$LIBICONV_SHA256" "$tarball"
    rm -rf "libiconv-$LIBICONV_VER"
    tar -xzf "$tarball"
    autotools_build "libiconv-$LIBICONV_VER" --enable-extra-encodings --disable-nls
}

build_brotli() {
    git_clone https://github.com/google/brotli.git
    cmake_build brotli -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF
}

build_fast_float() {
    git_clone https://github.com/fastfloat/fast_float.git
    cmake_build fast_float -DBUILD_TESTING=OFF
}

build_xxhash() {
    # The official cmake project lives in build/cmake, not the repo root
    # (Kosm8: -S <src>/build/cmake). Default branch is dev; no submodules.
    git_clone https://github.com/Cyan4973/xxHash.git
    cmake_build_at xxhash-build xxHash/build/cmake \
        -DBUILD_SHARED_LIBS=OFF -DXXHASH_BUILD_XXHSUM=OFF -DDISPATCH=ON
}

# ---- libass 链 ------------------------------------------------------------------

build_freetype() {
    git_clone https://gitlab.freedesktop.org/freetype/freetype.git
    meson_build freetype -Dzlib=enabled -Dbzip2=disabled -Dpng=disabled \
        -Dbrotli=disabled -Dharfbuzz=disabled
}

build_fribidi() {
    git_clone https://github.com/fribidi/fribidi.git
    meson_build fribidi -Ddocs=false -Dbin=false -Dtests=false
    sed -i 's/^Cflags:/Cflags: -DFRIBIDI_LIB_STATIC/' "$PREFIX/lib/pkgconfig/fribidi.pc"
}

build_harfbuzz() {
    git_clone https://github.com/harfbuzz/harfbuzz.git
    meson_build harfbuzz -Dfreetype=enabled -Dglib=disabled -Dgobject=disabled \
        -Dcairo=disabled -Dchafa=disabled -Dtests=disabled \
        -Dintrospection=disabled -Ddocs=disabled -Dutilities=disabled
    pc_add_libs_private "$PREFIX/lib/pkgconfig/harfbuzz.pc" -lpthread
}

build_libunibreak() {
    git_clone https://github.com/adah1972/libunibreak.git
    # autogen.sh runs ./configure itself unless NOCONFIGURE is set; the bare
    # run would fail cross-compile checks (PE binaries can't execute on Linux).
    pushd libunibreak >/dev/null
    NOCONFIGURE=1 ./autogen.sh
    popd >/dev/null
    autotools_build libunibreak
}

build_libass() {
    git_clone https://github.com/libass/libass.git
    # Inline env: keep the read_file shim out of later packages (single-script,
    # unlike BtbN's per-package docker layers). 子 shell 保证这个 CFLAGS 不外泄。
    (
        export CFLAGS="$CFLAGS -Dread_file=libass_internal_read_file"
        meson_build libass -Dtest=disabled -Dcompare=disabled -Dprofile=disabled \
            -Dfuzz=disabled -Dcheckasm=disabled -Dasm=enabled \
            -Dfontconfig=disabled -Ddirectwrite=enabled -Dlibunibreak=enabled
    )
}

# ---- 解码 / 色彩链 ----------------------------------------------------------------

build_dav1d() {
    git_clone https://code.videolan.org/videolan/dav1d.git
    meson_build dav1d -Denable_tests=false -Denable_tools=false -Denable_examples=false
}

build_lcms2() {
    git_clone https://github.com/mm2/Little-CMS.git
    meson_build Little-CMS -Dfastfloat=true
}

build_highway() {
    git_clone https://github.com/google/highway.git
    meson_build highway -Dcontrib=disabled -Dexamples=disabled -Dtests=disabled \
        -Dtest_standalone=true -Drvv=false
}

build_libjxl() {
    git_clone https://github.com/libjxl/libjxl.git
    cmake_build libjxl \
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
        -DBUILD_SHARED_LIBS=OFF -DJPEGXL_STATIC=ON -DBUILD_TESTING=OFF \
        -DJPEGXL_ENABLE_SKCMS=OFF -DJPEGXL_FORCE_SYSTEM_LCMS2=ON \
        -DJPEGXL_FORCE_SYSTEM_BROTLI=ON -DJPEGXL_FORCE_SYSTEM_HWY=ON \
        -DJPEGXL_ENABLE_HWY_AVX3=OFF -DJPEGXL_ENABLE_HWY_AVX3_ZEN4=OFF \
        -DJPEGXL_ENABLE_HWY_AVX3_SPR=OFF \
        -DJPEGXL_ENABLE_TOOLS=OFF -DJPEGXL_ENABLE_VIEWERS=OFF \
        -DJPEGXL_ENABLE_JPEGLI=OFF -DJPEGXL_ENABLE_DOXYGEN=OFF \
        -DJPEGXL_ENABLE_EXAMPLES=OFF -DJPEGXL_ENABLE_MANPAGES=OFF \
        -DJPEGXL_ENABLE_JNI=OFF -DJPEGXL_ENABLE_PLUGINS=OFF \
        -DJPEGXL_ENABLE_DEVTOOLS=OFF -DJPEGXL_ENABLE_BENCHMARK=OFF \
        -DJPEGXL_BUNDLE_LIBPNG=OFF -DJPEGXL_ENABLE_SJPEG=OFF \
        -DJPEGXL_EMSCRIPTEN=OFF
    # llvm-mingw C++ runtime: libc++ / advapi32 go into Libs.private
    pc_add_libs_private "$PREFIX/lib/pkgconfig/libjxl.pc" -lc++ -ladvapi32
    pc_add_libs_private "$PREFIX/lib/pkgconfig/libjxl_threads.pc" -lc++ -ladvapi32
    echo "Requires.private: lcms2" >> "$PREFIX/lib/pkgconfig/libjxl_cms.pc"
}

build_zimg() {
    git_clone https://github.com/sekrit-twc/zimg.git
    pushd zimg >/dev/null
    # upstream misses a stddef include in the API TU; drop the sed if they fix it
    sed -i '1i #include <cstddef>' src/zimg/api/zimg.cpp
    ./autogen.sh
    popd >/dev/null
    autotools_build zimg --enable-static --with-pic
}

# ---- Vulkan 链 ---------------------------------------------------------------------

build_vulkan_headers() {
    git_clone https://github.com/KhronosGroup/Vulkan-Headers.git
    cmake_build Vulkan-Headers -DVULKAN_HEADERS_ENABLE_MODULE=NO \
        -DVULKAN_HEADERS_ENABLE_TESTS=NO -DVULKAN_HEADERS_ENABLE_INSTALL=YES
}

build_vulkan_shim_loader() {
    # BtbN's static vulkan loader. The repo carries Vulkan-Headers as a git
    # submodule; the --recursive clone already brings it in, so no manual clone
    # (would collide: "destination path already exists").
    # 原脚本未指定 -G（默认 Unix Makefiles），保持不变。
    git_clone https://github.com/BtbN/Vulkan-Shim-Loader.git
    cmake -S Vulkan-Shim-Loader -B Vulkan-Shim-Loader/build \
        -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN_FILE" \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$PREFIX" \
        -DVULKAN_SHIM_IMPERSONATE=ON
    cmake --build Vulkan-Shim-Loader/build -j "$JOBS"
    cmake --install Vulkan-Shim-Loader/build
}

build_shaderc() {
    # shaderc dropped git submodules for a Chromium-style DEPS file; sync the
    # known-good third_party pointers with its own tool (BtbN does the same).
    git_clone https://github.com/google/shaderc.git
    pushd shaderc >/dev/null
    python3 utils/git-sync-deps
    # Flag set mirrors Kosm8/rm (verified green). ENABLE_SPIRV_TOOLS_INSTALL is
    # mandatory with current glslang: its install(EXPORT) configure-time check
    # requires SPIRV-Tools-opt in the export set even though we never install.
    cmake -S . -B build -GNinja \
        -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN_FILE" \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_FIND_ROOT_PATH="$PREFIX" \
        -DSHADERC_SKIP_TESTS=ON -DSHADERC_SKIP_EXAMPLES=ON \
        -DSHADERC_SKIP_EXECUTABLES=ON -DSHADERC_SKIP_SPVC=ON \
        -DSHADERC_SKIP_COPYRIGHT_CHECK=ON -DSHADERC_SKIP_INSTALL=ON \
        -DSPIRV_SKIP_EXECUTABLES=ON -DSPIRV_SKIP_TESTS=ON \
        -DSPIRV_WERROR=OFF -DDISABLE_RTTI=ON -DDISABLE_EXCEPTIONS=ON \
        -DENABLE_HLSL=OFF -DSHADERC_ENABLE_HLSL=OFF \
        -DENABLE_SPIRV_TOOLS_INSTALL=ON -DSPIRV_TOOLS_BUILD_STATIC=ON \
        -DSPIRV_TOOLS_LIBRARY_TYPE=STATIC -DMINGW_COMPILER_PREFIX="$TARGET" \
        -DENABLE_GLSLANG_BINARIES=OFF
    cmake --build build -j "$JOBS"
    # 手工安装（SKIP_INSTALL=ON，上游不提供 install 规则）
    mkdir -p "$PREFIX/include/shaderc" "$PREFIX/lib/pkgconfig"
    cp -a libshaderc/include/shaderc/. "$PREFIX/include/shaderc/"
    cp build/libshaderc/libshaderc_combined.a "$PREFIX/lib/"
    cp build/shaderc_combined.pc "$PREFIX/lib/pkgconfig/shaderc.pc"
    popd >/dev/null
}

build_spirv_cross() {
    git_clone https://github.com/KhronosGroup/SPIRV-Cross.git
    pushd SPIRV-Cross >/dev/null
    cmake -S . -B build -GNinja \
        -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN_FILE" \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$PREFIX" \
        -DBUILD_SHARED_LIBS=OFF -DSPIRV_CROSS_SHARED=OFF -DSPIRV_CROSS_CLI=OFF \
        -DSPIRV_CROSS_ENABLE_TESTS=OFF -DSPIRV_CROSS_ENABLE_MSL=OFF \
        -DSPIRV_CROSS_ENABLE_CPP=OFF -DSPIRV_CROSS_ENABLE_REFLECT=OFF \
        -DSPIRV_CROSS_ENABLE_UTIL=OFF -DSPIRV_CROSS_EXCEPTIONS_TO_ASSERTIONS=ON
    cmake --build build -j "$JOBS"
    # merge the static libs into one C-API archive (llvm-mingw proven recipe)
    pushd build >/dev/null
    llvm-lib /out:libspirv-cross-c.a libspirv-cross-c.a \
        libspirv-cross-core.a libspirv-cross-glsl.a libspirv-cross-hlsl.a
    popd >/dev/null
    cmake --install build
    # mpv only looks for spirv-cross-c-shared.pc
    ln -sf spirv-cross-c.pc "$PREFIX/lib/pkgconfig/spirv-cross-c-shared.pc"
    pc_add_libs_private "$PREFIX/lib/pkgconfig/spirv-cross-c-shared.pc" -lc++
    popd >/dev/null
}

build_libplacebo() {
    git_clone https://code.videolan.org/videolan/libplacebo.git
    meson_build libplacebo -Dvulkan=enabled -Dvk-proc-addr=enabled \
        -Dvulkan-registry="$PREFIX/share/vulkan/registry/vk.xml" \
        -Dshaderc=enabled -Dglslang=disabled -Dlcms=enabled -Dxxhash=enabled \
        -Dopengl=enabled -Dd3d11=enabled \
        -Ddemos=false -Dtests=false -Dbench=false -Dfuzz=false
    pc_add_libs_private "$PREFIX/lib/pkgconfig/libplacebo.pc" -lc++
}

# ---- mpv 直链 ------------------------------------------------------------------------

build_libudfread() {
    git_clone https://code.videolan.org/videolan/libudfread.git
    meson_build libudfread
}

build_libbluray() {
    git_clone https://code.videolan.org/videolan/libbluray.git
    # drop find_library() which breaks cross builds (must run BEFORE meson)
    # TODO(评审): 一刀切删除所有含 find_library 的行，上游 meson.build 一变就可能
    #             "undefined variable"；至少加断言核对删除行数。
    sed -i '/find_library/d' libbluray/meson.build
    # TODO(评审): -Dc_args 会整体覆盖环境变量 CFLAGS（见 mpv 段的 NOTE），
    #             所以 libbluray 实际没有拿到 -march=znver3 / -flto=thin /
    #             sections 标志。如需一致，改成 -Dc_args="$CFLAGS -Ddec_init=..."。
    meson_build libbluray \
        -Denable_docs=false -Denable_tools=false -Denable_devtools=false \
        -Denable_examples=false -Dbdj_jar=disabled \
        -Dfontconfig=disabled -Dlibxml2=disabled -Dfreetype=enabled \
        -Dc_args="-Ddec_init=libbluray_dec_init -Ddir_open_default=libbluray_dir_open_default -Dfile_open_default=libbluray_file_open_default"
    sed -i 's/-lbluray/-lbluray -lgdi32/' "$PREFIX/lib/pkgconfig/libbluray.pc"
}

build_libarchive() {
    git_clone https://github.com/libarchive/libarchive.git
    cmake_build libarchive -DCMAKE_INSTALL_LIBDIR=lib \
        -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF \
        -DENABLE_ZLIB=ON -DENABLE_ICONV=ON \
        -DENABLE_{CAT,CPIO,TAR,TEST,UNZIP}=OFF \
        -DENABLE_{LIBXML2,EXPAT,OPENSSL,PCREPOSIX,PCRE2POSIX}=OFF \
        -DENABLE_{BZIP2,LZMA,LZ4,ZSTD,LZO,LIBB2,CNG}=OFF \
        -DENABLE_WIN32_XMLLITE=OFF -DENABLE_ACL=OFF -DENABLE_WERROR=OFF \
        -DPOSIX_REGEX_LIB=OFF -DWINDOWS_VERSION=WIN10
}

build_uchardet() {
    git_clone https://gitlab.freedesktop.org/uchardet/uchardet.git
    cmake_build uchardet -DBUILD_SHARED_LIBS=OFF -DBUILD_BINARY=OFF \
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5
}

build_luajit() {
    git_clone https://github.com/LuaJIT/LuaJIT.git v2.1
    pushd LuaJIT >/dev/null
    # LuaJIT is the ONE package that runs the *host* GCC (minilua / buildvm / the
    # architecture probe in src/Makefile). A globally exported CFLAGS carrying
    # clang-only -flto=thin leaks into that host build:
    #   cc1: error: unrecognized argument to '-flto=' option: 'thin'
    #   Makefile:270: *** Unsupported target architecture.  Stop.
    # Note it dies on "make clean" already, because the probe runs at parse time.
    # Run the whole LuaJIT build in a subshell with CFLAGS/CXXFLAGS/LDFLAGS removed
    # from the environment. The parent shell keeps them for FFmpeg / mpv below.
    # TARGET_CFLAGS (make command-line var, always wins over the Makefile) feeds
    # only the cross clang: plain -O3/-march, NO LTO and NO section flags, because
    # LuaJIT's amalgamated build + self-modifying codegen dislikes LTO.
    local lj_cflags="-O3 -pipe -march=znver3"
    # libm is the only private dep on llvm-mingw
    sed -i 's/^Libs.private:.*/Libs.private: -lm/' etc/luajit.pc
    # FILE_T and INSTALL_DEP are only needed to glue the install target
    (
        unset CFLAGS CXXFLAGS LDFLAGS
        make TARGET_SYS=Windows clean
        make TARGET_SYS=Windows PREFIX="$PREFIX" HOST_CC=gcc CROSS="$TARGET-" \
            TARGET_CFLAGS="$lj_cflags" BUILDMODE=static FILE_T=luajit.exe \
            INSTALL_DEP=src/luajit.exe amalg
        make TARGET_SYS=Windows PREFIX="$PREFIX" FILE_T=luajit.exe \
            INSTALL_DEP= install
    )
    popd >/dev/null
}

build_cppwinrt() {
    # win32-smtc needs the C++/WinRT projection headers, generated from the
    # Windows metadata that windows-rs carries. Versions follow upstream mpv CI.
    #
    # cppwinrt source tarball; tag has no "v" prefix. (The nuget package is a
    # zip and ships a Windows exe -- useless on the Linux runner.)
    wget -q "https://github.com/microsoft/cppwinrt/archive/refs/tags/$CPPWINRT_VER.tar.gz" -O - | tar -xz

    # windows-rs: sparse checkout, 只取默认 Windows metadata
    git clone --depth=1 --filter=blob:none --sparse -b "$WINDOWS_RS_VER" \
        https://github.com/microsoft/windows-rs.git
    git -C windows-rs sparse-checkout set crates/libs/bindgen/default

    local src="cppwinrt-$CPPWINRT_VER"
    # host build: override the target CFLAGS/CXXFLAGS (znver3 is meaningless here)
    CFLAGS="-O2 -pipe" CXXFLAGS="-O2 -pipe" LDFLAGS= \
        cmake -S "$src" -B "$src/build" -GNinja -DCMAKE_CXX_COMPILER=g++ \
            -DCMAKE_BUILD_TYPE=Release -DCPPWINRT_BUILD_VERSION="$CPPWINRT_VER"
    cmake --build "$src/build" --target cppwinrt -j "$JOBS"

    "$src/build/cppwinrt" \
        -input windows-rs/crates/libs/bindgen/default \
        -output "$PREFIX/include"
}

# ---- FFmpeg --------------------------------------------------------------------------

build_ffmpeg() {
    # Only the libs mpv actually needs: zlib, iconv, dav1d (AV1), libjxl
    # (jpeg-xl decode + screenshot), zimg, schannel (https/m3u8).
    # Built-in hwaccels (d3d11va/dxva2) are always on for mingw targets.
    #
    # git_clone 的第 2 参数是分支，不能用来改目录名；这里仓库目录统一为小写 ffmpeg。
    git clone --depth=1 --recursive --shallow-submodules \
        https://github.com/FFmpeg/FFmpeg.git ffmpeg
    pushd ffmpeg >/dev/null
    # llvm-mingw ships no $TARGET-pkg-config, and ffmpeg configure does NOT read
    # the PKG_CONFIG env var: it defaults to ${cross_prefix}pkg-config and
    # silently degrades to /bin/false when missing (-> "dav1d not found using
    # pkg-config"). Pass it explicitly; search dirs come from the global
    # PKG_CONFIG_LIBDIR export above.
    # ffmpeg's configure 自行组装 CFLAGS/LDFLAGS；显式经 --extra-cflags/
    # --extra-ldflags 传入，保证 sections + LTO 标志一定生效。
    ./configure --prefix="$PREFIX" --pkg-config=pkg-config --pkg-config-flags="--static" \
        --cross-prefix="$TARGET-" --arch=x86_64 --target-os=mingw32 \
        --enable-cross-compile \
        --enable-gpl --enable-static --disable-shared --disable-{doc,programs} \
        --disable-autodetect --disable-debug --disable-avdevice \
        --enable-runtime-cpudetect --enable-lto=thin \
        --extra-cflags="$CFLAGS" --extra-ldflags="$LDFLAGS" \
        --enable-{zlib,iconv,libdav1d,libjxl,libzimg,schannel,d3d11va,d3d12va} \
        --disable-encoders \
        --enable-encoder={libjxl,png,ac3,dca,eac3,truehd} \
        --disable-{librav1e,librsvg,openal} \
        || { cat ffbuild/config.log; exit 1; }
    make -j"$JOBS"
    make install
    popd >/dev/null
}

# ---- mpv -----------------------------------------------------------------------------

build_mpv() {
    # NOTE: -Dc_args/-Dc_link_args override (not append to) the CFLAGS/LDFLAGS
    # environment variables, so they are re-added here or mpv would silently
    # lose -march=znver3 / -flto=thin / the trimming flags.
    #
    # meson issue 10172: --prefer-static makes meson search for libiconv only in
    # the compiler's own directories -> add -L$PREFIX/lib -liconv explicitly.
    #
    # uchardet master deprecates uchardet_get_charset, which mpv master still
    # uses (and mpv builds with -Werror) -- silence until mpv switches API.
    local args=(
        --cross-file "$CROSS_FILE"
        --werror
        -Dlibmpv=false
        -Dtests=false
        # static single-file exe; crossfile built-ins already set
        # buildtype=release / default_library=static / prefer_static=true
        -Db_ndebug=true
        -Db_lto=true
        -Db_lto_mode=thin
        -Dc_link_args="-L$PREFIX/lib -liconv $LDFLAGS"
        -Dcpp_link_args="-L$PREFIX/lib -liconv $LDFLAGS"
        -Dc_args="-Wno-deprecated-declarations $CFLAGS"
        -Dgpl="$GPL"
        -Dlua=luajit
        -D{d3d11,iconv,lcms2,libarchive,libbluray,shaderc,spirv-cross,uchardet,vulkan,win32-smtc,zimg,zlib}=enabled
        # Explicitly disable everything not built above, so nothing unwanted gets
        # picked up accidentally (crossfile already sets wrap_mode=nofallback).
        -D{cdda,cuda-hwaccel,jpeg,javascript,libcurl,openal,pulse,rubberband,sdl2-audio,sdl2-video,sixel,subrandr,vapoursynth,dvdnav,egl-angle,egl-angle-lib,egl-angle-win32}=disabled
    )
    meson setup "${args[@]}" build
    meson compile -C build -j "$JOBS"
}

build_package() {
    mkdir -p "$ARTIFACT_DIR"
    cp build/mpv.{exe,com} "$ARTIFACT_DIR/"
    # strip symbols/debug info that --gc-sections cannot remove
    "${TARGET}-strip" -s "$ARTIFACT_DIR/mpv.exe" "$ARTIFACT_DIR/mpv.com" || true
    ls -l "$ARTIFACT_DIR"
}

# ===========================4. main=============================================

# 阶段表：id=显示名。顺序 = 依赖拓扑；id 同时是 build_<id>() 函数名和命令行选择器。
# 新增组件：写一个 build_<id>()，然后在表里加一行即可。
readonly STAGES=(
    "zlib=Building zlib"
    "libiconv=Building libiconv"
    "brotli=Building brotli"
    "fast_float=Building fast_float"
    "xxhash=Building xxhash"
    "freetype=Building freetype"
    "fribidi=Building fribidi"
    "harfbuzz=Building harfbuzz"
    "libunibreak=Building libunibreak"
    "libass=Building libass"
    "dav1d=Building dav1d"
    "lcms2=Building lcms2"
    "highway=Building highway"
    "libjxl=Building libjxl"
    "zimg=Building zimg"
    "vulkan_headers=Building Vulkan-Headers"
    "vulkan_shim_loader=Building Vulkan-Shim-Loader"
    "shaderc=Building shaderc"
    "spirv_cross=Building SPIRV-Cross"
    "libplacebo=Building libplacebo"
    "libudfread=Building libudfread"
    "libbluray=Building libbluray"
    "libarchive=Building libarchive"
    "uchardet=Building uchardet"
    "luajit=Building LuaJIT"
    "cppwinrt=Building cppwinrt"
    "ffmpeg=Building FFmpeg"
    "mpv=Building mpv"
    "package=Packaging"
)

main() {
    check_toolchain
    setup_environment
    write_meson_cross_file
    write_cmake_toolchain_file

    # 命令行参数 = 只构建这些阶段（仍按 STAGES 的拓扑顺序执行，不按参数顺序）
    local selected=("$@")
    local entry id label
    local valid=()
    for entry in "${STAGES[@]}"; do valid+=("${entry%%=*}"); done
    for id in "${selected[@]}"; do
        [[ " ${valid[*]} " == *" $id "* ]] \
            || die "unknown stage '$id' (valid: ${valid[*]})"
    done

    for entry in "${STAGES[@]}"; do
        id=${entry%%=*}; label=${entry#*=}
        if (( ${#selected[@]} )) && [[ " ${selected[*]} " != *" $id "* ]]; then
            continue
        fi
        group "$label"
        "build_$id"
        endgroup
    done
}

main "$@"
