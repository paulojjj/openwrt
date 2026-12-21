# SPDX-License-Identifier: GPL-2.0-only

PART_NAME=firmware
REQUIRE_IMAGE_METADATA=1

# Stock-layout BE5000: the stock tclinux_slave slot holds a raw "kernel"
# partition (FIP + stock-style FIT, read by the stock U-Boot) and a "ubi"
# partition (rootfs and rootfs_data volumes); sysupgrade.bin is the usual
# NAND sysupgrade tar. Only that slot is ever written: the stock firmware in
# tclinux is never touched. If the new image does not boot, the stock U-Boot
# falls back to tclinux after its retry count (xiaomi-bootslot confirm never
# ran).
xiaomi_be5000_stock_check_layout() {
	# An older kernel (JFFS2 layout) has no "kernel"/"ubi" partitions here;
	# never let nand.sh fall back to formatting another partition.
	[ -n "$(find_mtd_index kernel)" ] && [ -n "$(find_mtd_index ubi)" ] && \
		return 0
	echo "No kernel/ubi partitions: boot the initramfs-factory image first."
	return 1
}

platform_check_image() {
	case "$(board_name)" in
	xiaomi,be5000|airoha,an7563-evb)
		[ "$(get_magic_long "$1")" = "d00dfeed" ] && return 0
		echo "Expected an AN7563 FIT firmware image."
		return 1
		;;
	xiaomi,be5000-stock)
		xiaomi_be5000_stock_check_layout || return 1
		nand_do_platform_check "$(board_name)" "$1"
		return $?
		;;
	xiaomi,be5000-fullflash)
		xiaomi_be5000_stock_check_layout || return 1
		# platform_pre_upgrade has to be able to select the slot
		/usr/sbin/xiaomi-bootslot check || return 1
		nand_do_platform_check "$(board_name)" "$1"
		return $?
		;;
	esac
	echo "Unsupported board."
	return 1
}

# The FIT stays raw in "firmware" (the bootloader reads it from there),
# the overlay is the rootfs_data volume in the "ubi" partition.
xiaomi_be5000_do_upgrade() {
	local ubidev

	# Old kernels do not expose the new UBI partition. Boot the new
	# initramfs before migrating; never write an image we cannot provision.
	[ -n "$(find_mtd_index ubi)" ] || {
		echo "Boot the new initramfs before migrating to the UBI layout." >&2
		return 1
	}
	# An explicit upgrade may initialize the overlay partition. Normal
	# preinit only attempts attachment and never formats on an error.
	ubidev="$(nand_attach_ubi ubi)" || return 1
	[ -n "$ubidev" ] || return 1

	get_image "$1" | mtd write - "$PART_NAME" || return 1

	[ -n "$(nand_find_volume "$ubidev" rootfs_data)" ] && \
		{ ubirmvol "/dev/$ubidev" -N rootfs_data || return 1; }
	ubimkvol "/dev/$ubidev" -N rootfs_data -m || return 1

	if [ -n "$UPGRADE_BACKUP" ]; then
		CI_UBIPART=ubi nand_restore_config "$UPGRADE_BACKUP" || return 1
	fi
	return 0
}

# First install (from an initramfs): always start from an empty UBI. The stock
# overlay is a valid UBI inside our partition; nand.sh would attach it and keep
# the stock "cfg" volume, which takes 28 MiB from rootfs_data.
xiaomi_be5000_fullflash_format() {
	local mtdnum

	[ "$(rootfs_type)" = "tmpfs" ] || return 0
	mtdnum="$(find_mtd_index ubi)"
	[ -n "$mtdnum" ] || return 1
	ubidetach -m "$mtdnum" 2>/dev/null
	ubiformat "/dev/mtd$mtdnum" -y
}

# Full flash layout: OpenWrt boots from the first slot. When installing from an
# initramfs the flags may still point to the second one, which is about to
# become UBI data. Nothing has been written yet: give up if they cannot be set.
platform_pre_upgrade() {
	case "$(board_name)" in
	xiaomi,be5000-fullflash)
		/usr/sbin/xiaomi-bootslot select || {
			echo "Cannot select the boot slot, nothing was written." >&2
			reboot -f
			exit 1
		}
		xiaomi_be5000_fullflash_format
		;;
	esac
}

platform_do_upgrade() {
	case "$(board_name)" in
	xiaomi,be5000)
		xiaomi_be5000_do_upgrade "$1"
		;;
	xiaomi,be5000-stock|\
	xiaomi,be5000-fullflash)
		xiaomi_be5000_stock_check_layout || return 1
		nand_do_upgrade "$1"
		;;
	*)
		default_do_upgrade "$1"
		;;
	esac
}
