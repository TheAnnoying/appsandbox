#!/usr/bin/env bash
# App Sandbox bootstrap script for Arch / Omarchy live ISOs.
# Runs automatically via cloud-init on first boot of the bootstrap ESP.
set -uo pipefail
LOG_TMP=/var/log/appsandbox-bootstrap.log
: > "$LOG_TMP"
exec > >(tee -a "$LOG_TMP") 2>&1
set -x

echo "================================================================"
echo "==== appsandbox-bootstrap (Arch/Omarchy) starting $(date -u) ===="
echo "================================================================"

SEED_MNT=/run/asb-seed
SFS_MNT=/run/asb-sfs
TGT_MNT=/mnt/asb-target
ESP_MNT=/mnt/asb-esp
mkdir -p "$SEED_MNT" "$SFS_MNT" "$TGT_MNT" "$ESP_MNT"

# 1. Locate and mount the App Sandbox cidata seed ISO.
SEED_DEV=""
for _ in $(seq 1 30); do
    for cand in /dev/disk/by-label/cidata /dev/disk/by-label/CIDATA /dev/sr*; do
        [ -b "$cand" ] || continue
        if mount -o ro "$cand" "$SEED_MNT" 2>/dev/null; then
            if [ -f "$SEED_MNT/asb-bootstrap.sh" ]; then
                SEED_DEV="$cand"
                break 2
            fi
            umount "$SEED_MNT" 2>/dev/null || true
        fi
    done
    sleep 1
done
if [ -z "$SEED_DEV" ]; then
    echo "FAIL: could not locate App Sandbox cidata seed ISO"
    exit 1
fi
echo "OK: seed ISO mounted from $SEED_DEV"

# 2. Locate the target GPT disk created by iso-patch (ESP + Linux root).
ESP_PART=""
ROOT_PART=""
for _ in $(seq 1 20); do
    ESP_PART=$(blkid -t PARTLABEL="EFI System Partition" -o device 2>/dev/null | head -1 || true)
    ROOT_PART=$(blkid -t PARTLABEL="Linux root" -o device 2>/dev/null | head -1 || true)
    if [ -n "$ESP_PART" ] && [ -n "$ROOT_PART" ]; then break; fi
    udevadm settle 2>/dev/null || true
    sleep 1
done
if [ -z "$ESP_PART" ] || [ -z "$ROOT_PART" ]; then
    echo "FAIL: target GPT partitions not found (ESP=$ESP_PART ROOT=$ROOT_PART)"
    lsblk -o NAME,SIZE,FSTYPE,LABEL,PARTLABEL
    exit 1
fi
echo "OK: target partitions ESP=$ESP_PART ROOT=$ROOT_PART"

# 3. Locate the Omarchy prebuilt Btrfs root image inside the live ISO.
ROOT_SFS=""
for cand in /run/archiso/bootmnt/arch/x86_64/omarchy-root.sfs; do
    if [ -f "$cand" ]; then ROOT_SFS="$cand"; break; fi
done
if [ -z "$ROOT_SFS" ]; then
    echo "FAIL: omarchy-root.sfs not found on live ISO"
    find /run/archiso -maxdepth 4 2>/dev/null || true
    exit 1
fi

mount -t squashfs -o ro "$ROOT_SFS" "$SFS_MNT" || { echo "FAIL: mount $ROOT_SFS"; exit 1; }
ROOT_IMG=$(find "$SFS_MNT" -maxdepth 2 -name 'omarchy-root.img' | head -1 || true)
if [ -z "$ROOT_IMG" ]; then
    echo "FAIL: omarchy-root.img missing inside $ROOT_SFS"
    ls -la "$SFS_MNT"
    exit 1
fi

echo "==== Writing $ROOT_IMG -> $ROOT_PART (no LUKS) ===="
ls -lh "$ROOT_IMG"
dd if="$ROOT_IMG" of="$ROOT_PART" bs=4M status=none || { echo "FAIL: dd root image"; exit 1; }
sync
echo "OK: dd completed"
umount "$SFS_MNT"
udevadm trigger --action=change "$ROOT_PART" 2>/dev/null || true
udevadm settle 2>/dev/null || true

