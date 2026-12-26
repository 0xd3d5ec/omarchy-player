# Player

![Player in action: the slice visualizer reacting to the music, the song name opening on hover, and the card with controls, sources and queue](assets/demo.gif)

An [Omarchy](https://omarchy.org/) shell plugin for the [cliamp](https://github.com/bjarneo/cliamp) music player, and for media playing in other apps: browser tabs, and video or music players such as Omaview, mpv or VLC.

- **Bar**: a deck of slanted, slice-shaped visualizer bars that glow with the music. Hover it and the name of what is playing slides open beside it.
- **Card**: the track, transport controls, a source picker (cliamp providers and their playlists) and the queue, plus a section for whatever another app is playing (a YouTube tab, a video in Omaview, and the like).
- cliamp plays in the background with no window, and opening cliamp shows that same player (same queue, same song), never a second one.

Plugin id: `mavrick.cliamp`.

## Requirements

- Omarchy (the Quickshell-based Omarchy shell).
- [cliamp](https://github.com/bjarneo/cliamp) v3 or newer, on your `PATH`.
- For visualizing other apps: `python3` with `numpy`, and PipeWire's `pw-dump` and `pw-record` (installed with PipeWire on Omarchy).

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
| Hover over the visualizer | The name of what plays now (cliamp or the other app) slides open beside it, and closes again shortly after you leave. Click the name to pause / resume, right click for the card. Dimmed while paused; a long name rotates fully round, rests at its start, then rotates again |
| Click while cliamp is not running | Opens the card with the controls; **play** starts cliamp in its hidden session and plays, the **power** button starts it without playing |

The visualizer is always shown. Its slices move while cliamp or the other app the bar follows is playing, and it only does work while the bar is visible.

## Card

Close it with **Esc**, by clicking anywhere outside it, or with `Super + Alt + M`. While the card is open it holds the keyboard (so Esc reaches it): typing goes nowhere until it closes, but your Super shortcuts still work.

- **Other players** (top, only when needed): while another app plays or pauses media, its title, artist or channel, artwork, progress (click to seek where the app allows) and previous / play-pause / next show above the cliamp player, under their own separator. When it stops or closes, the section disappears. Any app that publishes standard media controls (MPRIS) is recognised: browsers (YouTube, Spotify Web, SoundCloud, any site), Omaview, mpv (with mpv-mpris), VLC, Spotify and so on, and each one gets its own block. A browser reports only the tab that last played, so if two tabs play at once you control the more recent one.
- **Track**: title, artist, album, and a progress bar; click the bar to seek. Under the title a playful sound verb, the way Claude Code shows one while it works, in the small capitals of the Audio card's volume mood: GROOVING…, OSCILLATING…, NYQUISTING… while it plays, FERMATA-ING…, LETTING IT RING… while paused. Each new track rolls a new pair; pausing and resuming keeps it.
- **Search**: press **/** or click the search bar to search the current source (see [Search](#search)).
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
| `Super + Shift + Alt + M` | Open cliamp's window on the background player (replaces Omarchy's Music TUI key, which would start a second cliamp) |

**Which player they control:** the bar and the Play / Next / Previous / Stop shortcuts follow what is playing. While another app plays and cliamp does not, they control that app. If you pause it from the bar, the next press resumes it. As soon as cliamp plays, or the app drops the media, they go back to cliamp. Shuffle and repeat are always cliamp. The visualizer follows the same player as the buttons: while the bar follows another app that is playing, it shows that app's own sound (only its audio stream, not the whole system mix).

The hardware media keys (Play, Next, Prev) are separate: they use Omarchy's own MPRIS bindings, which pick their own active player.

The shortcuts call these commands, which you can also use in your own scripts:

```bash
omarchy-shell shell toggle mavrick.cliamp   # card
omarchy-shell player toggle                 # also: next, prev, stop, shuffle, repeat, start, open, quit, settings
```

To change a key, edit its `o.bind(...)` line. Run `omarchy menu keybindings --print` first to check the new key is free.

## Search

Press **/** in the open card (or click the search bar above the queue) to search the source that feeds the queue: Local, Radio or Podcasts through cliamp's own search. Songs already in the queue are listed first, marked *In queue*, since cliamp's local search can miss files added since it last indexed them. A source that cannot search, such as cliamp radio, searches its queue.

| Key | Action |
| --- | --- |
| Type | Search as you type |
| Up / Down (or Ctrl + P / N) | Move through the results |
| Enter, or click | Play it (a result from the source is added to the queue and plays) |
| Backspace, Ctrl + Backspace, Ctrl + U | Delete a character, a word, everything |
| Esc | Clear the search, then leave it, then close the card |

## Settings

Click the gear at the top of the card (or run `omarchy-shell player settings`) for the settings page. The header also has a button to open cliamp's window and a power button that quits cliamp, or starts it in the background when it is off.

Every option is a per-widget setting in `~/.config/omarchy/shell.json`, so `omarchy bar set` works too:

| Setting | Default | Values | What it does |
| --- | --- | --- | --- |
| `visualizer` | `"slices"` | `"slices"`, `"single"`, `"split"` | A deck of slices; one slice lit by a soft glowing arc that rises with the sound ("Glow"); or one solid slice in three pieces whose top and bottom flash to the theme accent on the beat ("Split") |
| `bands` | `10` | 4–24 | Number of slices in the deck |
| `trackName` | `"hover"` | `"hover"`, `"always"`, `"hidden"` | The name slides open on hover, is always shown, or is never shown (only the visualizer) |
| `titleWidth` | `130` | 60–600 | Fixed width of the name slot; longer names rotate inside it, through slanted, slice-shaped edges |
| `fps` | `30` | 5–60 | Visualizer frame rate (lower uses less CPU) |
| `browserVisualizer` | `true` | `true`, `false` | Visualize another app's audio (a browser tab, a video player) while it plays |

```bash
omarchy bar set mavrick.cliamp visualizer '"single"' --json
omarchy bar set mavrick.cliamp trackName '"hidden"' --json
omarchy bar set mavrick.cliamp bands 12 --json
```

The slice shape is set in `BarWidget.qml` (visualizer section): `sliceH` is the height as a fraction of the bar, `sliceW` the width as a fraction of the height (now `0.8`), and `skew` the lean.

## Notes

- **Background player:** the widget runs cliamp's own terminal UI in a hidden tmux session (`cliamp-session` in this folder, on its own tmux server `-L cliamp`, settings in `tmux-cliamp.conf`). Play / pause (click the name or Super + Alt + P) starts it when no cliamp is running. **Super + Shift + Alt + M** opens a window attached to that same player; closing the window only hides it again and the music keeps playing. Press `q` in cliamp, or run `omarchy-shell player quit` / `cliamp quit`, to quit it. `omarchy-shell player open` opens the window too.
- The visualizer for other apps runs `browser-vis.py` (in this folder): it finds the app's PipeWire playback stream with `pw-dump`, records just that stream with `pw-record`, and turns it into bands with numpy. It runs only while another app is what the bar follows and is playing, and stops with the widget.
- **One cliamp at a time.** cliamp's terminal UI cannot attach to a separate background cliamp, and only the first cliamp started gets the remote control the bar uses. So the widget never starts a player while another cliamp runs. A cliamp started some other way (plain `cliamp` in a terminal) is its own player: if the bar cannot reach it, the card says so. Quit it and open cliamp with Super + Shift + Alt + M instead.
- **Local files:** under Source → Local, the first entry is your Music folder (`$XDG_MUSIC_DIR`, else `~/Music`): it replaces the queue with every file in it and plays. Your saved local playlists follow.
- Saving a file in this folder reloads the widget. If a change does not appear, run `omarchy restart shell`.
- Track names come from cliamp and online streams. The widget shows them as plain text and cuts very long ones short.
