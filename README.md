# Kitsune Mica 🦊

A [Millennium](https://github.com/SteamClientHomebrew/Millennium) plugin that gives the Steam client a translucent **Mica / acrylic backdrop**.

Fork of [dwmx](https://github.com/shdwmtr/dwmx), with the main Steam window now included and a few stability fixes.

## Requirements

- Windows 11
- Transparency effects turned **on** (Settings → Personalization → Colors)
- A theme with transparent backgrounds - e.g. [Kitsune Theme](https://github.com/K1tsune12/steam-kitsune-theme) or [SpaceTheme](https://github.com/SpaceTheme/Steam)

## Install

1. Install **Millennium** (v3.0+).
2. Place this plugin in `...\Steam\millennium\plugins\kitsune-mica\`.
3. Turn on transparency effects in Windows.
4. Restart Steam and enable **Kitsune Mica** in *Millennium → Plugins*.

## Build

```bash
pnpm install
pnpm build
```

## Changelog

- **v1.0.9** - The theme is there from the first frame when Steam opens. The current Steam client shows its window seconds before Millennium applies the theme, so the default look flashed first; the plugin now remembers the theme's stylesheets and puts them in the main window while Steam creates it.
- **v1.0.8** - Checked against the new Steam client. Notification toasts are skipped by name instead of only by height, so a tall toast no longer gets the glass by accident; a toast plugin can ask for the glass by putting `[mica]` in the toast's title and calling `PatchMarkedWindows`. Popups opened from another popup now get the blur too, and the friends list keeps it when Steam starts minimized. The settings page no longer breaks if a Steam update removes one of its controls.
- **v1.0.7** - Steam keeps the same clear glass whether or not it has focus: the window frame Steam stretches over the whole window was drawn darker and greyer while active, and the plugin now removes it and uses a plain blur instead of acrylic. A switch in the plugin's settings ("Same glass with or without focus") brings the old behaviour back. Steam's menus get the blur again (the December 2026 client made them shorter than the notification-size cutoff). New windows no longer miss the blur after Steam has been idle for a while, and an unusual window address can no longer stop a window from opening.
- **v1.0.6** - Kitsune Mica now has its own page in Millennium's settings, with a check for updates button. The friends list and chat windows get the blur too.
- **v1.0.5** - Reduced crashes during heavy notification activity (promotions, lots of notifications at once).
- **v1.0.4** - Fixed a crash that could happen when a notification appeared right after Steam opened.
- **v1.0.3** - Fixed an occasional crash when launching Steam. Minor cleanup.
- **v1.0.2** - Fixed a Steam client crash.
- **v1.0.1** - Stability fix for newer Windows.
- **v1.0.0** - First release: Mica/acrylic backdrop, with the main window included.

## Credits

Based on [dwmx](https://github.com/shdwmtr/dwmx) by shdwmtr. MIT licensed - see [LICENSE](./LICENSE).
