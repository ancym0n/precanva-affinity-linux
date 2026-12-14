# Affinity Photo 2 (2.6.5)

Installer and launcher for Affinity Photo 2 version `2.6.5` on Linux with working Affinity ID login for paid lifetime licenses.

## Requirements

Download the official Windows x64 MSI installer (`affinity-photo-msi-2.6.5.exe`) from your Affinity account. Do not use the ARM64 build or the MSIX package.

Install the host dependencies first (Arch Linux and Omarchy):

```bash
sudo pacman -S --needed wine winetricks curl tar xz zstd 7zip cabextract python jq
```

## Installation

Run the installer script and point it at your downloaded `.exe`:

```bash
./apps/affinity-photo-2/2.6.5/install.sh ~/Downloads/affinity-photo-msi-2.6.5.exe
```

This sets up a dedicated Wine prefix at `~/.AffinityPhoto2`, installs the tested ElementalWarrior Wine `11.22-r2`, `vkd3d-proton 3.1`, and selective DXVK `3.1.1` (Direct3D 11 and DXGI only, keeping Wine builtin `d3d9`) from GitHub Releases, configures `.NET 4.8`, WinRT metadata, and NGEN native image precompilation, extracts and installs the embedded MSI silently, seeds default performance preferences on fresh installs, and registers the launcher and `.afphoto` file association.

To update only the launcher and desktop files on an existing install without touching your prefix or login session:

```bash
./apps/affinity-photo-2/2.6.5/install.sh --update-launcher
```

Optional environment variables:

- `USE_LATEST_RELEASES=1`: Pulls the newest Wine, `vkd3d-proton`, and DXVK tags from GitHub Releases instead of the pinned ones in `shared/runtime.env`.
- `AFFINITY_PHOTO2_PREFIX`: Overrides the Wine prefix path (defaults to `~/.AffinityPhoto2`).

```bash
USE_LATEST_RELEASES=1 ./apps/affinity-photo-2/2.6.5/install.sh ~/Downloads/affinity-photo-msi-2.6.5.exe
```

## Usage

1. Open **Affinity Photo 2** from your app menu or run `affinity-photo-2`.
2. Sign in with your Affinity ID email and password to activate your lifetime license.
3. Direct3D 11 canvas rendering uses selective DXVK (`d3d11`, `dxgi`, `d3d10core`) with Wine builtin `d3d9` for menus, while Wine OpenCL is disabled by default to avoid live-preview stalls in tools like Mesh Warp. Useful flags and overrides:
   ```bash
   affinity-photo-2 --doctor          # print runtime diagnostics
   AFFINITY_DXVK=0 affinity-photo-2   # fall back to wined3d Vulkan
   AFFINITY_OPENCL=1 affinity-photo-2 # test OpenCL compute
   ```
4. On Hyprland, the launcher keeps `Photo.exe` opaque across config reloads and theme switches, centers GTK file chooser dialogs, and syncs the XWayland keyboard layout with your active Hyprland layout.
