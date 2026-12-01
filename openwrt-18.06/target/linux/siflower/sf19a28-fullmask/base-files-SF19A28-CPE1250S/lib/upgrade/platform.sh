#!/bin/sh
# Platform upgrade helpers for Siflower SF19A28 full-mask boards (CPE1250S).
#
# Without this file /sbin/sysupgrade refuses to run at all:
#     type platform_check_image >/dev/null 2>/dev/null || {
#         echo "Firmware upgrade is not implemented for this platform."
# and LuCI hides the upgrade entry point, because
#     supports_sysupgrade() == nixio.fs.access("/lib/upgrade/platform.sh")
#
# Image layout produced by target/linux/siflower/image/Makefile:
#   uImage (LZMA kernel, 64-byte header) + root.squashfs (XZ)
#   -> 0xFF padding -> jffs2 EOF marker "deadc0de" -> 0xFF padding
# The whole blob is written to the "firmware" MTD partition; the kernel's
# uimage-fw parser splits it back into "kernel" + "rootfs" at boot, and
# the rootfs is split again into "rootfs" + "rootfs_data" (jffs2 overlay).
#
# Derived from the vendor (stock) firmware /lib/upgrade/platform.sh.

PART_NAME=firmware

# Board id of this device, as reported by the kernel ("machine" in
# /proc/cpuinfo). The same string is compiled into the kernel from the
# DTS "model" property, so an image built for another board carries a
# different one and can be detected.
PLATFORM_BOARD_ID="sf19a28-cpe1250s"

platform_machine() {
	grep "machine" /proc/cpuinfo | sed "s/.*:[ \t]*//" | sed "s/[ \t]*$//"
}

platform_expected_image() {
	local machine=$(platform_machine)

	case "$machine" in
		"sf19a28-cpe1250s")	echo "cpe1250s"; return;;
		"sf19a28")		echo "siwifi-1688a"; return;;
		"sf16a18")		echo "siwifi-1688a"; return;;
		"sf19a28-ms1200s")	echo "sf19a28-ms1200s"; return;;
	esac
}

# Identify the image by its leading uImage magic (0x27051956).
# The vendor "w18" variant used a non-standard magic and is not produced
# by this SDK, so it is intentionally not supported here.
siwifixx_identify() {
	local magic

	magic=$(get_magic_long "$1")
	case "$magic" in
		"27051956")
			echo "a18"
			return
			;;
	esac

	echo "Sysupgrade is unknown"
}

# Extract the board id an image was built for.
#
# The board id lives in the DTS "model" property, which is compiled into
# the kernel and appended to the LZMA-compressed uImage payload, so it
# cannot be grepped directly in the image. We therefore extract the
# kernel payload and decompress it.
#
# uImage header (big endian):
#   0x0c u32 ih_size  -> size of the LZMA payload
#   0x40      payload (ih_size bytes, LZMA "alone" format)
#
# Returns the board id on stdout, or nothing if it cannot be determined.
platform_image_board_id() {
	local image="$1"
	local size
	local id

	# ih_size at offset 12, big endian
	size=$(dd if="$image" bs=1 skip=12 count=4 2>/dev/null \
		| hexdump -v -n 4 -e '1/1 "%02x"')

	if [ -n "$size" ]; then
		size=$(( 0x${size} ))
	fi

	if [ -n "$size" ] && [ "$size" -gt 0 ]; then
		# extract the kernel payload and decompress it. "strings" is used
		# because the model string is embedded in the appended DTB and
		# is surrounded by binary data. The pattern is restricted to the
		# "sf19a28-cpe*" board ids on purpose: the clock node names
		# ("sf19a28-bus1-clk", "sf19a28-uart-clk", ...) also start with
		# "sf19a28-" and occur earlier in the kernel image, so a wider
		# pattern would match one of them instead of the board id.
		id=$(dd if="$image" bs=64 skip=1 count=$(( (size + 63) / 64 )) 2>/dev/null \
			| head -c "$size" \
			| lzma -d 2>/dev/null \
			| strings 2>/dev/null \
			| grep -m1 -o "sf19a28-cpe[0-9a-z]*" | head -n 1)
	fi

	# Fallback: the LZMA stream carries its own end-of-stream marker, so
	# the decoder also stops at the end of the kernel when the trailing
	# root filesystem and padding are fed in as well.
	if [ -z "$id" ]; then
		id=$(dd if="$image" bs=64 skip=1 2>/dev/null \
			| lzma -d 2>/dev/null \
			| strings 2>/dev/null \
			| grep -m1 -o "sf19a28-cpe[0-9a-z]*" | head -n 1)
	fi

	echo "$id"
}

