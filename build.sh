#!/bin/bash
set -euo pipefail

my_top_dir="$PWD"
LOG_FILE="$my_top_dir/KernelBuild.log"

# Truncate log first, then redirect stdout/stderr
: > "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

NPROC="${JOBS:-$(nproc)}"

KERNEL_DIR="$my_top_dir/kernel-5.15"
REL_KERNEL_OUT="$my_top_dir/out_krn/target/product/mgk_64_entry_level_k515/obj/KERNEL_OBJ"
kernel_out_dir="$REL_KERNEL_OUT/kernel-5.15"
MODULES_STAGING_DIR="$REL_KERNEL_OUT/staging"
KERNEL_ZIMAGE_OUT="$kernel_out_dir/arch/arm64/boot/Image.gz"
TARGET_KERNEL_CONFIG="$kernel_out_dir/.config"

# Optional: enable ccache if available and not disabled
if command -v ccache >/dev/null 2>&1 && [ "${USE_CCACHE:-1}" = "1" ]; then
    CC_PREFIX="ccache "
    export CCACHE_SLOPPINESS="${CCACHE_SLOPPINESS:-file_macro,include_file_mtime,time_macros}"
else
    CC_PREFIX=""
fi

export PATH="${my_top_dir}/prebuilts/build-tools/path/linux-x86:${my_top_dir}/prebuilts/build-tools/linux-x86/bin:${my_top_dir}/prebuilts/clang/host/linux-x86/clang-r450784d/bin:${my_top_dir}/kernel/prebuilts/kernel-build-tools/linux-x86/bin:${kernel_out_dir}/host_tools:${PATH}"

export CLANG_TRIPLE=""
export CROSS_COMPILE="aarch64-linux-gnu-"
export CROSS_COMPILE_COMPAT=""
export CROSS_COMPILE_ARM32=""
export ARCH="arm64"
export SUBARCH=""
export MAKE_GOALS="all"
export HOSTCC="${CC_PREFIX}clang"
export HOSTCXX="${CC_PREFIX}clang++"
export CC="${CC_PREFIX}clang"
export CPP="${CC_PREFIX}clang-cpp"
export LLD="ld.lld"
export AR="llvm-ar"
export RANLIB="llvm-ranlib"
export OBJCOPY="llvm-objcopy"
export OBJDUMP="llvm-objdump"
export SIZE="llvm-size"
export READELF="llvm-readelf"
export STRIP="strip"

export C_INCLUDE_PATH="${my_top_dir}/prebuilts/clang/host/linux-x86/clang-r450784d/lib64/clang/14.0.6/include:/usr/local/include:/usr/include/x86_64-linux-gnu:/usr/include:${my_top_dir}/kernel/prebuilts/kernel-build-tools/linux-x86/include${C_INCLUDE_PATH:+:${C_INCLUDE_PATH}}"
export LIBRARY_PATH="${my_top_dir}/prebuilts/clang/host/linux-x86/clang-r450784d/lib64/clang/14.0.6/lib:/usr/local/lib:/usr/lib:${my_top_dir}/kernel/prebuilts/kernel-build-tools/linux-x86/lib64${LIBRARY_PATH:+:${LIBRARY_PATH}}"
export LD_LIBRARY_PATH="${my_top_dir}/prebuilts/clang/host/linux-x86/clang-r450784d/lib64/clang/14.0.6/lib:/usr/local/lib:/usr/lib:${my_top_dir}/kernel/prebuilts/kernel-build-tools/linux-x86/lib64${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"

mkdir -vp "$kernel_out_dir" "$MODULES_STAGING_DIR"

python3 "$my_top_dir/kernel-5.15/scripts/gen_build_config.py" \
    --kernel-defconfig mgk_64_k515_defconfig \
    --kernel-defconfig-overlays "" \
    --kernel-build-config-overlays "" \
    -m user \
    -o "${REL_KERNEL_OUT}/build.config"

cp -p "$my_top_dir/kernel-5.15/arch/arm64/configs/mgk_64_k515_defconfig" "${REL_KERNEL_OUT}/mgk_64_k515.config"

