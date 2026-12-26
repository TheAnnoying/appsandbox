/* arch_vhdx.c - Arch / Omarchy ISO -> bootstrap Gen2 VHDX. */

#include "arch_vhdx.h"
#include "ubuntu_vhdx.h"
#include "ubuntu_media.h"
#include "iso_mount.h"
#include "iso_patch_log.h"

#include <windows.h>
#include <virtdisk.h>
#include <winioctl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#pragma comment(lib, "virtdisk.lib")

#define ARCH_ESP_BYTES (UBUNTU_ESP_MIB * 1024ULL * 1024ULL)

static const GUID VHDX_VENDOR_MS_ARCH = {
    0xec984aec, 0xa0f9, 0x47e9,
    { 0x90, 0x1f, 0x71, 0x41, 0x5a, 0x66, 0x34, 0x5b }
};

static BOOL arch_mkdir_p(const wchar_t *path)
{
    wchar_t buf[MAX_PATH];
    if (wcslen(path) >= MAX_PATH) return FALSE;
    wcscpy_s(buf, MAX_PATH, path);
    for (wchar_t *p = buf + 3; *p; p++) {
        if (*p == L'\\') {
            *p = L'\0';
            if (buf[0]) CreateDirectoryW(buf, NULL);
            *p = L'\\';
        }
    }
    return CreateDirectoryW(buf, NULL) || GetLastError() == ERROR_ALREADY_EXISTS;
}

static BOOL arch_write_ascii(const wchar_t *path, const char *text)
{
    HANDLE h = CreateFileW(path, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS,
                           FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        log_err(L"CreateFileW failed (%lu): %s", GetLastError(), path);
        return FALSE;
    }
    DWORD len = (DWORD)strlen(text), written = 0;
    BOOL ok = WriteFile(h, text, len, &written, NULL) && written == len;
    CloseHandle(h);
    return ok;
}

static BOOL arch_extract_search_uuid(const wchar_t *iso_root, char *out, size_t cap)
{
    wchar_t cfg_path[MAX_PATH];
    out[0] = '\0';
    swprintf_s(cfg_path, MAX_PATH, L"%s\\boot\\grub\\grub.cfg", iso_root);
    FILE *f = NULL;
    if (_wfopen_s(&f, cfg_path, L"rb") != 0 || !f) return FALSE;
    char line[2048];
    BOOL found = FALSE;
    while (fgets(line, sizeof(line), f)) {
        const char *p = strstr(line, "archisosearchuuid=");
        if (!p) continue;
        p += 18;
        size_t n = strcspn(p, " \t\r\n\"'");
        if (n > 0 && n < cap) {
            memcpy(out, p, n);
            out[n] = '\0';
            found = TRUE;
            break;
        }
    }
    fclose(f);
    return found;
}

static BOOL arch_find_boot_pair(const wchar_t *iso_root,
                                wchar_t *kernel_name, size_t kcap,
                                wchar_t *initrd_name, size_t icap)
{
    static const struct { const wchar_t *k; const wchar_t *i; } candidates[] = {
        { L"vmlinuz-linux-omarchy", L"initramfs-linux-omarchy.img" },
        { L"vmlinuz-linux-cachyos", L"initramfs-linux-cachyos.img" },
        { L"vmlinuz-linux",         L"initramfs-linux.img" },
    };
    for (size_t idx = 0; idx < ARRAYSIZE(candidates); idx++) {
        wchar_t kp[MAX_PATH], ip[MAX_PATH];
        swprintf_s(kp, MAX_PATH, L"%s\\arch\\boot\\x86_64\\%s", iso_root, candidates[idx].k);
        swprintf_s(ip, MAX_PATH, L"%s\\arch\\boot\\x86_64\\%s", iso_root, candidates[idx].i);
        if (GetFileAttributesW(kp) != INVALID_FILE_ATTRIBUTES &&
            GetFileAttributesW(ip) != INVALID_FILE_ATTRIBUTES) {
            wcscpy_s(kernel_name, kcap, candidates[idx].k);
            wcscpy_s(initrd_name, icap, candidates[idx].i);
            return TRUE;
        }
    }
    return FALSE;
}

