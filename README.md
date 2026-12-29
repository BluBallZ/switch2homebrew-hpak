# Switch2Homebrew → hpak bridge

hpak can only add sources that serve a **libget** `repo.json` (`<url>/repo.json`).
switch2homebrew.com serves its own catalog API instead, so it can't be added directly.
This folder converts the catalog into an hpak repository you can host anywhere.

## Files

- `repo.json` — the generated hpak repository

- `icons.zip` — per-app artwork for hpak. Each entry is `<package-name>/icon.png` (a
  ≤256px PNG). hpak downloads `<source-url>/icons.zip` on refresh and shows the icons in the store grid.

- `build-repo.ps1` — regenerates `repo.json` from the live catalog API
  
- `build-icons.ps1` — regenerates `icons.zip` from `repo.json`. For each app it looks for an icon in this order: the latest GitHub release asset (`icon.png/jpg`), common repo
  paths (`icon.*`, `metadata/icon.*`, `switch/icon.*`, …), any `*icon*`/`cover` image,
  then an icon inside a small release ZIP. Images are downscaled to ≤256px PNG.
  
- `.github/workflows/refresh.yml` — regenerates `repo.json` **and** `icons.zip`
  **daily at 06:17 UTC** and commits them if anything changed. Can also be run manually
  (Actions tab → "Refresh catalog" → Run workflow).

## Add it in hpak

Source URL: `https://raw.githubusercontent.com/BluBallZ/switch2homebrew-hpak/main`

1. Open **hpak** → **Sources** tab.
2. Press **Y** ("Add source") → enter the URL above (no trailing slash) → OK.
3. Select the new **Switch2Homebrew** source and **Refresh** it.
4. It now behaves like any built-in source: browse, install, update.

Installed packages land in the folders from the catalog (e.g. `sdmc:/switch/kaiplayer/`),
the same places the standalone Store app uses.

## Notes / limits

- **Zip packages** (RetroArch, Sphaira, SciMVM, etc.) are extracted to the **root** of the
  SD card by hpak, so they may appear in a different folder than with the standalone app
  (which targets `sdmc:/switch/...`). Move the folder if you need.

- **Updates**: the GitHub workflow rebuilds `repo.json` and `icons.zip` daily — just press
  Refresh in hpak to pull updates.
