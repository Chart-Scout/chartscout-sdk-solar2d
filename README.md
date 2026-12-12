# ChartScout SDK for Solar2D

Usage counts, crash reports, remote settings and cross-promotion for your Solar2D (formerly Corona
SDK) app, with [ChartScout](https://chartscout.com). No identifiers of any kind, so it is safe for
kids' apps.

One Lua file, Lua 5.1, no plugins or native code needed.

## Install

1. In ChartScout, open your app's **Usage & crashes** page, **Set up** tab, and copy the ChartScout ID
   (`csa_` and 20 letters and digits).
2. Copy `chartscout.lua` into your project, next to `main.lua`.
3. At the top of `main.lua`:

```lua
local chartscout = require("chartscout")
chartscout.init("csa_k3v9q2m8x4w7r1t6p5z0")
```

That's all for usage counts and crash reports. Options, all optional:

```lua
chartscout.init("csa_k3v9q2m8x4w7r1t6p5z0", {
    debug = true,                  -- log what the SDK does to the console
    dev = true,                    -- a development build: not counted as usage (see Notes)
    baseUrl = "https://chartscout.com",
    appVersion = "1.4.2",          -- rarely needed; default system.getInfo("appVersionString")
    store = "amazon",              -- where this build is sold (see Cross-promotion)
})
```

`init` returns `true` when the SDK is running. With a malformed ChartScout ID it prints why and stays off.

## Count your own events

```lua
chartscout.track("level_complete")
chartscout.track("store_opened")
```

Names are 1 to 40 of `A-Z a-z 0-9 _ . : -` (other characters become `_`). Up to 49 names a day get
their own count; any more are counted under `other`.

## Remote settings

Change values in ChartScout without an app update. Settings are fetched when the app starts and
kept on the device, so they can be read straight after `init`, even offline.

```lua
local maxHints = chartscout.getNumber("max_hints", 3)              -- 3 when there is no setting
local holidays = chartscout.getBool("show_holiday_theme", false)
local welcome  = chartscout.getString("welcome_text", "Welcome!")
local shopJson = chartscout.getJson("shop")                         -- JSON text, or nil
local shop = shopJson and require("json").decode(shopJson)

chartscout.onSettingsChanged = function(settings)
    -- new settings arrived and differ from the stored ones (settings is a table: key -> value)
    applyTheme(chartscout.getBool("show_holiday_theme", false))
end
```

A getter returns the fallback when the setting is missing or has another type. Settings are for
values and switches of features already in your app, never for new code.

## Cross-promotion

Show your other apps (or your website or shop) in this one. Set the promos up in ChartScout on the
**Usage & crashes** page, **Cross-promo** tab. They come with ChartScout's answer when the app starts
and are kept on the device, so they can be read straight after `init`, even offline.

```lua
local promo = chartscout.pickPromo()                   -- one at random by weight, or nil
if promo then
    chartscout.loadPromoImage(promo, function(filename, baseDir)
        if not filename then return end                -- offline and not downloaded yet
        local ad = display.newImageRect(filename, baseDir, promo.width, promo.height)
        ad.x, ad.y = display.contentCenterX, display.contentCenterY
        chartscout.promoShown(promo.id)                -- each time it appears
        ad:addEventListener("tap", function()
            showParentalGate(function()                -- your own gate (required in kids apps)
                system.openURL(promo.url)
                chartscout.promoTapped(promo.id)
            end)
            return true
        end)
    end)
end
```

- `chartscout.getPromos()`: all of them (a list, maybe empty). Each has `id`, `url`, `weight`, `width`
  and `height` (content units at scale 1) and `images` (`["1"]`, `["2"]`, `["4"]`: those there are).
- `chartscout.promoImageUrl(promo, scale)`: the image address for scale 1, 2 or 4, or the nearest
  there is; without a scale, the one for this screen. `loadPromoImage(promo, listener, scale)`
  downloads it into `system.CachesDirectory` once and reuses the file after that; the listener gets
  `nil` when it can't.
- `chartscout.getLink("rateThisAppURL")`: one of the app's links for its store (`moreURL`,
  `privacyPolicy`, ...), or `nil`.
- `chartscout.onPromosChanged = function(promos, links) ... end`: new promos or links arrived.

ChartScout shows how often each promo was shown and tapped; nothing else is sent about them. The SDK
never opens a link itself: Apple's Kids Category and Google Play Families allow links out of the app
only behind a parental gate, so run yours before `system.openURL`, then call `promoTapped`.

Promos are set per store. By default the SDK asks for `meta` on Meta Quest; elsewhere for the store
Solar2D's `targetAppStore` names, else `appstore` on iOS and macOS, `googleplay` on Android and
`other` on the rest. For a build sold somewhere else, pass `store` to `init`: `appstore`,
`googleplay`, `amazon`, `samsung`, `meta`, `steam` or `other`.

Apps built before this SDK keep reading their old promo files; nothing changes for them.

## Crashes and errors

