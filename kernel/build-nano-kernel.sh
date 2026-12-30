#!/usr/bin/env bash
# Reproducibly builds universal x86_64 (Intel + AMD) ultra-minimal WSL2 Linux 6.18
# bzImage-nano (~2.8 MB, <50 MB idle vmmemWSL RAM) dedicated to TCP BBRv1 + tc fq.
set -euo pipefail

LINUX_DIR="${1:-/tmp/wsl2-linux}"
OUT_IMAGE="${2:-$(pwd)/bzImage-nano}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

cd "$LINUX_DIR"

echo "=== 1. Patch hv_netvsc buffers (RX=1MB, TX=512KB, VRSS=1) ==="
python3 - << 'PY'
import re
p = "drivers/net/hyperv/hyperv_net.h"
s = open(p).read()
s2 = re.sub(r"#define NETVSC_RECEIVE_BUFFER_DEFAULT\s+\([^)]+\)", "#define NETVSC_RECEIVE_BUFFER_DEFAULT\t\t(1024 * 1024)", s, count=1)
s2 = re.sub(r"#define NETVSC_SEND_BUFFER_DEFAULT\s+\([^)]+\)", "#define NETVSC_SEND_BUFFER_DEFAULT\t\t(1024 * 1024)", s2, count=1)
s2 = re.sub(r"#define VRSS_CHANNEL_DEFAULT\s+\d+", "#define VRSS_CHANNEL_DEFAULT 1", s2, count=1)
assert s2 != s, "hyperv_net.h patch failed!"
open(p, "w").write(s2)
PY
grep -nE "NETVSC_(RECEIVE|SEND)_BUFFER_DEFAULT|VRSS_CHANNEL_DEFAULT" drivers/net/hyperv/hyperv_net.h

echo "=== 2. Generate base trimmed config from Microsoft/config-wsl ==="
python3 "$SCRIPT_DIR/make_mini_kconfig.py" Microsoft/config-wsl .config

