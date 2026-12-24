#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Assemble the start of the tclinux_slave slot of the Xiaomi BE5000 for its
stock U-Boot.

The stock U-Boot ("flash imgread") reads a FIP from the start of the slot.
It only looks up the BL33 (non-trusted firmware) entry of the TOC and loads
the FIT at the BL33 offset + 0x100, past an EcoNet "HDR2" header that it only
reads to print the image version. The stock TF-A checks no certificate chain
on this board (the stock images carry an all-zero BL33 hash), so the TOC holds
the BL33 entry alone, at 0x2000 as in the stock images, followed by a minimal
HDR2. The FIT uses the EcoNet node names (fdt@1, kernel@1, filesystem@1,
conf@1).

With --initrd the separate initramfs cpio (kept compressed by the
build, unpacked by the kernel) is a ramdisk of the FIT: an embedded cpio would
make the kernel too big to be decompressed below the FIT. The stock U-Boot
does not load a FIT whole, only the parts it expects up to the end of
kernel@1, plus the strings block; see load_whole().

Without --rootfs the output is this raw head alone: the "kernel" partition of
the UBI layout (the squashfs and the overlay are UBI volumes after it), for
the sysupgrade tar and for the initramfs written from the stock firmware.
With --rootfs (old raw layout) the squashfs follows on the next erase block
(where mtdsplit's denx,fit parser looks for it) and rootfs_data starts on the
erase block after it with a 0xdeadc0de marker.

Refuses to write an image that would not boot or would not fit:
  - FIT at 0x2100, squashfs aligned, no stray 0xdeadc0de before rootfs_data;
  - image smaller than --max-size (the "kernel" partition, or with --rootfs
    the slot block known to be weak, 0x1720000);
  - decompressed kernel (for an initramfs, with its cpio) below the FIT load
    address used by the U-Boot.
"""
import argparse
import os
import struct
import subprocess
import sys
import tempfile
import uuid

ERASE = 0x20000
FIT_AT = 0x2100
FIP_TOC = 0xAA640001
BL33_UUID = uuid.UUID('a7eed0d6-eafc-4bd5-9782-9934f234b6e4').bytes_le
DEADCODE = b'\xde\xad\xc0\xde'

ITS = """/dts-v1/;
/ {
	description = "ARM OpenWrt FIT (stock-compat)";
	#address-cells = <1>;
	images {
		fdt@1 {
			description = "ECONET Flattened Device Tree blob";
			data = /incbin/("%(dtb)s");
			type = "flat_dt"; arch = "arm"; compression = "none";
			hash@1 { algo = "sha1"; };
		};
		kernel@1 {
			description = "ECONET Linux kernel";
			data = /incbin/("%(kernel)s");
			type = "kernel"; arch = "arm"; os = "linux"; compression = "lzma";
			load = <%(load)s>; entry = <%(load)s>;
			hash@1 { algo = "sha1"; };
		};
		filesystem@1 {
			description = "ECONET Root File System";
			data = /incbin/("%(dummy)s");
			type = "filesystem"; arch = "arm"; os = "linux"; compression = "none";
			hash@1 { algo = "sha1"; };
		};%(rdnode)s
	};
	configurations {
		default = "conf@1";
		conf@1 {
			description = "Boot Linux kernel with FDT blob";
			kernel = "kernel@1"; fdt = "fdt@1"; filesystem = "filesystem@1";%(rdprop)s
		};
	};
};
"""


RDNODE = """
		ramdisk@1 {
			description = "OpenWrt initramfs";
			data = /incbin/("%s");
			type = "ramdisk"; arch = "arm"; os = "linux"; compression = "none";
			hash@1 { algo = "sha1"; };
		};"""


def fip_header(bl33_size):
	"""FIP TOC (TF-A layout) with a single BL33 entry at 0x2000, then HDR2."""
	toc = bytearray(0x2000)
	struct.pack_into('<IIQ', toc, 0, FIP_TOC, 0x12345678, 0)
	toc[16:32] = BL33_UUID
	struct.pack_into('<QQQ', toc, 32, 0x2000, bl33_size, 0)
	# end marker: null UUID, offset = end of the last image
	struct.pack_into('<QQQ', toc, 56 + 16, 0x2000 + bl33_size, 0, 0)
	hdr2 = bytearray(0x100)
	hdr2[0:4] = b'HDR2'
	struct.pack_into('<I', hdr2, 4, len(hdr2))
	hdr2[0x10:0x18] = b'OpenWrt\n'
	return bytes(toc + hdr2)


def load_whole(fit):
	"""Make "flash imgread" load the whole FIT.

	It reads the first 2 KiB, the strings block (off_dt_strings and
	size_dt_strings of the header), then only up to 2 KiB past the end of
	kernel@1 and filesystem@1: a ramdisk and the configurations node after it
	never reach the RAM ("Could not find configuration node"). Put the strings
	before the structure block and declare them as long as the rest of the FIT.
	Nodes, properties, data and hashes do not change.
	"""
	h = list(struct.unpack_from('>10I', fit))
	off_struct, off_strings, off_rsvmap = h[2:5]
	size_strings, size_struct = h[8:10]
	if h[1] != len(fit) or h[5] != 17 or off_rsvmap != 0x28 or any(fit[0x28:0x38]):
		die('unexpected FIT header')
	strings = fit[off_strings:off_strings + size_strings]
	strings += bytes(-(0x38 + len(strings)) % 8)
	h[2] = 0x38 + len(strings)
	h[3] = 0x38
	h[1] = h[2] + size_struct
	h[8] = h[1] - h[3]
	return (struct.pack('>10I', *h) + bytes(16) + strings +
		fit[off_struct:off_struct + size_struct])


def size(x):
	"""Byte count: 0x.../decimal, or with an OpenWrt k/m suffix (6144k)."""
	x = x.strip().lower()
	mult = {'k': 1024, 'm': 1024 * 1024}.get(x[-1:], 1)
	return int(x[:-1] if mult > 1 else x, 0) * mult


def die(msg):
	sys.exit('be5000-stock-slot: ' + msg)


def main():
	ap = argparse.ArgumentParser()
	ap.add_argument('--kernel', required=True, help='lzma kernel')
	ap.add_argument('--kernel-raw', required=True, help='uncompressed Image')
	ap.add_argument('--dtb', required=True)
	ap.add_argument('--rootfs', help='squashfs (old raw layout only)')
	ap.add_argument('--initrd', help='separate initramfs cpio, as the FIT ramdisk')
	ap.add_argument('--out', required=True)
	ap.add_argument('--load', type=lambda x: int(x, 0), default=0x80088000)
	ap.add_argument('--fit-loadaddr', type=lambda x: int(x, 0), default=0x81800000)
	ap.add_argument('--max-size', type=size, default=0x1720000)
	ap.add_argument('--mkimage', default='mkimage')
	a = ap.parse_args()

	# Kernel decompressed at --load must end below where the U-Boot keeps the FIT.
	# Leave 2 MiB for bss and the early page tables.
	kend = a.load + os.path.getsize(a.kernel_raw) + 0x200000
	if kend >= a.fit_loadaddr:
		die('kernel too big: ends at 0x%x, FIT is loaded at 0x%x' % (kend, a.fit_loadaddr))

	with tempfile.TemporaryDirectory() as tmp:
		dummy = os.path.join(tmp, 'dummy.sqfs')
		# filesystem@1 only satisfies the stock imgread; the real rootfs follows the FIT
		open(dummy, 'wb').write(b'hsqs' + bytes(4092))
		its = os.path.join(tmp, 'slot.its')
		open(its, 'w').write(ITS % {'dtb': os.path.abspath(a.dtb),
					    'kernel': os.path.abspath(a.kernel),
					    'dummy': dummy, 'load': '0x%x' % a.load,
					    'rdnode': RDNODE % os.path.abspath(a.initrd) if a.initrd else '',
					    'rdprop': ' ramdisk = "ramdisk@1";' if a.initrd else ''})
		fitf = os.path.join(tmp, 'slot.itb')
		subprocess.run([a.mkimage, '-f', its, fitf], check=True, stdout=subprocess.DEVNULL)
		fit = open(fitf, 'rb').read()

	if fit[:4] != b'\xd0\x0d\xfe\xed':
		die('mkimage did not produce a FIT')
	if a.initrd:
		fit = load_whole(fit)

	img = bytearray(fip_header(0x100 + len(fit)) + fit)
	if not a.rootfs:
		if len(img) > a.max_size:
			die('head is 0x%x bytes, must fit in 0x%x' % (len(img), a.max_size))
		open(a.out, 'wb').write(img)
		print('be5000-stock-slot: FIT 0x%x+0x%x, end 0x%x (max 0x%x), kernel end 0x%x' %
		      (FIT_AT, len(fit), len(img), a.max_size, kend))
		return
	img += b'\xff' * (-len(img) % ERASE)
	rootfs_off = len(img)
	rootfs = open(a.rootfs, 'rb').read()
	if rootfs[:4] != b'hsqs':
		die('rootfs is not a squashfs')
	used = struct.unpack_from('<Q', rootfs, 40)[0]
	img += rootfs[:used]
	img += b'\xff' * (-len(img) % ERASE)
	data_off = len(img)

	# mtd -j and fstools take the first block starting with 0xdeadc0de as rootfs_data
	for off in range(0, data_off, ERASE):
		if img[off:off + 4] == DEADCODE:
			die('stray 0xdeadc0de at 0x%x, before rootfs_data' % off)

	img += DEADCODE + b'\xff' * (ERASE - 4)
	if len(img) >= a.max_size:
		die('image is 0x%x bytes, must stay below 0x%x' % (len(img), a.max_size))

	open(a.out, 'wb').write(img)
	print('be5000-stock-slot: FIT 0x%x+0x%x, squashfs 0x%x, rootfs_data 0x%x, '
	      'end 0x%x (max 0x%x), kernel end 0x%x' %
	      (FIT_AT, len(fit), rootfs_off, data_off, len(img), a.max_size, kend))


if __name__ == '__main__':
	main()
