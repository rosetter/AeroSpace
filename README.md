# AeroSpace (personal fork)

A personal fork of [nikitabobko/AeroSpace](https://github.com/nikitabobko/AeroSpace) — an i3-like
tiling window manager for macOS — carrying a small set of modifications I find useful. Some are
ported from community forks (credited below), some are original. Everything else works exactly like
upstream; see the [upstream docs](https://nikitabobko.github.io/AeroSpace/guide).

Branch layout: one branch per feature (`persistence`, `layout-commands`, `tab-fix`, `max-width`,
`focus-tweaks`), based on upstream `main` and merged into `integration`. Feature branches are
rebased onto upstream releases and dropped individually if upstream ships its own version.

## Modifications from others

- **Window layout persistence** — ported from [webdz9r/AeroSpace](https://github.com/webdz9r/AeroSpace).
  The full layout (tiling trees, pane weights, floating windows, visible and focused workspaces) is
  saved to disk and restored on startup, so restarting AeroSpace no longer collapses every window
  onto one workspace. Gated by the `restore-windows-on-startup` config option (default `true`).
- **Native macOS tab handling** — 4 commits applied from [lucasoskorep/AeroSpace](https://github.com/lucasoskorep/AeroSpace).
  Background tabs of native macOS tab groups are no longer tiled as phantom windows; the active tab
  keeps the group's tiling slot when you switch tabs. Windows on inactive macOS Spaces are suspended
  and restored to their slot instead of being forgotten.
- **`max-window-width`** — ported from [MintCollector/AeroSpace](https://github.com/MintCollector/AeroSpace).
  Caps the width of horizontally tiled windows; capped windows are centered as a group. Accepts a
  single number or a table keyed by the number of top-level columns
  (`[max-window-width]` / `1 = 1536`). Replaces the old rewrite-gaps-and-reload shell hack.
- **Focus tweaks** — ported from [MintCollector/AeroSpace](https://github.com/MintCollector/AeroSpace).
  `no-focus = true` on `[[on-window-detected]]` rules stops matched windows from grabbing focus when
  they appear (so an app opening a window on another workspace doesn't switch you to it), plus
  suppression of macOS's automatic cross-workspace focus jump after closing a window.
- **Window matching semantics** — from [pfilipp/aerospace-layout-manager](https://github.com/pfilipp/aerospace-layout-manager)
  (design only, reimplemented in Swift). When a saved window's CGWindowID is gone (app relaunched or
  machine rebooted), it is matched by bundle id and a title ladder: exact → substring →
  case-insensitive → first window of the bundle. Used by both startup restore and `load-layout`.

## Local modifications

- **`save-layout` / `load-layout` commands** — `save-layout [--workspace X] [--file F]` serializes
  all workspaces (or one) to a JSON file, including pane weights and window identity;
  `load-layout [--workspace X] [--file F]` restores it, matching windows by CGWindowID first and by
  bundle id + title otherwise — so a layout survives closing and reopening the apps. Unmatched
  windows are skipped; rerun `load-layout` after slow apps finish opening.
- **Persistence schema v2** — saved windows carry bundle id and title (gathered asynchronously from
  AX and cached), enabling the second-chance matching above.
- **Robustness fixes** found while integrating the ports: a quit-time deadlock when suspended
  windows are present (AX termination helpers could block the main thread forever); just-closed
  windows being misclassified as inactive-Space windows due to a stale CGWindowList snapshot; saved
  tiling slots going stale when a layout restore rebuilds the tree (could lose a window or crash);
  registration attempts against already-terminated apps.
- **Destroy-jump suppression hardening** — same-app scoping, longer suppression window, and
  immediate focus bounce-back on app activation (see known issues).

## New options and commands (quick reference)

| Addition | Where | What |
| --- | --- | --- |
| `restore-windows-on-startup` | config, top level | Restore the window layout at startup (default `true`) |
| `max-window-width` | config, top level | Cap tiled window width; int or per-column-count table |
| `no-focus` | config, `[[on-window-detected]]` | Matched windows don't grab focus when they appear |
| `save-layout [--workspace X] [--file F]` | CLI | Serialize layout to a file |
| `load-layout [--workspace X] [--file F]` | CLI | Restore layout from a file |

## Known issues

- Closing the last window of an app can still switch to that app's window on another workspace in
  some cases (upstream [#1097](https://github.com/nikitabobko/AeroSpace/issues/1097),
  [#854](https://github.com/nikitabobko/AeroSpace/issues/854)) — the suppression here reduces but
  doesn't eliminate it.

## Building

Same as upstream: `./build-debug.sh` builds a debug binary into `.debug/` (run it from Terminal.app
so the accessibility prompt is attributed to Terminal), `./install-from-sources.sh` builds and
installs a release bundle. See `dev-docs/development.md`.