platform_check_image() {
	[ "$#" -gt 1 ] && return 1

	local file_type=$(siwifixx_identify "$1")
	local error=0

	case "$file_type" in
		"a18")
			local dev_siwifi_id=$(platform_expected_image)
			echo "Found A18 image with device siwifi_id $dev_siwifi_id"

			if [ "$dev_siwifi_id" != "siwifi-1688a" -a \
			     "$dev_siwifi_id" != "siwifi-ms1200s" -a \
			     "$dev_siwifi_id" != "cpe1250s" ]; then
				echo "Invalid image type."
				error=1
			fi

			# Cross-board guard: this NOR layout has no A/B slot, so
			# flashing an image built for another board leaves the
			# device unbootable. The board id is compiled into the
			# kernel, so it can be read back from the image.
			if [ $error -eq 0 ]; then
				local img_id=$(platform_image_board_id "$1")
				echo "Image board id: ${img_id:-unknown}"

				if [ -z "$img_id" ]; then
					echo "Could not determine image board id."
					echo "Use sysupgrade -F to override."
					error=1
				elif [ "$img_id" != "$PLATFORM_BOARD_ID" ]; then
					echo "Image is for '$img_id', this board is '$PLATFORM_BOARD_ID'."
					echo "Use sysupgrade -F to override."
					error=1
				fi
			fi
		;;
		*)
			echo "Invalid image type. Please use only .bin files"
			error=1
		;;
	esac

	return $error
}

platform_do_upgrade() {
	local siwifi_id=$(platform_expected_image)
	local cmd=""
	local save_config="$SAVE_CONFIG"

	case "$siwifi_id" in
		"siwifi-1688a")	cmd=${1:-$ARGV};;
		"siwifi-ms1200s")	cmd=${1:-$ARGV};;
		"siwifi-1688b")	cmd=${1:-$ARGV};;
		"cpe1250s")	cmd=${1:-$ARGV};;
	esac

	# The vendor script leaves $cmd empty for a board it does not know
	# and then flashes an empty image. Refuse instead.
	if [ -z "$cmd" ]; then
		echo "Unsupported board '$siwifi_id', refusing to flash."
		exit 1
	fi

	# The "firmware" partition holds a squashfs plus a jffs2 volume, so
	# "mtd -j <tar> write - firmware" (the path default_do_upgrade takes
	# when SAVE_CONFIG=1) cannot locate a jffs2 volume inside it and
	# aborts the upgrade after the partition has already been erased.
	# Write the image first and restore the configuration afterwards
	# through platform_copy_config().
	if [ "$save_config" = "1" ]; then
		export SAVE_CONFIG=0
	fi

	default_do_upgrade "$cmd"

	if [ "$save_config" = "1" ]; then
		export SAVE_CONFIG="$save_config"
	fi

	return 0
}

# Restore the configuration archive into the jffs2 overlay. This layout
# has a dedicated "rootfs_data" partition, so the generic helper picks
# the right target.
platform_copy_config() {
	jffs2_copy_config
}

# There is no A/B slot on this NOR layout: the "firmware" partition is
# rewritten in place, so a failed flash leaves the device unbootable.
# Refuse to flash when the running board cannot be identified.
platform_pre_upgrade() {
	local dev_siwifi_id=$(platform_expected_image)

	if [ -z "$dev_siwifi_id" ]; then
		echo "Unknown board, refusing to flash."
		exit 1
	fi

	return 0
}

disable_watchdog() {
	killall watchdog
	( ps | grep -v 'grep' | grep '/dev/watchdog' ) && {
		echo 'Could not disable watchdog'
		return 1
	}
}
