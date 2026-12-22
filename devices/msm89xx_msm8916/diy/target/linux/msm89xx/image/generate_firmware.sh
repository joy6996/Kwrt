#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Build firmware bundle: compiles qhypstub (AArch64 asm) and lk2nd (ARM),
# signs them with qtestsign, and packs a ZIP.

set -euo pipefail

OUT_FILE="${1:-uz801v3-firmware.zip}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

###############################################################################
# Pinned third-party inputs (reproducible, integrity-checked boot chain)
###############################################################################

QHYPSTUB_COMMIT="fca3c513b6fb5e5b8fabae21dac1f4a5c0b51bc6"
LK2ND_COMMIT="de1b35f4bf19b2ea47339fa30e2fd54ca4d0cfca"
QTESTSIGN_COMMIT="0eef3b552b1ada848f22bad38ab2e40407307c5b"
FWZIP_URL="https://github.com/Mio-sha512/openstick-stuff/raw/672c139734f42b0d3bbaa0f21038943a998511ac/builder-stuff/dragonboard-410c-bootloader-emmc-linux-176.zip"
FWZIP_SHA256="a37c4e82a970ae2350fcfc7180559caf1dc3928e7c169316fe4ab899b7d305ad"

###############################################################################
# Temporary working directory
###############################################################################

# Respect OpenWrt-provided TMPDIR if present; otherwise create a private one.
CLEANUP_DIR=""
if [ -z "${TMPDIR:-}" ]; then
    TMPDIR="$(mktemp -d)"
    CLEANUP_DIR="$TMPDIR"
fi

trap 'if [ -n "$CLEANUP_DIR" ]; then rm -rf "$CLEANUP_DIR"; fi' EXIT

BUILDDIR="$TMPDIR/msm8916-firmware-build"
mkdir -p "$BUILDDIR"

###############################################################################
# Persistent download cache
###############################################################################

: "${TOPDIR:?TOPDIR not set}"

DL_DIR="$TOPDIR/dl/msm8916-firmware"

mkdir -p "$DL_DIR"

###############################################################################
# Toolchain detection
###############################################################################

if [ -n "${STAGING_DIR:-}" ]; then

    TOOLCHAIN_DIR="$(find "$STAGING_DIR/../toolchain-"* \
        -maxdepth 0 -type d 2>/dev/null | head -1 || true)"

    if [ -n "$TOOLCHAIN_DIR" ] && [ -d "$TOOLCHAIN_DIR/bin" ]; then

        export PATH="$TOOLCHAIN_DIR/bin:$PATH"

        AARCH64_PREFIX="$(
            ls \
                "$TOOLCHAIN_DIR/bin/"aarch64-openwrt-linux-musl-gcc \
                "$TOOLCHAIN_DIR/bin/"aarch64-openwrt-linux-gcc \
                2>/dev/null |
            head -1 |
            xargs -r basename |
            sed 's/-gcc$//'
        )"

        if [ -n "$AARCH64_PREFIX" ]; then

            AARCH64_CROSS="${AARCH64_PREFIX}-"
            AARCH64_CC="${AARCH64_PREFIX}-gcc"
            AARCH64_AS="${AARCH64_PREFIX}-as"
            AARCH64_LD="${AARCH64_PREFIX}-ld"
            AARCH64_AR="${AARCH64_PREFIX}-ar"
            AARCH64_OBJCOPY="${AARCH64_PREFIX}-objcopy"

        fi
    fi

    if [ -d "$STAGING_DIR/../host/bin" ]; then
        export PATH="$STAGING_DIR/../host/bin:$PATH"
    fi

fi

###############################################################################
# Default toolchain names
###############################################################################

: "${AARCH64_CROSS:=aarch64-openwrt-linux-}"
: "${AARCH64_CC:=aarch64-openwrt-linux-gcc}"
: "${AARCH64_AS:=aarch64-openwrt-linux-as}"
: "${AARCH64_LD:=aarch64-openwrt-linux-ld}"
: "${AARCH64_AR:=aarch64-openwrt-linux-ar}"
: "${AARCH64_OBJCOPY:=aarch64-openwrt-linux-objcopy}"
: "${ARM_CROSS:=arm-none-eabi-}"

