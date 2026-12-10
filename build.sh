#!/bin/bash
#
# Single self-contained builder & DKMS installer for patched rtl8187
# Supports Linux 5.x, 6.x, and 7.x kernels (e.g., Kali Linux 2026.3 / 7.1.x)
# Enables NL80211_IFTYPE_AP (Master mode) and preserves the monitor-mode
# MOREFRAG injection fix in drivers/net/wireless/realtek/rtl818x/rtl8187/dev.c

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP_DIR="${SCRIPT_DIR}/tmp"
CLONE_DIR="${TMP_DIR}/linux"
SRC_DIR="${TMP_DIR}/src"

DKMS_NAME="rtl8187-ap"
DKMS_VERSION="1.0"
DKMS_SRC="/usr/src/${DKMS_NAME}-${DKMS_VERSION}"

CLEAN=0
BUILD=0
INSTALL=0
UNINSTALL=0
NO_DKMS=0

usage() {
	cat << EOF
Usage: sudo $0 <options>

Options:
  -b    Download matching rtl8187 driver source, patch AP + injection fixes, and build
  -i    Install patched rtl8187 driver (uses DKMS for auto-rebuild on kernel updates)
  -u    Uninstall patched rtl8187 driver and restore the stock kernel driver
  -c    Clean temporary build directory (tmp/)
  -n    Disable DKMS during -i (install directly into /lib/modules/\$(uname -r)/updates/)
  -h    Show this help message

Examples:
  sudo $0 -bi     # Build and install in one step
  sudo $0 -u      # Uninstall and revert to stock driver
EOF
}

require_root() {
	if [ "${EUID}" -ne 0 ]; then
		echo "! This action must be run as root (use: sudo $0 $*)" >&2
		exit 1
	fi
}