COMMON_MAKE_ARGS=(
    -j"$NPROC"
    -C "$KERNEL_DIR"
    O="$kernel_out_dir"
    LLVM=1
    LLVM_IAS=1
    DEPMOD=depmod
    DTC="${kernel_out_dir}/scripts/dtc/dtc"
)

# 1. Defconfig + main kernel & modules build in one pass
make "${COMMON_MAKE_ARGS[@]}" \
    gki_defconfig \
    ../../../../out_krn/target/product/mgk_64_entry_level_k515/obj/KERNEL_OBJ/mgk_64_k515.config \
    entry_level.config \
    userdebug.config
    
# Disable Clang / Kernel LTO
"$KERNEL_DIR/scripts/config" --file "$TARGET_KERNEL_CONFIG" \
    --disable LTO \
    --disable LTO_CLANG \
    --disable LTO_CLANG_THIN \
    --disable LTO_CLANG_FULL \
    --enable LTO_NONE

make "${COMMON_MAKE_ARGS[@]}" olddefconfig
make "${COMMON_MAKE_ARGS[@]}" all Image.lz4
make "${COMMON_MAKE_ARGS[@]}" INSTALL_MOD_PATH="$MODULES_STAGING_DIR" modules_install

# 2. Build and install external MediaTek kernel modules
VENDOR_MODULES=(
    "vendor/mediatek/kernel_modules/met_drv_v3"
    "vendor/mediatek/kernel_modules/connectivity/common"
    "vendor/mediatek/kernel_modules/connectivity/conninfra"
    "vendor/mediatek/kernel_modules/connectivity/connfem"
    "vendor/mediatek/kernel_modules/connectivity/gps/gps_stp"
    "vendor/mediatek/kernel_modules/connectivity/gps/data_link/plat/v010"
    "vendor/mediatek/kernel_modules/connectivity/gps/data_link/plat/v030"
    "vendor/mediatek/kernel_modules/connectivity/gps/data_link/plat/v050"
    "vendor/mediatek/kernel_modules/connectivity/gps/gps_pwr"
    "vendor/mediatek/kernel_modules/connectivity/gps/gps_scp"
    "vendor/mediatek/kernel_modules/gpu"
    "vendor/mediatek/kernel_modules/connectivity/fmradio"
)

# Pre-create output directories in a single mkdir call
mkdir -p "${VENDOR_MODULES[@]/#/${REL_KERNEL_OUT}/}"

build_one_module() {
    local mod_rel="$1"
    local mod_src="$my_top_dir/$mod_rel"

    # Skip cleanly if the module directory isn't present in this source drop
    if [ ! -d "$mod_src" ]; then
        echo "Skipping missing module directory: $mod_rel"
        return 0
    fi

    # If the module has no Kbuild or Makefile, check if it uses another build system
    if [ ! -f "$mod_src/Kbuild" ] && [ ! -f "$mod_src/Makefile" ]; then
        echo "No Kbuild/Makefile found in $mod_rel; listing contents:"
        ls -la "$mod_src"
        return 1
    fi

    make -j"$NPROC" \
        -C "$KERNEL_DIR" \
        O="$kernel_out_dir" \
        M="$mod_src" \
        KERNEL_SRC="$KERNEL_DIR" \
        LLVM=1 \
        LLVM_IAS=1 \
        DEPMOD=depmod \
        DTC="${kernel_out_dir}/scripts/dtc/dtc" \
        modules

    make -j"$NPROC" \
        -C "$KERNEL_DIR" \
        O="$kernel_out_dir" \
        M="$mod_src" \
        KERNEL_SRC="$KERNEL_DIR" \
        LLVM=1 \
        LLVM_IAS=1 \
        DEPMOD=depmod \
        DTC="${kernel_out_dir}/scripts/dtc/dtc" \
        INSTALL_MOD_PATH="$MODULES_STAGING_DIR" \
        "INSTALL_MOD_DIR=extra/../$mod_rel" \
        "INSTALL_HDR_PATH=${REL_KERNEL_OUT}/kernel_uapi_headers/usr" \
        modules_install
}