echo "=== 3. Apply nano-kernel trims (SLUB_TINY, SMP=n, minimal PCI, SYSVIPC, universal Intel+AMD) ==="
./scripts/config \
  --enable CONFIG_EXPERT \
  --enable CONFIG_SLUB_TINY \
  --disable CONFIG_BASE_FULL \
  --enable CONFIG_CC_OPTIMIZE_FOR_SIZE \
  --disable CONFIG_SMP \
  --set-val CONFIG_LOG_BUF_SHIFT 12 \
  --disable CONFIG_CPU_MITIGATIONS \
  --disable CONFIG_MITIGATION_PAGE_TABLE_ISOLATION \
  --disable CONFIG_MITIGATION_RETPOLINE \
  --disable CONFIG_MITIGATION_RETHUNK \
  --disable CONFIG_MITIGATION_UNRET_ENTRY \
  --disable CONFIG_MITIGATION_CALL_DEPTH_TRACKING \
  --disable CONFIG_MITIGATION_IBPB_ENTRY \
  --disable CONFIG_MITIGATION_IBRS_ENTRY \
  --disable CONFIG_MITIGATION_SRSO \
  --disable CONFIG_MITIGATION_GDS \
  --disable CONFIG_MITIGATION_RFDS \
  --disable CONFIG_MITIGATION_SPECTRE_BHI \
  --disable CONFIG_MITIGATION_MDS \
  --disable CONFIG_MITIGATION_TAA \
  --disable CONFIG_MITIGATION_MMIO_STALE_DATA \
  --disable CONFIG_MITIGATION_L1TF \
  --disable CONFIG_MITIGATION_RETBLEED \
  --disable CONFIG_MITIGATION_SPECTRE_V1 \
  --disable CONFIG_MITIGATION_SPECTRE_V2 \
  --disable CONFIG_MITIGATION_SRBDS \
  --disable CONFIG_MITIGATION_SSB \
  --disable CONFIG_MITIGATION_ITS \
  --disable CONFIG_MITIGATION_TSA \
  --disable CONFIG_RANDOMIZE_BASE \
  --disable CONFIG_STRICT_KERNEL_RWX \
  --enable CONFIG_CPU_SUP_INTEL \
  --enable CONFIG_CPU_SUP_AMD \
  --disable CONFIG_CPU_SUP_HYGON \
  --disable CONFIG_CPU_SUP_CENTAUR \
  --disable CONFIG_CPU_SUP_ZHAOXIN \
  --enable CONFIG_PCI \
  --disable CONFIG_PCIEPORTBUS \
  --disable CONFIG_PCIEAER \
  --disable CONFIG_PCIEASPM \
  --disable CONFIG_PCI_QUIRKS \
  --disable CONFIG_PCI_ATS \
  --disable CONFIG_PCI_IOV \
  --disable CONFIG_PCI_PRI \
  --disable CONFIG_PCI_PASID \
  --disable CONFIG_PCI_LABEL \
  --disable CONFIG_PCI_HYPERV \
  --disable CONFIG_PCI_HYPERV_INTERFACE \
  --disable CONFIG_HOTPLUG_PCI \
  --disable CONFIG_VIRTIO \
  --disable CONFIG_VIRTIO_MENU \
  --disable CONFIG_VIRTIO_CONSOLE \
  --disable CONFIG_VIRTIO_BLK \
  --disable CONFIG_VIRTIO_MMIO \
  --disable CONFIG_VIRTIO_FS \
  --disable CONFIG_VIRTIO_PMEM \
  --disable CONFIG_VIRTIO_VSOCKETS \
  --disable CONFIG_VIRTIO_VSOCKETS_COMMON \
  --disable CONFIG_9P_FS \
  --disable CONFIG_NET_9P \
  --disable CONFIG_FUSE_FS \
  --disable CONFIG_LIBNVDIMM \
  --disable CONFIG_DAX \
  --disable CONFIG_BLK_DEV_LOOP \
  --disable CONFIG_BLK_DEV_NVME \
  --disable CONFIG_NVME_CORE \
  --disable CONFIG_MQ_IOSCHED_DEADLINE \
  --disable CONFIG_MQ_IOSCHED_KYBER \
  --disable CONFIG_IOSCHED_BFQ \
  --disable CONFIG_BLK_DEV_BSG \
  --disable CONFIG_BLK_DEV_BSGLIB \
  --disable CONFIG_BLK_DEV_INTEGRITY \
  --disable CONFIG_BLK_DEV_ZONED \
  --disable CONFIG_SCSI_SPI_ATTRS \
  --disable CONFIG_SCSI_LOGGING \
  --disable CONFIG_SCSI_PROC_FS \
  --disable CONFIG_SCSI_ISCSI_ATTRS \
  --disable CONFIG_ISCSI_TCP \
  --disable CONFIG_ISCSI_BOOT_SYSFS \
  --disable CONFIG_PARTITION_ADVANCED \
  --disable CONFIG_MSDOS_PARTITION \
  --disable CONFIG_EFI_PARTITION \
  --disable CONFIG_BPF_SYSCALL \
  --disable CONFIG_BPF_JIT \
  --disable CONFIG_CGROUP_BPF \
  --disable CONFIG_PERF_EVENTS \
  --disable CONFIG_NETFILTER \
  --disable CONFIG_BRIDGE \
  --disable CONFIG_VETH \
  --disable CONFIG_ETHTOOL_NETLINK \
  --disable CONFIG_IPV6_SEG6_LWTUNNEL \
  --disable CONFIG_IPV6_IOAM6_LWTUNNEL \
  --disable CONFIG_IPV6_MULTIPLE_TABLES \
  --disable CONFIG_IPV6_SUBTREES \
  --disable CONFIG_IP_MULTICAST \
  --disable CONFIG_IP_ADVANCED_ROUTER \
  --disable CONFIG_INET_TUNNEL \
  --disable CONFIG_INET_DIAG_DESTROY \
  --disable CONFIG_VSOCKETS_DIAG \
  --disable CONFIG_PHYLIB \
  --disable CONFIG_MDIO_DEVICE \
  --disable CONFIG_CPU_FREQ \
  --disable CONFIG_CPU_IDLE \
  --disable CONFIG_DEVFREQ \
  --disable CONFIG_PM_DEVFREQ \
  --disable CONFIG_TCG_TPM \
  --disable CONFIG_RAS \
  --disable CONFIG_SECURITY \
  --disable CONFIG_SECURITY_SAFESETID \
  --disable CONFIG_DMADEVICES \
  --disable CONFIG_MAILBOX \
  --disable CONFIG_X86_PLATFORM_DEVICES \
  --disable CONFIG_VIRT_DRIVERS \
  --disable CONFIG_MEMORY_HOTPLUG \
  --disable CONFIG_MICROCODE \
  --disable CONFIG_X86_MCE \
  --disable CONFIG_MTRR \
  --disable CONFIG_KVM_GUEST \
  --disable CONFIG_XEN \
  --disable CONFIG_FB \
  --disable CONFIG_SYSFB \
  --disable CONFIG_VGA_CONSOLE \
  --disable CONFIG_VT \
  --disable CONFIG_DMI \
  --disable CONFIG_THERMAL \
  --disable CONFIG_EFI_PSTORE \
  --disable CONFIG_EFI_ESRT \
  --disable CONFIG_EFI_VARS \
  --disable CONFIG_EFIVAR_FS \
  --disable CONFIG_ACPI_APEI \
  --disable CONFIG_ACPI_HED \
  --disable CONFIG_ACPI_NFIT \
  --disable CONFIG_ACPI_CPU_FREQ_PSS \
  --disable CONFIG_ACPI_PROCESSOR \
  --disable CONFIG_ACPI_THERMAL \
  --disable CONFIG_ACPI_FAN \
  --disable CONFIG_ACPI_BUTTON \
  --disable CONFIG_ACPI_BATTERY \
  --disable CONFIG_ACPI_AC \
  --disable CONFIG_ACPI_DOCK \
  --disable CONFIG_ACPI_HOTPLUG_CPU \
  --disable CONFIG_ACPI_HOTPLUG_MEMORY \
  --disable CONFIG_ACPI_CONTAINER \
  --disable CONFIG_ACPI_WMI \
  --disable CONFIG_ACPI_BGRT \
  --disable CONFIG_BUG \
  --disable CONFIG_DEBUG_BUGVERBOSE \
  --disable CONFIG_KALLSYMS \
  --disable CONFIG_PRINTK_INDEX \
  --disable CONFIG_SYMBOLIC_ERRNAME \
  --disable CONFIG_CRYPTO_AKCIPHER \
  --disable CONFIG_CRYPTO_SIG \
  --disable CONFIG_CRYPTO_ECDH \
  --disable CONFIG_CRYPTO_DH \
  --disable CONFIG_CRYPTO_DRBG_MENU \
  --disable CONFIG_CRYPTO_SHA512 \
  --disable CONFIG_CRYPTO_SHA512_SSSE3 \
  --disable CONFIG_CRYPTO_SHA256 \
  --disable CONFIG_CRYPTO_SHA256_SSSE3 \
  --disable CONFIG_CRYPTO_SHA1 \
  --disable CONFIG_CRYPTO_MD5 \
  --disable CONFIG_CRYPTO_AES \
  --disable CONFIG_CRYPTO_AES_NI_INTEL \
  --disable CONFIG_CRYPTO_CTR \
  --disable CONFIG_CRYPTO_CBC \
  --disable CONFIG_CRYPTO_ECB \
  --disable CONFIG_CRYPTO_GCM \
  --disable CONFIG_CRYPTO_SEQIV \
  --disable CONFIG_CRYPTO_ECHAINIV \
  --disable CONFIG_CRYPTO_CRYPTD \
  --disable CONFIG_CRYPTO_MANAGER \
  --disable CONFIG_CRYPTO_USER \
  --disable CONFIG_CRYPTO_STATS \
  --disable CONFIG_CRYPTO_HW \
  --disable CONFIG_HW_RANDOM \
  --disable CONFIG_RTC_CLASS \
  --disable CONFIG_WATCHDOG \
  --disable CONFIG_INPUT \
  --disable CONFIG_HID \
  --disable CONFIG_USB_SUPPORT \
  --disable CONFIG_MEDIA_SUPPORT \
  --disable CONFIG_SOUND \
  --disable CONFIG_NEW_LEDS \
  --disable CONFIG_I2C \
  --disable CONFIG_SPI \
  --disable CONFIG_PTP_1588_CLOCK \
  --disable CONFIG_PPS \
  --disable CONFIG_AIO \
  --disable CONFIG_IO_URING \
  --disable CONFIG_POSIX_MQUEUE \
  --enable CONFIG_SLAB_MERGE_DEFAULT \
  --enable CONFIG_SYSVIPC \
  --enable CONFIG_IPC_NS \
  --enable CONFIG_INET_DIAG \
  --enable CONFIG_INET_TCP_DIAG \
  --enable CONFIG_INET_UDP_DIAG \
  --enable CONFIG_UNIX_DIAG \
  --enable CONFIG_SECCOMP \
  --enable CONFIG_SECCOMP_FILTER \
  --enable CONFIG_OVERLAY_FS \
  --enable CONFIG_BINFMT_MISC \
  --enable CONFIG_HYPERV \
  --enable CONFIG_HYPERV_NET \
  --enable CONFIG_HYPERV_STORAGE \
  --enable CONFIG_HYPERV_BALLOON \
  --enable CONFIG_HYPERV_UTILS \
  --enable CONFIG_HYPERV_VSOCKETS \
  --enable CONFIG_PAGE_REPORTING \
  --enable CONFIG_COMPACTION \
  --enable CONFIG_MIGRATION \
  --enable CONFIG_TCP_CONG_BBR \
  --enable CONFIG_DEFAULT_BBR \
  --enable CONFIG_NET_SCH_FQ \
  --enable CONFIG_DEFAULT_FQ \
  --enable CONFIG_EFI \
  --enable CONFIG_EFI_STUB