ensure_dependencies() {
	local krel="$1"
	local missing_pkgs=()

	command -v git >/dev/null 2>&1 || missing_pkgs+=(git)
	command -v make >/dev/null 2>&1 || missing_pkgs+=(build-essential)
	command -v gcc >/dev/null 2>&1 || missing_pkgs+=(build-essential)
	command -v python3 >/dev/null 2>&1 || missing_pkgs+=(python3)

	if [ "${NO_DKMS}" -eq 0 ] && ! command -v dkms >/dev/null 2>&1; then
		missing_pkgs+=(dkms)
	fi

	if [ ! -d "/lib/modules/${krel}/build" ]; then
		missing_pkgs+=("linux-headers-${krel}")
	fi

	if [ ${#missing_pkgs[@]} -eq 0 ]; then
		return 0
	fi

	# Deduplicate package names
	local unique_pkgs=()
	local pkg
	for pkg in "${missing_pkgs[@]}"; do
		if [[ ! " ${unique_pkgs[*]:-} " =~ " ${pkg} " ]]; then
			unique_pkgs+=("${pkg}")
		fi
	done

	if ! command -v apt-get >/dev/null 2>&1; then
		echo "! Missing required tools/headers: ${unique_pkgs[*]}" >&2
		exit 1
	fi

	echo ">> Installing missing dependencies: ${unique_pkgs[*]}"
	if ! apt-get update; then
		echo "! Failed to update apt package lists." >&2
		exit 1
	fi

	if ! apt-get install -y "${unique_pkgs[@]}"; then
		echo "" >&2
		echo "! Failed to install: ${unique_pkgs[*]}" >&2
		echo "  If linux-headers-${krel} was not found, update your system and reboot first:" >&2
		echo "    sudo apt update && sudo apt full-upgrade -y && sudo reboot" >&2
		exit 1
	fi
}

fetch_rtl8187_source() {
	local krel="$1"
	local kver_full kver_majmin
	local targets=()

	kver_full="$(echo "${krel}" | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+' || true)"
	kver_majmin="$(echo "${krel}" | grep -oE '^[0-9]+\.[0-9]+' || true)"

	if [ -n "${KERNEL_TAG:-}" ]; then
		targets+=("${KERNEL_TAG}|https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git")
		targets+=("${KERNEL_TAG}|https://github.com/torvalds/linux.git")
	fi

	if [ -n "${kver_full}" ] && [[ "${kver_full}" != *.0 ]]; then
		targets+=("v${kver_full}|https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git")
	fi

	if [ -n "${kver_majmin}" ]; then
		targets+=("v${kver_majmin}|https://github.com/torvalds/linux.git")
		targets+=("v${kver_majmin}|https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git")
	fi

	local entry tag repo cloned=0
	for entry in "${targets[@]}"; do
		tag="${entry%%|*}"
		repo="${entry#*|}"
		rm -rf "${CLONE_DIR}"
		echo ">> Trying kernel source ${tag} from ${repo} ..."
		if git clone --depth 1 --branch "${tag}" --filter=blob:none --sparse "${repo}" "${CLONE_DIR}"; then
			if git -C "${CLONE_DIR}" sparse-checkout set drivers/net/wireless/realtek/rtl818x; then
				if [ -f "${CLONE_DIR}/drivers/net/wireless/realtek/rtl818x/rtl8187/dev.c" ]; then
					cloned=1
					break
				fi
			fi
		fi
	done

	if [ "${cloned}" -ne 1 ]; then
		echo "! Failed to download rtl8187 source for kernel ${krel}." >&2
		echo "  You can override the tag manually, e.g.: sudo KERNEL_TAG=v7.1 $0 -bi" >&2
		exit 1
	fi
}

patch_rtl8187_source() {
	local dev_c="${SRC_DIR}/rtl8187/dev.c"

	echo ">> Patching rtl8187/dev.c for AP (Master) mode and monitor injection ..."
	python3 - "${dev_c}" << 'PYEOF'
import re
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    text = f.read()

# 1. Allow NL80211_IFTYPE_AP in rtl8187_add_interface()
if "case NL80211_IFTYPE_AP:" not in text:
    text, count = re.subn(
        r"(switch\s*\(\s*vif->type\s*\)\s*\{\s*\n)([ \t]*)(case\s+NL80211_IFTYPE_STATION:)",
        r"\1\2case NL80211_IFTYPE_AP:\n\2\3",
        text,
        count=1,
    )
    if count != 1:
        sys.exit("! Could not locate switch (vif->type) in rtl8187/dev.c")

# 2. Advertise NL80211_IFTYPE_AP in dev->wiphy->interface_modes
if "BIT(NL80211_IFTYPE_AP)" not in text:
    text, count = re.subn(
        r"(dev->wiphy->interface_modes\s*=\s*)(BIT\(NL80211_IFTYPE_STATION\))",
        r"\1BIT(NL80211_IFTYPE_AP) |\n\t\t\t\t      \2",
        text,
        count=1,
    )
    if count != 1:
        sys.exit("! Could not locate dev->wiphy->interface_modes in rtl8187/dev.c")

# 3. Preserve monitor-mode fragmentation injection fix in rtl8187_tx()
#    (Skip if already present in distro-patched source such as Kali)
morefrag_guard = re.search(
    r"if\s*\(\s*ieee80211_has_morefrags\s*\(\s*tx_hdr->frame_control\s*\)\s*\)\s*\{[^}]{0,300}NL80211_IFTYPE_MONITOR[^}]{0,200}RTL818X_TX_DESC_FLAG_MOREFRAG",
    text,
    flags=re.DOTALL,
)
if not morefrag_guard:
    text, count = re.subn(
        r"([ \t]*)if\s*\(\s*ieee80211_has_morefrags\s*\(\s*tx_hdr->frame_control\s*\)\s*\)\s*\n[ \t]*flags\s*\|=\s*RTL818X_TX_DESC_FLAG_MOREFRAG\s*;",
        (
            r"\1if (ieee80211_has_morefrags(tx_hdr->frame_control)) {\n"
            r"\1\tif (likely(info->control.vif != NULL &&\n"
            r"\1\t\t   info->control.vif->type != NL80211_IFTYPE_MONITOR)) {\n"
            r"\1\t\tflags |= RTL818X_TX_DESC_FLAG_MOREFRAG;\n"
            r"\1\t}\n"
            r"\1}"
        ),
        text,
        count=1,
    )
    if count != 1:
        sys.exit("! Could not locate RTL818X_TX_DESC_FLAG_MOREFRAG block in rtl8187/dev.c")

with open(path, "w", encoding="utf-8", newline="\n") as f:
    f.write(text)
PYEOF
}

prepare_src_tree() {
	rm -rf "${SRC_DIR}"
	mkdir -p "${SRC_DIR}"

	cp "${CLONE_DIR}/drivers/net/wireless/realtek/rtl818x/"*.h "${SRC_DIR}/"
	cp -R "${CLONE_DIR}/drivers/net/wireless/realtek/rtl818x/rtl8187" "${SRC_DIR}/"

	cat > "${SRC_DIR}/Makefile" << 'EOF'
obj-m := rtl8187/
EOF

	cat > "${SRC_DIR}/dkms.conf" << EOF
PACKAGE_NAME="${DKMS_NAME}"
PACKAGE_VERSION="${DKMS_VERSION}"
AUTOINSTALL="yes"

BUILT_MODULE_NAME[0]="rtl8187"
BUILT_MODULE_LOCATION[0]="rtl8187"
DEST_MODULE_LOCATION[0]="/updates/dkms"

MAKE[0]="make -C \${kernel_source_dir} M=\${dkms_tree}/\${PACKAGE_NAME}/\${PACKAGE_VERSION}/build CONFIG_RTL8187=m modules"
CLEAN="make -C \${kernel_source_dir} M=\${dkms_tree}/\${PACKAGE_NAME}/\${PACKAGE_VERSION}/build clean"
EOF
}

do_clean() {
	echo ">> Cleaning temporary build artifacts ..."
	rm -rf "${TMP_DIR}" "${SCRIPT_DIR}"/*.tar.xz
}

do_build() {
	local krel
	krel="$(uname -r)"

	ensure_dependencies "${krel}"

	rm -rf "${TMP_DIR}"
	mkdir -p "${TMP_DIR}"

	fetch_rtl8187_source "${krel}"
	prepare_src_tree
	patch_rtl8187_source

	echo ">> Building rtl8187.ko for kernel ${krel} ..."
	make -C "/lib/modules/${krel}/build" M="${SRC_DIR}" CONFIG_RTL8187=m modules

	if [ ! -f "${SRC_DIR}/rtl8187/rtl8187.ko" ]; then
		echo "! Build completed without producing rtl8187.ko." >&2
		exit 1
	fi

	echo ">> Build succeeded: ${SRC_DIR}/rtl8187/rtl8187.ko"
}

reload_module() {
	local action_label="$1"
	local load_err=""

	modprobe -r rtl8187 2>/dev/null || true
	if ! load_err="$(modprobe rtl8187 2>&1)"; then
		echo "! Warning: built/installed successfully, but reloading rtl8187 returned:" >&2
		echo "  ${load_err}" >&2
		if echo "${load_err}" | grep -qiE "key was rejected|required key|lockdown|operation not permitted"; then
			echo "  -> Secure Boot appears to be enabled. Disable Secure Boot in BIOS/UEFI (or sign the module) and reboot." >&2
		fi
		return 0
	fi

	echo ">> Module reloaded cleanly after ${action_label}."
}

remove_existing_overrides() {
	local mod_file
	shopt -s nullglob
	for mod_file in /lib/modules/*/updates/rtl8187.ko* /lib/modules/*/updates/dkms/rtl8187.ko*; do
		rm -f "${mod_file}"
	done
	shopt -u nullglob
}

do_install() {
	local krel
	krel="$(uname -r)"

	if [ ! -f "${SRC_DIR}/rtl8187/rtl8187.ko" ]; then
		echo "! Build output not found. Run build first: sudo $0 -bi" >&2
		exit 1
	fi

	if [ "${NO_DKMS}" -eq 0 ] && command -v dkms >/dev/null 2>&1; then
		echo ">> Installing via DKMS (${DKMS_NAME}/${DKMS_VERSION}) for kernel ${krel} ..."
		dkms remove -m "${DKMS_NAME}" -v "${DKMS_VERSION}" --all >/dev/null 2>&1 || true
		remove_existing_overrides
		rm -rf "${DKMS_SRC}"
		mkdir -p "${DKMS_SRC}"
		cp -R "${SRC_DIR}/." "${DKMS_SRC}/"
		make -C "/lib/modules/${krel}/build" M="${DKMS_SRC}" clean >/dev/null 2>&1 || true

		dkms add -m "${DKMS_NAME}" -v "${DKMS_VERSION}"
		dkms build -m "${DKMS_NAME}" -v "${DKMS_VERSION}" -k "${krel}"
		dkms install -m "${DKMS_NAME}" -v "${DKMS_VERSION}" -k "${krel}" --force
	else
		echo ">> Installing directly into /lib/modules/${krel}/updates/ ..."
		remove_existing_overrides
		make -C "/lib/modules/${krel}/build" M="${SRC_DIR}" INSTALL_MOD_DIR=updates modules_install
		depmod -a "${krel}"
	fi

	reload_module "install"

	echo ""
	echo ">> Installation complete!"
	echo "   Active driver path : $(modinfo -n rtl8187 2>/dev/null || echo 'unknown')"
	echo "   Check AP mode with : iw list | grep -A8 'Supported interface modes'"
	echo "   Replug your RTL8187 USB adapter if it was connected before install."
	echo ""
}

do_uninstall() {
	local kdir kver

	echo ">> Uninstalling patched rtl8187 driver ..."
	if command -v dkms >/dev/null 2>&1; then
		dkms remove -m "${DKMS_NAME}" -v "${DKMS_VERSION}" --all >/dev/null 2>&1 || true
	fi
	rm -rf "${DKMS_SRC}"

	remove_existing_overrides

	for kdir in /lib/modules/*; do
		if [ -d "${kdir}" ]; then
			kver="$(basename "${kdir}")"
			depmod -a "${kver}" >/dev/null 2>&1 || true
		fi
	done

	reload_module "uninstall"

	echo ""
	echo ">> Uninstalled! Stock driver path:"
	echo "   $(modinfo -n rtl8187 2>/dev/null || echo 'unknown')"
	echo ""
}

if [ $# -eq 0 ]; then
	usage
	exit 1
fi

while getopts ":cbiunh" opt; do
	case "${opt}" in
		c) CLEAN=1 ;;
		b) BUILD=1 ;;
		i) INSTALL=1 ;;
		u) UNINSTALL=1 ;;
		n) NO_DKMS=1 ;;
		h)
			usage
			exit 0
			;;
		\?)
			echo "Invalid option: -${OPTARG}" >&2
			usage
			exit 1
			;;
	esac
done

if ([ "${INSTALL}" -eq 1 ] && [ "${UNINSTALL}" -eq 1 ]) ||
   ([ "${BUILD}" -eq 1 ] && [ "${UNINSTALL}" -eq 1 ]); then
	echo "! Cannot combine -u with -b or -i." >&2
	usage
	exit 1
fi

if [ "${BUILD}" -eq 1 ] || [ "${INSTALL}" -eq 1 ] || [ "${UNINSTALL}" -eq 1 ]; then
	require_root "$@"
fi

if [ "${CLEAN}" -eq 1 ]; then
	do_clean
fi

if [ "${BUILD}" -eq 1 ]; then
	do_build
fi

if [ "${INSTALL}" -eq 1 ]; then
	do_install
fi

if [ "${UNINSTALL}" -eq 1 ]; then
	do_uninstall
fi
