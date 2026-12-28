# Switch2Homebrew → hpak bridge

hpak can only add sources that serve a **libget** `repo.json` (`<url>/repo.json`).
switch2homebrew.com serves its own catalog API instead, so it can't be added directly.
This folder converts the catalog into an hpak repository you can host anywhere.

## Files

- `repo.json` — the generated hpak repository: **72 installable packages** (the catalog
  also lists ~336 entries that have no downloadable package; those are skipped, and the
  standalone Store app can't install them either).
- `icons.zip` — per-app artwork for hpak. Each entry is `<package-name>/icon.png` (a
  ≤256px PNG). hpak downloads `<source-url>/icons.zip` on refresh and shows the icons in
  the store grid. **65 of 72** apps have an icon; the remaining 7 upstream repos ship no
  icon anywhere (checked the repo tree and the release archives), so those show a placeholder.
- `build-repo.ps1` — regenerates `repo.json` from the live catalog API
  (`https://switch2homebrew.com/api/store/v1/catalog?sources=1`). If the site's
  Cloudflare protection blocks the request, it automatically falls back to the same
  data committed in the `coldbreathAI/Switch2Homebrew-Store` repo
  (`source/catalog-reviewed.json` + `source/catalog-en.json`), so the build never fails.
  Run: `powershell -ExecutionPolicy Bypass -File build-repo.ps1`
- `build-icons.ps1` — regenerates `icons.zip` from `repo.json`. For each app it looks for
  an icon in this order: the latest GitHub release asset (`icon.png/jpg`), common repo
  paths (`icon.*`, `metadata/icon.*`, `switch/icon.*`, …), any `*icon*`/`cover` image,
  then an icon inside a small release ZIP. Images are downscaled to ≤256px PNG.
  Run: `powershell -ExecutionPolicy Bypass -File build-icons.ps1`
- `.github/workflows/refresh.yml` — regenerates `repo.json` **and** `icons.zip`
  **daily at 06:17 UTC** and commits them if anything changed. Can also be run manually
  (Actions tab → "Refresh catalog" → Run workflow).

## Add it in hpak

Source URL: `https://raw.githubusercontent.com/BluBallZ/switch2homebrew-hpak/main`
(no token needed — the repository is public).

1. Open **hpak** → **Sources** tab.
2. Press **Y** ("Add source") → enter the URL above (no trailing slash) → OK.
3. Select the new **Switch2Homebrew** source and **Refresh** it.
4. It now behaves like any built-in source: browse, install, update.

Installed packages land in the folders from the catalog (e.g. `sdmc:/switch/kaiplayer/`),
the same places the standalone Store app uses.

## Notes / limits

- **Zip packages** (RetroArch, Sphaira, SciMVM, etc.) are extracted to the **root** of the
  SD card by hpak, so they may appear in a different folder than with the standalone app
  (which targets `sdmc:/switch/...`). Move the folder if you prefer.
- **Icons**: hpak auto-downloads `<source-url>/icons.zip` and shows each app's artwork.
  65 of 72 apps have icons; the other 7 (KaiKart, mgba, melonds-switch2, the three
  OverkillLabs3 game ports, and the PSP2I port) ship no icon in their repo or release
  archives, so they display a placeholder.
- **Updates**: the GitHub workflow rebuilds `repo.json` and `icons.zip` daily — just press
  Refresh in hpak to pull updates. To rebuild manually: run `build-repo.ps1` and
  `build-icons.ps1`, then push both files.

Generated from catalog revision 92.