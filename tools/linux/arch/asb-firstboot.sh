#!/usr/bin/env bash
# App Sandbox first-boot provisioning for Arch / Omarchy guests.
set -uo pipefail
LOG_FILE=/var/log/appsandbox-firstboot.log
: > "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1
set -x

echo "================================================================"
echo "==== appsandbox-firstboot (Arch/Omarchy) starting $(date -u) ==="
echo "================================================================"

TGT_KVER=$(uname -r)
EXTRAS=/opt/appsandbox
echo "running kernel: $TGT_KVER"
uname -a

# --- STEP 1: Hostname ---
HN=omarchy
if [ -s /etc/appsandbox-hostname ]; then HN=$(tr -d '\r\n[:space:]' < /etc/appsandbox-hostname); fi
[ -n "$HN" ] || HN=omarchy
echo "$HN" > /etc/hostname
hostnamectl set-hostname "$HN" 2>/dev/null || true
if [ -f /etc/hosts ]; then
    sed -i "s/^127\.0\.1\.1.*/127.0.1.1\t$HN/" /etc/hosts || true
    grep -q '^127.0.1.1' /etc/hosts || printf '127.0.1.1\t%s\n' "$HN" >> /etc/hosts
fi
rm -f /etc/appsandbox-hostname

# --- STEP 2: Timezone ---
TZ=Etc/UTC
if [ -s /etc/appsandbox-timezone ]; then TZ=$(tr -d '\r\n[:space:]' < /etc/appsandbox-timezone); fi
[ -e "/usr/share/zoneinfo/$TZ" ] || TZ=Etc/UTC
ln -sf "/usr/share/zoneinfo/$TZ" /etc/localtime
rm -f /etc/appsandbox-timezone

# --- STEP 3: Locale + keyboard ---
LOC=en_US.UTF-8
if [ -s /etc/appsandbox-locale ]; then LOC=$(tr -d '\r\n[:space:]' < /etc/appsandbox-locale); fi
echo "LANG=$LOC" > /etc/locale.conf
if [ -f /etc/locale.gen ]; then
    sed -i "s/^#\(${LOC}[[:space:]]\)/\1/" /etc/locale.gen || true
    locale-gen 2>&1 | tail -10 || true
fi
KB=""
[ -s /etc/appsandbox-keyboard ] && KB=$(tr -d '\r\n[:space:]' < /etc/appsandbox-keyboard)
[ -n "$KB" ] && echo "KEYMAP=$KB" > /etc/vconsole.conf || true
rm -f /etc/appsandbox-locale /etc/appsandbox-keyboard /etc/appsandbox-keyboard-variant /etc/appsandbox-input-method

# --- STEP 4: User account (wheel group on Arch) ---
set +x
ASB_USER=""
ASB_HASH=""
[ -s /etc/appsandbox-admin-user ] && ASB_USER=$(tr -d '\r\n[:space:]' < /etc/appsandbox-admin-user)
[ -s /etc/appsandbox-admin-hash ] && ASB_HASH=$(tr -d '\r\n' < /etc/appsandbox-admin-hash)
[ -n "$ASB_USER" ] || ASB_USER=user
if ! id "$ASB_USER" >/dev/null 2>&1; then
    useradd -m -s /bin/bash -G wheel,video,render,audio,input "$ASB_USER" || true
fi
if [ -n "$ASB_HASH" ]; then
    usermod -p "$ASB_HASH" "$ASB_USER" || true
fi
rm -f /etc/appsandbox-admin-hash
unset ASB_HASH
set -x

# Allow wheel sudo
if [ -d /etc/sudoers.d ]; then
    echo "%wheel ALL=(ALL:ALL) ALL" > /etc/sudoers.d/10-wheel
    chmod 0440 /etc/sudoers.d/10-wheel
fi

