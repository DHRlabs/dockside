<p align="center">
  <img src="docs/hero.png" alt="Dockside beside the macOS Dock" width="900">
</p>

# Dockside

**The empty space beside your Dock, put to work.**

On most Macs the space on either side of the Dock sits empty and forgotten. Dockside puts something useful there: a small glass bubble with your AI usage on the left, and a strip with live system stats on the right. Glance down, know where you stand, get back to work.

Dockside is a native macOS app with a Settings window and a quiet presence beside the Dock.

## What it shows

### AI usage

<img src="docs/usage.png" alt="AI usage meters" width="520">

The weekly percentage is the largest number in each cell. The white tick shows how much of the weekly window has elapsed. The smaller five-hour percentage appears when the account reports that window.

- **Claude** five-hour and weekly usage, with each seat recognizable by its icon tint. The overlay shows Fable when that seat reports it.
- **Codex** five-hour and weekly usage, plus available banked resets, from the local Codex CLI.
- **Gemini** five-hour and weekly usage from the local Antigravity CLI.
- The normal and compact bubbles show the Claude, Codex, and Antigravity marks. A feed account with `"maker": "Anthropic"` uses the same Claude mark. Other custom feed accounts use their configured color. Hover and VoiceOver give the full account names.
- Hover for weekly pace projections, reset times, and a seven-day reset timeline.

### System stats

<img src="docs/stats.png" alt="System stats strip" width="520">

- CPU, GPU, and RAM gauges, plus CPU temperature.
- A Show desktop button at the outer end of the strip.
- Readings ease toward new values instead of jumping.
- Stats hide beside a side Dock; app buttons stay.

### Both, beside the Dock

<img src="docs/strip.png" alt="Dockside on both sides of the Dock" width="900">

## Features

- Sizes itself to the Dock and follows its position.
- Hides and shows with the Dock, including in full-screen apps.
- Four themes: **Rounded Ticks**, **Glass**, **Material**, and **Pixel**. Choose one in Settings or the right-click **Theme** menu.
- A compact layout kicks in automatically when the room beside the Dock gets tight, using smooth solid vertical capsules (thin five-hour bar beside a wider weekly bar) with a bright fill cap and pace tick.
- CPU and GPU render as centered split-orbit halo rings that warm amber at 80%, orange at 92%, and glow red at 100%; if either stays pinned at 100% for 5 seconds, a white-hot comet sweeps the ring until load drops.
- RAM and swap have separate gauges. The hover overlay includes a minute of CPU, GPU, RAM, and temperature history with peak values, swap, and top apps.
- Respects light and dark appearance and Reduce Transparency.
- Launch at Login is available in Settings and the right-click menu.

## Install

### Download