Unhandled Lua errors are reported on their own (type `LuaError`), and so is an app that ended while
in the foreground (a native crash, out of memory, or a force quit; reported on the next start as
`AppExit`). The SDK listens to `unhandledError` but returns `false`, so your own error handling and
Solar2D's error alert work as before.

To report an error you handled yourself:

```lua
local ok, err = pcall(loadSaveFile)
if not ok then
    chartscout.reportError(err)                     -- kind "error", sent with the next send
end

chartscout.reportError({ type = "StoreError", message = "Purchase timed out", stack = debug.traceback() })
chartscout.reportError("Save file is unreadable", true)  -- fatal: the app is about to close; sent at once
```

The same error (type and stack) within 10 seconds is counted once.

## Sending

The SDK sends when the app starts, when it goes to the background (at most every 5 minutes, or
whenever a crash is waiting) and right after an unhandled error. Everything is written to the
device first and removed only after ChartScout has received it, so nothing is lost offline.
`chartscout.flush()` sends now; you rarely need it.

## What it collects

- **Usage**, per UTC day and app version: whether this device was active that day, week and month
  (0 or 1), whether it is a new install, days since install, sessions, seconds in the foreground,
  counts of your own events, and how often each of your promos was shown and tapped.
- **Crashes and errors**: time, app version, type, message and stack.
- **Device**: platform (iOS, Android, Quest, Windows, macOS, ...), OS version, and the store the build
  is for.
- **Only when the app is not marked kids-safe in ChartScout**: the device model, and the last 20
  event names before a crash.

## What it doesn't

- No device ID, advertising ID, install ID or user ID. Each device keeps its own counts and flags and
  sends only those, so nothing can tie two sends to one device or person.
- No IP address is kept by ChartScout.
- Apps marked kids-safe send no device model and no event trail, and ChartScout keeps no country for
  them. Until the SDK first hears from ChartScout it acts as kids-safe.

It stores two small files in the app's Documents directory: `chartscout_state.json` and
`chartscout_settings.json` (remote settings, promos and links), and promo images you load in the
Caches directory.

## Store privacy forms

For ChartScout itself (add whatever your other SDKs collect):

- **App Store privacy label**: Crash Data and Product Interaction, used for Analytics, **not linked
  to the user** and **not used for tracking**.
- **Google Play data safety**: App info and performance > Crash logs, and App activity > App
  interactions; collected, not shared, encrypted in transit, used for Analytics. No identifiers.
- **Apple privacy manifest** (iOS builds): add Crash Data and Product Interaction to your app's
  manifest, **not linked**, **not used for tracking**, for Analytics. ChartScout's Lua code calls
  none of Apple's required-reason APIs.

## As a self-hosted plugin (not tested yet)

The plain file above is the supported way. If you would rather load it as
`require("plugin.chartscout")`, `plugin/build.sh` builds a flat `data.tgz` holding
`plugin.chartscout.lua` (a copy of `chartscout.lua`) and `plugin/metadata.lua`. Host it and list it
in `build.settings`:

```lua
settings = {
    plugins = {
        ["plugin.chartscout"] = {
            publisherId = "com.chartscout",
            supportedPlatforms = {
                iphone = { url = "https://example.com/plugin.chartscout/data.tgz" },
                android = { url = "https://example.com/plugin.chartscout/data.tgz" },
                ["mac-sim"] = { url = "https://example.com/plugin.chartscout/data.tgz" },
                ["win32-sim"] = { url = "https://example.com/plugin.chartscout/data.tgz" },
            },
        },
    },
}
```

For local use, put the archive at `Solar2DPlugins/com.chartscout/plugin.chartscout/<platform>/data.tgz`
(`~/Solar2DPlugins` on macOS, `%APPDATA%\Solar2DPlugins` on Windows). This layout follows Solar2D's
self-hosted plugin guide but has not been tried in a Solar2D build.

## Notes

- Runs in the Solar2D Simulator, and builds started with `dev = true`, are sent marked as
  development. ChartScout still answers (remote settings, kids-safe) and shows that the app was
  heard from, so you can check your setup, but it keeps none of their usage or crashes. Leave `dev`
  off in store builds. Relaunching in the Simulator is not reported as an `AppExit`. Development
  runs keep their own files, so a test build on a device never uses up the real app's counts.
- When the app version is empty (as it can be in the Simulator) it is sent as `0` unless you pass
  `appVersion`.
- Every call catches its own errors; the SDK never stops your app.

## Tests

The tests run the SDK against stand-ins for Solar2D's `json`, `network`, `system`, `Runtime`,
`timer` and `display`. No Lua install is needed: they use [fengari](https://github.com/fengari-lua/fengari) (Lua in
JavaScript) and [luaparse](https://github.com/fstirlitz/luaparse) (to check the file is Lua 5.1),
installed anywhere outside this repository:

```
npm install --prefix C:\Temp\lua-tools fengari luaparse
$env:NODE_PATH = "C:\Temp\lua-tools\node_modules"      # bash: export NODE_PATH=...
node tests/run.js
```

With a Lua 5.1 or later interpreter you can also run `lua tests/test_chartscout.lua` from the
repository root.

## License

MIT. Copyright (c) 2026 Eggroll Games, LLC.