# --- STEP 5: SSH + App Sandbox public key ---
if [ -f /etc/appsandbox-ssh-enabled ]; then
    echo "==== STEP 5: SSH server + authorized_keys ===="
    HOME_DIR=$(getent passwd "$ASB_USER" | cut -d: -f6)
    if [ -s /etc/appsandbox-ssh-pubkey ] && [ -n "$HOME_DIR" ]; then
        install -d -m 0700 -o "$ASB_USER" -g "$ASB_USER" "$HOME_DIR/.ssh"
        touch "$HOME_DIR/.ssh/authorized_keys"
        chown "$ASB_USER:$ASB_USER" "$HOME_DIR/.ssh/authorized_keys"
        chmod 0600 "$HOME_DIR/.ssh/authorized_keys"
        PUBKEY=$(tr -d '\r\n' < /etc/appsandbox-ssh-pubkey)
        grep -qxF "$PUBKEY" "$HOME_DIR/.ssh/authorized_keys" || echo "$PUBKEY" >> "$HOME_DIR/.ssh/authorized_keys"
        echo "OK: deployed authorized_keys for $ASB_USER"
    fi
    systemctl enable --now sshd.service 2>&1 || echo "WARN: sshd.service enable failed"
    command -v ufw >/dev/null 2>&1 && (ufw allow ssh 2>/dev/null || ufw allow 22/tcp 2>/dev/null || true)
    rm -f /etc/appsandbox-ssh-pubkey
fi

# --- STEP 6: Diagnostics & missing build header packages ---
echo "==== STEP 6: package & headers inventory ===="
ls -la /lib/modules/"$TGT_KVER"/build 2>&1 || true
pacman -Q mesa vulkan-dzn vulkan-icd-loader libdrm libxcb alsa-lib systemd directx-headers dkms hyprland sddm greetd ly uwsm 2>&1 || true
ls -la /usr/share/vulkan/icd.d/ 2>&1 || true
ls -la /usr/lib/dri/ 2>&1 | grep -E 'd3d12|swrast|kms' || true

# appsandbox-display needs DirectX-Headers (<wsl/winadapter.h> + <directx/d3d12.h>).
# Prefer host-staged offline headers in /opt/appsandbox/directx-headers/include.
if [ -f "$EXTRAS/directx-headers/include/wsl/winadapter.h" ]; then
    echo "OK: using offline DirectX-Headers from $EXTRAS/directx-headers/include"
elif ! pkg-config --exists DirectX-Headers 2>/dev/null; then
    echo "INFO: DirectX-Headers missing offline; checking pacman"
    if ip route 2>/dev/null | grep -q '^default'; then
        pacman -Sy --noconfirm --needed directx-headers 2>&1 | tail -25 || echo "WARN: pacman directx-headers failed"
    else
        echo "WARN: no default route; cannot install directx-headers online"
    fi
fi

# --- STEP 7: Build & install App Sandbox guest daemons ---
if [ -d "$EXTRAS/agent-src" ] && command -v gcc >/dev/null 2>&1 && command -v make >/dev/null 2>&1; then
    echo "==== STEP 7: build appsandbox guest daemons ===="
    cd "$EXTRAS/agent-src"
    if grep -q 'pkg-config --cflags libdrm DirectX-Headers' Makefile; then
        sed -i 's|\$(shell pkg-config --cflags libdrm DirectX-Headers)|$(shell pkg-config --cflags libdrm) $(if $(wildcard ../directx-headers/include/wsl/winadapter.h),-I../directx-headers/include -I../directx-headers/include/wsl/stubs,$(shell pkg-config --cflags DirectX-Headers 2>/dev/null))|' Makefile
        echo "OK: patched agent-src/Makefile for split libdrm + offline DirectX-Headers"
    fi
    if make -j"$(nproc)" 2>&1 | tail -60; then
        make install PREFIX=/usr/local SYSTEM_UNITS= USER_UNITS= 2>&1 | tail -15 || true
    else
        echo "WARN: agent build had errors (check header deps)"
    fi
    cd /
fi
ls -la /usr/local/bin/appsandbox-* 2>&1 || true

# --- STEP 8: Install systemd units + modules-load.d ---
for unit in appsandbox-agent.service appsandbox-audio.service \
            appsandbox-display.service appsandbox-input.service \
            asb-evict-simpledrm.service; do
    [ -f "$EXTRAS/systemd/$unit" ] && install -m 0644 "$EXTRAS/systemd/$unit" /etc/systemd/system/
