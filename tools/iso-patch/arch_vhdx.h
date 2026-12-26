/* arch_vhdx.h - Arch / Omarchy ISO -> bootstrap Gen2 VHDX.
 *
 * Creates a dynamic GPT VHDX with a 512 MiB FAT32 ESP seeded with the
 * ISO's own EFI GRUB binary, kernel, initramfs, and a serial-enabled
 * bootstrap grub.cfg that boots the live ISO (attached at SCSI slot 1)
 * with cloud-init reading the App Sandbox cidata seed ISO (SCSI slot 2).
 *
 * The native Linux bootstrap then writes the distro root filesystem (e.g.
 * Omarchy's unencrypted Btrfs omarchy-root.img) to partition 2, expands
 * it to fill the VHDX, plants firstboot + App Sandbox GPU-PV components +
 * SSH key, switches the ESP to boot partition 2 directly, and reboots.
 */
#ifndef ARCH_VHDX_H
#define ARCH_VHDX_H

#include <windows.h>

int do_arch_to_vhdx(const wchar_t *iso_path,
                    const wchar_t *vhdx_path,
                    int size_gb);

#endif
