#!/usr/bin/env bash
set -euo pipefail

PREFIX="${AFFINITY_PHOTO2_PREFIX:-$HOME/.AffinityPhoto2}"
WINE_USER="${USER:-$(id -un)}"
WINE_BIN="$PREFIX/ElementalWarriorWine/bin"
APP_EXE="$PREFIX/drive_c/Program Files/Affinity/Photo 2/Photo.exe"
APP_DIR="$(dirname "$APP_EXE")"
APP_APPDATA="$PREFIX/drive_c/users/${WINE_USER}/AppData/Roaming/Affinity/Photo/2.0"
WIN_XML="$APP_APPDATA/Settings/Window.xml"
CACHE_ROOT="${XDG_CACHE_HOME:-$HOME/.cache}/affinity-photo-2"

try_nocow() {
    if command -v chattr >/dev/null 2>&1; then
        chattr +C "$@" 2>/dev/null || true
    fi
}

detect_x_display() {
    if [ -n "${DISPLAY:-}" ]; then
        printf '%s\n' "$DISPLAY"
        return 0
    fi
    local sock
    for sock in /tmp/.X11-unix/X*; do
        if [ -S "$sock" ]; then
            printf ':%s\n' "${sock##*/X}"
            return 0
        fi
    done
    printf '%s\n' ":0"
}

unix_to_win_path() {
    local raw="$1"
    case "$raw" in
        [A-Za-z]:\\*|[A-Za-z]:/*|\\\\*|affinity-photo2-auth:*|affinity-photo2-dropbox-auth:*|affinity:*)
            printf '%s\n' "$raw"
            return 0
            ;;
    esac
    local abs=""
    if command -v realpath >/dev/null 2>&1; then
        abs="$(realpath -s -m "$raw" 2>/dev/null || realpath -m "$raw" 2>/dev/null || true)"
    fi
    if [ -z "$abs" ]; then
        case "$raw" in
            /*) abs="$raw" ;;
            *) abs="$PWD/$raw" ;;
        esac
    fi
    local drive_c="$PREFIX/drive_c"
    if command -v realpath >/dev/null 2>&1; then
        drive_c="$(realpath -s -m "$drive_c" 2>/dev/null || printf '%s' "$drive_c")"
    fi
    if [[ "$abs" == "$drive_c"/* ]]; then
        local rel="${abs#"$drive_c"/}"
        printf 'C:\\%s\n' "${rel//\//\\}"
    else
        printf 'Z:%s\n' "${abs//\//\\}"
    fi
}

# Raise soft open-file limit when a distro defaults to 1024 so Wine and heavy projects do not hit EMFILE.
if cur_nofile="$(ulimit -Sn 2>/dev/null || true)" && [[ "$cur_nofile" =~ ^[0-9]+$ ]] && [ "$cur_nofile" -lt 65536 ]; then
    hard_nofile="$(ulimit -Hn 2>/dev/null || echo 65536)"
    if [[ "$hard_nofile" =~ ^[0-9]+$ ]]; then
        target_nofile="$hard_nofile"
        [ "$target_nofile" -gt 524288 ] && target_nofile=524288
        ulimit -Sn "$target_nofile" 2>/dev/null || true
    else
        ulimit -Sn 524288 2>/dev/null || true
    fi
fi

export WINEPREFIX="$PREFIX"
export WINE="$WINE_BIN/wine"
export WINELOADER="$WINE_BIN/wine"
export WINESERVER="$WINE_BIN/wineserver"
export PATH="$WINE_BIN:$PATH"
export WINEBOOT_HIDE_DIALOG=1
export DISPLAY
DISPLAY="$(detect_x_display)"

# Force en_US.UTF-8 locale to prevent known Affinity locale startup crashes
export LANG="en_US.UTF-8"
export LC_ALL="en_US.UTF-8"

# Silence all Wine debug channels by default for faster startup and lower CPU overhead.
# Set AFFINITY_DEBUG=1 (or pass custom WINEDEBUG) to enable Wine error diagnostics.
if [ -z "${WINEDEBUG:-}" ]; then
    if [ "${AFFINITY_DEBUG:-0}" = "1" ]; then
        export WINEDEBUG="err+all,fixme-all,warn-all"
    else
        export WINEDEBUG="-all"
    fi
fi

# Explicit DLL overrides:
# - vkd3d-proton for Direct3D 12 (d3d12, d3d12core)
# - Selective DXVK for Direct3D 11 and DXGI canvas swapchain (d3d11, dxgi, d3d10core)
#   when installed and AFFINITY_DXVK != 0, unlocking tear-free low-latency presentation
# - Always keep ElementalWarrior Wine builtin d3d9 (patch 0054 prevents black WPF popup menus)
# - Always keep builtin crypt32 (native crypt32 breaks HTTPS TLS Affinity ID login)
# - Disable winemenubuilder.exe so cold boots do not spawn desktop-entry rebuild daemons
# - Disable OpenCL compute by default because Wine OpenCL synchronization causes
#   live-preview stalls in tools like Mesh Warp (set AFFINITY_OPENCL=1 to re-enable,
#   or AFFINITY_DXVK=0 to revert Direct3D 11 to wined3d Vulkan).
USE_SELECTIVE_DXVK=0
if [ "${AFFINITY_DXVK:-1}" != "0" ] && [ -f "$APP_DIR/d3d11.dll" ] && [ -f "$APP_DIR/dxgi.dll" ]; then
    USE_SELECTIVE_DXVK=1
fi
if [ -z "${WINEDLLOVERRIDES:-}" ]; then
    if [ "$USE_SELECTIVE_DXVK" = "1" ]; then
        D3D11_OVR="d3d11=n,b;dxgi=n,b;d3d10core=n,b;d3d9=b"
    else
        D3D11_OVR="d3d11=b;dxgi=b;d3d10core=b;d3d9=b"
    fi
    if [ "${AFFINITY_OPENCL:-0}" = "1" ]; then
        export WINEDLLOVERRIDES="d3d12=n,b;d3d12core=n,b;${D3D11_OVR};crypt32=b;winemenubuilder.exe=d"
    else
        export WINEDLLOVERRIDES="d3d12=n,b;d3d12core=n,b;${D3D11_OVR};crypt32=b;opencl=d;winemenubuilder.exe=d"
    fi
fi

# Detect GPU vendor(s) so NVIDIA, AMD (RADV), Intel (ANV), and hybrid PRIME laptops
# each get clean driver settings without breaking other hardware.
# Set AFFINITY_GPU=nvidia|amd|intel|mesa to override automatic selection.
HAS_NVIDIA=0
HAS_AMD=0
HAS_INTEL=0
DRM_SYSFS="${AFFINITY_DRM_SYSFS:-/sys/class/drm}"
NVIDIA_DEV="${AFFINITY_NVIDIA_DEV:-/dev/nvidia0}"

for vendor_file in "$DRM_SYSFS"/card[0-9]*/device/vendor; do
    [ -r "$vendor_file" ] || continue
    vendor_id="$(tr '[:upper:]' '[:lower:]' < "$vendor_file" 2>/dev/null || true)"
    case "$vendor_id" in
        0x10de) HAS_NVIDIA=1 ;;
        0x1002) HAS_AMD=1 ;;
        0x8086) HAS_INTEL=1 ;;
    esac