int do_arch_to_vhdx(const wchar_t *iso_path_arg,
                    const wchar_t *vhdx_path_arg,
                    int size_gb)
{
    int exit_code = 1;
    wchar_t iso_path[MAX_PATH], vhdx_path[MAX_PATH], iso_root[MAX_PATH];
    wchar_t esp_mount[MAX_PATH] = { 0 };
    wchar_t phys_path[MAX_PATH];
    wchar_t kernel_name[128], initrd_name[128];
    char search_uuid[128] = { 0 };
    HANDLE iso_handle = INVALID_HANDLE_VALUE;
    HANDLE vhdx_handle = INVALID_HANDLE_VALUE;
    HANDLE disk_handle = INVALID_HANDLE_VALUE;
    BOOL vhdx_created = FALSE;
    DWORD disk_number = 0, result;

    if (size_gb < 16) size_gb = 16;
    uint64_t total_bytes = (uint64_t)size_gb * 1024ULL * 1024ULL * 1024ULL;

    DWORD plen = GetFullPathNameW(iso_path_arg, MAX_PATH, iso_path, NULL);
    if (!plen || plen >= MAX_PATH || GetFileAttributesW(iso_path) == INVALID_FILE_ATTRIBUTES) {
        log_err(L"ISO not found: %s", iso_path_arg);
        return 1;
    }
    plen = GetFullPathNameW(vhdx_path_arg, MAX_PATH, vhdx_path, NULL);
    if (!plen || plen >= MAX_PATH || _wcsicmp(iso_path, vhdx_path) == 0) {
        log_err(L"Invalid output VHDX path: %s", vhdx_path_arg);
        return 1;
    }

    log_progress(5, L"Inspecting Arch/Omarchy ISO");
    iso_handle = iso_mount(iso_path, iso_root);
    if (iso_handle == INVALID_HANDLE_VALUE) goto cleanup;

    {
        wchar_t efi_src[MAX_PATH], omarchy_sfs[MAX_PATH], airootfs_sfs[MAX_PATH];
        swprintf_s(efi_src, MAX_PATH, L"%s\\EFI\\BOOT\\BOOTx64.EFI", iso_root);
        swprintf_s(omarchy_sfs, MAX_PATH, L"%s\\arch\\x86_64\\omarchy-root.sfs", iso_root);
        swprintf_s(airootfs_sfs, MAX_PATH, L"%s\\arch\\x86_64\\airootfs.sfs", iso_root);

        if (GetFileAttributesW(efi_src) == INVALID_FILE_ATTRIBUTES) {
            log_err(L"Missing EFI\\BOOT\\BOOTx64.EFI in ISO");
            goto cleanup;
        }
        if (GetFileAttributesW(omarchy_sfs) == INVALID_FILE_ATTRIBUTES &&
            GetFileAttributesW(airootfs_sfs) == INVALID_FILE_ATTRIBUTES) {
            log_err(L"ISO is missing arch\\x86_64\\omarchy-root.sfs or airootfs.sfs");
            goto cleanup;
        }
        if (!arch_find_boot_pair(iso_root, kernel_name, ARRAYSIZE(kernel_name),
                                 initrd_name, ARRAYSIZE(initrd_name))) {
            log_err(L"Could not find Arch/Omarchy x86_64 kernel and initramfs in ISO");
            goto cleanup;
        }
        if (!arch_extract_search_uuid(iso_root, search_uuid, sizeof(search_uuid))) {
            log_err(L"Could not find archisosearchuuid in ISO boot\\grub\\grub.cfg");
            goto cleanup;
        }
        log_msg(L"Arch/Omarchy media: kernel=%s uuid=%hs", kernel_name, search_uuid);
    }

    if (!DeleteFileW(vhdx_path) && GetLastError() != ERROR_FILE_NOT_FOUND) {
        log_err(L"Could not replace output VHDX: %s", vhdx_path);
        goto cleanup;
    }

    log_msg(L"Creating %d GiB dynamic VHDX...", size_gb);
    log_progress(15, L"Creating VHDX");
    {
        VIRTUAL_STORAGE_TYPE st = { VIRTUAL_STORAGE_TYPE_DEVICE_VHDX, VHDX_VENDOR_MS_ARCH };
        CREATE_VIRTUAL_DISK_PARAMETERS params;
        ZeroMemory(&params, sizeof(params));
        params.Version = CREATE_VIRTUAL_DISK_VERSION_2;
        params.Version2.MaximumSize = total_bytes;
        params.Version2.BlockSizeInBytes = 1024 * 1024;
        params.Version2.SectorSizeInBytes = 512;
        params.Version2.PhysicalSectorSizeInBytes = 4096;
        result = CreateVirtualDisk(&st, vhdx_path, VIRTUAL_DISK_ACCESS_NONE, NULL,
                                   CREATE_VIRTUAL_DISK_FLAG_NONE, 0, &params, NULL, &vhdx_handle);
        if (result != ERROR_SUCCESS) {
            log_err(L"CreateVirtualDisk failed (%lu)", result);
            goto cleanup;
        }
        vhdx_created = TRUE;
    }
    {
        ATTACH_VIRTUAL_DISK_PARAMETERS ap;
        ZeroMemory(&ap, sizeof(ap));
        ap.Version = ATTACH_VIRTUAL_DISK_VERSION_1;
        result = AttachVirtualDisk(vhdx_handle, NULL,
                                   ATTACH_VIRTUAL_DISK_FLAG_NO_DRIVE_LETTER |
                                   ATTACH_VIRTUAL_DISK_FLAG_BYPASS_DEFAULT_ENCRYPTION_POLICY,
                                   0, &ap, NULL);
        if (result != ERROR_SUCCESS) {
            log_err(L"AttachVirtualDisk(VHDX) failed (%lu)", result);
            goto cleanup;
        }
    }
    {
        DWORD path_bytes = sizeof(phys_path);
        result = GetVirtualDiskPhysicalPath(vhdx_handle, &path_bytes, phys_path);
        if (result != ERROR_SUCCESS) {
            log_err(L"GetVirtualDiskPhysicalPath failed (%lu)", result);
            goto cleanup;
        }
        disk_number = get_disk_number_from_path(phys_path);
    }

    disk_handle = CreateFileW(phys_path, GENERIC_READ | GENERIC_WRITE,
                              FILE_SHARE_READ | FILE_SHARE_WRITE,
                              NULL, OPEN_EXISTING,
                              FILE_FLAG_NO_BUFFERING | FILE_FLAG_WRITE_THROUGH, NULL);
    if (disk_handle == INVALID_HANDLE_VALUE) {
        log_err(L"Open physical disk failed: %lu", GetLastError());
        goto cleanup;
    }

    log_progress(30, L"Partitioning");
    linux_gpt_layout_t layout = { 0 };
    if (!apply_linux_gpt_layout(disk_handle, total_bytes, ARCH_ESP_BYTES, &layout))
        goto cleanup;

    {
        DWORD bytes;
        DeviceIoControl(disk_handle, IOCTL_DISK_UPDATE_PROPERTIES,
                        NULL, 0, NULL, 0, &bytes, NULL);
    }
    CloseHandle(disk_handle);
    disk_handle = INVALID_HANDLE_VALUE;
    Sleep(1500);

    log_progress(50, L"Formatting ESP");
    {
        wchar_t esp_vol[MAX_PATH];
        if (!u_find_partition_volume(disk_number, layout.esp_offset, esp_vol, MAX_PATH)) {
            log_err(L"Could not find ESP volume");
            goto cleanup;
        }
        if (!mount_temp_volume(esp_vol, esp_mount)) {
            log_err(L"mount ESP failed: %lu", GetLastError());
            goto cleanup;
        }
    }
    if (!format_volume(esp_mount, L"FAT32", L"ESP")) {
        log_err(L"format ESP failed");
        goto cleanup;
    }

    log_progress(70, L"Installing bootstrap loader");
    {
        wchar_t efi_dir[MAX_PATH], grub_dir[MAX_PATH], boot_dir[MAX_PATH];
        wchar_t src[MAX_PATH], dst[MAX_PATH];
        swprintf_s(efi_dir, MAX_PATH, L"%sEFI\\BOOT", esp_mount);
        swprintf_s(grub_dir, MAX_PATH, L"%sboot\\grub", esp_mount);
        swprintf_s(boot_dir, MAX_PATH, L"%sasb-boot", esp_mount);
        if (!arch_mkdir_p(efi_dir) || !arch_mkdir_p(grub_dir) || !arch_mkdir_p(boot_dir)) {
            log_err(L"Failed creating ESP directories");
            goto cleanup;
        }

        swprintf_s(src, MAX_PATH, L"%s\\EFI\\BOOT\\BOOTx64.EFI", iso_root);
        swprintf_s(dst, MAX_PATH, L"%s\\BOOTx64.EFI", efi_dir);
        if (!CopyFileW(src, dst, FALSE)) {
            log_err(L"Copy BOOTx64.EFI failed (%lu)", GetLastError());
            goto cleanup;
        }

        swprintf_s(src, MAX_PATH, L"%s\\arch\\boot\\x86_64\\%s", iso_root, kernel_name);
        swprintf_s(dst, MAX_PATH, L"%s\\%s", boot_dir, kernel_name);
        if (!CopyFileW(src, dst, FALSE)) {
            log_err(L"Copy kernel failed (%lu)", GetLastError());
            goto cleanup;
        }

        swprintf_s(src, MAX_PATH, L"%s\\arch\\boot\\x86_64\\%s", iso_root, initrd_name);
        swprintf_s(dst, MAX_PATH, L"%s\\%s", boot_dir, initrd_name);
        if (!CopyFileW(src, dst, FALSE)) {
            log_err(L"Copy initramfs failed (%lu)", GetLastError());
            goto cleanup;
        }

        /* BOOTx64.EFI's embedded config searches for /boot/<archisosearchuuid>.uuid
           (hinted at its own ESP first). Placing that marker on our ESP guarantees
           GRUB loads OUR serial-enabled bootstrap grub.cfg instead of falling back
           to the ISO's quiet grub.cfg. archiso initramfs still finds the ISO by
           its ISO9660 filesystem UUID (archisosearchuuid=...). */
        {
            wchar_t uuid_w[128], uuid_marker[MAX_PATH];
            MultiByteToWideChar(CP_UTF8, 0, search_uuid, -1, uuid_w, ARRAYSIZE(uuid_w));
            swprintf_s(uuid_marker, MAX_PATH, L"%sboot\\%s.uuid", esp_mount, uuid_w);
            if (!arch_write_ascii(uuid_marker, search_uuid)) goto cleanup;
        }

        char grub_cfg[2048];
        int n = snprintf(grub_cfg, sizeof(grub_cfg),
            "insmod part_gpt\n"
            "insmod fat\n"
            "insmod serial\n"
            "serial --unit=0 --speed=115200\n"
            "terminal_input serial console\n"
            "terminal_output serial console\n"
            "set default=0\n"
            "set timeout=0\n"
            "menuentry \"AppSandbox Bootstrap\" {\n"
            "    search --no-floppy --set=root --file /asb-boot/%ls\n"
            "    linux /asb-boot/%ls archisobasedir=arch archisosearchuuid=%s copytoram=n "
            "initramfs_options=size=90%% console=tty0 console=ttyS0,115200 "
            "disablehooks=plymouth plymouth.enable=0 systemd.unit=multi-user.target "
            "cloud-init=enabled initramfs_async=0 "
            "systemd.mask=systemd-networkd-wait-online.service "
            "systemd.mask=systemd-time-wait-sync.service "
            "systemd.mask=omarchy-cache-warm.service "
            "systemd.mask=omarchy-luks-calibrate.service "
            "systemd.mask=omarchy-mirror-verify.service "
            "systemd.mask=omarchy-root-image-verify.service "
            "systemd.mask=omarchy-greeter-ready.service "
            "systemd.mask=serial-getty@ttyS0.service\n"
            "    initrd /asb-boot/%ls\n"
            "}\n",
            kernel_name, kernel_name, search_uuid, initrd_name);
        if (n < 0 || (size_t)n >= sizeof(grub_cfg)) goto cleanup;

        swprintf_s(dst, MAX_PATH, L"%s\\grub.cfg", grub_dir);
        if (!arch_write_ascii(dst, grub_cfg)) goto cleanup;
        swprintf_s(dst, MAX_PATH, L"%s\\grub.cfg", efi_dir);
        if (!arch_write_ascii(dst, grub_cfg)) goto cleanup;
    }

    log_progress(99, L"Done");
    log_done(vhdx_path);
    exit_code = 0;

cleanup:
    unmount_temp_volume(esp_mount);
    if (disk_handle != INVALID_HANDLE_VALUE) CloseHandle(disk_handle);
    if (vhdx_handle != INVALID_HANDLE_VALUE) {
        DetachVirtualDisk(vhdx_handle, DETACH_VIRTUAL_DISK_FLAG_NONE, 0);
        CloseHandle(vhdx_handle);
    }
    if (iso_handle != INVALID_HANDLE_VALUE) iso_unmount(iso_handle, iso_root);
    if (exit_code != 0 && vhdx_created) DeleteFileW(vhdx_path);
    return exit_code;
}
