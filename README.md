# Player

![Player in action: the slice visualizer reacting to the music, the song name opening on hover, and the card with controls, sources and queue](assets/demo.gif)

An [Omarchy](https://omarchy.org/) shell plugin for the [cliamp](https://github.com/bjarneo/cliamp) music player, and for media playing in your browser.

- **Bar**: a deck of slanted, slice-shaped visualizer bars that glow with the music. Hover it and the name of what is playing slides open beside it.
- **Card**: the track, transport controls, a source picker (cliamp providers and their playlists) and the queue, plus a section for whatever a browser tab is playing (YouTube and the like).
- cliamp runs headless in the background: no terminal window.

Plugin id: `mavrick.cliamp`.

## Requirements

- Omarchy (the Quickshell-based Omarchy shell).
- [cliamp](https://github.com/bjarneo/cliamp) v3 or newer, on your `PATH`.
- For the browser visualizer: `python3` with `numpy`, and PipeWire's `pw-dump` and `pw-record` (installed with PipeWire on Omarchy).

## Install

```bash
omarchy plugin add https://github.com/0xd3d5ec/omarchy-player.git --enable
```

It goes on the bar in the centre by default. Move it with `omarchy bar put mavrick.cliamp --section left` (or `center`, `right`).

Update later with `omarchy plugin update mavrick.cliamp`, remove with `omarchy plugin remove mavrick.cliamp`.

For the keyboard shortcuts, append [`extras/hypr-bindings.lua`](extras/hypr-bindings.lua) to `~/.config/hypr/bindings.lua` (see [Keyboard shortcuts](#keyboard-shortcuts)).

## Bar

| Action | What it does |
| --- | --- |
| Left / right click on the visualizer | Open or close the card |
| Middle click on the visualizer | Play / pause |
| Scroll on the visualizer | Volume up / down by 1 dB |
| Scroll on the name | Skip: down = next track, up = previous |
| Hover over the visualizer | The name of what plays now (cliamp or the browser) slides open beside it, and closes again shortly after you leave. Click the name to pause / resume, right click for the card. Dimmed while paused; a long name rotates fully round, rests at its start, then rotates again |
| Click while cliamp is not running | Opens the card; its **Start in background** button starts cliamp headless |

The visualizer is always shown. Its slices move while cliamp or the browser the bar follows is playing, and it only does work while the bar is visible.

## Card

Close it with **Esc**, by clicking anywhere outside it, or with `Super + Alt + M`. While the card is open it holds the keyboard (so Esc reaches it): typing goes nowhere until it closes, but your Super shortcuts still work.

- **Browser** (top, only when needed): while a browser tab plays or pauses media (YouTube, Spotify Web, SoundCloud, any site), its title, channel or artist, thumbnail, progress (click to seek where the site allows) and previous / play-pause / next show above the cliamp player, under their own separator. When the tab stops or closes, the section disappears. Brave, Chrome, Chromium, Firefox, Vivaldi, Edge, Zen and other browsers are recognised, and each playing browser gets its own block. A browser reports only the tab that last played, so if two tabs play at once you control the more recent one.
- **Track**: title, artist, album, and a progress bar; click the bar to seek.
- **Controls**: shuffle, previous, play / pause, stop, next, repeat (off → all → one).
- **Source**: one chip per cliamp provider (cliamp radio, Radio, Local, Podcasts, and Spotify, Navidrome, Jellyfin… once they are set up in `cliamp setup`). The highlighted chip is the source feeding the queue now. Click a chip to unfold its playlists, then click a playlist to load it into the queue. The queue list below refreshes from cliamp on its own, also when you switch source inside cliamp itself.
- **Queue**: folded by default. Click the header to unfold it, then click a track to play it.

## Keyboard shortcuts

Not set up by the plugin itself: append [`extras/hypr-bindings.lua`](extras/hypr-bindings.lua) to `~/.config/hypr/bindings.lua`. They sit between the `Player (cliamp) shortcuts BEGIN/END` markers there.

| Keys | Action |
| --- | --- |
| `Super + Alt + M` | Open / close the Player card (on the focused monitor) |
| `Super + Alt + P` | Play / pause |
| `Super + Alt + N` | Next track |
| `Super + Alt + B` | Previous track |
| `Super + Alt + X` | Stop |
| `Super + Alt + Z` | Shuffle on / off |
| `Super + Alt + O` | Cycle repeat mode |

**Which player they control:** the bar and the Play / Next / Previous / Stop shortcuts follow what is playing. While a browser tab plays and cliamp does not, they control the browser. If you pause the browser from the bar, the next press resumes it. As soon as cliamp plays, or the browser drops the media, they go back to cliamp. Shuffle and repeat are always cliamp. The visualizer follows the same player as the buttons: while the bar follows a browser that is playing, it shows that browser's own sound (only its audio stream, not the whole system mix).

The hardware media keys (Play, Next, Prev) are separate: they use Omarchy's own MPRIS bindings, which pick their own active player.

The shortcuts call these commands, which you can also use in your own scripts:

```bash
omarchy-shell shell toggle mavrick.cliamp   # card
omarchy-shell player toggle                 # also: next, prev, stop, shuffle, repeat, start, quit
```

To change a key, edit its `o.bind(...)` line. Run `omarchy menu keybindings --print` first to check the new key is free.

## Settings

Per-widget options, set with `omarchy bar set` (stored in `~/.config/omarchy/shell.json`):

| Setting | Default | Range | What it does |
| --- | --- | --- | --- |
| `bands` | `10` | 4–24 | Number of visualizer slices |
| `fps` | `30` | 5–60 | Visualizer frame rate (lower uses less CPU) |
| `titleWidth` | `130` | 60–600 | Fixed width of the name slot on the bar; longer names rotate inside it, through slanted, slice-shaped edges |

```bash
omarchy bar set mavrick.cliamp bands 12
omarchy bar set mavrick.cliamp fps 24
omarchy bar set mavrick.cliamp titleWidth 260
```

The slice shape is set in `BarWidget.qml` (visualizer section): `sliceH` is the height as a fraction of the bar, `sliceW` the width as a fraction of the height (now `0.8`), and `skew` the lean.

## Notes

- cliamp runs headless (`cliamp --daemon --auto-play`): no terminal window, the music plays in the background. Play / pause (click the name or Super + Alt + P) also starts it when it is not running. Quit it with `omarchy-shell player quit` or `cliamp quit`. A cliamp you open in a terminal yourself is controlled the same way.
- The browser visualizer runs `browser-vis.py` (in this folder): it finds the browser's PipeWire playback stream with `pw-dump`, records just that stream with `pw-record`, and turns it into bands with numpy. It runs only while a browser is what the bar follows and is playing, and stops with the widget.
- Saving a file in this folder reloads the widget. If a change does not appear, run `omarchy restart shell`.
- Track names come from cliamp and online streams. The widget shows them as plain text and cuts very long ones short.