done
if [ -e "$NVIDIA_DEV" ]; then
    HAS_NVIDIA=1
fi

IS_HYBRID_PRIME=0
if [ "$HAS_NVIDIA" = "1" ] && { [ "$HAS_AMD" = "1" ] || [ "$HAS_INTEL" = "1" ]; }; then
    IS_HYBRID_PRIME=1
fi

GPU_MODE="${AFFINITY_GPU:-auto}"
if [ "$GPU_MODE" = "auto" ]; then
    if [ "$HAS_NVIDIA" = "1" ]; then
        GPU_MODE="nvidia"
    elif [ "$HAS_AMD" = "1" ]; then
        GPU_MODE="amd"
    elif [ "$HAS_INTEL" = "1" ]; then
        GPU_MODE="intel"
    else
        GPU_MODE="other"
    fi
fi

NV_SHADER_CACHE="$CACHE_ROOT/nv-shaders"
NV_COMPUTE_CACHE="$CACHE_ROOT/nv-compute"
MESA_SHADER_CACHE="$CACHE_ROOT/mesa-shaders"
VKD3D_SHADER_CACHE="$CACHE_ROOT/vkd3d"

case "$GPU_MODE" in
    nvidia)
        if [ "$HAS_NVIDIA" = "1" ]; then
            if [ -z "${VK_DRIVER_FILES:-}" ] && [ -z "${VK_ICD_FILENAMES:-}" ]; then
                for icd in \
                    /usr/share/vulkan/icd.d/nvidia_icd.json \
                    /usr/share/vulkan/icd.d/nvidia_icd.x86_64.json \
                    /etc/vulkan/icd.d/nvidia_icd.json; do
                    if [ -f "$icd" ]; then
                        export VK_DRIVER_FILES="$icd"
                        export VK_ICD_FILENAMES="$icd"
                        break
                    fi
                done
            fi
            export __GLX_VENDOR_LIBRARY_NAME="${__GLX_VENDOR_LIBRARY_NAME:-nvidia}"
            if [ "$IS_HYBRID_PRIME" = "1" ]; then
                export __NV_PRIME_RENDER_OFFLOAD="${__NV_PRIME_RENDER_OFFLOAD:-1}"
                export __NV_PRIME_RENDER_OFFLOAD_PROVIDER="${__NV_PRIME_RENDER_OFFLOAD_PROVIDER:-NVIDIA-G0}"
            fi
            if [ -z "${__EGL_VENDOR_LIBRARY_FILENAMES:-}" ]; then
                for egl in \
                    /usr/share/glvnd/egl_vendor.d/10_nvidia.json \
                    /etc/glvnd/egl_vendor.d/10_nvidia.json; do
                    if [ -f "$egl" ]; then
                        export __EGL_VENDOR_LIBRARY_FILENAMES="$egl"
                        break
                    fi
                done
            fi
            mkdir -p "$NV_SHADER_CACHE" "$NV_COMPUTE_CACHE"
            try_nocow "$NV_SHADER_CACHE" "$NV_COMPUTE_CACHE"
            export __GL_SHADER_DISK_CACHE="${__GL_SHADER_DISK_CACHE:-1}"
            export __GL_SHADER_DISK_CACHE_SKIP_CLEANUP="${__GL_SHADER_DISK_CACHE_SKIP_CLEANUP:-1}"
            export __GL_SHADER_DISK_CACHE_SIZE="${__GL_SHADER_DISK_CACHE_SIZE:-1073741824}"
            export __GL_SHADER_DISK_CACHE_PATH="${__GL_SHADER_DISK_CACHE_PATH:-$NV_SHADER_CACHE}"
            export CUDA_CACHE_MAXSIZE="${CUDA_CACHE_MAXSIZE:-2147483648}"
            export CUDA_CACHE_PATH="${CUDA_CACHE_PATH:-$NV_COMPUTE_CACHE}"
        fi
        ;;
    amd|intel|mesa)
        if [ "${__GLX_VENDOR_LIBRARY_NAME:-}" = "nvidia" ]; then
            unset __GLX_VENDOR_LIBRARY_NAME
        fi
        unset __NV_PRIME_RENDER_OFFLOAD __NV_PRIME_RENDER_OFFLOAD_PROVIDER
        case "${__EGL_VENDOR_LIBRARY_FILENAMES:-}" in
            *nvidia*) unset __EGL_VENDOR_LIBRARY_FILENAMES ;;
        esac
        if [ "$IS_HYBRID_PRIME" = "1" ] && [ -z "${VK_DRIVER_FILES:-}" ] && [ -z "${VK_ICD_FILENAMES:-}" ]; then
            if [ "$GPU_MODE" = "amd" ]; then
                for icd in \
                    /usr/share/vulkan/icd.d/radeon_icd.x86_64.json \
                    /usr/share/vulkan/icd.d/radeon_icd.json; do
                    if [ -f "$icd" ]; then
                        export VK_DRIVER_FILES="$icd"
                        export VK_ICD_FILENAMES="$icd"
                        break
                    fi
                done
            elif [ "$GPU_MODE" = "intel" ]; then
                for icd in \
                    /usr/share/vulkan/icd.d/intel_icd.x86_64.json \
                    /usr/share/vulkan/icd.d/intel_icd.json \
                    /usr/share/vulkan/icd.d/intel_hasvk_icd.x86_64.json \
                    /usr/share/vulkan/icd.d/intel_hasvk_icd.json; do
                    if [ -f "$icd" ]; then
                        export VK_DRIVER_FILES="$icd"
                        export VK_ICD_FILENAMES="$icd"
                        break
                    fi
                done
            fi
        fi
        mkdir -p "$MESA_SHADER_CACHE"
        try_nocow "$MESA_SHADER_CACHE"
        export MESA_SHADER_CACHE_DIR="${MESA_SHADER_CACHE_DIR:-$MESA_SHADER_CACHE}"
        export MESA_SHADER_CACHE_MAX_SIZE="${MESA_SHADER_CACHE_MAX_SIZE:-1G}"
        ;;
