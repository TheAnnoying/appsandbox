/* ubuntu_vhdx.h - direct Ubuntu ISO -> bootable VHDX (no subiquity).
 *
 * Reads an Ubuntu desktop ISO, extracts casper/minimal.squashfs into a
 * fresh ext4 partition, installs signed shim+grub from the ISO's .debs,
 * plants a one-shot first-boot systemd unit that runs grub-install +
 * update-grub on first boot to byte-converge with vanilla Ubuntu.
 *
 * Output protocol: same STATUS:/PROGRESS:/ERROR:/DONE: stdout/stderr
 * lines as the rest of iso-patch.
 */
#ifndef UBUNTU_VHDX_H
#define UBUNTU_VHDX_H

#include <windows.h>
#include <stdint.h>

typedef struct {
    uint64_t esp_offset;       /* bytes */
    uint64_t esp_length;       /* bytes */
    uint64_t root_offset;      /* bytes */
    uint64_t root_length;      /* bytes */
} linux_gpt_layout_t;

BOOL u_find_partition_volume(DWORD disk_number, uint64_t partition_offset,
                             wchar_t *out_vol, size_t out_cap);
BOOL apply_linux_gpt_layout(HANDLE disk_handle,
                            uint64_t total_bytes,
                            uint64_t esp_size_bytes,
                            linux_gpt_layout_t *out_layout);

/* iso_path        : path to ubuntu-XX.XX-desktop-<arch>.iso (amd64 or arm64)
 * vhdx_path       : output VHDX (overwritten if exists)
 * size_gb         : virtual disk size in GiB (>= 16)
 * manifest_path   : NULL or tab-separated <src>\t<rootfs-dest> to inject
 *                   files into the rootfs (analog of --stage for Windows)
 *
 * Returns 0 on success. */
int do_ubuntu_to_vhdx(const wchar_t *iso_path,
                      const wchar_t *vhdx_path,
                      int size_gb,
                      const wchar_t *manifest_path, const wchar_t *extras);

int prefetch_ubuntu_iso_build_deps(const wchar_t *iso_path,
                                  const wchar_t *out_dir, const wchar_t *mirror);

#endif