###############################################################################
# Sanity checks
###############################################################################

echo "[+] Checking toolchains..."

command -v "${AARCH64_CC}" >/dev/null ||
{
    echo "[!] Error: ${AARCH64_CC} not found"
    exit 1
}

command -v "${AARCH64_AS}" >/dev/null ||
{
    echo "[!] Error: ${AARCH64_AS} not found"
    exit 1
}

command -v "${ARM_CROSS}gcc" >/dev/null ||
{
    echo "[!] Error: ${ARM_CROSS}gcc not found"
    exit 1
}

echo "[+] Found aarch64 toolchain: $(command -v ${AARCH64_CC})"
echo "[+] Found aarch64 assembler: $(command -v ${AARCH64_AS})"
echo "[+] Found arm toolchain: $(command -v ${ARM_CROSS}gcc)"

###############################################################################
# Bootloader patch self-check
###############################################################################

verify_aboot_markers() {
    local bin="$1"
    local marker

    if [ ! -f "$bin" ]; then
        echo "[!] Error: missing aboot binary: $bin" >&2
        exit 1
    fi

    for marker in "boot failover count" "rebooting the device - recovery"; do
        if ! grep -aqF -- "$marker" "$bin"; then
            echo "[!] Error: $bin lacks expected lk2nd patch marker: $marker" >&2
            exit 1
        fi
    done
}

###############################################################################
# Repository cache (checked out to pinned commits)
###############################################################################

case_commit() {
    case "$1" in
        qhypstub) echo "$QHYPSTUB_COMMIT" ;;
        lk2nd) echo "$LK2ND_COMMIT" ;;
        qtestsign) echo "$QTESTSIGN_COMMIT" ;;
        *)
            echo "[!] Error: no pinned commit configured for repository $1" >&2
            exit 1
            ;;
    esac
}

for name in qhypstub lk2nd qtestsign; do

    pin="$(case_commit "$name")"
    CACHE_DIR="$DL_DIR/$name"
    BUILD_DIR="$BUILDDIR/$name"

    if [ ! -d "$CACHE_DIR/.git" ] || \
       ! git -C "$CACHE_DIR" rev-parse \
            --is-inside-work-tree >/dev/null 2>&1; then

        rm -rf "$CACHE_DIR"

        echo "[+] Downloading $name..."

        git clone \
            "https://github.com/msm8916-mainline/$name.git" \
            "$CACHE_DIR"

    else

        echo "[+] Using cached $name"

    fi

    # A cached clone is only reusable after checking out and verifying the
    # pinned commit.  Fetch the pin if an older cache predates it.
    if ! git -C "$CACHE_DIR" cat-file -e "${pin}^{commit}" 2>/dev/null; then
        echo "[+] Fetching pinned commit for $name..."
        git -C "$CACHE_DIR" fetch --tags --force origin || true
        if ! git -C "$CACHE_DIR" cat-file -e "${pin}^{commit}" 2>/dev/null; then
            git -C "$CACHE_DIR" fetch --depth 1 origin "$pin"
        fi
    fi

    git -C "$CACHE_DIR" checkout --detach --force "$pin"

    actual="$(git -C "$CACHE_DIR" rev-parse HEAD)"
    if [ "$actual" != "$pin" ]; then
        echo "[!] Error: $name HEAD $actual does not match pinned $pin" >&2
        exit 1
    fi
    echo "[+] $name at pinned commit $pin"

    rm -rf "$BUILD_DIR"

    cp -a "$CACHE_DIR" "$BUILD_DIR"

done

###############################################################################
# Build qhypstub (pure AArch64 assembly)
###############################################################################

echo "[+] Compiling qhypstub..."