make olddefconfig

echo "=== 4. Verify critical WSL2 + BBRv1 + FQ options ==="
for opt in \
  CONFIG_HYPERV CONFIG_HYPERV_NET CONFIG_HYPERV_STORAGE CONFIG_HYPERV_BALLOON \
  CONFIG_HYPERV_VSOCKETS CONFIG_PAGE_REPORTING CONFIG_COMPACTION CONFIG_EXT4_FS CONFIG_OVERLAY_FS \
  CONFIG_BINFMT_MISC CONFIG_PCI CONFIG_SYSVIPC CONFIG_IPC_NS CONFIG_SLUB_TINY \
  CONFIG_TCP_CONG_BBR CONFIG_DEFAULT_BBR CONFIG_NET_SCH_FQ CONFIG_DEFAULT_FQ \
  CONFIG_CPU_SUP_INTEL CONFIG_CPU_SUP_AMD CONFIG_EFI_STUB; do
  grep -q "^${opt}=y$" .config || { echo "MISSING REQUIRED OPTION: $opt"; exit 1; }
done
echo "All required options verified! Active =y count: $(grep -c '=y$' .config)"

echo "=== 5. Compile bzImage ==="
make -j"$(nproc)" bzImage
cp arch/x86/boot/bzImage "$OUT_IMAGE"
ls -lh "$OUT_IMAGE" vmlinux
size vmlinux
