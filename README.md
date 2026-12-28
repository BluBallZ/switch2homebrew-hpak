# Switch2Homebrew → hpak bridge

hpak can only add sources that serve a **libget** `repo.json` (`<url>/repo.json`).
switch2homebrew.com serves its own catalog API instead, so it can't be added directly.
This folder converts the catalog into an hpak repository you can host anywhere.

## Files

- `repo.json` — the generated hpak repository: **72 installable packages** (the catalog
  also lists ~336 entries that have no downloadable package; those are skipped, and the
  standalone Store app can't install them either).
- `build-repo.ps1` — regenerates `repo.json` from the live catalog API
  (`https://switch2homebrew.com/api/store/v1/catalog?sources=1`). If the site's
  Cloudflare protection blocks the request, it automatically falls back to the same
  data committed in the `coldbreathAI/Switch2Homebrew-Store` repo
  (`source/catalog-reviewed.json` + `source/catalog-en.json`), so the build never fails.
  Run: `powershell -ExecutionPolicy Bypass -File build-repo.ps1`
- `.github/workflows/refresh.yml` — regenerates `repo.json` **daily at 06:17 UTC** and
  commits it if anything changed. Can also be run manually (Actions tab → "Refresh
  repo.json" → Run workflow).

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
- **No icons**: hpak looks for `icon.png` next to the release file, and most upstream
  releases don't ship one, so entries show without artwork.
- **Updates**: the GitHub workflow rebuilds `repo.json` daily — just press Refresh in
  hpak to pull updates. To rebuild manually: run `build-repo.ps1` and push `repo.json`.

Generated from catalog revision 92.