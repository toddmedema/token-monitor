# Bionic Token Monitor

Native macOS menu-bar widget for **[LM Studio Bionic](https://bionic.lmstudio.com)** — the local-LLM agent harness.
It tracks your token metrics in real time: current and average generation speed
(tokens/sec), tokens today / total, estimated dollar value, per-model statistics,
a daily / weekly / monthly / yearly usage chart, and a recent-calls feed.

It works with **any model you load into [Bionic](https://bionic.lmstudio.com)** — no per-model setup. Token
counting uses each model's own `tokenizer.json` (BPE), with a character-count
heuristic fallback for models that ship none.

## Screenshot

<img src="screenshot.png" alt="Bionic Token Monitor — Overview" width="360" />

- Pure Swift + SwiftUI (`MenuBarExtra`) — no Python, no browser, no network beyond `127.0.0.1`
- Reads Bionic session journals **read-only** — never writes to Bionic's data
- Zero third-party dependencies; builds with plain `swiftc` (Xcode Command Line Tools)

## Features

- **Overview** — hero current tokens/sec (labelled "current speed", summed
  across parallel requests) beside a
  "today" block with average speed, combined speed (parallel requests add up),
  peak speed and total run time. A 3×2 icon
  grid: tokens today, tokens (all), estimated $ value, calls today, top model
  today and loaded-model context window (hover either for full details). Below,
  a usage bar chart with a Daily / Weekly / Monthly / Yearly range switcher, and
  the last few calls with column headers (speed, tokens, model, duration, time).
- **Live status** — menu-bar label + in-app phase indicator
  (Generating / Tool running / Idle) driven by the journal's activity gaps,
  the server log and the model engine's GPU use. While requests are generating,
  however long they take, the newest finished speed stays on screen with a
  generating marker (`⚡︎`). When idle for more
  than a minute the menu bar shows `● idle` instead of a stale speed number.
- **Models** — one accordion per model you have used, sorted by recent use:
  call count, total tokens, average speed, estimated $, tools used, first/last
  used. New models appear automatically as you use them.
- **Dynamic model discovery** — tokenizers are discovered from your models root
  (`~/.lmstudio/models/<publisher>/<model>/tokenizer.json`); models without one
  fall back to the `chars/3.5` heuristic and are marked as estimates.
- **Pricing editor** — per-model input/output $ per 1M tokens with a default
  price, searchable, add/edit/delete, auto-saved as you type.
- **Settings** — start-at-login toggle, data export, Bionic root, models
  root, API base, sub-session inclusion, speed gap threshold; auto-saved.
- **About** — version, creator info, and the Check for Updates button.
- **Start at login** — Settings toggle registers the app as a macOS login item
  (ServiceManagement); macOS handles any approval prompt.
- **In-app updates** — About tab → Check for Updates compares the running
  version against `version.json` in this repo. If a newer release exists it
  offers to download the latest release zip, replace the app in place
  (login item and permissions survive the swap) and relaunch itself.
- **Data export** — one-click JSON export of the current stats to the Desktop.
- **CLI** — environment check, JSON dump, state reset, and a BPE self-test
  (see below).

## How it works

1. **Data source** — for each Bionic project, the app opens the session journal
   `<bionicRoot>/projects/<project>/.internal/ng-sessions.sqlite` as a
   read-only SQLite database (WAL-safe: prefers `mode=ro`, falls back to a
   read-write handle with `PRAGMA query_only = ON`).
2. **Incremental scan** — `state.json` stores per-session scan frontiers and a
   cache of per-entry metadata (model, tokens, timing, tools). On each tick the
   scanner walks only new journal entries. All aggregates are **derived** from
   the entry cache (never mutated incrementally), so replays, forks, and
   shared chains cannot double-count.
3. **Token counting** — for each entry the model's BPE `tokenizer.json` is
   loaded and counted exactly; if the tokenizer is missing, `chars / 3.5` is
   used and the entry is flagged as an estimate.
4. **Speed & phase** — per-call speed = tokens / generation seconds, with a
   configurable gap threshold (`maxGapSecondsForSpeed`, default 1800 s) that
   splits stalls. A second guard, the **plausible-speed ceiling**
   (`maxPlausibleTps`, default 1000 t/s), discards entries whose implied speed
   exceeds it: Bionic batch-flushes journal entries on session replay/sync with
   millisecond spacing, which would otherwise produce impossible readings in
   the millions of t/s. Raise the ceiling on very fast hardware if real speeds
   get dropped. The phase (generating / tool running / idle) comes from the
   live journal tail plus polling the Bionic local API
   (`http://127.0.0.1:1234/api/v0/models`).
   The journal records a reply only once it is finished, and some runtimes log
   nothing while generating, so the app also reads from the I/O registry how
   much GPU time processes under LM Studio's folder (`~/.lmstudio`) used. At 20%
   or more it shows generating, however long ago the request started.
   **Combined speed** is all generated tokens divided by the wall-clock time
   during which at least one request was generating, with overlaps counted
   once, so two parallel 30 t/s requests read as 60 t/s. It combines two
   sources, counting a call seen by both once:
   - journal replies from every session, sub-sessions included whatever the
     sub-session setting says. The window runs from the preceding message to
     the reply, so it includes prompt processing; the token count is Bionic's
     own.
   - `omlx` completion lines in the server log (including API calls), timed as
     `tokens / logged tok/s`. Log timestamps are whole seconds, so their
     overlap edges are only accurate to about 1 s.

   The headline and menu bar cover the 5 minutes up to the newest finished
   request; the "today" row covers the whole day. Both update as requests
   finish, since neither source reports progress mid-request. The today figure
   is wall-clock based, so a request left open while the Mac slept lowers it.
5. **Money** — estimated $ uses input and output prices where the server log
   provides prompt-token counts. Journal-only calls lack prompt counts, so
   their estimate includes generated-token cost only. For local models this
   is a comparison aid, not a billing figure.
6. **Persistence** — config and scan state live in
   `~/Library/Application Support/TokenMonitor/` (`config.json`,
   `state.json`). A template config is written on first launch; everything else
   can be edited from the Settings tab.

## Requirements

- macOS 13+ on Apple Silicon (arm64)
- Xcode Command Line Tools: `xcode-select --install`
- LM Studio Bionic (running, or at least with existing session history)

## Build & run

```sh
./build.sh                 # build Bionic Token Monitor.app and launch it
./build.sh --no-open       # build only
./package.sh               # build plus versioned ZIP download package
```

The app runs in the menu bar (no Dock icon). Quit from the power icon at the
top-right of the widget, or `pkill BionicTokenMonitor`. The refresh icon next
to it forces a full journal rescan.

The binary is ad-hoc codesigned (not notarized). On your own machine that's
fine; if you copy the app to another Mac, Gatekeeper will ask — right-click →
Open, or `xattr -dr com.apple.quarantine "Bionic Token Monitor.app"`.

### Releasing a new version

1. Bump `APP_VERSION` in `build.sh` and set `version.json` to the same version.
2. Run `./package.sh`. It creates `Bionic-Token-Monitor-X.Y.Z.zip`, containing
   `Bionic Token Monitor.app`, plus the legacy `BionicTokenMonitor.zip` alias
   used by older installed versions.
3. Publish both ZIP assets with the release:
   `gh release create vX.Y.Z Bionic-Token-Monitor-X.Y.Z.zip BionicTokenMonitor.zip --title "vX.Y.Z" --notes "..."`

Existing users then see the new version in About → Check for Updates and can
self-update in place.

## CLI

The same binary doubles as a CLI tool:

```sh
BIN="Bionic Token Monitor.app/Contents/MacOS/BionicTokenMonitor"

$BIN --doctor        # check Bionic root, journal layout, tokenizers, state
$BIN --dump          # one scan + derived stats as JSON (validation/baselines)
$BIN --rescan        # clear scan state; next launch full-scans the journal
$BIN --selftest corpus.jsonl [tokenizer.json]
                     # print "<line> <token count>" per corpus line
```

`--selftest` is how the BPE implementation is validated:
`tools/check_selftest.py` compares the app's counts against the Hugging Face
`tokenizers` library on a corpus and requires a 100% exact match. A synthetic
starter corpus is provided as `corpus.sample.jsonl`
(`cp corpus.sample.jsonl corpus.jsonl`).

## Development tools (`tools/`)

- `make_corpus.py` — extract a tokenization test corpus from the journal.
- `check_selftest.py` — verify the app's BPE against HF `tokenizers`
  (needs a venv with `tokenizers` installed).
- `analyze_journal.py` — ad-hoc journal exploration (schema walk, entry dumps).

## Configuration

`~/Library/Application Support/TokenMonitor/config.json` (template below; all
fields optional, defaults in parentheses). Can also be overridden per launch via
`TOKEN_MONITOR_BIONIC_ROOT` / `TOKEN_MONITOR_MODELS_ROOT` environment variables.

| Field | Default | Meaning |
|---|---|---|
| `bionicRoot` | `~/.lmstudio/apps/bionic` | Where Bionic stores projects/journals |
| `modelsRoot` | `~/.lmstudio/models` | Where model folders + `tokenizer.json` live |
| `apiBase` | `http://127.0.0.1:1234` | Bionic local API for live model state |
| `includeSubSessions` | `false` | Count sub-agent sessions too |
| `maxGapSecondsForSpeed` | `1800` | Idle gap (s) that splits a generation for speed math |
| `maxPlausibleTps` | `1000` | Speed ceiling (t/s) for artifact detection — entries implying a faster speed are excluded from peak/average/run time (batch-flushed journal entries); raise for very fast setups |
| `pricing` | `_default: 0.60 / 2.40` | Per-model `{inputPerM, outputPerM}` |

## Limitations

- **Apple Silicon only** — the build targets `arm64-apple-macosx13.0`; no Intel build.
- **Bionic-dependent** — there is no data without Bionic session journals; if
  Bionic changes its journal schema the parser may break (`--doctor` reports the
  expected layout, and a rescan recovers from partial damage).
- **Money is an estimate** — it only means what you configure it to mean; useful
  for comparing models, not for invoicing.
- **Heuristic fallback** — models without `tokenizer.json` get `chars/3.5`
  counts and are marked as estimates in the UI.
- **Ad-hoc signed, not notarized** — Gatekeeper friction when distributing
copies to other Macs.
- **Live speed is sampled** — phase/speed come from polling, not hard
  real-time signals. The speed itself only moves when a request finishes.
- **GPU activity is per engine, not per request** — a busy engine shows as
  generating even if the request it is working on never finishes. Engines that
  run from outside `~/.lmstudio` aren't seen.

## Project layout

```
Sources/
  App.swift       UI (menu bar, tabs, charts, settings, about)
  Metrics.swift   Scanner, stats, state persistence (no UI)
  Journal.swift   read-only SQLite wrapper + journal walk
  BPE.swift       BPE tokenizer (validated 100% vs HF tokenizers)
  ByteTable.swift byte -> token id helpers for BPE
  LiveAPI.swift   Bionic local API polling
  EngineActivity.swift  model engine GPU use, from the I/O registry
  Pricing.swift   config model + paths
  main.swift      CLI dispatch (--doctor/--selftest/--rescan/--dump) + app entry
build.sh          swiftc build + .app bundle + Info.plist
version.json      latest published version (read by the in-app update check)
tools/            Python dev/verification scripts
config.example.json
corpus.sample.jsonl
```

## Creator

Built by **Annindya Das** · © 2026