esac

# Leave DXVK_CONFIG unset (d3d9.deferSurfaceCreation=True causes blank dialogs)
unset DXVK_CONFIG
export DXVK_ASYNC=0
export DXVK_LOG_LEVEL=none

if [ "$USE_SELECTIVE_DXVK" = "1" ]; then
    DXVK_STATE_CACHE="$CACHE_ROOT/dxvk"
    DXVK_CONF="$CACHE_ROOT/dxvk.conf"
    mkdir -p "$DXVK_STATE_CACHE"
    try_nocow "$DXVK_STATE_CACHE"
    if [ ! -f "$DXVK_CONF" ]; then
        cat > "$DXVK_CONF" <<'DXVKEOF'
dxgi.syncInterval = 0
dxgi.tearFree = True
dxgi.maxFrameLatency = 1
DXVKEOF
    fi
    export DXVK_STATE_CACHE_PATH="${DXVK_STATE_CACHE_PATH:-$DXVK_STATE_CACHE}"
    export DXVK_CONFIG_FILE="${DXVK_CONFIG_FILE:-$DXVK_CONF}"
fi

# vkd3d-proton D3D12 runtime settings and dedicated persistent shader cache
mkdir -p "$VKD3D_SHADER_CACHE"
try_nocow "$VKD3D_SHADER_CACHE"
export VKD3D_SHADER_CACHE_PATH="${VKD3D_SHADER_CACHE_PATH:-$VKD3D_SHADER_CACHE}"
export VKD3D_DEBUG="${VKD3D_DEBUG:-none}"
export VKD3D_FEATURE_LEVEL="${VKD3D_FEATURE_LEVEL:-12_1}"
export VKD3D_SHADER_DEBUG="${VKD3D_SHADER_DEBUG:-none}"
export VKD3D_SHADER_MODEL="${VKD3D_SHADER_MODEL:-6_5}"
if [ "${XDG_SESSION_TYPE:-wayland}" = "wayland" ]; then
    export VKD3D_DISABLE_EXTENSIONS="${VKD3D_DISABLE_EXTENSIONS:-VK_KHR_present_id,VK_KHR_present_wait}"
    if [ "$GPU_MODE" = "nvidia" ] && [ "$HAS_NVIDIA" = "1" ]; then
        export VKD3D_CONFIG="${VKD3D_CONFIG:-swapchain_legacy}"
    fi
