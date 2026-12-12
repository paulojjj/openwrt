#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Build a kernel image for the stock Xiaomi U-Boot on EcoNet/Airoha boards.

The stock U-Boot ("flash imgread") reads a FIP from the start of a firmware
slot. It only looks up the BL33 (non-trusted firmware) entry of the TOC and
loads the FIT found at the BL33 offset + 0x100, behind an EcoNet "HDR2"
header that it only reads to print a version string. The stock TF-A checks no
certificate chain on these boards (the stock images carry an all-zero BL33
hash), so the TOC holds the BL33 entry alone, at 0x2000 as in the stock
images.

The FIT has to use the EcoNet node names (fdt@1, kernel@1, filesystem@1 and
conf@1), with the fdt image before the kernel image: imgread walks the
structure in that order. filesystem@1 is a placeholder that only satisfies
imgread; the real root filesystem lives elsewhere.

The decompressed kernel must end below the address the U-Boot loads the FIT
to (--fit-loadaddr), or the decompression overwrites its own input.
"""
import argparse
import os
import struct
import subprocess
import sys
import tempfile
import uuid

FIP_TOC_NAME = 0xAA640001
BL33_OFFSET = 0x2000
HDR2_SIZE = 0x100
BL33_UUID = uuid.UUID('a7eed0d6-eafc-4bd5-9782-9934f234b6e4').bytes_le

ITS = """/dts-v1/;
/ {
	description = "OpenWrt FIT for the stock EcoNet U-Boot";
	#address-cells = <1>;
	images {
		fdt@1 {
			description = "Flattened Device Tree blob";
			data = /incbin/("%(dtb)s");
			type = "flat_dt"; arch = "arm"; compression = "none";
			hash@1 { algo = "sha1"; };
		};
		kernel@1 {
			description = "Linux kernel";
			data = /incbin/("%(kernel)s");
			type = "kernel"; arch = "arm"; os = "linux"; compression = "lzma";
			load = <%(load)s>; entry = <%(load)s>;
			hash@1 { algo = "sha1"; };
		};
		filesystem@1 {
			description = "Placeholder, the root filesystem is not here";
			data = /incbin/("%(dummy)s");
			type = "filesystem"; arch = "arm"; os = "linux"; compression = "none";
			hash@1 { algo = "sha1"; };
		};
	};
	configurations {
		default = "conf@1";
		conf@1 {
			description = "OpenWrt";
			kernel = "kernel@1"; fdt = "fdt@1"; filesystem = "filesystem@1";
		};
	};
};
"""


def die(msg):
	sys.exit('xiaomi-econet-fip: ' + msg)


def fip_header(bl33_size):
	"""TF-A FIP TOC with a single BL33 entry, then a minimal HDR2."""
	toc = bytearray(BL33_OFFSET)
	struct.pack_into('<IIQ', toc, 0, FIP_TOC_NAME, 0x12345678, 0)
	toc[16:32] = BL33_UUID
	struct.pack_into('<QQQ', toc, 32, BL33_OFFSET, bl33_size, 0)
	# terminator: null UUID, offset = end of the last image
	struct.pack_into('<QQQ', toc, 56 + 16, BL33_OFFSET + bl33_size, 0, 0)
	hdr2 = bytearray(HDR2_SIZE)
	hdr2[0:4] = b'HDR2'
	struct.pack_into('<I', hdr2, 4, HDR2_SIZE)
	hdr2[0x10:0x18] = b'OpenWrt\n'
	return bytes(toc + hdr2)


def main():
	ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
	ap.add_argument('--kernel', required=True, help='lzma compressed kernel')
	ap.add_argument('--kernel-raw', help='uncompressed kernel, for the size check')
	ap.add_argument('--dtb', required=True)
	ap.add_argument('--output', required=True)
	ap.add_argument('--load', type=lambda x: int(x, 0), required=True)
	ap.add_argument('--fit-loadaddr', type=lambda x: int(x, 0), default=0x81800000)
	ap.add_argument('--mkimage', default='mkimage')
	a = ap.parse_args()

	if a.kernel_raw:
		# 2 MiB for the bss and the early page tables
		kend = a.load + os.path.getsize(a.kernel_raw) + 0x200000
		if kend >= a.fit_loadaddr:
			die('kernel too big: ends at 0x%x, the FIT is loaded at 0x%x'
			    % (kend, a.fit_loadaddr))

	with tempfile.TemporaryDirectory() as tmp:
		dummy = os.path.join(tmp, 'dummy')
		with open(dummy, 'wb') as f:
			# squashfs magic, as in the stock images
			f.write(b'hsqs' + bytes(4092))
		its = os.path.join(tmp, 'image.its')
		with open(its, 'w') as f:
			f.write(ITS % {'dtb': os.path.abspath(a.dtb),
				       'kernel': os.path.abspath(a.kernel),
				       'dummy': dummy, 'load': '0x%x' % a.load})
		itb = os.path.join(tmp, 'image.itb')
		subprocess.run([a.mkimage, '-f', its, itb], check=True,
			       stdout=subprocess.DEVNULL)
		with open(itb, 'rb') as f:
			fit = f.read()

	if fit[:4] != b'\xd0\x0d\xfe\xed':
		die('mkimage did not produce a FIT')

	with open(a.output, 'wb') as f:
		f.write(fip_header(HDR2_SIZE + len(fit)) + fit)


if __name__ == '__main__':
	main()
