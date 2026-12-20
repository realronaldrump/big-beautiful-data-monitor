# Big Beautiful Data Monitor

<img src="Branding/Logo.png" width="240" alt="Big Beautiful Data Monitor glass-wave logo">

A native Mac menu bar app for seeing how much internet data your Mac uses and which apps use it, with a calm, visual interface.

The [product specification](SPEC.md) describes the experience; [App](App/) is the menu bar app and [Engine](Engine/) is the Swift package with the monitoring engine and storage. Requires macOS 26 or later and Swift 6.2. Everything stays on this Mac: no account, no cloud, no VPN, no permission prompts.

Logo artwork and its generation prompt are in [Branding](Branding/).

## Using it

- **Menu bar.** The small wave rises and falls with live activity. Download speed (↓) is above
  upload speed (↑). Click it to open the panel. The numbers can be turned off in the ⋯ menu.
- **Panel.** Live download and upload speeds, a daily total and the name and icon of the app using the most data, a ribbon
  of the last minute (downloads above the line, uploads below), and the apps active right now.
  Hover the total or its app label for today's downloaded and uploaded amounts; hover the ribbon for
  that second's speed, hover an icon for its name and today's amount. Click an icon for details.
- **Open monitor** shows both speeds in the header across all four views. Downloads are teal and uploads
  are purple. In a narrow window the arrows and rates stack to keep both visible.
  - **Now** shows active apps around a ripple that responds to live activity. Busy apps swell, idle
    ones fade, and hovering holds a bubble steady for inspection. The center names the leading
    identifiable app and shows downloads and uploads on hover. Click the total here or in the
    menu bar panel to jump to today’s Day view.
  - **Day** shows a ring of local hours with midnight at the top. Hover for the hour’s amount.
    Click a petal or **Explore hours** to see downloads, uploads, the full app list and the busiest
    minute or a recording gap. Use the arrows to step between recorded hours. The disclosure control
    shows each app’s split. Click an app name for its history. **All day** returns to the day.
    Up to three Moments describe a gap or spike, unusual activity, usage while away or the daily comparison.
    Click a Moment to investigate it, or hover and click × to dismiss it.
  - **Month** shows one circle per day, sized by that day’s total. Hover for the daily breakdown,
    click a day to open it or click the hotspot amount to open the filtered Apps view.
  - **Apps:** every app's data for a period, with the period's total on top. Click the period's name
    to choose a day, week, month, year, all time or a custom range of days; the arrows step to earlier
    or later ones. Click a column title to sort by name, downloads (↓), uploads (↑) or total; click it
    again to reverse the order. Hover an app to see its share of the total; click it for details.
    Switch between **All data**, **Hotspot** and **While away** to filter the totals and the app list.
    Comparisons for periods in progress use completed local hours. The previous period must be covered by history.
    Click an app to open it for that same period and filter. Switch between days, weeks, months, years
    and all time, or click a date for the hourly breakdown. **Original selection** restores the starting context.
- The panel’s **⋯ menu** controls Open at login, Show download and upload speeds in menu bar, Reset data and Quit.
- Shortcuts while the window is in front: ⌘1 to ⌘4 switch views; ⌘W closes the window.

## Where things live

- The app: `/Applications/Big Beautiful Data Monitor.app`
- Its history: `~/Library/Application Support/Big Beautiful Data Monitor/Usage.sqlite`
  (minute detail for 30 days, hourly totals and recording interruptions kept until reset).
  If saving fails, the app retries automatically and attempts to keep a local Usage.sqlite.pending file
  alongside the database. A quiet menu bar dot and a status line in the panel indicate trouble.

## Rebuilding after a change

In Terminal, from this folder:

```bash
./install.sh
```

Or in Xcode: open `App/Big Beautiful Data Monitor.xcodeproj`, pick **DataMonitor** in the scheme menu at
the top of the window, then choose **Product › Run**. (That runs a development copy from Xcode's build
folder; `install.sh` is what puts the real one in Applications.)

## Removing it

1. Click the wave, then **⋯ › Quit**.
2. Drag `Big Beautiful Data Monitor` from Applications to the Trash.
3. Optionally delete the folder `~/Library/Application Support/Big Beautiful Data Monitor`.
4. If it still appears under **System Settings › General › Login Items & Extensions**, remove it there.

## How it measures

The Mac’s physical network counters give the total each second, including local network transfers.
Live rates divide the bytes in the last few readings by the time they actually covered.
They update every second, including with all windows closed. Recording gaps never count as live speed.
When the panel is closed and the main window is closed, minimized or fully covered, only the menu bar
receives live display updates. Recording continues. The next visible view refreshes from the latest saved
and in-progress minutes.
A long-running `nettop` samples apps every second with a window open and every 10 seconds otherwise.
It finishes the current sample before changing speeds, so opening the window can take up to
10 seconds to refresh the app breakdown. The total keeps updating every second.
The same reconciliation runs for pending and saved minutes, separately for each network. The app
shares estimated packet headers by usage. Per-app amounts are estimates. Hotspot activity uses
the expensive-path signal from macOS. While away uses minutes without keyboard or mouse input.