else
    export VKD3D_DISABLE_EXTENSIONS="${VKD3D_DISABLE_EXTENSIONS:-VK_KHR_present_id}"
fi

resolve_target_dpi() {
    local req="${AFFINITY_DPI:-}"
    [ -n "$req" ] || return 0
    if [ "$req" = "auto" ]; then
        local scale=""
        if [ -n "${QT_SCALE_FACTOR:-}" ]; then
            scale="$QT_SCALE_FACTOR"
        elif [ -n "${GDK_SCALE:-}" ]; then
            scale="$GDK_SCALE"
        elif command -v xrdb >/dev/null 2>&1; then
            local xdpi
            xdpi="$(DISPLAY="$DISPLAY" xrdb -query 2>/dev/null | awk '/^Xft\.dpi:/{print int($2); exit}' || true)"
            if [ -n "$xdpi" ] && [ "$xdpi" -ge 72 ] && [ "$xdpi" -le 480 ] 2>/dev/null; then
                printf '%s\n' "$xdpi"
                return 0
            fi
        fi
        if [ -n "$scale" ]; then
            awk -v s="$scale" 'BEGIN { d = int(96 * s + 0.5); if (d >= 72 && d <= 480) print d }'
        fi
        return 0
    fi
    if [[ "$req" =~ ^[0-9]+$ ]] && [ "$req" -ge 72 ] && [ "$req" -le 480 ]; then
        printf '%s\n' "$req"
    fi
}