done
for conf in "$EXTRAS"/systemd/modules-load.d-*.conf; do
    [ -f "$conf" ] || continue
    install -m 0644 "$conf" "/etc/modules-load.d/$(basename "$conf" | sed 's/^modules-load.d-//')"
done
[ -f "$EXTRAS/modprobe.d-asb_drm.conf" ] && install -m 0644 "$EXTRAS/modprobe.d-asb_drm.conf" /etc/modprobe.d/asb_drm.conf
echo dxgkrnl > /etc/modules-load.d/dxgkrnl.conf

# --- STEP 9: Build & install asb_drm.ko + dxgkrnl.ko ---
if [ -d "/lib/modules/$TGT_KVER/build" ]; then
    echo "==== STEP 9: build asb_drm + dxgkrnl for $TGT_KVER ===="
    for mod in asb_drm dxgkrnl; do
        SRC="$EXTRAS/$mod-src"
        [ -d "$SRC" ] || { echo "SKIP $mod: no $SRC"; continue; }
        if command -v dkms >/dev/null 2>&1; then
            ver=$(awk -F= '/^PACKAGE_VERSION=/{gsub(/"/,"",$2); print $2}' "$SRC/dkms.conf" 2>/dev/null)
            [ -z "$ver" ] && ver=1.0.0
            rm -rf "/usr/src/$mod-$ver"
            cp -r "$SRC" "/usr/src/$mod-$ver"
            dkms add -m "$mod" -v "$ver" 2>&1 | tail -5 || true
            dkms build -m "$mod" -v "$ver" -k "$TGT_KVER" 2>&1 | tail -15 || true
            dkms install -m "$mod" -v "$ver" -k "$TGT_KVER" 2>&1 | tail -5 || true
        else
            echo "INFO: dkms missing, building $mod directly"
            BUILD_DIR="/tmp/build-$mod"
            rm -rf "$BUILD_DIR" && cp -r "$SRC" "$BUILD_DIR"
            if make -C "/lib/modules/$TGT_KVER/build" M="$BUILD_DIR" modules 2>&1 | tail -20; then
                install -d "/lib/modules/$TGT_KVER/updates"
                install -m 0644 "$BUILD_DIR/$mod.ko" "/lib/modules/$TGT_KVER/updates/$mod.ko"
            fi
        fi
    done
    depmod -a "$TGT_KVER" || true
    modprobe asb_drm 2>&1 || echo "WARN: modprobe asb_drm failed"
    modprobe dxgkrnl 2>&1 || echo "WARN: modprobe dxgkrnl failed"
else
    echo "WARN: /lib/modules/$TGT_KVER/build missing — cannot build kernel modules offline"
fi

# --- STEP 10: wsl-deps + wsl-mesa (for Vulkan dzn ICD) + GPU helper ---
if [ -d "$EXTRAS/wsl-deps" ]; then
    echo /opt/appsandbox/wsl-deps > /etc/ld.so.conf.d/appsandbox-wsl-deps.conf
    ldconfig || true
fi
if [ -f "$EXTRAS/wsl-mesa.tar.zst" ]; then
    echo "==== Extracting wsl-mesa.tar.zst to /opt/wsl-mesa ===="
    tar --zstd -xf "$EXTRAS/wsl-mesa.tar.zst" -C / 2>&1 || echo "WARN: wsl-mesa extract failed"
fi