1. Get the latest DMG from [GitHub Releases](https://github.com/DHRlabs/dockside/releases/latest).
2. Open it and drag Dockside to Applications.
3. The app is not notarized, so the first launch needs right-click, then **Open**. Or open **System Settings > Privacy & Security** and choose **Open Anyway**.
4. Grant Accessibility when asked. Dockside needs it to find where the Dock is and how big it is.

### Build from source

Requirements: macOS 14 or later and the Xcode Command Line Tools.

```sh
git clone https://github.com/DHRlabs/dockside.git
cd dockside
bash Scripts/build.sh
cp -R build/Dockside.app /Applications/
```

To make a DMG yourself: `bash Scripts/package-dmg.sh <version>` writes `build/Dockside-<version>.dmg`.

## Using Dockside

- Each AI Usage bubble cell shows the account icon and banked reset count top left, the weekly percent top right, one full-width weekly bar with a white tick for the share of the window that has elapsed, and, when the account has a five-hour window, a thinner five-hour bar with its own tick underneath. An account with only a five-hour window is tagged `5h`. Spark's cell puts its bolt and average decoding speed on top, marked `avg`, its lane blocks on the weekly bar's row, and its phase or state (`Decoding`, `Idle`, `offline`) with `tok/s` below; an average that is not being decoded right now is dimmed and carries its age (`Idle · 5m`, `Prefilling · 2m`, `offline · 1h`, `stale · 1h`). While prefill runs the area below the lanes holds two smaller rows: the phase (`Prefill-throttled` in amber, or `Prefilling`) with `tok/s`, then the live rates (`decode 10.4 · pre 812`, or `dec 10.4 · pre 812` where that does not fit). The cells are small, so they make these deliberate omissions, all covered by the hover card, the zoomed card and VoiceOver: the normal cell says only `avg`, not which average, and drops `avg` when a long number and a waiting count leave no room; a small compact cell shows `avg tok/s` under the number, gives up `avg` before `tok/s` when an age is shown, and writes `off` for `offline` when tight; while throttled it moves `tok/s` beside the number (`t/s` if very long, with smaller type when even that does not fit), writes `throttled` under it, and shows neither `avg` nor the live rates. A very long number shrinks to fit the compact cell.
- Hover the bubble for a card per account: a trajectory chart of the week so far against even pace with a dotted projection to the reset, a five-hour row, a Fable row when the account reports it, banked reset expiries that wrap onto more rows as needed, and the local reset time. Spark's card charts live decoding and prefill samples (15 minutes by default, up to 2 hours in Settings): the estimated decode speed prefill took rests on zero in amber, with decode in green stacked on top of it (only amber shows while only prefill runs), under the average decoding speed across lanes and its current phase (`Decoding`, `Prefill-throttled`, `Prefilling`, `Idle`). The line drops sharply to zero and breaks wherever Spark was neither decoding nor prefilling or was not heard from, and hovering on a break shows no speed. The estimate is each prefill `tok/s` times a factor taken from Ladder's window when the sample is read: `(clean_avg_tps - mixed_avg_tps) / mixed_avg_prefill_tps`, else `clean_avg_tps / prefill_avg_tps`, else one eighth, always held between 0.05 and 0.35. A reading taken just before a failed poll was noticed is plotted after that break. Per-lane and prefill detail are in the zoomed Throughput card and chart tooltip. A Weekly Resets timeline sits below the cards: each badge stands at its true reset time on a vertical stem, and badges that would touch stack on the next tier up. The trajectory charts draw the real usage line. Dockside keeps a point when use moves by half a point after five minutes, at once when it jumps 2 points, and every 20 minutes otherwise, at most 240 per account across weekly and Fable, in `usage-history.json` beside `last-feed.json`. A feed may also send each window's measured points as `"series": [[unixSeconds, usedPercent], ...]`; Dockside merges them with saved measurements and keeps the newer observations when timestamps are close. Weekly and Fable share the cap, and each keeps its earliest and latest measurements when thinned. A week tracked since its start draws as one solid curve, and a week tracked only since midweek draws a faint dashed lead-in before its solid measured curve. The file holds numbers and a hash of where each reading came from, never the feed URL or the Claude organization ID. Dockside saves the latest usage between chart points and remembers mid-window resets across restarts, so stale feed points cannot restore usage from before a reset. A window reset, a new feed URL, or a change between this Mac's own readings and the feed also clears the account's points, and choosing another Claude organization clears Claude's.
- Hover the System Stats strip for the past minute of CPU, GPU, RAM, and temperature, plus swap and the top apps for CPU, GPU, and memory.
- Click any tile in a hover overlay to zoom into it. The card grows out of the tile with a short animation (skipped when macOS Reduce Motion is on), and the hover window keeps the same size and place while it zooms in and out: the AI Usage overlay is 644 points wide for any number of tiles, and a zoomed card taller than the window scrolls inside it. A tile clicked in a scrolled overview grows from where it sits on screen, and leaving the zoom returns the overview to the same scroll position. Pressing Esc mid-animation reverses from the card's current size instead of jumping to an end. Esc, the **← All** or **← All stats** pill, or moving away returns. An account tile, Spark tile, or Weekly Resets badge opens a larger chart with a hover crosshair and tooltip, plus a rail of detail cards: pace, per-machine tokens, draw guard, banked resets, and past windows for an account (when the feed sends them), and throughput, queue, model, and lanes for Spark. The System Stats overlay is 520 points wide in both views. A System Stats tile opens a 60-second chart with live, peak, average, and low readings and a breakdown (top apps, memory split, or thermal state).
- **Spark Lanes** in Settings → General is **Auto** (the lanes Spark reports) or a fixed 1 to 16. Lanes are always evenly spaced. A solid green `+N` pill beside the bolt counts sessions waiting for a lane plus busy sessions past the last lane shown. **Spark History** sets the chart length from 15 minutes to 2 hours (15 minutes by default).
- Right-click either strip and choose **Settings…**. **General** controls which strips run, Spark, login, and Dock alignment. **Accounts & Feed** controls the feed and its account names, which sources each account reads, the Claude organization, account order, and the polling cadence. **Appearance** selects one of four themes. **Resources** controls individual stats, gauge effects, and the temperature unit.
- Settings apply immediately. If both strips are hidden, reopen Dockside from Applications to reach Settings again. Show Desktop remains available when its provider is running and the button fits.
- **Centered** places each strip in the free space on its side of a bottom Dock.

## Requirements and notes

- **Claude meters** read the usage numbers the Claude desktop app already saves on your Mac. You need the Claude desktop app, and Homebrew `zstd` to decode them: `brew install zstd`.
- Set `ClaudeOrganizationID` to select one organization from the desktop cache. An unset or blank value lets Dockside read the latest usage entry for any organization.
- **Codex meters** read rate limits through the local `codex app-server` when the Codex CLI is installed and has account usage available.
- **Gemini meters** read usage through the local `agy` CLI when Antigravity is installed and has account usage available.
- **Local T3 logs** supply Claude's five-hour and weekly numbers from the `rate_limit_event` lines in `~/.t3/userdata/logs/provider`. Dockside reads only the personal Claude instance, never the Bryten seats, and decodes only the usage numbers.
- Local usage works without a separate server or feed. Dockside reads no credentials. The CLIs use their own account sessions.
- CPU, GPU, and RAM come from system counters. Temperature uses CPU sensor keys verified on Apple M5; other hardware may show `--`.
- Accessibility is the only permission Dockside needs.

### Optional usage feed

In **Settings → Accounts & Feed**, enter your Agent Ladder `/api/usage` endpoint or a legacy feed URL and click **Apply**. **Clear** switches to local sources. The existing defaults key also works.

```sh
defaults write com.dhrlabs.dockside UsageFeedURL "https://your-host/usage.json"
```

The URL accepts HTTP or HTTPS. Command-line changes take effect within 15 seconds.

Dockside reads the feed every 15 seconds. It saves decoded readings in `last-feed.json` in Dockside's macOS caches directory and restores them at launch for the same endpoint. Readings still expire at their original reset times.

Turning the feed off and on again restores the saved readings for its endpoint at once. A reply with no accounts, such as a Spark-only reply, never replaces the saved accounts.

Agent Ladder supplies Claude seat display names and optional icon colors through `claude_pool`. Use those display names in `UsageFeedAccounts`. When a seat omits its display name, Dockside uses the pool name, with `Claude` for the personal seat. Other account names are `Codex`, `Gemini`, `Grok`, `DeepSeek`, and `OpenRouter`.

In Agent Ladder's `/api/usage`, a `primary` window without `duration_mins` is the five-hour window and a `secondary` window without it is the weekly one; any other explicit duration is ignored. A `used` value above 100 shows as 100, and a window without `measured_at` takes the top-level `generated_at`. A `claude_pool` seat Ladder has not reported yet shows an empty meter with its Claude icon and color. An Agent Ladder account may also carry top-level `verdict`, `reason`, and `r` (headroom ratio), `machine_usage` (`seven_day` and `five_hour` token totals with a `machines` split and a `history` of past windows), and `draw_guard` (or `spare_draw`); the zoomed account view shows them, each piece is optional, and a malformed one never affects the windows.

The legacy feed uses this shape:

```json
{
  "accounts": [
    {
      "name": "Codex",
      "state": "ok",
      "at": "2026-01-01T12:00:00Z",
      "windows": [
        { "label": "5 hours", "used": 42, "resetsAt": "2026-01-01T15:00:00Z" },
        { "label": "week", "used": 17, "resetsAt": "2026-01-05T00:00:00Z" }
      ]
    }
  ]
}
```

- `name` is matched case-insensitively against the configured account names. `state` must be `ok` for the reading to count.
- `at` is when the numbers were taken. `used` is a percentage from 0 to 100. `resetsAt` is when the window resets. Dates are ISO 8601.
- The five-hour window accepts `5 hours` or `five_hour` and appears as `<name> 5h`. The weekly window accepts `week` or `seven_day` and appears as `<name>`.
- A window labeled `primary` or `secondary` uses `durationMins` to select the meter. Use `300` for five hours or `10080` for a week.
- An optional `Fable`, `fable`, or `seven_day_overage_included` window shows a second weekly number for Fable as `<name> Fable` in the hover card, after the weekly row.
- Dockside keeps each feed account's last valid reading through temporary failures until its reset time.
- An account can include `resets`, an array of `{ "kind": "full", "title": "Full reset", "expiresAt": "2026-12-12T20:00:00Z" }` entries sorted by UTC expiry.
- The header shows the count of unexpired resets in muted text (for example, `↻2`) when it fits in the normal bubble. The hover card lists local expiry dates in every visible stage, and VoiceOver reads the count and dates.

Set the feed account list with the existing defaults key. Enable, disable, and reorder those accounts and the local accounts in Settings.

```sh
defaults write com.dhrlabs.dockside UsageFeedAccounts "Work,Codex"
```

Unset or empty means `Codex` alone. Claude, Codex, Gemini, and Antigravity use their built-in colors. `Grok`, `DeepSeek`, and `OpenRouter` also have built-in colors and stay hidden until the feed carries a current reading for them. Other accounts use the optional `"color": "#RRGGBB"` field or a neutral color when it is missing or invalid. Dockside shifts saturated red and magenta-red feed colors to amber. Every account whose maker is `Anthropic` fills its bars with Claude orange; its optional `color` tints its Claude icon, so each seat stays recognizable at a glance.

Each account reads from every source that is on, and for each window (five-hour, weekly and Fable) the freshest current reading wins. Claude can use the usage feed, the Claude Desktop cache, and local T3 logs. Codex can use the feed and the local Codex CLI. Gemini can use the feed and the local `agy` CLI. Other feed accounts use the feed alone. With no saved choice every source an account can use is on, so a feed that lists Claude, Codex, or Gemini runs beside the local sources. Expand an account in **Settings → Accounts & Feed** to check or uncheck its sources; unchecking all of them shows **No source** and stops polling for that account. The account row's pill shows the source on screen and its age.

**Feed Accounts** in Settings edits `UsageFeedAccounts` as a comma-separated list. **Polling Cadence** (`DocksidePollingCadence`) sets how often sources refresh: **Fast** (default) reads the feed, Claude cache, and T3 logs every 15 seconds and the Codex and `agy` commands every 60; **Balanced** uses 30 and 60; **Calm** uses 60 and 180. Setting changes take effect while Dockside is running.

### Optional Spark status

Dockside uses the `spark` object from `UsageFeedURL` when `SparkStatusURL` is unset or matches the feed URL. Set `SparkStatusURL` to a distinct Agent Ladder `/api/usage` endpoint to poll Spark separately.

```sh
defaults write com.dhrlabs.dockside SparkStatusURL "<Agent Ladder usage endpoint>"
```

The NVIDIA green Spark cell follows the account meters once a reading is available. Its headline number is Agent Ladder's `clean_avg_tps`, labeled `Avg decoding`: total `tok/s` across lanes while Spark decodes with no prefill beside it. Otherwise Dockside shows `active_avg_tps`, every decoding sample, labeled `All-decode avg`, or `Avg with prefill` when the whole window is verified as prefill-throttled (`mixed_samples` positive and equal to `active_samples`). A window average counts only with a positive sample count of its own. When the window holds no samples at all, Dockside shows `last_clean_avg_tps`, or else `last_active_avg_tps` (labeled `All-decode avg`), dimmed with its age, and a dash only when there is neither. Idle and prefill-only polls never dilute an average. It never shows a `0` average, and a speed above 0 and below 0.1 reads `<0.1`.

Whether Spark is decoding now comes from `phase` (`decoding` or `mixed`), not from the running count. A phase, a live rate or the lane inferred from decoding counts only while its reading is less than a minute old, and a reading with no time of its own has none of them. Idle means no running lane and either `phase` `idle` or, with no phase, no live speed: a Spark that is prefilling with nothing running is not idle.

Prefill takes speed from decoding, so while `prefill_tps` is above 0 the tile and zoomed card show one line, `decode X tok/s · prefill Y tok/s`, in place of the model row or the busy and queued counts (a long model name truncates to make room). A `mixed` phase reads `Prefill-throttled`, and a prefill-only one dashes the decode rate. Hover for the active model, the current phase, owned and shared lanes, waiting requests, and the decode and prefill chart. Click to zoom for a phase chip, the per-lane average, the average with prefill (`mixed_avg_tps`), the prefill rate and share, waiting prompt tokens when Ladder reports them, and the chart's peak and low decode speed. Its chart tooltip gives the decode speed, the raw prefill rate and the estimated cost. The zoomed card shows no average of its own beside Ladder's.

A reply that carries any active-decode field, even as `null`, comes from a current Agent Ladder, and Dockside computes no average of its own for it. A native Ladder (`speed_source` omitted or `native`) that sends every average as `null` shows a dash, and no average from an earlier reply stands in. With `speed_source` `counter` or `legacy` and all four averages empty, Dockside shows its plotted average, else the reply's `tps` as `Last reading`. Only a field a reply leaves out is filled from before, and only by a speed measured the same way. An older Ladder that sends none of those fields is averaged by Dockside from the `tps` readings it has plotted (the zoomed card calls this the `chart avg`), counting only readings with a running lane and a new `tps_at` that was not first reported with no lane running, which it remembers while Spark is hidden; with none in the window it shows the last `tps` reading, labeled `Last reading`. One that sends `active_avg_tps` without the clean and mixed split gets the `All-decode avg` label. A burst that finished between two polls (`recent_decode_tps`, `recent_prefill_tps`, `recent_at`, under a minute old) is charted once while Spark is idle, without lighting a lane. The chart starts over when the Spark endpoint or its set of models changes, or when the readings switch between native decode rates and plain `tps`, and a speed measured one way is never carried into a reply of the other kind. The overlay scrolls when the cards exceed the space above the Dock.

Idle time starts with the first idle reading and continues through failed polls until a reading reports activity, including a cached one. When Spark shows nothing live, every surface dims the lanes and keeps the number that was on screen, dimmed with its age: Ladder's average, or an older Ladder's plotted average or cached reading. It shows `--` when there is none. It reads `offline` only when the last reply said Spark was unreachable, and `stale` when Dockside's own information is old: the usage request failed or passed its 12-second total deadline, or `checked_at` is more than three minutes old. The model name shortens before the lane and state text does. Running and waiting counts read `--`, with dashed lanes, when the reading is offline, stale, or carries no time of its own. A reading with zero lanes shows no lane blocks. A partial offline reply keeps the known models and updates each lane count independently when supplied. Displayed ages and the plotted average keep updating while Dockside is visible, even when no poll arrives.

Delete `SparkStatusURL` to return to the usage feed's Spark status. The cell is hidden when neither source supplies a reading.

## Buttons from other apps

Other apps can add buttons to the strip at the right end of the Dock. The wire contract is in [PROTOCOL.md](PROTOCOL.md).

## Development

```sh
bash Scripts/check-compact-layout.sh
bash Scripts/check-feed-accounts.sh
bash Scripts/check-button-reconnect.sh
bash Scripts/check-fable-hover.sh
bash Scripts/check-spark-cell.sh
bash Scripts/check-system-stats.sh
bash Scripts/check-v07-overlay-settings.sh
```

These scripts check compact-layout geometry, local usage and feed accounts, button reconnect, the hover-only Fable rows, Spark polling and rendering, system stats and hover reads, and the v0.7 overlays and Settings window.

## Credits and license

The pace math and the Claude desktop usage read are adapted from [Codenotch](https://github.com/vinzdg/codenotch) by vinzdg (MIT). The temperature reader and memory accounting are adapted from [Stats](https://github.com/exelban/stats) by Serhiy Mytrovtsiy (MIT). See [NOTICE](NOTICE) for details.

Dockside is licensed under the [GNU General Public License v3.0](LICENSE). The adapted MIT code keeps its MIT notices in NOTICE.