run_doctor() {
    local ok=0
    printf 'Affinity Photo 2 (2.6.5) Diagnostics\n'
    printf '====================================\n'
    printf 'Prefix:          %s\n' "$PREFIX"

    if [ -x "$WINE" ]; then
        printf 'Wine:            %s\n' "$("$WINE" --version 2>/dev/null || echo present)"
    else
        printf 'Wine:            MISSING (%s)\n' "$WINE"
        ok=1
    fi

    if [ -r /dev/ntsync ] && [ -w /dev/ntsync ]; then
        printf 'Wine sync:       NTSYNC (/dev/ntsync active)\n'
    else
        printf 'Wine sync:       wineserver fallback (/dev/ntsync unavailable)\n'
    fi

    if [ -f "$APP_EXE" ]; then
        printf 'Photo.exe:       OK\n'
    else
        printf 'Photo.exe:       MISSING (%s)\n' "$APP_EXE"
        ok=1
    fi

    local ngen_dir="$PREFIX/drive_c/windows/assembly/NativeImages_v4.0.30319_64"
    local ngen_hits=0
    if [ -d "$ngen_dir" ]; then
        ngen_hits="$(find "$ngen_dir" -maxdepth 1 -type d \( -iname 'Photo*' -o -iname 'Serif*' \) 2>/dev/null | wc -l | tr -d ' ')"
    fi
    if [ "$ngen_hits" -gt 0 ]; then
        printf '.NET 4.8 NGEN:   OK (%s Affinity native images cached)\n' "$ngen_hits"
    else
        printf '.NET 4.8 NGEN:   not precompiled\n'
    fi

    if [ -f "$APP_DIR/d3d12.dll" ] && [ -f "$APP_DIR/d3d12core.dll" ]; then
        printf 'vkd3d-proton:    OK (d3d12.dll, d3d12core.dll)\n'
    else
        printf 'vkd3d-proton:    MISSING in app dir\n'
    fi

    if [ "$USE_SELECTIVE_DXVK" = "1" ]; then
        printf 'DXVK (D3D11):    OK (d3d11.dll, dxgi.dll, d3d10core.dll; d3d9=builtin; AFFINITY_DXVK=0 to disable)\n'
    elif [ "${AFFINITY_DXVK:-1}" = "0" ]; then
        printf 'DXVK (D3D11):    disabled via AFFINITY_DXVK=0 (using wined3d Vulkan)\n'
    else
        printf 'DXVK (D3D11):    not installed (using wined3d Vulkan)\n'
    fi
    if [ -f "$APP_DIR/d3d9.dll" ]; then
        printf 'WARNING:         d3d9.dll present in app dir (may cause black WPF menus)\n'
    fi

    local gac_base="$PREFIX/drive_c/windows/Microsoft.NET/assembly/GAC_MSIL"
    if [ -f "$gac_base/System.Runtime.WindowsRuntime/v4.0_4.0.0.0__b77a5c561934e089/System.Runtime.WindowsRuntime.dll" ] \
        && [ -f "$gac_base/System.Runtime.WindowsRuntime.UI.Xaml/v4.0_4.0.0.0__b77a5c561934e089/System.Runtime.WindowsRuntime.UI.Xaml.dll" ]; then
        printf 'WinRT GAC:       OK\n'
    else
        printf 'WinRT GAC:       MISSING\n'
    fi

    local wm_status="MISSING" wm_dir
    for wm_dir in \
        "$PREFIX/drive_c/windows/system32/winmetadata" \
        "$PREFIX/drive_c/windows/system32/WinMetadata"; do
        if [ -f "$wm_dir/Windows.winmd" ]; then
            local extra_count=0 f
            for f in "$wm_dir"/*.winmd; do
                [ -e "$f" ] || continue
                [ "$(basename "$f")" != "Windows.winmd" ] && extra_count=$((extra_count + 1))
            done
            wm_status="OK (extra winmd in dir: ${extra_count})"
            break
        fi
    done
    printf 'Windows.winmd:   %s\n' "$wm_status"

    printf 'Session:         XDG_SESSION_TYPE=%s DESKTOP=%s DISPLAY=%s\n' \
        "${XDG_SESSION_TYPE:-unset}" "${XDG_CURRENT_DESKTOP:-unset}" "$DISPLAY"
    printf 'GPU detected:    nvidia=%s amd=%s intel=%s hybrid_prime=%s mode=%s\n' \
        "$HAS_NVIDIA" "$HAS_AMD" "$HAS_INTEL" "$IS_HYBRID_PRIME" "$GPU_MODE"
    printf 'Vulkan ICD:      %s\n' "${VK_DRIVER_FILES:-auto}"
    printf 'Shader cache:    %s\n' "$CACHE_ROOT"
    printf 'DLL overrides:   %s\n' "$WINEDLLOVERRIDES"
    printf 'WINEDEBUG:       %s (AFFINITY_DEBUG=1 for errors)\n' "$WINEDEBUG"
    printf 'vkd3d config:    %s\n' "${VKD3D_CONFIG:-default}"
    printf 'FD limit:        %s\n' "$(ulimit -Sn 2>/dev/null || echo unknown)"

    if [ -f "$PREFIX/user.reg" ]; then
        local crypt32_val gfx_val takefocus_val renderer_val vram_val dpi_hex
        crypt32_val="$(awk -F= '/^"\*crypt32"=/{gsub(/["\r]/,"",$2); print $2; exit}' "$PREFIX/user.reg" 2>/dev/null || true)"
        gfx_val="$(awk -F= '/^"Graphics"=/{gsub(/["\r]/,"",$2); print $2; exit}' "$PREFIX/user.reg" 2>/dev/null || true)"
        takefocus_val="$(awk -F= '/^"UseTakeFocus"=/{gsub(/["\r]/,"",$2); print $2; exit}' "$PREFIX/user.reg" 2>/dev/null || true)"
        renderer_val="$(awk -F= '/^"renderer"=/{gsub(/["\r]/,"",$2); print $2; exit}' "$PREFIX/user.reg" 2>/dev/null || true)"
        vram_val="$(awk -F= '/^"VideoMemorySize"=/{gsub(/["\r]/,"",$2); print $2; exit}' "$PREFIX/user.reg" 2>/dev/null || true)"
        dpi_hex="$(awk -F: '/^"LogPixels"=dword:/{gsub(/[^0-9a-fA-F]/,"",$2); print $2; exit}' "$PREFIX/user.reg" 2>/dev/null || true)"
        local dpi_dec="96"
        if [ -n "$dpi_hex" ]; then
            dpi_dec="$((16#$dpi_hex))"
        fi
        printf 'Wine registry:   crypt32=%s Graphics=%s UseTakeFocus=%s renderer=%s VRAM=%s DPI=%s\n' \
            "${crypt32_val:-unset}" "${gfx_val:-unset}" "${takefocus_val:-unset}" \
            "${renderer_val:-unset}" "${vram_val:-auto}" "$dpi_dec"
    fi

    if [ -f "$APP_APPDATA/Settings/PerformancePreferences.xml" ]; then
        local dithering opencl_pref ram_pref
        dithering="$(sed -n 's/.*<UseDithering>\([^<]*\)<\/UseDithering>.*/\1/p' "$APP_APPDATA/Settings/PerformancePreferences.xml" 2>/dev/null | awk 'NR==1{print; exit}' || true)"
        opencl_pref="$(sed -n 's/.*<UseHardwareAcceleration2>\([^<]*\)<\/UseHardwareAcceleration2>.*/\1/p' "$APP_APPDATA/Settings/PerformancePreferences.xml" 2>/dev/null | awk 'NR==1{print; exit}' || true)"
        ram_pref="$(awk '/<RAMUsageLimit>/{f=1} f && /<Value>/{gsub(/[^0-9]/,""); print; exit}' "$APP_APPDATA/Settings/PerformancePreferences.xml" 2>/dev/null || true)"
        printf 'Perf prefs:      RAM=%s MiB UseDithering=%s UseHardwareAcceleration2=%s\n' \
            "${ram_pref:-auto}" "${dithering:-unset}" "${opencl_pref:-nil}"
    else
        printf 'Perf prefs:      not created yet\n'
    fi

    local crash_count=0
    if [ -d "$APP_APPDATA/CrashReports/reports" ]; then
        crash_count="$(find "$APP_APPDATA/CrashReports/reports" -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ')"
    fi
    printf 'Crash reports:   %s\n' "$crash_count"

    if [ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]; then
        local sock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/hypr/${HYPRLAND_INSTANCE_SIGNATURE}/.socket2.sock"
        printf 'Hyprland:        active (hyprctl=%s setxkbmap=%s python3=%s socket2=%s)\n' \
            "$(command -v hyprctl >/dev/null 2>&1 && echo yes || echo no)" \
            "$(command -v setxkbmap >/dev/null 2>&1 && echo yes || echo no)" \
            "$(command -v python3 >/dev/null 2>&1 && echo yes || echo no)" \
            "$([ -S "$sock" ] && echo yes || echo no)"
    else
        printf 'Hyprland:        inactive (skipped cleanly)\n'
    fi

    return "$ok"
}