if [ ! -f "$BUILDDIR/qhypstub/qhypstub.elf" ]; then

    env -u MAKEFLAGS MAKEFLAGS= \
    make -C "$BUILDDIR/qhypstub" clean \
        CROSS_COMPILE="$AARCH64_CROSS" \
        CC="$AARCH64_CC" \
        AS="$AARCH64_AS" \
        LD="$AARCH64_LD" \
        AR="$AARCH64_AR" \
        OBJCOPY="$AARCH64_OBJCOPY" || true

    env -u MAKEFLAGS MAKEFLAGS= \
    make -C "$BUILDDIR/qhypstub" \
        CROSS_COMPILE="$AARCH64_CROSS" \
        CC="$AARCH64_CC" \
        AS="$AARCH64_AS" \
        LD="$AARCH64_LD" \
        AR="$AARCH64_AR" \
        OBJCOPY="$AARCH64_OBJCOPY"

else

    echo "[+] qhypstub already compiled"

fi

###############################################################################
# Build lk2nd
###############################################################################

echo "[+] Compiling lk2nd..."

if [ ! -f "$BUILDDIR/lk2nd/build-lk1st-msm8916/emmc_appsboot.mbn" ]; then

(
    cd "$BUILDDIR/lk2nd"

    # Project patches (recovery key GPIO + boot-failover counter).  Resolve
    # them relative to this script: the KWRT layout keeps the patches beside
    # generate_firmware.sh under devices/.../diy/target/linux/msm89xx/image/.
    LK2ND_PATCHES="$SCRIPT_DIR/lk2nd-patches"
    if [ ! -d "$LK2ND_PATCHES" ]; then
        echo "[!] Error: lk2nd patch directory not found: $LK2ND_PATCHES" >&2
        exit 1
    fi
    shopt -s nullglob
    LK2ND_PATCH_FILES=("$LK2ND_PATCHES"/*.patch)
    if [ "${#LK2ND_PATCH_FILES[@]}" -eq 0 ]; then
        echo "[!] Error: no lk2nd patches found in $LK2ND_PATCHES" >&2
        exit 1
    fi
    for p in "${LK2ND_PATCH_FILES[@]}"; do
        echo "[+] Applying $(basename "$p")"
        if ! patch -p1 --forward --batch < "$p"; then
            echo "[!] Error: failed to apply lk2nd patch $(basename "$p")" >&2
            exit 1
        fi
    done

    # --- Per-board recovery-key selection -------------------------------------
    # The recovery key is the GPIO lk2nd samples at power-on to decide whether
    # to boot the recovery partition.  It is board-specific:
    #   * mf800b / mifib-v12 are buttonless; their reset button is wired to
    #     TLMM GPIO102 (active-low) and is safe to use as the recovery key.
    #   * hmuf02v5 (== hmu05, same board) has its reset button on TLMM GPIO37,
    #     which is ALSO the EDL strap: holding it at power-on drops the SoC
    #     straight into EDL before lk2nd runs, so it can never act as a
    #     recovery key.  Leave it unset there - recovery stays reachable via
    #     `reboot recovery` and the 3-strike auto-failover.
    # Derive the family from the firmware.zip path ($1); an explicit
    # RECOVERY_KEY_GPIO env var still overrides the auto-detection.
    FW_NAME="$(basename "${OUT_FILE%.zip}")"
    _auto_gpio=""; _auto_low=""
    case "$FW_NAME" in
        *mifib-v12*|*mf800b*) _auto_gpio=102; _auto_low=1 ;;
    esac
    if [ -n "${RECOVERY_KEY_GPIO:-}" ]; then
        RECOVERY_KEY_ACTIVE_LOW="${RECOVERY_KEY_ACTIVE_LOW:-1}"
    else
        RECOVERY_KEY_GPIO="$_auto_gpio"
        RECOVERY_KEY_ACTIVE_LOW="$_auto_low"
    fi
    if [ -n "$RECOVERY_KEY_GPIO" ]; then
        WANT_KEY_LINE="gpio=${RECOVERY_KEY_GPIO} active_low=${RECOVERY_KEY_ACTIVE_LOW:-1}"
    else
        WANT_KEY_LINE="none"
    fi

    # Force a rebuild when the recovery-key setting changes between boards, so a
    # lk2nd binary cached from a previous board is never silently reused.
    LK_BUILDDIR="$BUILDDIR/lk2nd/build-lk1st-msm8916"
    KEY_STAMP="$BUILDDIR/.recovery_key.stamp"
    if [ -f "$LK_BUILDDIR/emmc_appsboot.mbn" ] && \
       [ "$(cat "$KEY_STAMP" 2>/dev/null)" != "$WANT_KEY_LINE" ]; then
        echo "[+] recovery key setting changed ($(cat "$KEY_STAMP" 2>/dev/null || echo none) -> $WANT_KEY_LINE); forcing lk2nd rebuild"
        rm -f "$LK_BUILDDIR/emmc_appsboot.mbn"
    fi

    # DEFINES must be set BEFORE the project include is read.
    #
    # Re-derive them on every run: strip any previously injected lines first,
    # otherwise a changed setting would never take effect on a rebuild of an
    # already-configured tree.
    sed -i \
        -e '/^DEFINES += RECOVERY_KEY_GPIO=/d' \
        -e '/^DEFINES += RECOVERY_KEY_ACTIVE_LOW=/d' \
        -e '/^DEFINES += BOOT_FAILOVER_COUNT=/d' \
        project/lk1st-msm8916.mk
    {
        # The recovery key is OPT-IN.  It is board-specific, and a pin that
        # does not match the board's own DTS (or one that idles low) makes
        # every single boot land in recovery.  Enable it per board with
        #   RECOVERY_KEY_GPIO=<n> [RECOVERY_KEY_ACTIVE_LOW=0|1]
        # only after the pin has been verified from Linux on real hardware.
        if [ -n "${RECOVERY_KEY_GPIO:-}" ]; then
            echo "DEFINES += RECOVERY_KEY_GPIO=${RECOVERY_KEY_GPIO}"
            echo "DEFINES += RECOVERY_KEY_ACTIVE_LOW=${RECOVERY_KEY_ACTIVE_LOW:-1}"
        fi
        echo 'DEFINES += BOOT_FAILOVER_COUNT=3'
        cat project/lk1st-msm8916.mk
    } > project/lk1st-msm8916.mk.new
    mv project/lk1st-msm8916.mk.new project/lk1st-msm8916.mk
    echo "$WANT_KEY_LINE" > "$KEY_STAMP"

    grep -qxF 'DEFINES += USE_TARGET_HS200_CAPS=1' \
        project/lk1st-msm8916.mk || \
        echo 'DEFINES += USE_TARGET_HS200_CAPS=1' \
        >> project/lk1st-msm8916.mk

    make clean || true

    make \
        LK2ND_BUNDLE_DTB="msm8916-512mb-mtp.dtb" \
        LK2ND_COMPATIBLE="yiming,uz801-v3" \
        TOOLCHAIN_PREFIX="$ARM_CROSS" \
        lk1st-msm8916

    # The recovery-key code is only compiled for boards that inject
    # RECOVERY_KEY_GPIO; verify its marker when that path was requested.
    if [ -n "${RECOVERY_KEY_GPIO:-}" ] && \
       ! grep -aqF -- "recovery key pressed" \
            "$BUILDDIR/lk2nd/build-lk1st-msm8916/emmc_appsboot.mbn"; then
        echo "[!] Error: lk2nd aboot lacks the recovery key marker" >&2
        exit 1
    fi
)

else

    echo "[+] lk2nd already compiled"

fi

# Verify the patches actually landed in the compiled bootloader before signing.
verify_aboot_markers "$BUILDDIR/lk2nd/build-lk1st-msm8916/emmc_appsboot.mbn"

###############################################################################
# Output directory
###############################################################################

OUTDIR="$BUILDDIR/output"

mkdir -p "$OUTDIR"

###############################################################################
# Qualcomm firmware
###############################################################################

FWZIP="$DL_DIR/dragonboard-410c-bootloader-emmc-linux-176.zip"

verify_fwzip() {
    echo "$FWZIP_SHA256  $1" | sha256sum -c - >/dev/null 2>&1
}

if [ ! -f "$FWZIP" ] || ! verify_fwzip "$FWZIP"; then

    if [ -f "$FWZIP" ]; then
        echo "[!] Cached Qualcomm firmware checksum mismatch; re-downloading..." >&2
        rm -f "$FWZIP"
    fi

    echo "[+] Downloading Qualcomm firmware..."

    rm -f "$FWZIP.part"
    if ! wget -q -O "$FWZIP.part" "$FWZIP_URL"; then
        rm -f "$FWZIP.part"
        echo "[!] Error: failed to download Qualcomm firmware" >&2
        exit 1
    fi
    if ! echo "$FWZIP_SHA256  $FWZIP.part" | sha256sum -c -; then
        rm -f "$FWZIP.part"
        echo "[!] Error: Qualcomm firmware SHA-256 mismatch" >&2
        exit 1
    fi
    mv -f "$FWZIP.part" "$FWZIP"

else

    echo "[+] Using cached Qualcomm firmware (sha256 verified)"

fi

###############################################################################
# Extract required firmware files
###############################################################################

unzip -o -j \
    -d "$OUTDIR" \
    "$FWZIP" \
    dragonboard-410c-bootloader-emmc-linux-176/rpm.mbn \
    dragonboard-410c-bootloader-emmc-linux-176/sbl1.mbn \
    dragonboard-410c-bootloader-emmc-linux-176/tz.mbn

###############################################################################
# Sign binaries
###############################################################################

echo "[+] Signing binaries..."

python3 \
    "$BUILDDIR/qtestsign/qtestsign.py" \
    hyp \
    "$BUILDDIR/qhypstub/qhypstub.elf" \
    -o "$OUTDIR/hyp.mbn"

python3 \
    "$BUILDDIR/qtestsign/qtestsign.py" \
    aboot \
    "$BUILDDIR/lk2nd/build-lk1st-msm8916/emmc_appsboot.mbn" \
    -o "$OUTDIR/aboot.mbn"

verify_aboot_markers "$OUTDIR/aboot.mbn"

###############################################################################
# Create firmware ZIP
###############################################################################

echo "[+] Creating firmware package..."

(
    cd "$OUTDIR"

    ZIP_NAME="$(basename "$OUT_FILE")"
    zip -9 \
        "$ZIP_NAME" \
        *.mbn

    # The zip is the artifact that reaches flash.sh; verify it is readable and
    # contains exactly the five signed boot-chain members.
    unzip -t "$ZIP_NAME" >/dev/null
    EXPECTED_MEMBERS="aboot.mbn hyp.mbn rpm.mbn sbl1.mbn tz.mbn"
    ACTUAL_MEMBERS="$(unzip -Z1 "$ZIP_NAME" | sort | tr '\n' ' ' | sed 's/ $//')"
    if [ "$ACTUAL_MEMBERS" != "$EXPECTED_MEMBERS" ]; then
        echo "[!] Error: firmware zip members mismatch" >&2
        echo "    expected: $EXPECTED_MEMBERS" >&2
        echo "    actual:   $ACTUAL_MEMBERS" >&2
        exit 1
    fi
)

###############################################################################
# Install final artifact
###############################################################################

DEST_DIR="$(dirname "$OUT_FILE")"

mkdir -p "$DEST_DIR"

mv -f \
    "$OUTDIR/$(basename "$OUT_FILE")" \
    "$OUT_FILE"

[ -s "$OUT_FILE" ] || {
    echo "[!] Error: output file missing or empty: $OUT_FILE" >&2
    exit 1
}

###############################################################################
# Done
###############################################################################

echo
echo "[+] Build completed successfully"
echo "[+] Output file: $OUT_FILE"

ls -lh "$OUT_FILE"
