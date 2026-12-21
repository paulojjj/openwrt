define Target/Description
	Build firmware images for Airoha AN7563 (ARMv8 Cortex-A53 running
	in AArch32 mode) based boards.
endef

define Build/an7563-uboot
  cat $(STAGING_DIR_IMAGE)/an7563_$1-u-boot.bin >> $@
endef

define Device/airoha_an7563-evb
  DEVICE_VENDOR := Airoha
  DEVICE_MODEL := AN7563 Evaluation Board
  DEVICE_DTS := an7563-evb
  KERNEL_LOADADDR := 0x80088000
  ARTIFACT/u-boot.bin := an7563-uboot rfb
  ARTIFACTS := u-boot.bin
endef
TARGET_DEVICES += airoha_an7563-evb

# LuCI languages besides English, which is built in
XIAOMI_BE5000_LUCI_LANGS := ru uk zh-cn de es fr pt-br

define Device/xiaomi_be5000
  DEVICE_VENDOR := Xiaomi
  DEVICE_MODEL := BE5000
  DEVICE_DTS := an7563-xiaomi-be5000
  DEVICE_PACKAGES := an7552-npu-firmware kmod-phy-airoha-en8811h \
	kmod-mt7996e kmod-mt7992-23-firmware wpad-mbedtls iw nand-utils \
	luci-app-an7552-npu luci-app-be5000-temp \
	$(foreach lang,$(XIAOMI_BE5000_LUCI_LANGS),luci-i18n-base-$(lang) \
		luci-i18n-firewall-$(lang) luci-i18n-package-manager-$(lang) \
		luci-i18n-an7552-npu-$(lang) luci-i18n-be5000-temp-$(lang))
  KERNEL_LOADADDR := 0x80088000
  IMAGE_SIZE := 24576k
  IMAGE/sysupgrade.bin := append-kernel | pad-to 128k | append-rootfs | \
	pad-rootfs | append-metadata | check-size
  ARTIFACT/u-boot.bin := an7563-uboot xiaomi_be5000
  ARTIFACTS := u-boot.bin
endef
TARGET_DEVICES += xiaomi_be5000

define Device/xiaomi_be5000-full
  $(Device/xiaomi_be5000)
  DEVICE_VARIANT := (VPN)
  DEVICE_PACKAGES += -dnsmasq dnsmasq-full \
	kmod-amneziawg amneziawg-tools luci-proto-amneziawg \
	luci-i18n-amneziawg-ru zapret luci-app-zapret \
	https-dns-proxy luci-app-https-dns-proxy pbr luci-app-pbr amnezia-xray-core \
	luci-app-xray kmod-nft-tproxy luci-app-amneziawg-menu luci-theme-argon \
	$(foreach lang,$(XIAOMI_BE5000_LUCI_LANGS),luci-i18n-https-dns-proxy-$(lang) \
		luci-i18n-pbr-$(lang) luci-i18n-amneziawg-menu-$(lang) \
		luci-i18n-argon-config-$(lang))
  SUPPORTED_DEVICES := xiaomi,be5000
  ARTIFACTS :=
endef
TARGET_DEVICES += xiaomi_be5000-full

# Stock-layout variant, booted by the stock Xiaomi U-Boot from the
# tclinux_slave slot (or from RAM, see below), with the stock firmware kept
# in tclinux. No U-Boot artifact.
#
# The slot holds a raw "kernel" partition, read by the stock U-Boot: a FIP
# (TOC with the BL33 entry alone + HDR2) with a stock-style FIT at 0x2100,
# then a "ubi" partition with the rootfs and rootfs_data volumes.
# sysupgrade.bin is the usual NAND sysupgrade tar. initramfs-factory.fip is
# the same raw head with an initramfs kernel: written to tclinux_slave from
# the stock firmware, it boots OpenWrt from RAM to sysupgrade from there; over
# serial, "tftpboot 0x84000000" it and "bootm 0x84002100" (the FIT).
define Build/be5000-stock-head
	$(TOPDIR)/target/linux/airoha/image/be5000-stock-slot.py \
		--kernel $@ \
		--kernel-raw $< \
		--dtb $(KDIR)/image-$(firstword $(DEVICE_DTS)).dtb \
		--load $(KERNEL_LOADADDR) \
		--max-size $(if $(word 1,$(1)),$(word 1,$(1)),$(KERNEL_SIZE)) \
		$(if $(findstring with-initrd,$(word 2,$(1))), \
			--initrd $(KERNEL_BUILD_DIR)/initrd$(if $(TARGET_PER_DEVICE_ROOTFS),.$(ROOTFS_ID/$(DEVICE_NAME))).cpio$(strip $(call Build/initrd_compression))) \
		--out $@.head
	mv $@.head $@