if [ "${1:-}" = "--doctor" ]; then
    run_doctor
    exit $?
fi

FRESH_LAUNCH=1
HYPR_EVAL_OK=0
HYPR_RULES_LUA='hl.window_rule({ name = "affinity-photo-2-runtime", enabled = true, match = { class = "(?i)^photo\\.exe$" }, opaque = true, opacity = "1.0 override 1.0 override 1.0 override", no_blur = true, no_shadow = true, no_anim = true, no_follow_mouse = true }); hl.window_rule({ name = "affinity-photo-2-portal-runtime", enabled = true, match = { class = "(?i)^xdg-desktop-portal-gtk$", title = ".*\\(Photo\\)$" }, float = true, center = true, opaque = true, opacity = "1.0 override 1.0 override 1.0 override", no_blur = true, no_anim = true }); hl.exec_scheduled_prop_refresh_immediately()'
if [ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ] && command -v hyprctl >/dev/null 2>&1; then
    # Apply runtime Hyprland window rules for color accuracy (100% opaque, no blur),
    # stable dropdown menus (no animations, no follow_mouse focus jumps), and crisp opaque file portals.
    if hyprctl eval "$HYPR_RULES_LUA" >/dev/null 2>&1; then
        HYPR_EVAL_OK=1
    fi

    # Single consolidated Hyprland pre-launch pass (stale process check, Window.xml monitor sizing,
    # and async XWayland keyboard layout sync) instead of multiple sequential subprocesses.
    if command -v python3 >/dev/null 2>&1; then
        STALE_PIDS="$(pgrep -f 'Affinity/Photo 2/Phot[o]\.exe' 2>/dev/null || true)"
        HYPR_PRE="$(python3 - "$WIN_XML" "$STALE_PIDS" "$DISPLAY" <<'PYEOF' 2>/dev/null || true
import json, math, os, re, shutil, subprocess, sys
from pathlib import Path

win_xml, stale_pids_raw, display = sys.argv[1:4]

def hjson(cmd):
    r = subprocess.run(["hyprctl", cmd, "-j"], text=True, capture_output=True)
    return json.loads(r.stdout) if r.returncode == 0 and r.stdout.strip() else None

fresh = 1
if stale_pids_raw.strip():
    clients = hjson("clients") or []
    mapped = sum(1 for c in clients if (c.get("class") or "").lower() == "photo.exe" and c.get("mapped"))
    if mapped > 0:
        fresh = 0
    else:
        print("CLEANUP_STALE")

if fresh == 1 and Path(win_xml).is_file():
    monitors = hjson("monitors") or []
    m = next((x for x in monitors if x.get("focused")), monitors[0] if monitors else None)
    if m:
        sc = float(m.get("scale") or 1.0)
        res = m.get("reserved") or [0, 0, 0, 0]
        mw = math.floor((m["width"] / sc) - (res[0] + res[2]))
        mh = math.floor((m["height"] / sc) - (res[1] + res[3]))
        if mw >= 800 and mh >= 600:
            p = Path(win_xml)
            txt = p.read_text(encoding="utf-8")
            new_txt = re.sub(
                r"(<Size>\s*<Width>)\d+(</Width>\s*<Height>)\d+(</Height>\s*</Size>)",
                rf"\g<1>{mw}\g<2>{mh}\g<3>",
                txt,
                count=1,
            )
            if new_txt != txt:
                p.write_text(new_txt, encoding="utf-8")

