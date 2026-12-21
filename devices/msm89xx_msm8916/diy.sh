#!/bin/bash
# Device hook for msm89xx_msm8916 (ufi003) on the KWRT 25.12 base.
#
# Runs after devices/common/diy.sh and after the combined .config has been
# written.  The BSP itself (target, packages, overlay files) is delivered by the
# diy/ tree, which the workflow copies over the openwrt tree right after this
# script.  OpenWrt source patches live in patches/ and are applied by the
# workflow's "Apply patches" step.
echo "msm89xx_msm8916: device diy.sh done (target=msm89xx, profile=generic-ufi003-mb-v02)"
