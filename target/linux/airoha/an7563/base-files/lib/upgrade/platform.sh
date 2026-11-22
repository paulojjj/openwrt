# SPDX-License-Identifier: GPL-2.0-only

PART_NAME=firmware
REQUIRE_IMAGE_METADATA=1

. /lib/upgrade/be5000-ubi.sh

# Stock-layout BE5000: the image is the whole tclinux_slave slot (FIP + stock
# style FIT + squashfs + 0xdeadc0de rootfs_data marker, see
# image/be5000-stock-slot.py). Only that slot is ever written, and only while
# running from it: the stock firmware in tclinux is never touched. If the new
# image does not boot, the stock U-Boot falls back to tclinux after its retry
# count (xiaomi-bootslot confirm never ran).
BE5000_STOCK_PART=tclinux_slave
BE5000_STOCK_PART_SIZE=$((0x2400000))
BE5000_STOCK_MAX=$((0x1720000))	# a weak block of this slot starts here
BE5000_STOCK_EB=$((0x20000))

be5000_hex_at() { # <file> <offset> <count>
	dd if="$1" bs=1 skip="$2" count="$3" 2>/dev/null | hexdump -v -e '1/1 "%02x"'
}

be5000_le32_at() { # <file> <offset>
	dd if="$1" bs=1 skip="$2" count=4 2>/dev/null | hexdump -v -e '1/4 "%u"'
}

be5000_roundup() {
	echo $(( ($1 + BE5000_STOCK_EB - 1) / BE5000_STOCK_EB * BE5000_STOCK_EB ))
}

xiaomi_be5000_stock_check_image() {
	local img="$1" boot idx fit sq used data end

	boot="$(fw_printenv -n flag_boot_rootfs 2>/dev/null)"
	[ "$boot" = "1" ] || {
		echo "Not running from $BE5000_STOCK_PART (flag_boot_rootfs=$boot), refusing."
		return 1
	}
	idx="$(find_mtd_index "$BE5000_STOCK_PART")"
	[ -n "$idx" ] && \
	[ "$(cat /sys/class/mtd/mtd$idx/size)" = "$BE5000_STOCK_PART_SIZE" ] || {
		echo "Unexpected $BE5000_STOCK_PART partition."
		return 1
	}
	[ "$(cat /sys/class/mtd/mtd$idx/bad_blocks)" = "0" ] || {
		echo "$BE5000_STOCK_PART has bad blocks; mtd would shift the image."
		return 1
	}

	[ "$(be5000_hex_at "$img" 0 4)" = "010064aa" ] || {
		echo "Not a BE5000 slot image (no FIP TOC)."
		return 1
	}
	[ "$(be5000_hex_at "$img" $((0x2100)) 4)" = "d00dfeed" ] || {
		echo "No FIT at 0x2100."
		return 1
	}
	fit=$((0x$(be5000_hex_at "$img" $((0x2104)) 4)))
	sq=$(be5000_roundup $((0x2100 + fit)))
	[ "$(be5000_hex_at "$img" "$sq" 4)" = "68737173" ] || {
		echo "No squashfs after the FIT."
		return 1
	}
	used="$(be5000_le32_at "$img" $((sq + 40)))"
	data=$(be5000_roundup $((sq + used)))
	[ "$(be5000_hex_at "$img" "$data" 4)" = "deadc0de" ] || {
		echo "No rootfs_data marker after the squashfs."
		return 1
	}
	end=$((data + BE5000_STOCK_EB))
	[ "$end" -lt "$BE5000_STOCK_MAX" ] && \
	[ "$(wc -c < "$img")" -ge "$end" ] || {
		echo "Bad image size (end 0x$(printf %x $end))."
		return 1
	}
	return 0
}

platform_check_image() {
	case "$(board_name)" in
	xiaomi,be5000|airoha,an7563-evb)
		[ "$(get_magic_long "$1")" = "d00dfeed" ] && return 0
		echo "Expected an AN7563 FIT firmware image."
		return 1
		;;
	xiaomi,be5000-stock)
		xiaomi_be5000_stock_check_image "$1"
		return $?
		;;
	esac
	echo "Unsupported board."
	return 1
}

# The FIT stays raw in "firmware" (the bootloader reads it from there),
# the overlay is the rootfs_data volume of the UBI in "ubi-data". An
# initramfs has not attached it: be5000_ubi_attach() does that (or formats
# a partition that is not ours) so that the old overlay is replaced here too.
xiaomi_be5000_do_upgrade() {
	local ubidev

	get_image "$1" | mtd write - "$PART_NAME" || return 1

	ubidev="$(be5000_ubi_attach)"
	if [ -z "$ubidev" ]; then
		v "cannot attach the ubi-data partition, the overlay starts empty"
		return 0
	fi

	[ -n "$(nand_find_volume "$ubidev" rootfs_data)" ] && \
		ubirmvol "/dev/$ubidev" -N rootfs_data
	ubimkvol "/dev/$ubidev" -N rootfs_data -m || return 1

	if [ -n "$UPGRADE_BACKUP" ]; then
		CI_UBIPART="$BE5000_UBI_PART" nand_restore_config "$UPGRADE_BACKUP"
	fi
	return 0
}

# The NPU forwards Wi-Fi traffic by itself until the mt7996 driver stops
# it, and sysupgrade leaves the driver loaded while it writes the image.
# The reboot after that hung twice on the device; with the driver unloaded
# first it has not so far. netifd and hostapd are already gone at this
# point, so unload the driver directly.
platform_pre_upgrade() {
	case "$(board_name)" in
	xiaomi,be5000)
		rmmod mt7996e 2>/dev/null
		;;
	esac
	return 0
}

platform_do_upgrade() {
	case "$(board_name)" in
	xiaomi,be5000)
		xiaomi_be5000_do_upgrade "$1"
		;;
	xiaomi,be5000-stock)
		# "mtd -j" puts the saved config where the 0xdeadc0de marker is
		PART_NAME="$BE5000_STOCK_PART"
		default_do_upgrade "$1"
		;;
	*)
		default_do_upgrade "$1"
		;;
	esac
}