# 4. Mount the written Btrfs partition and resize to fill the VHDX.
mount "$ROOT_PART" "$TGT_MNT" || { echo "FAIL: mount $ROOT_PART"; exit 1; }
btrfs subvolume list "$TGT_MNT" || true
btrfs filesystem resize max "$TGT_MNT" || echo "WARN: btrfs resize max failed"

TARGET_ROOT="$TGT_MNT"
SUBVOL_NAME=""
for sv in omarchy-root @; do
    if [ -d "$TGT_MNT/$sv/etc" ]; then
        TARGET_ROOT="$TGT_MNT/$sv"
        SUBVOL_NAME="$sv"
        echo "OK: detected Btrfs root subvolume '$SUBVOL_NAME'"
        break
    fi
done
SUBVOL_OPT=""
ROOTFLAGS=""
if [ -n "$SUBVOL_NAME" ]; then
    SUBVOL_OPT="subvol=$SUBVOL_NAME,"
    ROOTFLAGS="rootflags=subvol=$SUBVOL_NAME"
else
    echo "OK: using flat Btrfs root"
fi

# 5. Inspect root image basics for diagnostics (visible on COM1 pipe).
echo "==== Installed Omarchy root summary ===="
ls -la "$TARGET_ROOT/boot/" 2>&1 || true
ls -la "$TARGET_ROOT/usr/lib/modules/" 2>&1 || true
ls -la "$TARGET_ROOT/etc/systemd/system/" 2>&1 | head -40 || true
ls -la "$TARGET_ROOT/usr/share/wayland-sessions/" 2>&1 || true
grep -E '^(mesa|vulkan|hypr|linux-omarchy|dkms|openssh|sddm|greetd|ly|uwsm|pipewire|gcc|make|base-devel)' \
    "$TARGET_ROOT"/var/lib/pacman/local/*/desc 2>/dev/null | head -40 || true

# 6. Copy App Sandbox extras + markers + firstboot script/service into root.
mkdir -p "$TARGET_ROOT/opt/appsandbox"
if [ -f "$SEED_MNT/extras.tar" ]; then
    tar -xf "$SEED_MNT/extras.tar" -C "$TARGET_ROOT/opt/appsandbox" || { echo "FAIL: unpack extras.tar"; exit 1; }
    echo "OK: unpacked extras.tar into /opt/appsandbox"
fi

for f in admin-user admin-hash hostname timezone locale keyboard keyboard-variant input-method ssh-enabled ssh-pubkey; do
    if [ -f "$SEED_MNT/$f.marker" ]; then
        install -m 0600 "$SEED_MNT/$f.marker" "$TARGET_ROOT/etc/appsandbox-$f"
    fi
done

install -m 0755 "$SEED_MNT/asb-firstboot.sh" "$TARGET_ROOT/usr/local/bin/appsandbox-firstboot.sh"
mkdir -p "$TARGET_ROOT/etc/systemd/system/multi-user.target.wants"
cat > "$TARGET_ROOT/etc/systemd/system/appsandbox-firstboot.service" <<'EOF'
[Unit]
Description=AppSandbox Arch/Omarchy first-boot setup
After=local-fs.target
ConditionPathExists=!/var/lib/appsandbox-firstboot.done

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/appsandbox-firstboot.sh
StandardOutput=journal+console
StandardError=journal+console
TimeoutStartSec=900

[Install]
WantedBy=multi-user.target
EOF
ln -sf /etc/systemd/system/appsandbox-firstboot.service \
    "$TARGET_ROOT/etc/systemd/system/multi-user.target.wants/appsandbox-firstboot.service"

# 7. Write fstab matching the real ESP + root UUIDs.
ROOT_UUID=$(blkid -s UUID -o value "$ROOT_PART")
ESP_UUID=$(blkid -s UUID -o value "$ESP_PART")
echo "OK: ROOT_UUID=$ROOT_UUID ESP_UUID=$ESP_UUID"
cat > "$TARGET_ROOT/etc/fstab" <<EOF
UUID=$ROOT_UUID  /      btrfs  ${SUBVOL_OPT}rw,relatime,compress=zstd:1  0 0
UUID=$ESP_UUID   /boot  vfat   rw,relatime,fmask=0077,dmask=0077,codepage=437,iocharset=ascii,shortname=mixed,utf8,errors=remount-ro  0 2
EOF

# 8. Build a clean Hyper-V-bootable initramfs inside the target root (never reuse
#    the live archiso initramfs, which expects /run/archiso/bootmnt!).
mount "$ESP_PART" "$ESP_MNT" || { echo "FAIL: mount ESP $ESP_PART"; exit 1; }
KVER=$(ls "$TARGET_ROOT/usr/lib/modules" 2>/dev/null | head -1 || true)
echo "OK: target kernel version: $KVER"
ls -la "$TARGET_ROOT/etc/mkinitcpio.d/" 2>&1 || true
ls -la "$TARGET_ROOT/usr/lib/modules/$KVER/" 2>&1 | head -20 || true

cat > "$TARGET_ROOT/etc/mkinitcpio-appsandbox.conf" <<'EOF'
MODULES=(hv_vmbus hv_storvsc hv_netvsc hv_sock hv_utils btrfs)
BINARIES=()
FILES=()
HOOKS=(base udev modconf block filesystems)
COMPRESSION="zstd"
EOF

KERNEL_SRC=""
for cand in \
    "$TARGET_ROOT/usr/lib/modules/$KVER/vmlinuz" \
    "$TARGET_ROOT/boot/vmlinuz-linux-omarchy" \
    "$TARGET_ROOT/boot/vmlinuz-linux" \
    "/run/archiso/bootmnt/arch/boot/x86_64/vmlinuz-linux-omarchy"; do
    if [ -f "$cand" ]; then KERNEL_SRC="$cand"; break; fi
done
if [ -z "$KERNEL_SRC" ]; then
    echo "FAIL: could not find target kernel image"
    exit 1
fi

INITRD_OUT="/boot/initramfs-appsandbox.img"
mkdir -p "$TARGET_ROOT/boot"
if [ -n "$KVER" ] && [ -x "$TARGET_ROOT/usr/bin/mkinitcpio" ]; then
    echo "==== Building initramfs for $KVER with mkinitcpio ===="
    arch-chroot "$TARGET_ROOT" mkinitcpio -k "$KVER" \
        -c /etc/mkinitcpio-appsandbox.conf -g "$INITRD_OUT" 2>&1 || \
        echo "WARN: mkinitcpio returned $?"
fi
INITRD_SRC="$TARGET_ROOT$INITRD_OUT"
if [ ! -s "$INITRD_SRC" ]; then
    echo "FAIL: generated initramfs missing at $INITRD_SRC"
    ls -la "$TARGET_ROOT/boot/" 2>&1 || true
    exit 1
fi

# Generate initramfs cleanly with arch-chroot.
KBASE=vmlinuz-appsandbox
IBASE=initramfs-appsandbox.img
mkdir -p "$ESP_MNT/asb-boot" "$ESP_MNT/boot/grub" "$ESP_MNT/EFI/BOOT"
cp -f "$KERNEL_SRC" "$ESP_MNT/asb-boot/$KBASE"
cp -f "$INITRD_SRC" "$ESP_MNT/asb-boot/$IBASE"
mkdir -p "$TARGET_ROOT/var/log"
cp -f "$LOG_TMP" "$TARGET_ROOT/var/log/appsandbox-bootstrap.log" 2>/dev/null || true
cp -f "$LOG_TMP" "$ESP_MNT/appsandbox-bootstrap.log" 2>/dev/null || true

# Use ROOTFLAGS computed above for subvolume mount.
cat > "$ESP_MNT/boot/grub/grub.cfg" <<EOF
insmod part_gpt
insmod fat
insmod btrfs
insmod serial
serial --unit=0 --speed=115200
terminal_input serial console
terminal_output serial console
set default=0
set timeout=0
menuentry "Omarchy (AppSandbox)" {
    search --no-floppy --set=root --file /asb-boot/$KBASE
    linux /asb-boot/$KBASE root=UUID=$ROOT_UUID $ROOTFLAGS rw console=tty0 console=ttyS0,115200 video=efifb:off video=simplefb:off
    initrd /asb-boot/$IBASE
}
EOF
cp -f "$ESP_MNT/boot/grub/grub.cfg" "$ESP_MNT/EFI/BOOT/grub.cfg"

# Clean up mountpoints and reboot straight into installed Omarchy.
sync
umount "$ESP_MNT" || true
umount "$TGT_MNT" || true
umount "$SEED_MNT" || true
echo "==== appsandbox-bootstrap finished successfully, rebooting ===="
sleep 1
systemctl reboot --force
