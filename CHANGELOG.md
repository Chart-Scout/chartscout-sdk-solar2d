# Changelog

## 1.1.0 - 2026-12-12

- Development runs (the Simulator, `dev = true`) keep their own files (`chartscout_dev_state.json`,
  `chartscout_dev_settings.json`), so a test build on a device never uses up the real app's "new install"
  or "active today", nor leaves counts for its next real run to send. Real runs keep the same files.
- Cross-promotion: `getPromos`, `pickPromo`, `promoImageUrl`, `loadPromoImage`, `promoShown`,
  `promoTapped`, `getLink` and `onPromosChanged`. Promos and links come with ChartScout's answer
  and are kept on the device next to the settings. Shown and tapped counts go in the usage entries.
  The SDK never opens a link itself.
- New `store` option (where the build is sold), sent on every request. Default: from
  `targetAppStore`, else by platform.
- `onSettingsChanged` and `onPromosChanged` can also be passed to `init`.

## 1.0.0 - 2026-12-11

First release, following the ChartScout SDK protocol, version 1.

- Usage counts per UTC day and app version: active day, week and month, new installs, age, sessions,
  foreground seconds and the app's own events.
- Crash reports: unhandled Lua errors, errors the app reports, and apps that ended in the foreground.
- Remote settings, stored on the device, with a callback when they change.
- No identifiers; kids-safe apps send no device model and no event trail.
- Requests from the Solar2D Simulator, or with the `dev` option, are marked `dev` so ChartScout
  doesn't count them as usage or crashes.