# Install libLLVM.so.21.1 + libedit.so.2 compat shim into /opt/wsl-mesa when
# the host staged libllvm21.deb and /opt/wsl-mesa needs libLLVM.so.21.1.
WSL_MESA_LIB=/opt/wsl-mesa/lib/x86_64-linux-gnu
WSL_MESA_READY=0
if [ -d "$WSL_MESA_LIB" ]; then
    if [ -f "$EXTRAS/wsl-mesa-compat/libllvm21.deb" ] && [ ! -e "$WSL_MESA_LIB/libLLVM.so.21.1" ] &&
       LD_LIBRARY_PATH="$WSL_MESA_LIB:/usr/lib/wsl/lib" ldd "$WSL_MESA_LIB"/libgallium-*.so 2>/dev/null | grep -q 'libLLVM\.so\.21\.1.*not found'; then
        echo "==== Installing libLLVM.so.21.1 compat runtime into $WSL_MESA_LIB ===="
        TMP_LLVM=/tmp/asb-llvm21
        rm -rf "$TMP_LLVM" && mkdir -p "$TMP_LLVM"
        if (cd "$TMP_LLVM" && ar x "$EXTRAS/wsl-mesa-compat/libllvm21.deb" && { tar -xf data.tar.* ./usr/lib/x86_64-linux-gnu/libLLVM.so.21.1 2>/dev/null || tar -xf data.tar.* usr/lib/x86_64-linux-gnu/libLLVM.so.21.1; }); then
            install -m 0755 "$TMP_LLVM/usr/lib/x86_64-linux-gnu/libLLVM.so.21.1" "$WSL_MESA_LIB/libLLVM.so.21.1"
            ln -sf libLLVM.so.21.1 "$WSL_MESA_LIB/libLLVM-21.so"
            if [ ! -e "$WSL_MESA_LIB/libedit.so.2" ] && [ -e /usr/lib/libedit.so.0 ]; then
                ln -sf /usr/lib/libedit.so.0 "$WSL_MESA_LIB/libedit.so.2"
            fi
        fi
        rm -rf "$TMP_LLVM"
    fi
    if [ -f "$WSL_MESA_LIB"/libgallium-*.so ] &&
       ! LD_LIBRARY_PATH="$WSL_MESA_LIB:/usr/lib/wsl/lib" ldd "$WSL_MESA_LIB"/libgallium-*.so 2>/dev/null | grep -q 'not found'; then
        WSL_MESA_READY=1
        echo "OK: /opt/wsl-mesa runtime dependencies resolved cleanly (GPU-shared Hyprland enabled)"
    else
        echo "WARN: /opt/wsl-mesa missing runtime deps; falling back to native Arch Mesa + llvmpipe compositor"
    fi
fi
[ -f "$EXTRAS/appsandbox-gpu" ] && install -m 0755 "$EXTRAS/appsandbox-gpu" /usr/local/bin/
ln -sf /usr/lib/wsl/lib/nvidia-smi /usr/local/bin/nvidia-smi || true

# Check Omarchy greetd / Hyprland session config for diagnostics & autologin.
echo "==== greetd & hyprland config ===="
ls -la /etc/greetd/ /usr/share/wayland-sessions/ 2>&1 || true
cat /etc/greetd/config.toml 2>&1 || true
if [ -d /etc/greetd ] && [ -f /etc/greetd/config.toml ]; then
    cat > /etc/greetd/config.toml <<EOF
[terminal]
vt = 1

[default_session]
command = "uwsm start hyprland-uwsm.desktop"
user = "$ASB_USER"

[initial_session]
command = "uwsm start hyprland-uwsm.desktop"
user = "$ASB_USER"
EOF
    systemctl enable -f greetd.service 2>&1 || echo "WARN: greetd.service enable failed"
    echo "OK: configured and enabled greetd autologin for $ASB_USER"
fi

# Export GPU-PV env for user session + apps. When /opt/wsl-mesa is ready,
# Hyprland itself scans out zero-copy D3D12 shared textures on asb_drm
# (unlocking Match Window Size, high refresh rate, and full GPU animations).
install -d /etc/environment.d
HYPR_DROPIN='/etc/systemd/user/wayland-wm@hyprland\x2duwsm.desktop.service.d'
mkdir -p "$HYPR_DROPIN"
if [ "$WSL_MESA_READY" -eq 1 ]; then
    cat > /etc/environment.d/50-appsandbox-gpu.conf <<'EOF'