endef

define Device/xiaomi_be5000-stock
  DEVICE_VENDOR := Xiaomi
  DEVICE_MODEL := BE5000
  DEVICE_VARIANT := stock layout
  DEVICE_DTS := an7563-xiaomi-be5000-stock
  DEVICE_PACKAGES := an7552-npu-firmware kmod-phy-airoha-en8811h \
	kmod-mt7996e kmod-mt7992-23-firmware wpad-basic-mbedtls iw \
	uboot-envtools luci-ssl \
	kmod-sit 6in4 6rd 6to4 kmod-ip6-tunnel kmod-iptunnel6 ds-lite map \
	kmod-wireguard wireguard-tools luci-proto-wireguard \
	kmod-ovpn-backports kmod-tun kmod-gre kmod-l2tp kmod-pptp \
	kmod-sched-core kmod-sched kmod-sched-cake kmod-ifb \
	kmod-nf-nathelper kmod-nf-nathelper-extra kmod-nft-socket \
	kmod-nft-tproxy kmod-nft-queue kmod-nft-bridge kmod-nft-netdev \
	kmod-veth kmod-macvlan kmod-bonding kmod-tls kmod-vxlan \
	kmod-nf-conntrack-netlink kmod-pppol2tp kmod-mppe kmod-gre6 kmod-ipip \
	libatomic libpthread librt libstdcpp \
	iptables-nft ip6tables-nft iptables-mod-ipopt iptables-mod-extra \
	iptables-mod-nat-extra kmod-ipt-ipset \
	kmod-ipsec kmod-ipsec4 kmod-ipsec6 kmod-crypto-aead kmod-crypto-authenc \
	kmod-crypto-cbc kmod-crypto-des kmod-crypto-echainiv kmod-crypto-hmac \
	kmod-crypto-md5 kmod-crypto-sha1 kmod-lib-zlib-inflate \
	kmod-lib-zlib-deflate kmod-ipt-ipsec iptables-mod-ipsec \
	libip4tc libip6tc ip-full -ip-tiny \
	kmod-ipt-checksum kmod-ipt-cluster kmod-ipt-conntrack-label kmod-ipt-filter \
	kmod-ipt-hashlimit kmod-ipt-iprange kmod-ipt-led kmod-ipt-nat6 kmod-ipt-nflog \
	kmod-ipt-nfqueue kmod-ipt-offload kmod-ipt-physdev kmod-ipt-raw kmod-ipt-raw6 \
	kmod-ipt-rpfilter kmod-ipt-socket kmod-ipt-tee kmod-ipt-tproxy kmod-ipt-u32 \
	kmod-ip6tables-extra kmod-ebtables kmod-ebtables-ipv4 kmod-ebtables-ipv6 \
	kmod-ebtables-watchers kmod-arptables kmod-nf-dup-inet kmod-nf-nat6 \
	kmod-nf-ipvs kmod-nf-ipvs-ftp kmod-nf-ipvs-sip kmod-nft-arp kmod-nft-connlimit \
	kmod-nft-dup-inet kmod-nft-xfrm kmod-br-netfilter kmod-dummy \
	iptables-mod-checksum iptables-mod-cluster iptables-mod-filter \
	iptables-mod-hashlimit iptables-mod-iprange iptables-mod-led iptables-mod-nflog \
	iptables-mod-nfqueue iptables-mod-physdev iptables-mod-rpfilter \
	iptables-mod-socket iptables-mod-tee iptables-mod-tproxy iptables-mod-trace \
	iptables-mod-u32 ip6tables-extra ip6tables-mod-nat arptables-nft ebtables-nft \
	kmod-xfrm-interface kmod-ip-vti kmod-ip6-vti kmod-crypto-sha256 kmod-crypto-ecb \
	kmod-crypto-xcbc kmod-crypto-xts kmod-crypto-cts kmod-crypto-ecdh \
	kmod-crypto-user kmod-crypto-md4 kmod-crypto-rmd160 kmod-crypto-crc32c \
	qosify kmod-sched-bpf \
	bridger kmod-sched-flower kmod-sched-act-vlan \
	kmod-sched-connmark kmod-sched-ctinfo kmod-sched-pie kmod-sched-fq-pie \
	kmod-sched-red kmod-sched-mqprio kmod-sched-drr kmod-sched-prio \
	kmod-sched-skbprio kmod-netem kmod-tcp-bbr kmod-tcp-hybla kmod-tcp-scalable \
	kmod-crypto-pcbc kmod-crypto-arc4 kmod-netlink-diag kmod-inet-diag \
	kmod-packet-diag kmod-unix-diag kmod-ipvlan kmod-vrf kmod-macsec \
	kmod-geneve kmod-mpls kmod-fou kmod-fou6 kmod-nlmon kmod-team \
	kmod-team-mode-activebackup kmod-team-mode-loadbalance \
	kmod-team-mode-roundrobin kmod-team-mode-broadcast kmod-team-mode-random \
	kmod-l2tp-eth kmod-l2tp-ip kmod-openvswitch kmod-openvswitch-gre \
	kmod-openvswitch-vxlan kmod-openvswitch-geneve kmod-macremapper kmod-sctp \
	kmod-fuse kmod-fs-cifs kmod-fs-nfs kmod-fs-nfs-v4 kmod-zram kmod-lib-lzo \
	kmod-lib-lz4 kmod-lib-zstd kmod-ledtrig-activity kmod-ledtrig-pattern \
	kmod-ledtrig-oneshot kmod-ledtrig-transient kmod-leds-uleds kmod-softdog \
	kmod-cryptodev kmod-nf-conntrack6 kmod-jool-netfilter kmod-siit kmod-nsh \
	kmod-mdio-netlink kmod-batman-adv \
	kmod-ipt-account kmod-ipt-asn kmod-ipt-chaos kmod-ipt-compat-xtables \
	kmod-ipt-condition kmod-ipt-delude kmod-ipt-dhcpmac kmod-ipt-dnetmap \
	kmod-ipt-fuzzy kmod-ipt-geoip kmod-ipt-iface kmod-ipt-ipmark kmod-ipt-ipp2p \
	kmod-ipt-ipv4options kmod-ipt-length2 kmod-ipt-logmark kmod-ipt-lscan \
	kmod-ipt-lua kmod-ipt-proto kmod-ipt-psd kmod-ipt-quota2 kmod-ipt-sysrq \
	kmod-ipt-tarpit kmod-nf-nathelper-rtsp
  KERNEL_LOADADDR := 0x80088000
  # "kernel" partition: the first 6 MiB of the 36 MiB slot
  KERNEL_SIZE := 6144k
  KERNEL := kernel-bin | lzma | be5000-stock-head
  KERNEL_INITRAMFS := kernel-bin | lzma | be5000-stock-head 36864k with-initrd
  KERNEL_INITRAMFS_SUFFIX := -factory.fip
  IMAGES := sysupgrade.bin
  IMAGE/sysupgrade.bin := sysupgrade-tar | append-metadata
  DEVICE_COMPAT_VERSION := 2.0
  DEVICE_COMPAT_MESSAGE := The overlay moved from JFFS2 to UBI (tclinux_slave \
	is now a raw "kernel" partition and a "ubi" partition). Do not force this \
	sysupgrade from the old layout: back up the settings, boot the \
	initramfs-factory image (from the stock firmware or over serial), \
	sysupgrade from it and restore the settings.
endef
TARGET_DEVICES += xiaomi_be5000-stock

# OpenWrt alone in the flash, still booted by the stock U-Boot: "kernel" at the
# start of the tclinux slot, one "ubi" in the rest of tclinux, tclinux_slave and
# the stock overlay. There is no stock firmware left to fall back to: going back
# is the U-Boot recovery (reset button, DHCP + TFTP of the signed image).
define Device/xiaomi_be5000-fullflash
  $(call Device/xiaomi_be5000-stock)
  DEVICE_VARIANT := full flash layout
  DEVICE_DTS := an7563-xiaomi-be5000-fullflash
  DEVICE_COMPAT_VERSION := 1.0
  DEVICE_COMPAT_MESSAGE :=
endef
TARGET_DEVICES += xiaomi_be5000-fullflash
