# Changelog

## 1.2.0 - 2026-12-16

- Sessions: ChartScout now gets a record of each session, for its history log: when it started, app and
  OS version, seconds in the foreground, and the events tracked in it with their times (the first 500).
  Each session has a random ID, made when it starts, not made from anything about the device, and
  thrown away with it: two sessions never share one. Sent for kids-safe apps too.
- The type of device (phone, tablet, headset, TV, computer or other) is sent on every request, for
  kids-safe apps too. The device model is still left out for those.
- Coming back after 30 minutes or more away starts a new session, as before, and now also sends at
  once, like an app start.
- Crashes and errors name the session they happened in, except in kids-safe apps.
- Up to 20 sessions wait on the device while it is offline. Anything SDK 1.1.0 had waiting is kept.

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