if shutil.which("setxkbmap"):
    devs = hjson("devices") or {}
    kbs = devs.get("keyboards") or []
    main = next((k for k in kbs if k.get("main")), kbs[0] if kbs else {})
    lay = (main.get("layout") or "").split(",")[0].strip()
    if lay:
        print(f"KBLAYOUT={lay}")

print(f"FRESH={fresh}")
PYEOF
        )"
        HYPR_KB_LAYOUT=""
        NEED_STALE_CLEANUP=0
        while IFS= read -r line; do
            case "$line" in
                FRESH=0) FRESH_LAUNCH=0 ;;
                CLEANUP_STALE) NEED_STALE_CLEANUP=1 ;;
                KBLAYOUT=*) HYPR_KB_LAYOUT="${line#KBLAYOUT=}" ;;
            esac
        done <<< "$HYPR_PRE"

        # Sync XWayland keyboard layout asynchronously so AltGr diacritics work without blocking launch.
        if [ -n "$HYPR_KB_LAYOUT" ] && command -v setxkbmap >/dev/null 2>&1; then
            (
                X11_KB_LAYOUT="$(DISPLAY="$DISPLAY" setxkbmap -query 2>/dev/null | awk '/^layout:/{print $2}' || true)"
                if [ "${X11_KB_LAYOUT%%,*}" != "$HYPR_KB_LAYOUT" ]; then
                    DISPLAY="$DISPLAY" setxkbmap "$HYPR_KB_LAYOUT" >/dev/null 2>&1 || true
                fi
            ) </dev/null >/dev/null 2>&1 &
        fi

        if [ "$NEED_STALE_CLEANUP" = "1" ] && [ -n "$STALE_PIDS" ]; then
            ALL_OLD=1
            while IFS= read -r pid; do
                [ -n "$pid" ] || continue
                ETIMES="$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ' || echo 0)"
                if [ "${ETIMES:-0}" -lt 15 ]; then
                    ALL_OLD=0
                fi
            done <<< "$STALE_PIDS"
            if [ "$ALL_OLD" = "1" ]; then
                while IFS= read -r pid; do
                    [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
                done <<< "$STALE_PIDS"
                sleep 1
                while IFS= read -r pid; do
                    [ -n "$pid" ] && kill -9 "$pid" 2>/dev/null || true
                done <<< "$STALE_PIDS"
                "$WINESERVER" -k 2>/dev/null || true
                sleep 1
            fi
        fi
    fi
fi

# Ensure Affinity hot write directories use NOCOW on Btrfs (no-op on ext4, tmpfs, xfs, or zfs)
if [ "$FRESH_LAUNCH" = "1" ]; then
    for d in \
        "$APP_APPDATA/temp" \
        "$APP_APPDATA/temp-critical" \
        "$APP_APPDATA/autosave" \
        "$APP_APPDATA/backup" \
        "$APP_APPDATA/shunt" \
        "$PREFIX/drive_c/users/${WINE_USER}/AppData/Roaming/Affinity/Common/2.0/clipboard"; do
        mkdir -p "$d" 2>/dev/null || true
        if [ -d "$d" ]; then
            try_nocow "$d"
        fi
    done

    # Optional HiDPI scaling override (AFFINITY_DPI=auto or numeric 72..480, e.g. 144 for 150%).
    TARGET_DPI="$(resolve_target_dpi || true)"
    if [ -n "$TARGET_DPI" ]; then
        CUR_DPI_HEX="$(awk -F: '/^"LogPixels"=dword:/{gsub(/[^0-9a-fA-F]/,"",$2); print $2; exit}' "$PREFIX/user.reg" 2>/dev/null || true)"
        CUR_DPI_DEC="${CUR_DPI_HEX:+$((16#$CUR_DPI_HEX))}"
        if [ "${CUR_DPI_DEC:-96}" != "$TARGET_DPI" ]; then
            "$WINE" reg add 'HKCU\Control Panel\Desktop' /v 'LogPixels' /t REG_DWORD /d "$TARGET_DPI" /f >/dev/null 2>&1 || true
            "$WINE" reg add 'HKCU\Software\Wine\Fonts' /v 'LogPixels' /t REG_DWORD /d "$TARGET_DPI" /f >/dev/null 2>&1 || true
        fi
    fi

    # If no Photo.exe is running, shut down any lingering wineserver from a previous Wine version
    if command -v pgrep >/dev/null 2>&1 && ! pgrep -f 'Affinity/Photo 2/Phot[o]\.exe' >/dev/null 2>&1; then
        CURRENT_WINE_REAL="$(readlink -f "$WINE_BIN/wineserver" 2>/dev/null || true)"
        while IFS= read -r ws_pid; do
            [ -n "$ws_pid" ] || continue
            ws_exe="$(readlink -f "/proc/$ws_pid/exe" 2>/dev/null || true)"
            if [ -n "$ws_exe" ] && [ -n "$CURRENT_WINE_REAL" ] && [ "$ws_exe" != "$CURRENT_WINE_REAL" ] && [[ "$ws_exe" == "$PREFIX"/* ]]; then
                kill "$ws_pid" 2>/dev/null || true
                sleep 0.5
            fi
        done < <(pgrep -x wineserver 2>/dev/null || true)
    fi

    # Keep wineserver warm for a short bounded linger window (default 15s) so quick re-opens stay fast
    # while still exiting automatically with zero lingering background process on idle or logout.
    # Set AFFINITY_WINESERVER_LINGER=0 to disable.
    WS_LINGER="${AFFINITY_WINESERVER_LINGER:-15}"
    if [[ "$WS_LINGER" =~ ^[0-9]+$ ]] && [ "$WS_LINGER" -gt 0 ] && [ -x "$WINESERVER" ]; then
        "$WINESERVER" -p="$WS_LINGER" </dev/null >/dev/null 2>&1 || true
    fi
fi

# Keep shadowing per-namespace Wine winmd files out of the way of Windows.winmd
for WM_DIR in \
    "$PREFIX/drive_c/windows/system32/winmetadata" \
    "$PREFIX/drive_c/windows/system32/WinMetadata"; do
    if [ -f "$WM_DIR/Windows.winmd" ]; then
        for f in "$WM_DIR"/*.winmd; do
            [ -e "$f" ] || continue
            base="$(basename "$f")"
            if [ "$base" != "Windows.winmd" ]; then
                mkdir -p "$WM_DIR/.wine-shadowed"
                mv -f "$f" "$WM_DIR/.wine-shadowed/$base" 2>/dev/null || true
            fi
        done
    fi
done

args=()
for arg in "$@"; do
    case "$arg" in
        affinity-photo2-auth:*|affinity-photo2-dropbox-auth:*|affinity:*|[A-Za-z]:\\*|[A-Za-z]:/*|\\\\*)
            args+=("$arg")
            ;;
        file://*)
            decoded="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.unquote(urllib.parse.urlparse(sys.argv[1]).path))' "$arg" 2>/dev/null || { tmp="${arg#file://}"; printf '%s\n' "${tmp#localhost}"; })"
            args+=("$(unix_to_win_path "$decoded")")
            ;;
        *)
            if [ -e "$arg" ]; then
                args+=("$(unix_to_win_path "$arg")")
            else
                args+=("$arg")
            fi
            ;;
    esac
done

# Re-apply runtime Hyprland rules after config reloads or theme switches
# (such as hyprctl reload or dotfiles sync timers) until Photo.exe exits.
# Tracks Photo.exe PID directly (O(1) os.kill(pid, 0)) for ~0.0% idle CPU.
if [ "$HYPR_EVAL_OK" = "1" ] && [ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ] && command -v python3 >/dev/null 2>&1; then
    HYPR_SOCK="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/hypr/${HYPRLAND_INSTANCE_SIGNATURE}/.socket2.sock"
    HYPR_WATCHER_LOCK="$PREFIX/.cache/hypr-watcher.lock"
    if [ -S "$HYPR_SOCK" ]; then
        mkdir -p "$PREFIX/.cache"
        python3 - "$HYPR_SOCK" "$HYPR_RULES_LUA" "$HYPR_WATCHER_LOCK" </dev/null >/dev/null 2>&1 <<'PYEOF' &
import fcntl, os, socket, subprocess, sys, time

sock_path, rules_lua, lock_path = sys.argv[1:4]
needle_exe = "Affinity/Photo 2/Photo.exe"

try:
    lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
    fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError:
    sys.exit(0)

def find_photo_pid():
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        try:
            with open(f"/proc/{entry}/cmdline", "rb") as f:
                cmd = f.read().decode("utf-8", "ignore").replace("\\", "/")
            if needle_exe in cmd:
                return int(entry)
        except OSError:
            continue
    return None

def pid_alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False

try:
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.connect(sock_path)
    sock.settimeout(5.0)
except OSError:
    sys.exit(0)

start = time.monotonic()
tracked_pid = None
buf = ""
try:
    while True:
        if tracked_pid is not None:
            if not pid_alive(tracked_pid):
                tracked_pid = find_photo_pid()
                if tracked_pid is None:
                    break
        else:
            tracked_pid = find_photo_pid()
            if tracked_pid is None and (time.monotonic() - start) > 30.0:
                break
        try:
            chunk = sock.recv(4096)
        except socket.timeout:
            continue
        except OSError:
            break
        if not chunk:
            break
        buf += chunk.decode("utf-8", "ignore")
        while "\n" in buf:
            line, buf = buf.split("\n", 1)
            if line.startswith("configreloaded>>"):
                time.sleep(0.2)
                if (tracked_pid is not None and pid_alive(tracked_pid)) or find_photo_pid() is not None:
                    subprocess.run(
                        ["hyprctl", "eval", rules_lua],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    )
finally:
    sock.close()
    try:
        os.close(lock_fd)
    except OSError:
        pass
PYEOF
    fi
fi

exec "$WINE" "$APP_EXE" ${args[@]+"${args[@]}"}
