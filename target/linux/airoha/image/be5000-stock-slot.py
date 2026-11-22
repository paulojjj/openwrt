#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Assemble the tclinux_slave image of the Xiaomi BE5000 for its stock U-Boot.

The stock U-Boot ("flash imgread") reads a FIP from the start of the slot.
It only looks up the BL33 (non-trusted firmware) entry of the TOC and loads
the FIT at the BL33 offset + 0x100, past an EcoNet "HDR2" header that it only
reads to print the image version. The stock TF-A checks no certificate chain
on this board (the stock images carry an all-zero BL33 hash), so the TOC holds
the BL33 entry alone, at 0x2000 as in the stock images, followed by a minimal
HDR2. The FIT uses the EcoNet node names (fdt@1, kernel@1, filesystem@1,
conf@1). The OpenWrt squashfs follows on the next erase block
(where mtdsplit's denx,fit parser looks for it) and rootfs_data starts on the
erase block after it with a 0xdeadc0de marker, so that a fresh overlay is
created on first boot (or "mtd -j" puts the saved config there).

Refuses to write an image that would not boot or would not fit:
  - FIT at 0x2100, squashfs aligned, no stray 0xdeadc0de before rootfs_data;
  - image smaller than --max-size (the slot block known to be weak, 0x1720000);
  - decompressed kernel below the FIT load address used by the U-Boot.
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
		};
	};
	configurations {
		default = "conf@1";
		conf@1 {
			description = "Boot Linux kernel with FDT blob";
			kernel = "kernel@1"; fdt = "fdt@1"; filesystem = "filesystem@1";
		};
	};
};
"""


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


def die(msg):
	sys.exit('be5000-stock-slot: ' + msg)


def main():
	ap = argparse.ArgumentParser()
	ap.add_argument('--kernel', required=True, help='lzma kernel')
	ap.add_argument('--kernel-raw', required=True, help='uncompressed Image')
	ap.add_argument('--dtb', required=True)
	ap.add_argument('--rootfs', required=True, help='squashfs')
	ap.add_argument('--out', required=True)
	ap.add_argument('--load', type=lambda x: int(x, 0), default=0x80088000)
	ap.add_argument('--fit-loadaddr', type=lambda x: int(x, 0), default=0x81800000)
	ap.add_argument('--max-size', type=lambda x: int(x, 0), default=0x1720000)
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
					    'dummy': dummy, 'load': '0x%x' % a.load})
		fitf = os.path.join(tmp, 'slot.itb')
		subprocess.run([a.mkimage, '-f', its, fitf], check=True, stdout=subprocess.DEVNULL)
		fit = open(fitf, 'rb').read()

	if fit[:4] != b'\xd0\x0d\xfe\xed':
		die('mkimage did not produce a FIT')

	img = bytearray(fip_header(0x100 + len(fit)) + fit)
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