LD_LIBRARY_PATH=/opt/wsl-mesa/lib/x86_64-linux-gnu:/usr/lib/wsl/lib
GALLIUM_DRIVER=d3d12
MESA_LOADER_DRIVER_OVERRIDE=d3d12
__GLX_VENDOR_LIBRARY_NAME=mesa
LIBVA_DRIVER_NAME=d3d12
LIBVA_DRIVERS_PATH=/opt/wsl-mesa/lib/x86_64-linux-gnu/dri
VK_DRIVER_FILES=/opt/wsl-mesa/share/vulkan/icd.d/dzn_icd.x86_64.json
EOF
    rm -f "$HYPR_DROPIN/no-gpu.conf"
    cat > "$HYPR_DROPIN/asb-gpu.conf" <<'EOF'
[Service]
Environment=LD_LIBRARY_PATH=/opt/wsl-mesa/lib/x86_64-linux-gnu:/usr/lib/wsl/lib
Environment=GALLIUM_DRIVER=d3d12
Environment=MESA_LOADER_DRIVER_OVERRIDE=d3d12
Environment=__GLX_VENDOR_LIBRARY_NAME=mesa
Environment=VK_DRIVER_FILES=/opt/wsl-mesa/share/vulkan/icd.d/dzn_icd.x86_64.json
EOF
else
    cat > /etc/environment.d/50-appsandbox-gpu.conf <<'EOF'
GALLIUM_DRIVER=d3d12
MESA_LOADER_DRIVER_OVERRIDE=d3d12
__GLX_VENDOR_LIBRARY_NAME=mesa
LIBVA_DRIVER_NAME=d3d12
LD_LIBRARY_PATH=/usr/lib/wsl/lib
EOF
    if [ -f /opt/wsl-mesa/share/vulkan/icd.d/dzn_icd.x86_64.json ]; then
        echo "VK_DRIVER_FILES=/opt/wsl-mesa/share/vulkan/icd.d/dzn_icd.x86_64.json" >> /etc/environment.d/50-appsandbox-gpu.conf
    elif [ -f /usr/local/share/vulkan/icd.d/dzn_icd.x86_64.json ]; then
        echo "VK_DRIVER_FILES=/usr/local/share/vulkan/icd.d/dzn_icd.x86_64.json" >> /etc/environment.d/50-appsandbox-gpu.conf
    elif [ -f /usr/share/vulkan/icd.d/dzn_icd.x86_64.json ]; then
        echo "VK_DRIVER_FILES=/usr/share/vulkan/icd.d/dzn_icd.x86_64.json" >> /etc/environment.d/50-appsandbox-gpu.conf
    fi
    rm -f "$HYPR_DROPIN/asb-gpu.conf"
    cat > "$HYPR_DROPIN/no-gpu.conf" <<'EOF'
[Service]
UnsetEnvironment=GALLIUM_DRIVER MESA_LOADER_DRIVER_OVERRIDE LIBVA_DRIVER_NAME VK_DRIVER_FILES
Environment=LIBGL_ALWAYS_SOFTWARE=1
Environment=GALLIUM_DRIVER=llvmpipe
EOF
fi

# --- STEP 11: Enable services + disable sleep ---
systemctl daemon-reload || true
for u in appsandbox-agent.service appsandbox-audio.service \
         appsandbox-display.service appsandbox-input.service \
         asb-evict-simpledrm.service; do
    [ -f "/etc/systemd/system/$u" ] && systemctl enable "$u" 2>&1 || true
done
systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target 2>&1 || true

# Enable tty1 autologin fallback for debugging + Hyprland launch check
mkdir -p /var/lib
touch /var/lib/appsandbox-firstboot.done
systemctl disable appsandbox-firstboot.service 2>&1 || true
sync

echo "==== Verification summary ===="
ls -la /dev/dxg /dev/uinput /dev/dri/ 2>&1 || true
lsmod | grep -E '^(asb_drm|dxgkrnl|snd_aloop)' || true
systemctl is-active sshd.service appsandbox-agent.service appsandbox-display.service appsandbox-input.service 2>&1 || true
echo "==== appsandbox-firstboot finished, rebooting ===="
systemctl reboot --force