Backblaze runs its upload workers outside the main app. The monitor recognizes their package
paths and uses the installed Backblaze name and icon. If a worker finishes before the next
sample, its exact helper name can still identify it. Backblaze Restore keeps its own history.
Creative Cloud's external package helpers are recognized by their exact Adobe install paths.
A generic “Setup” name alone cannot identify an installer. The monitor remembers owners seen in
the initial snapshot and quiet readings so it can recognize workers that quit before their last transfer is reported.
It also recognizes Mac Help, Translation, Tips, Apple Account, Adobe licensing and several command-line tools.

The top app is the busiest identifiable application. If none can be identified, a named service
may appear instead. Summaries separate recording gaps from other unclear sources.

- **Unrecognized apps** covers process activity the Mac reported without a recognizable owner.
- **Unmatched traffic** is the remaining difference after accounting for apps, headers and relays.
- **During a recording gap** is the counter change detected on resume. It counts toward totals
  when observed, but has no known app, network or transfer time and never drives the live speed.
- Older combined “Mac system” amounts stay under **Source unclear**. A gap in retained legacy
  minutes marks the first minute after a break. Its total cannot tell us how much moved during the break.

For unresolved samples the monitor keeps the short name reported by macOS and raw directional
counts with the 30-day minute detail, locally. It records no command lines, executable paths for
these samples, or network addresses. These diagnostic counts never add to the measured totals.
`engine-probe --report --pids` includes today's unrecognized names for local investigation.

### Recovering older Backblaze usage

Earlier versions discarded the names of unidentified workers. On a Mac with old history,
`Tools/repair_backblaze.py` can estimate past backup usage from local Backblaze transfer times
and sizes. The monitor itself never reads backup logs. Reconstructed history appears under
**Backblaze**, with a cutoff shown in app details. Later samples use live worker attribution.

To preview a repair on an unrepaired database, run

```bash
/usr/bin/python3 -B Tools/repair_backblaze.py "$HOME/Library/Application Support/Big Beautiful Data Monitor/Usage.sqlite"
```

To apply it once, quit the monitor, add `--apply` to that command and reopen the app.
The tool makes a verified SQLite snapshot in the database’s `Backups` folder before writing.
It moves only supported upload-heavy activity out of the two old unknown categories. It skips
recording gaps and keeps each network’s totals and while-away amounts intact. The repair
doesn't save file names, and rerunning it leaves repaired history unchanged.

### Recovering older Creative Cloud downloads

The separate offline tool `Tools/repair_creative_cloud.py` takes a database path and previews matches
against the local Creative Cloud download log. Only substantial download-heavy minutes in the old
Unrecognized apps group that overlap completed package transfers are considered. Check concurrent
activity before applying estimates. Open downloads, overnight transfers and recording gaps are skipped.
It uses the same `--apply`, snapshot and verification process as the Backblaze repair.

### Other measurement details

Unusual activity compares an app with the preceding week’s recorded days at the same point in the day.
It requires three recorded days, a nonzero baseline, at least double its average and at least 100 MB extra.

Proxies and VPN tunnels such as AdGuard and Tailscale resend other apps' traffic through their own
connections, so `nettop` sees those bytes twice. The app recognizes them from their network extension
type and counts them last: the app that asked for the data keeps it, and the proxy or tunnel only gets
what nothing else explains (its own updates, or tunnel traffic no app can be matched to).

Notes from building it on macOS 27, where the spec's assumptions did not hold:

| Spec said | What actually happens | What the app does |
|---|---|---|
| `NET_RT_IFLIST2` gives 64-bit totals | Only the low 32 bits, rounded to 1 KB | Reads `net.link.generic.ifdata`, exact to the byte |
| Read `nettop` through a pipe | Output arrives in 6-second clumps | Runs it on a pseudo-terminal |
| (not covered) | `nettop` spins at ~140% CPU when its input is closed | Gives it an input that never closes |
| (not covered) | An orphaned `nettop` keeps running after a crash | Ties it to the app; the kernel stops it |
| `nettop` defaults are fine | It also counts traffic that never leaves the Mac | Adds `-t wifi -t wired` |
| `proc_pidinfo` works for all processes | Refused for other users' processes | Uses the `kern.proc` sysctl |

The engine has its own command-line probe and tests:

```bash
cd Engine && swift test
```

```bash
Engine/.build/release/engine-probe --report
```

Run `./Tools/check_background.sh` from the project root to check the real display model with a
temporary database and synthetic readings. The check verifies that a background tick updates the
menu bar without invalidating hidden views, then verifies that reopening shows the correct totals.
