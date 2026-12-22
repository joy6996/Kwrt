#!/bin/bash
# Device hook for msm89xx_msm8916 (ufi003) on the KWRT 25.12 base.
#
# Runs after devices/common/diy.sh and after the combined .config has been
# written.  The BSP itself (target, packages, overlay files) is delivered by the
# diy/ tree, which the workflow copies over the openwrt tree right after this
# script.  OpenWrt source patches live in patches/ and are applied by the
# workflow's "Apply patches" step.
set -euo pipefail

# devices/common/diy.sh downloads an fstools patch (0300-block-dont-log-error-when-fstab-missing)
# from openwrt/fstools master; it does not apply to the fstools 2026.05.23 shipped
# with OpenWrt v25.12.7.  Our own 0001-block-skip-nonexistent-fstab patch in diy/
# already guards the missing-fstab case, so drop the incompatible one.
rm -f package/system/fstools/patches/0300-block-dont-log-error-when-fstab-missing.patch

# devices/common/diy.sh removes the telephony feed, but the ufi003 image ships
# ufi-voice-asterisk, which depends on asterisk (telephony feed).  Restore the
# feed at the OpenWrt v25.12.7 pin and install it so defconfig can resolve the
# asterisk packages the image needs.  Replace any existing telephony entry so
# repeated runs stay idempotent.
sed -i '/^src-git telephony /d' feeds.conf.default
echo "src-git telephony https://github.com/openwrt/telephony.git^c58ec5a6703966dcccb53d0919698c8aba3a9ef5" >> feeds.conf.default
./scripts/feeds update telephony
./scripts/feeds install -a -p telephony

echo "msm89xx_msm8916: device diy.sh done (target=msm89xx, profile=generic-ufi003-mb-v02)"
