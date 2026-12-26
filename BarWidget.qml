import QtQuick
import QtQuick.Shapes
import QtQuick.Layouts
import QtQuick.Effects
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Hyprland
import Quickshell.Services.Mpris
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Cliamp in the bar: a live bar-spectrum visualizer, then previous,
// play/pause and next. Clicking the visualizer opens a card with the track,
// stop / shuffle / repeat, and a queue list that only unfolds on request.
//
// Data comes from cliamp itself:
//   cliamp remote events state   - NDJSON state stream (kept open, retried
//                                  every few seconds while cliamp is down)
//   cliamp visstream --fps N     - spectrum bands, run only while playing
//                                  and the widget is actually on screen
//   cliamp queue --json          - fetched only while the queue is unfolded
// Every command runs as an argv array; nothing from cliamp reaches a shell.
BarWidget {
  id: root
  moduleName: "mavrick.cliamp"

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  // ---- state from cliamp ------------------------------------------------
  property bool connected: false
  property string playerState: "stopped"   // playing | paused | stopped
  property string title: ""
  property string artist: ""
  property string album: ""
  property bool isStream: false
  property real duration: 0
  property real basePosition: 0
  property real baseStamp: 0
  property int trackIndex: -1
  property int queueLength: 0
  property int queueRevision: -1
  property bool shuffleOn: false
  property string repeatMode: "off"

  readonly property bool playing: connected && playerState === "playing"
  readonly property bool hasTrack: connected && title !== ""

  // ---- sound verbs: a playful word under the track name, new each track --
  readonly property var playVerbs: [
    "Grooving", "Vibing", "Head-bobbing", "Jamming", "Riffing", "Shredding",
    "Amplifying", "Reverberating", "Oscillating", "Modulating", "Resonating", "Harmonizing",
    "Crossfading", "Beat-matching", "Remixing", "Scratching", "Looping", "Sampling",
    "Pitch-bending", "Phase-shifting", "Bit-crushing", "Sine-waving", "Bass-boosting", "Dithering",
    "Hertzing", "Decibelling", "Woofering", "Tweetering", "FFT-ing", "Nyquisting",
    "Wobbling", "Vinyl-spinning", "Syncopating", "Panning"
  ]
  readonly property var pauseVerbs: [
    "Resting", "Fermata-ing", "Holding the note", "Sustaining",
    "Taking five", "Intermission-ing", "Breathing between bars", "Counting in",
    "Waiting for the drop", "Letting it ring", "Decaying", "Reverb-tailing",
    "Hushing", "Soundchecking", "Tuning up", "Dead-air-ing", "Buffering feelings"
  ]
  property int verbSeed: Math.floor(Math.random() * 1000003)
  // A new track rolls new words; pausing and resuming keeps the pair.
  onTitleChanged: verbSeed = Math.floor(Math.random() * 1000003)
  readonly property string soundVerb: !hasTrack ? ""
    : playerState === "playing" ? playVerbs[verbSeed % playVerbs.length] + "…"
    : playerState === "paused" ? pauseVerbs[verbSeed % pauseVerbs.length] + "…"
    : ""

  // ---- visualizer ------------------------------------------------------
  // ---- options ---------------------------------------------------------
  // Every option lives in this widget's shell.json entry (`omarchy bar set
  // mavrick.cliamp <key> <value>`), and the card's settings page writes them
  // the same way. A choice made there shows at once: it is held here until
  // shell.json reloads with it.
  property var optOverrides: ({})
  function opt(name, fallback) {
    if (optOverrides[name] !== undefined) return optOverrides[name]
    return root.setting(name, fallback)
  }
  function setOpt(name, value) {
    var o = Object.assign({}, optOverrides)
    o[name] = value
    optOverrides = o
    Quickshell.execDetached(["omarchy-bar", "set", "mavrick.cliamp", name, JSON.stringify(value), "--json"])
  }
  onSettingsChanged: {
    var o = {}, dropped = false
    for (var k in optOverrides) {
      if (root.setting(k, undefined) !== optOverrides[k]) o[k] = optOverrides[k]
      else dropped = true
    }
    if (dropped) optOverrides = o
  }
  // "slices": the deck of slices; "single": one slice that fills with the sound.
  // "slices": the deck; "single": one slice lit by a glowing arc; "split":
  // one solid slice in three pieces whose top and bottom flash with the sound.
  readonly property string visStyle: {
    var v = String(opt("visualizer", "slices"))
    return v === "single" || v === "split" ? v : "slices"
  }
  // "hover": the name slides open on hover; "always": always shown; "hidden".
  readonly property string nameMode: {
    var m = String(opt("trackName", "hover"))
    return m === "always" || m === "hidden" ? m : "hover"
  }
  readonly property bool browserVis: opt("browserVisualizer", true) !== false

  readonly property int bandCount: Math.max(4, Math.min(24, Number(root.opt("bands", 10))))
  readonly property int fps: Math.max(5, Math.min(60, Number(root.opt("fps", 30))))
  property var bands: []
  readonly property bool onScreen: visible && !!bar && !bar.barHidden && !underFullscreen && !bar.sessionLocked
  // The visualizer follows what the bar follows: the browser's own audio
  // (browser-vis.py taps just its PipeWire stream) while a browser is the
  // target and playing, cliamp otherwise.
  readonly property bool visFromBrowser: browserVis && browserTarget !== null && browserTarget.isPlaying && browserToken !== ""
  readonly property bool visPlaying: playing || visFromBrowser
  readonly property bool visualizing: visPlaying && onScreen && !bar.vertical
  // Plain lowercase words naming the app, matched against PipeWire stream
  // names, most specific first: the MPRIS bus name ("omaview", "brave"),
  // then its desktop entry and the first word of its name. Never anything
  // shell-like; joined with commas for browser-vis.py.
  readonly property string browserToken: {
    var p = browserTarget
    if (!p) return ""
    var bus = String(p.dbusName || "").toLowerCase().replace(/^org\.mpris\.mediaplayer2\./, "")
    var out = []
    var srcs = [bus, String(p.desktopEntry || "").toLowerCase(), String(p.identity || "").toLowerCase()]
    for (var i = 0; i < srcs.length; i++) {
      var m = srcs[i].match(/[a-z0-9]+/)
      if (m && m[0].length >= 3 && m[0].length <= 40 && out.indexOf(m[0]) === -1) out.push(m[0])
    }
    return out.slice(0, 3).join(",")
  }
  readonly property string browserVisScript: decodeURIComponent(String(Qt.resolvedUrl("browser-vis.py")).replace(/^file:\/\//, ""))
  readonly property var visCommand: visFromBrowser
    ? ["python3", "-I", browserVisScript, "--match", browserToken, "--bands", String(bandCount), "--fps", String(fps)]
    : ["cliamp", "visstream", "--fps", String(fps)]
  // Switching source restarts the stream: stop briefly, then start the new one.
  onVisCommandChanged: visSwitch.restart()
  Timer { id: visSwitch; interval: 150 }

  // ---- card ------------------------------------------------------------
  property bool popupOpen: false
  property bool queueOpen: false
  property var queueItems: []
  property real nowStamp: Date.now()

  // Sources (cliamp providers) and their playlists.
  property var providers: []
  property string activeSource: ""        // provider key currently feeding the queue
  property string activePlaylist: ""      // its playlist name, when loaded from here
  property bool sourceFromWidget: false
  property real loadStamp: 0
  property string browseProvider: ""      // provider whose playlists are unfolded
  property var playlists: []
  property bool playlistsLoading: false
  property bool queuePending: false

  // Keyboard routing: `omarchy-shell shell toggle mavrick.cliamp` finds the
  // instance on the focused monitor through these three.
  readonly property bool opened: popupOpen
  function open() { popupOpen = true }
  function close() { popupOpen = false }
  // Opens the card at its settings page, on the focused monitor's bar.
  function showSettings() {
    var mon = Hyprland.focusedMonitor
    if (mon && root.barScreen && root.barScreen.name !== mon.name) return
    popupOpen = true
    settingsOpen = true
  }
  // The card's settings page; it closes with the card.
  property bool settingsOpen: false
  function toggle() { popupOpen = !popupOpen }

  function providerName(key) {
    for (var i = 0; i < providers.length; i++) if (providers[i].key === key) return providers[i].name
    return key
  }

  // cliamp does not report the provider of the queue, so read it off the
  // track path where the path says (cliamp radio, local files, Spotify).
  function inferSource(path) {
    if (/^https?:\/\/radio\.cliamp\.stream\//.test(path)) return "cliamp"
    if (path.indexOf("/") === 0 || path.indexOf("file:") === 0) return "local"
    if (path.indexOf("spotify:") === 0) return "spotify"
    return ""
  }

  function browse(key) {
    if (browseProvider === key) { browseProvider = ""; return }
    browseProvider = key
    playlists = []
    playlistsLoading = true
    playlistsProc.running = false
    playlistsProc.command = ["cliamp", "remote", "call", "provider.playlists",
      "--params", JSON.stringify({ provider: key, limit: 200 })]
    playlistsProc.running = true
    playlistsTimeout.restart()
  }

  // The Local source also offers the Music folder itself, so local files
  // play without saving a playlist first (or opening cliamp's own UI).
  readonly property string musicDir: {
    var d = String(Quickshell.env("XDG_MUSIC_DIR") || "")
    if (d.indexOf("/") !== 0) d = String(Quickshell.env("HOME") || "") + "/Music"
    return d
  }
  function loadFolder(dir) {
    folderClear.dir = dir
    folderClear.running = true
  }
  Process {
    id: folderClear
    property string dir: ""
    command: ["cliamp", "remote", "call", "queue.clear"]
    onExited: if (dir !== "") {
      folderAdd.command = ["cliamp", "remote", "call", "queue.add",
        "--params", JSON.stringify({ paths: [dir], play: true })]
      folderAdd.running = true
    }
  }
  Process { id: folderAdd }

  function loadPlaylist(key, item) {
    if (item.folder) {
      loadFolder(item.id)
      activeSource = key
      activePlaylist = item.name
      sourceFromWidget = true
      loadStamp = Date.now()
      browseProvider = ""
      queueOpen = true
      return
    }
    Quickshell.execDetached(["cliamp", "remote", "call", "queue.load",
      "--params", JSON.stringify({ provider: key, playlist: item.id })])
    activeSource = key
    activePlaylist = item.name
    sourceFromWidget = true
    loadStamp = Date.now()
    browseProvider = ""
    queueOpen = true
  }

  function refreshProviders() {
    if (!providersProc.running) providersProc.running = true
  }

  // Untrusted text from tracks/streams: cap length, strip control chars.
  function clean(value, max) {
    var s = value === undefined || value === null ? "" : String(value)
    s = s.replace(/[\u0000-\u001f\u007f]/g, " ")
    return s.length > max ? s.slice(0, max) + "…" : s
  }

  function num(value, fallback) {
    var n = Number(value)
    return isFinite(n) ? n : fallback
  }

  function cliamp(args) {
    Quickshell.execDetached(["cliamp"].concat(args))
  }

  // cliamp runs in the background with no window (in a hidden tmux
  // session, see cliamp-session); the widget talks to it over its IPC socket.
  property bool starting: false
  property bool pendingLaunch: false
  // Play starts cliamp playing; the power button starts it quietly.
  property bool launchPlays: true
  function launch(play) {
    if (root.connected || root.starting) return
    launchPlays = play !== false
    root.starting = true
    root.pendingLaunch = true
    startGuard.restart()
    // Only start one if no cliamp player runs at all (see the scan below).
    if (!procScan.running) procScan.running = true
  }
  onConnectedChanged: {
    if (connected) {
      starting = false
      // The card may have opened before cliamp was up (play starts it), so
      // the sources and queue it asked for then came back empty.
      refreshProviders()
      if (popupOpen && queueOpen) refreshQueue()
    }
    if (!procScan.running) procScan.running = true
  }
  // A freshly started cliamp can answer before its sources are ready; ask
  // again while the card shows and none have arrived.
  Timer {
    interval: 1500
    repeat: true
    running: root.connected && root.popupOpen && root.providers.length === 0
    onTriggered: root.refreshProviders()
  }

  // ---- one player only ---------------------------------------------------
  // cliamp's terminal UI cannot attach to a headless cliamp: each is a full
  // player, and only the first one started owns the control socket. The
  // scan finds cliamp players (not the short-lived subcommands) so that the
  // widget never starts a second one.
  readonly property var cliampCommands: ["help", "h", "remote", "visstream", "open", "protocol", "provider",
    "favorite", "fav", "rate", "save", "lyrics", "playlist", "history", "play", "pause", "toggle", "stop",
    "next", "prev", "seek", "status", "quit", "queue", "playnext", "load", "volume", "mute", "speed",
    "shuffle", "repeat", "mono", "eq", "device", "theme", "vis", "sleep", "setup", "plugins", "upgrade",
    "spotify", "search", "search-sc"]
  property int daemonPlayers: 0
  property int terminalPlayers: 0
  readonly property bool terminalRunning: terminalPlayers > 0

  function applyScan(out) {
    var daemons = 0, terminals = 0
    var lines = String(out || "").split("\n")
    for (var i = 0; i < lines.length && i < 200; i++) {
      var tok = lines[i].trim().split(/\s+/)
      if (tok.length < 2) continue
      // A finished subcommand not yet reaped shows as "[cliamp] <defunct>".
      if (lines[i].indexOf("<defunct>") !== -1 || tok[1].charAt(0) === "[") continue
      var args = tok.slice(2)
      var first = ""
      for (var j = 0; j < args.length; j++) if (args[j].charAt(0) !== "-") { first = args[j]; break }
      if (first !== "" && cliampCommands.indexOf(first) !== -1) continue
      if (args.indexOf("--daemon") !== -1 || args.indexOf("-d") !== -1) daemons++
      else terminals++
    }
    daemonPlayers = daemons
    terminalPlayers = terminals
  }

  // The background cliamp is cliamp's own terminal UI kept in a hidden
  // tmux session (cliamp-session, in this folder). Opening cliamp attaches
  // a window to that same player, so there is only ever one.
  readonly property string sessionScript: decodeURIComponent(String(Qt.resolvedUrl("cliamp-session")).replace(/^file:\/\//, ""))
  function openUi() {
    Quickshell.execDetached(["omarchy-launch-or-focus-tui", "--app-id=org.omarchy.cliamp", sessionScript, "open"])
  }

  function afterScan() {
    if (pendingLaunch) {
      pendingLaunch = false
      if (daemonPlayers + terminalPlayers === 0) Quickshell.execDetached(launchPlays ? [sessionScript, "start", "--auto-play"] : [sessionScript, "start"])
      else starting = false
    }
  }

  Process {
    id: procScan
    command: ["pgrep", "-a", "-x", "cliamp"]
    stdout: StdioCollector { onStreamFinished: root.applyScan(text) }
    // pgrep exits 1 with no output when no cliamp runs; the collector may
    // then report nothing, so clear the counts here.
    onExited: function(code) { if (code !== 0) root.applyScan(""); root.afterScan() }
  }
  // Cheap check (one pgrep), only while it matters: cliamp is connected
  // (a terminal one may appear) or the card is open (to explain the state).
  Timer {
    interval: 4000
    repeat: true
    running: root.connected || root.popupOpen
    triggeredOnStart: true
    onTriggered: if (!procScan.running) procScan.running = true
  }
  Timer { id: startGuard; interval: 5000; onTriggered: root.starting = false }

  function applyState(d) {
    if (!d || typeof d !== "object") return
    var p = d.player || {}
    var t = d.track || {}
    var q = d.queue || {}
    playerState = ["playing", "paused", "stopped"].indexOf(p.state) >= 0 ? p.state : "stopped"
    title = clean(t.title, 200)
    artist = clean(t.artist, 200)
    album = clean(t.album, 200)
    isStream = !!t.stream
    var trackPath = clean(t.path, 2048)
    duration = Math.max(0, num(p.duration, 0))
    basePosition = Math.max(0, num(p.position, 0))
    baseStamp = Date.now()
    nowStamp = baseStamp
    trackIndex = Math.round(num(q.index, -1))
    queueLength = Math.max(0, Math.round(num(q.length, 0)))
    shuffleOn = !!q.shuffle
    repeatMode = ["off", "all", "one"].indexOf(q.repeat) >= 0 ? q.repeat : "off"
    var rev = Math.round(num(q.revision, -1))
    if (rev !== queueRevision) {
      // A queue change we did not start (cliamp's own UI, another command)
      // means the source may have moved on: forget what we loaded.
      if (queueRevision !== -1 && Date.now() - loadStamp > 5000) {
        sourceFromWidget = false
        activePlaylist = ""
      }
      queueRevision = rev
      if (queueOpen && popupOpen) refreshQueue()
    }
    if (!sourceFromWidget) activeSource = inferSource(trackPath)
    // cliamp names the queue's source: "provider:Playlist" or a playlist name.
    var src = clean(q.source, 200)
    if (src !== "") {
      var m = src.match(/^([A-Za-z0-9_.-]+):(.+)$/)
      if (m && providerKnown(m[1])) { activeSource = m[1]; activePlaylist = m[2] }
      else activePlaylist = src
    }
  }

  function providerKnown(key) {
    for (var i = 0; i < providers.length; i++) if (providers[i].key === key) return true
    return key === "local" || key === "cliamp" || key === "radio" || key === "podcast"
  }

  // ---- search ----------------------------------------------------------
  // "/" in the open card starts a search of the source that feeds the queue
  // (cliamp's provider.search). A source that cannot search, such as cliamp
  // radio, is searched by filtering its queue instead. The card never takes
  // the keyboard itself: the Esc layer below does, and types into this.
  property bool searchActive: false
  property string searchQuery: ""
  property var searchResults: []
  property bool searching: false
  property string searchedFor: ""
  property int searchCursor: 0
  readonly property string searchProvider: {
    for (var i = 0; i < providers.length; i++)
      if (providers[i].key === activeSource && providers[i].search) return activeSource
    return ""
  }
  readonly property string searchScope: searchProvider !== "" ? providerName(searchProvider) : strings.t("search.queue")
  function startSearch() {
    if (!connected || settingsOpen) return
    searchActive = true
    refreshQueue()
  }
  function endSearch() {
    searchActive = false
    searchQuery = ""
  }
  function typeSearch(text) {
    if (searchQuery.length + text.length <= 120) searchQuery += text
  }
  onSearchQueryChanged: {
    searchCursor = 0
    if (searchQuery.trim() === "") { searchDebounce.stop(); queueMatches = []; sourceMatches = []; searchResults = []; searching = false }
    else { searching = searchProvider !== ""; searchDebounce.restart() }
  }
  onSearchProviderChanged: if (searchQuery.trim() !== "") searchDebounce.restart()
  onQueueItemsChanged: if (searchActive && searchQuery.trim() !== "") showQueueMatches()
  Timer { id: searchDebounce; interval: 280; onTriggered: root.runSearch() }
  // Matches in the queue come first: they are what the source has loaded,
  // and a source's own search can miss them (cliamp's local index lags new
  // files). The source's results follow, without the ones already listed.
  property var queueMatches: []
  property var sourceMatches: []
  function matchQueue(q) {
    var words = q.toLowerCase().split(/\s+/), out = []
    for (var i = 0; i < queueItems.length && out.length < 50; i++) {
      var it = queueItems[i]
      var hay = (it.title + " " + it.artist + " " + it.path).toLowerCase(), ok = true
      for (var w = 0; w < words.length; w++) if (words[w] !== "" && hay.indexOf(words[w]) === -1) { ok = false; break }
      if (ok) out.push({ queueIndex: it.index, title: it.title, sub: it.artist, path: it.path, inQueue: true })
    }
    return out
  }
  function mergeResults() {
    var seen = {}, out = queueMatches.slice()
    for (var i = 0; i < out.length; i++) if (out[i].path) seen[out[i].path] = true
    for (var j = 0; j < sourceMatches.length; j++) if (!seen[sourceMatches[j].track.path]) out.push(sourceMatches[j])
    searchResults = out
  }
  function showQueueMatches() {
    var q = searchQuery.trim()
    queueMatches = q === "" ? [] : matchQueue(q)
    mergeResults()
  }
  function runSearch() {
    var q = searchQuery.trim()
    if (q === "") return
    sourceMatches = []
    showQueueMatches()
    if (searchProvider === "") { searching = false; return }
    searchedFor = q
    searchProc.command = ["cliamp", "remote", "call", "provider.search", "--params",
      JSON.stringify({ provider: searchProvider, query: q, limit: 30 })]
    if (searchProc.running) searchPending = true
    else searchProc.running = true
  }
  property bool searchPending: false
  function playResult(r) {
    if (!r) return
    if (r.queueIndex !== undefined)
      Quickshell.execDetached(["cliamp", "remote", "call", "queue.play", "index=" + r.queueIndex])
    else
      Quickshell.execDetached(["cliamp", "remote", "call", "queue.add", "--params",
        JSON.stringify({ tracks: [r.track], play: true })])
    endSearch()
  }
  // Keys while the card is open (from the Esc layer). Returns true if used.
  function searchKey(event) {
    if (!searchActive) {
      if ((event.text === "/" || event.key === Qt.Key_Slash) && connected && !settingsOpen) { startSearch(); return true }
      return false
    }
    var ctrl = (event.modifiers & Qt.ControlModifier) !== 0
    if (event.key === Qt.Key_Escape) {
      if (searchQuery !== "") searchQuery = ""
      else endSearch()
      return true
    }
    if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
      playResult(searchResults[searchCursor])
      return true
    }
    if (event.key === Qt.Key_Down || (ctrl && event.key === Qt.Key_N)) {
      searchCursor = Math.min(searchResults.length - 1, searchCursor + 1); return true
    }
    if (event.key === Qt.Key_Up || (ctrl && event.key === Qt.Key_P)) {
      searchCursor = Math.max(0, searchCursor - 1); return true
    }
    if (event.key === Qt.Key_Backspace) {
      if (ctrl) { var w = searchQuery.replace(/\s+$/, ""); searchQuery = w.slice(0, w.search(/\S+$/) >= 0 ? w.search(/\S+$/) : 0) }
      else searchQuery = searchQuery.slice(0, -1)
      return true
    }
    if (ctrl && event.key === Qt.Key_U) { searchQuery = ""; return true }
    if (!ctrl && (event.modifiers & Qt.AltModifier) === 0 && event.text.length > 0 && !/[\u0000-\u001f\u007f]/.test(event.text)) {
      typeSearch(event.text)
      return true
    }
    return false
  }

  Process {
    id: searchProc
    stdout: StdioCollector {
      onStreamFinished: {
        var raw = text
        if (raw.length > 1048576) return
        var data
        try { data = JSON.parse(raw) } catch (e) { return }
        // A reply to an older query: the newer one is on its way.
        if (root.searchedFor !== root.searchQuery.trim()) return
        var items = data && Array.isArray(data.items) ? data.items : []
        var out = []
        for (var i = 0; i < items.length && i < 30; i++) {
          var it = items[i] || {}
          var path = typeof it.path === "string" ? it.path : ""
          if (path === "" || path.length > 4096) continue
          var track = { path: path }
          if (typeof it.title === "string") track.title = it.title.slice(0, 300)
          if (typeof it.artist === "string") track.artist = it.artist.slice(0, 200)
          if (typeof it.album === "string") track.album = it.album.slice(0, 200)
          if (typeof it.duration === "number") track.duration = it.duration
          if (it.stream === true) track.stream = true
          if (it.live === true) track.live = true
          var sub = [root.clean(it.artist, 120), root.clean(it.album, 120)].filter(function(x) { return x !== "" }).join("  ·  ")
          if (sub === "" && typeof it.genre === "string") sub = root.clean(it.genre, 120)
          out.push({
            title: root.clean(it.title || path, 200),
            sub: sub,
            time: typeof it.duration === "number" && it.duration > 0 ? root.clock(it.duration) : "",
            track: track
          })
        }
        root.sourceMatches = out
        root.mergeResults()
      }
    }
    onExited: {
      if (root.searchPending) { root.searchPending = false; running = true; return }
      root.searching = false
    }
  }

  function refreshQueue() {
    if (queueProc.running) queuePending = true
    else queueProc.running = true
  }

  readonly property real position: {
    var pos = basePosition + (playing ? (nowStamp - baseStamp) / 1000 : 0)
    return duration > 0 ? Math.min(pos, duration) : pos
  }

  function clock(sec) {
    sec = Math.max(0, Math.floor(sec))
    var m = Math.floor(sec / 60), s = sec % 60
    return m + ":" + (s < 10 ? "0" : "") + s
  }

  // ---- theme accents ----------------------------------------------------
  // The shell exposes one accent; the theme's colors.toml has the rest of
  // the palette. Read it so the card can use two more accents, and read it
  // again whenever the theme changes (the accent changes with it).
  property var palette: ({})
  readonly property color accent1: Commons.Color.accent
  readonly property color accent2: pickColor(["magenta", "color5", "bright_magenta"], accent1)
  readonly property color accent3: pickColor(["cyan", "color6", "blue", "color4"], accent1)

  function pickColor(keys, fallback) {
    for (var i = 0; i < keys.length; i++) {
      var v = palette[keys[i]]
      if (v) return v
    }
    return fallback
  }

  function parsePalette(raw) {
    var out = {}
    var lines = String(raw || "").split("\n")
    for (var i = 0; i < lines.length && i < 400; i++) {
      var m = lines[i].match(/^\s*([a-z0-9_]+)\s*=\s*"(#[0-9a-fA-F]{6}(?:[0-9a-fA-F]{2})?)"/)
      if (m) out[m[1]] = m[2]
    }
    return out
  }

  FileView {
    id: themeFile
    path: Commons.Color.currentThemePath + "/colors.toml"
    watchChanges: true
    printErrors: false
    onLoaded: root.palette = root.parsePalette(text())
    onFileChanged: reload()
  }
  Connections {
    target: Commons.Color
    function onAccentChanged() { themeFile.reload() }
  }

  // ---- shared card pieces -----------------------------------------------
  readonly property real ctlSize: Style.space(34)

  // A transport button. In a RowLayout every one takes an equal share of
  // the card's width, so a row of them spans it edge to edge.
  component Ctl: Button {
    property bool primary: false
    property bool lit: false
    Layout.fillWidth: true
    Layout.preferredWidth: 1
    Layout.preferredHeight: root.ctlSize
    Layout.alignment: Qt.AlignVCenter
    horizontalPadding: 0
    verticalPadding: 0
    iconSize: primary ? Style.font.iconLarge : Style.font.icon
    accent: root.accent1
    foreground: primary || lit ? root.accent1 : Commons.Color.popups.text
    bordered: primary
    selected: lit
  }

  // A settings row: a caption over its control.
  component Setting: Column {
    property string label: ""
    default property alias control: holder.data
    width: parent ? parent.width : 0
    spacing: Style.space(6)
    Text {
      textFormat: Text.PlainText
      text: parent.label
      color: Qt.darker(Commons.Color.popups.text, 1.25)
      font.family: Style.font.family
      font.pixelSize: Style.font.caption
      font.bold: true
    }
    Item {
      id: holder
      width: parent.width
      height: childrenRect.height
    }
  }

  // Pick one of a few: equal-width chips spanning the row.
  component Choice: RowLayout {
    id: choice
    property var options: []
    property string value: ""
    signal picked(string value)
    width: parent ? parent.width : 0
    spacing: Style.space(6)
    LayoutMirroring.enabled: false
    Repeater {
      model: choice.options
      Button {
        required property var modelData
        readonly property string optValue: typeof modelData === "object" ? String(modelData.value) : String(modelData)
        text: typeof modelData === "object" ? String(modelData.label) : String(modelData)
        Layout.fillWidth: true
        Layout.preferredWidth: 1
        horizontalPadding: Style.space(4)
        foreground: optValue === choice.value ? root.accent1 : Commons.Color.popups.text
        accent: root.accent1
        fontSize: Style.font.bodySmall
        bordered: true
        selected: optValue === choice.value
        onClicked: if (optValue !== choice.value) choice.picked(optValue)
      }
    }
  }

  // One line of text that, when too long, slides right to left to show its
  // end, rests, then starts over.
  component Marquee: Item {
    id: mq
    property string text: ""
    property color color: Commons.Color.popups.text
    property real pixelSize: Style.font.body
    property bool bold: false
    property bool active: true
    property string fontFamily: Style.font.family
    // Cut the clipped edges on a slant, at the same lean as the visualizer
    // slices, instead of straight vertical lines.
    property bool sliceEdges: false
    readonly property bool slanted: sliceEdges && overflow > 0 && width > skew * 6
    readonly property real skew: Math.max(2, Math.round(height * 0.26))
    // At rest the name starts clear of the slanted left edge.
    readonly property real lead: slanted ? skew : 0
    readonly property real contentWidth: mqText.implicitWidth
    readonly property real overflow: Math.max(0, mqText.implicitWidth - width)
    implicitHeight: mqText.implicitHeight
    clip: true

    // Gap between the end of the name and its trailing copy.
    readonly property real gap: Math.round(mq.pixelSize * 2.5)
    readonly property real cycle: mqText.implicitWidth + gap

    // Slice-shaped window: a parallelogram leaning right, like the slices.
    Shape {
      id: sliceMask
      anchors.fill: parent
      visible: false
      layer.enabled: mq.slanted
      layer.smooth: true
      preferredRendererType: Shape.CurveRenderer
      ShapePath {
        strokeWidth: -1
        fillColor: "white"
        startX: mq.skew; startY: 0
        PathLine { x: mq.width; y: 0 }
        PathLine { x: mq.width - mq.skew; y: mq.height }
        PathLine { x: 0; y: mq.height }
        PathLine { x: mq.skew; y: 0 }
      }
    }

    Item {
      id: sliceBox
      anchors.fill: parent
      layer.enabled: mq.slanted
      layer.smooth: true
      layer.effect: MultiEffect {
        maskEnabled: true
        maskSource: sliceMask
        maskThresholdMin: 0.5
        maskSpreadAtMin: 0.2
      }

      // The name followed by a copy of itself: scrolling one full cycle
      // brings the copy exactly to where the original began, so the loop
      // wraps around without a jump.
      Row {
        id: strip
        x: mq.lead
        anchors.verticalCenter: parent.verticalCenter
        spacing: mq.gap
        Text {
          id: mqText
          textFormat: Text.PlainText
          text: mq.text
          color: mq.color
          font.family: mq.fontFamily
          font.pixelSize: mq.pixelSize
          font.bold: mq.bold
        }
        Text {
          visible: mq.overflow > 0
          textFormat: Text.PlainText
          text: mq.text
          color: mq.color
          font.family: mq.fontFamily
          font.pixelSize: mq.pixelSize
          font.bold: mq.bold
        }
      }
    }

    SequentialAnimation {
      running: mq.active && mq.overflow > 0 && !Style.reduceMotion
      loops: Animation.Infinite
      onRunningChanged: if (!running) strip.x = mq.lead
      // Rest with the start of the name in view.
      PauseAnimation { duration: 3000 }
      // Constant motion: linear, at a readable pace, one full rotation.
      NumberAnimation {
        target: strip; property: "x"; from: mq.lead; to: mq.lead - mq.cycle
        duration: Math.max(2000, mq.cycle * 28); easing.type: Easing.Linear
      }
      PropertyAction { target: strip; property: "x"; value: mq.lead }
    }
    onTextChanged: strip.x = mq.lead
    onLeadChanged: strip.x = mq.lead
  }

  component ProgressTrack: Rectangle {
    property real fraction: 0
    height: Style.space(4)
    radius: height / 2
    color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.15)
    Rectangle {
      height: parent.height
      radius: parent.radius
      width: parent.width * Math.max(0, Math.min(1, parent.fraction))
      gradient: Gradient {
        orientation: Gradient.Horizontal
        GradientStop { position: 0.0; color: root.accent1 }
        GradientStop { position: 1.0; color: root.accent2 }
      }
    }
  }

  // ---- processes -------------------------------------------------------
  Process {
    id: events
    command: ["cliamp", "remote", "events", "state"]
    running: true
    stdout: SplitParser {
      onRead: function(line) {
        if (line.length > 262144) return
        var msg
        try { msg = JSON.parse(line) } catch (e) { return }
        if (!msg || msg.event !== "state") return
        root.connected = true
        root.applyState(msg.data)
      }
    }
    onExited: {
      root.connected = false
      root.bands = []
      retry.start()
    }
  }

  // cliamp not running: try again later rather than spinning.
  Timer {
    id: retry
    interval: 4000
    onTriggered: events.running = true
  }

  Process {
    id: visProc
    command: root.visCommand
    running: root.visualizing && !visSwitch.running
    stdout: SplitParser {
      onRead: function(line) {
        if (line.length > 8192) return
        var msg
        try { msg = JSON.parse(line) } catch (e) { return }
        if (!msg || !Array.isArray(msg.bands)) return
        var out = []
        var n = Math.min(msg.bands.length, 64)
        for (var i = 0; i < n; i++) out.push(Math.max(0, Math.min(1, root.num(msg.bands[i], 0))))
        root.bands = out
      }
    }
    onRunningChanged: if (!running) root.bands = []
  }

  Process {
    id: queueProc
    command: ["cliamp", "queue", "--json", "--limit", "500"]
    stdout: StdioCollector {
      onStreamFinished: {
        var raw = text
        if (raw.length > 2097152) return
        var data
        try { data = JSON.parse(raw) } catch (e) { return }
        var items = data && Array.isArray(data.items) ? data.items : []
        var out = []
        for (var i = 0; i < items.length && i < 500; i++) {
          var it = items[i] || {}
          out.push({
            index: Math.round(root.num(it.index, i)),
            title: root.clean(it.title || it.path, 200),
            artist: root.clean(it.artist, 120),
            path: typeof it.path === "string" ? it.path.slice(0, 4096) : ""
          })
        }
        root.queueItems = out
      }
    }
    onExited: if (root.queuePending) { root.queuePending = false; running = true }
  }

  Process {
    id: providersProc
    command: ["cliamp", "remote", "call", "provider.list"]
    stdout: StdioCollector {
      onStreamFinished: {
        var raw = text
        if (raw.length > 262144) return
        var data
        try { data = JSON.parse(raw) } catch (e) { return }
        var items = data && Array.isArray(data.items) ? data.items : []
        var out = []
        for (var i = 0; i < items.length && i < 32; i++) {
          var it = items[i] || {}
          var key = root.clean(it.key, 64)
          if (key === "") continue
          out.push({ key: key, name: root.clean(it.name || key, 40), search: it.search === true })
        }
        root.providers = out
      }
    }
  }

  Process {
    id: playlistsProc
    stdout: StdioCollector {
      onStreamFinished: {
        root.playlistsLoading = false
        playlistsTimeout.stop()
        var raw = text
        if (raw.length > 2097152) return
        var data
        try { data = JSON.parse(raw) } catch (e) { return }
        var items = data && Array.isArray(data.items) ? data.items : []
        var out = []
        for (var i = 0; i < items.length && i < 200; i++) {
          var it = items[i] || {}
          if (it.id === undefined || it.id === null) continue
          out.push({
            id: root.clean(it.id, 512),
            name: root.clean(it.name || it.id, 120),
            count: Math.max(-1, Math.round(root.num(it.track_count, -1)))
          })
        }
        if (root.browseProvider === "local" && root.musicDir.length > 1)
          out.unshift({ id: root.musicDir, name: strings.t("card.musicFolder"), count: -1, folder: true })
        root.playlists = out
      }
    }
    onExited: root.playlistsLoading = false
  }

  // A provider that hangs (network catalog) should not leave "Loading" up.
  Timer {
    id: playlistsTimeout
    interval: 20000
    onTriggered: { playlistsProc.running = false; root.playlistsLoading = false }
  }

  // Progress clock: only while the card is open and the track is moving.
  Timer {
    interval: 1000
    repeat: true
    running: root.popupOpen && root.playing
    onTriggered: root.nowStamp = Date.now()
  }

  onPopupOpenChanged: {
    if (popupOpen) {
      nowStamp = Date.now()
      refreshProviders()
      if (queueOpen) refreshQueue()
    } else {
      browseProvider = ""
      settingsOpen = false
      endSearch()
    }
  }
  onQueueOpenChanged: if (queueOpen && popupOpen) refreshQueue()

  // ---- other players (MPRIS) ---------------------------------------------
  // Any app that publishes MPRIS counts: browsers (one player per browser,
  // for the tab that last played media), video and music players such as
  // Omaview, mpv or VLC. cliamp is handled on its own, and playerctld only
  // mirrors other players. Only players that have a track and are playing
  // or paused count; a stopped or closed one drops out of the card.
  function isBrowser(p) {
    if (!p) return false
    var id = (String(p.dbusName || "") + " " + String(p.desktopEntry || "") + " " + String(p.identity || "")).toLowerCase()
    return id.indexOf("cliamp") === -1 && id.indexOf("playerctld") === -1
  }

  readonly property var browserPlayers: {
    var all = Mpris.players ? Mpris.players.values : []
    var out = []
    for (var i = 0; i < all.length; i++) {
      var p = all[i]
      if (!isBrowser(p) || !p.trackTitle) continue
      if (p.playbackState === MprisPlaybackState.Stopped) continue
      out.push(p)
    }
    return out
  }

  readonly property var playingBrowser: {
    for (var i = 0; i < browserPlayers.length; i++) if (browserPlayers[i].isPlaying) return browserPlayers[i]
    return null
  }

  // The browser player the bar buttons last followed. It stays the target
  // after being paused from the bar (so the next press resumes it) until
  // cliamp starts playing or the browser drops the media.
  property var lastBrowser: null
  onPlayingBrowserChanged: if (playingBrowser) lastBrowser = playingBrowser
  onPlayingChanged: if (playing) lastBrowser = null

  // Bar buttons and shortcuts act on this: the browser while it is what
  // plays (or was last playing) and cliamp is not playing; otherwise cliamp.
  readonly property var browserTarget: {
    if (playing) return null
    if (playingBrowser) return playingBrowser
    if (lastBrowser && browserPlayers.indexOf(lastBrowser) !== -1) return lastBrowser
    return null
  }
  readonly property bool targetPlaying: browserTarget ? browserTarget.isPlaying : playing
  readonly property string targetTitle: browserTarget ? clean(browserTarget.trackTitle, 300) : title
  readonly property string targetArtist: browserTarget ? clean(browserTarget.trackArtist, 120) : artist
  // Longest the name may grow on the bar before it scrolls (setting).
  readonly property real titleMaxWidth: Style.space(Math.max(60, Math.min(600, Number(root.opt("titleWidth", 130)))))

  function browserLabel(p) {
    var name = clean(p.identity || p.desktopEntry || "", 40)
    return name !== "" ? name.charAt(0).toUpperCase() + name.slice(1) : strings.t("card.browser")
  }

  function control(action) {
    var p = browserTarget
    if (!p) {
      if (!root.connected) { if (action !== "stop") root.launch(); return }
      cliamp([action])
      return
    }
    if (action === "toggle" && p.canTogglePlaying) p.togglePlaying()
    else if (action === "next" && p.canGoNext) p.next()
    else if (action === "prev" && p.canGoPrevious) p.previous()
    else if (action === "stop" && p.canControl) p.stop()
  }

  // MPRIS does not push position; ask for it while the card shows a
  // playing browser block.
  Timer {
    interval: 1000
    repeat: true
    running: root.popupOpen && root.playingBrowser !== null
    onTriggered: {
      for (var i = 0; i < root.browserPlayers.length; i++) root.browserPlayers[i].positionChanged()
    }
  }

  // ---- keyboard / IPC ---------------------------------------------------
  // Transport commands go straight to cliamp, so they act on it even when
  // another MPRIS player owns the media keys. One instance per monitor
  // claims the target; any of them reaches the same cliamp.
  IpcHandler {
    target: "player"
    function toggle(): void { root.control("toggle") }
    function next(): void { root.control("next") }
    function prev(): void { root.control("prev") }
    function stop(): void { root.control("stop") }
    function shuffle(): void { root.cliamp(["shuffle", "toggle"]) }
    function repeat(): void { root.cliamp(["repeat"]) }
    function start(): void { root.launch() }
    function quit(): void { if (root.connected) root.cliamp(["quit"]) }
    function open(): void { root.openUi() }
    function settings(): void { root.broadcast("showSettings") }
  }

  // ---- bar layout ------------------------------------------------------
  // At rest the widget is just the visualizer. Hovering it slides the name
  // of what plays open beside it; leaving closes it again after a short
  // delay, so it does not flicker when the pointer crosses a gap.
  property bool controlsShown: false
  readonly property bool nameOut: nameMode === "always" || (nameMode === "hover" && controlsShown)
  HoverHandler {
    id: widgetHover
    onHoveredChanged: {
      if (hovered) { hideControls.stop(); root.controlsShown = true }
      else hideControls.restart()
    }
  }
  Timer { id: hideControls; interval: 700; onTriggered: root.controlsShown = false }

  // Scrolling on the name skips tracks: down = next, up = previous. One
  // step per notch, with a short rest so a fast flick skips only once.
  property real skipWheel: 0
  Timer { id: skipRest; interval: 350 }
  function skipScroll(dy) {
    if (skipRest.running) return
    skipWheel += dy
    if (Math.abs(skipWheel) < 120) return
    control(skipWheel < 0 ? "next" : "prev")
    skipWheel = 0
    skipRest.restart()
  }

  // Held down, the visualizer gives a little, as the bar's own buttons do
  // (WidgetButton's 0.9 press scale and easing); the hit area holds still.
  //
  // The bar lays its own mouse area over every widget (to drag them about)
  // and takes left presses, so the widget's mouse areas never see one. Like
  // WidgetButton, the widget offers triggerPress() and heldButtons: the bar
  // then sets heldButtons while the button is down and calls triggerPress()
  // on the click. Which part was pressed follows the pointer.
  // A system panel that is open covers the bar with its own click catcher
  // and hands a bar click on only to the bar's registered click targets, so
  // the widget registers itself as WidgetButton does; otherwise a click here
  // would only close that panel instead of switching to the card.
  property var registeredBar: null
  function syncClickRegistration() {
    if (registeredBar && registeredBar.unregisterClickTarget) registeredBar.unregisterClickTarget(root)
    registeredBar = root.bar
    if (registeredBar && registeredBar.registerClickTarget) registeredBar.registerClickTarget(root)
  }
  onBarChanged: syncClickRegistration()
  Component.onCompleted: syncClickRegistration()
  Component.onDestruction: if (registeredBar && registeredBar.unregisterClickTarget) registeredBar.unregisterClickTarget(root)

  property int heldButtons: Qt.NoButton
  readonly property bool overName: nameArea.containsMouse
  function triggerPress(button) {
    if (overName) {
      if (button === Qt.RightButton) popupOpen = !popupOpen
      else control("toggle")
    } else {
      if (button === Qt.MiddleButton) control("toggle")
      else popupOpen = !popupOpen
    }
  }
  readonly property bool visHeld: visArea.pressed || (heldButtons !== Qt.NoButton && !overName)
  readonly property bool nameHeld: nameArea.pressed || (heldButtons !== Qt.NoButton && overName)
  property real pressScale: visHeld ? 0.9 : 1
  Behavior on pressScale {
    NumberAnimation { duration: Style.duration(160); easing.type: Easing.Bezier; easing.bezierCurve: Style.easeOut }
  }

  implicitWidth: row.implicitWidth + Style.space(8)
  implicitHeight: barSize

  Row {
    id: row
    // Centred on whole pixels so the slices never land on half a pixel.
    x: Math.round((root.width - width) / 2)
    y: Math.round((root.height - height) / 2)
    spacing: Style.space(2)
    LayoutMirroring.enabled: false
    LayoutMirroring.childrenInherit: true

    // Visualizer (or a music glyph when there is nothing to draw).
    // Visualizer: a deck of slanted slices shaped like the wallpaper
    // switcher's (tall parallelograms leaning right, overlapping so their
    // slanted edges run side by side). The slices never change size; each
    // one glows brighter or dimmer with its band.
    Item {
      id: vis
      anchors.verticalCenter: parent.verticalCenter
      readonly property real sliceH: Math.round(Math.max(10, root.barSize * 0.62))
      readonly property real sliceW: Math.round(sliceH * 0.8)
      readonly property real skew: Math.round(sliceH * 0.26)
      // Overlap by the skew, less a hairline gap, like the switcher's -30.
      // Every term is a whole pixel, so each slice starts on the pixel grid
      // and all slices (and gaps) render identically.
      readonly property real gap: Math.max(1, Style.space(1.5))
      readonly property real step: sliceW - skew + gap
      // The outline is 1px wide; drawing it half a pixel inside the edge
      // puts it on exactly one pixel row/column instead of blurring over two.
      readonly property real inL: 0.5
      function edgeLeft(y) { return skew * (1 - y / sliceH) + inL }
      function edgeRight(y) { return sliceW - skew * y / sliceH - inL }
      readonly property real deckW: (root.bandCount - 1) * step + sliceW
      // The single slice is a little wider than a deck slice, for room
      // inside it; the same lean.
      readonly property bool single: root.visStyle !== "slices"
      // Same proportions as a deck slice, like the bar's other icons.
      readonly property real soloW: sliceW
      // Shorter than a deck slice, to sit level with the bar's icons. Its
      // height is built from whole pixels so Split's three pieces come out
      // exactly equal: three pieces and two gaps.
      readonly property real soloGap: Math.max(1, Style.space(1.5))
      readonly property real soloPiece: Math.max(2, Math.round((sliceH - 4 - 2 * soloGap) / 3))
      readonly property real soloH: 3 * soloPiece + 2 * soloGap
      // The deck's lean, scaled to this height, in whole pixels.
      readonly property real soloSkew: Math.round(soloH * skew / sliceH)
      width: !root.vertical
        ? (single ? soloW : deckW) + Style.space(12)
        : idleGlyph.implicitWidth + Style.space(12)
      height: root.barSize

      Item {
        id: barsRow
        scale: root.pressScale
        // Always drawn on a horizontal bar: stopped, between sources or with
        // cliamp closed, the deck rests dim instead of being swapped out.
        visible: !root.vertical && !vis.single
        // Centred, rounded to whole pixels.
        x: Math.round((vis.width - width) / 2)
        y: Math.round((vis.height - height) / 2)
        width: vis.deckW
        height: vis.sliceH

        Repeater {
          model: root.bandCount

          Item {
            id: slice
            required property int index
            // Map the cliamp bands onto however many slices we draw.
            readonly property real level: {
              var b = root.bands
              if (!b || b.length === 0) return 0
              var i = Math.min(b.length - 1, Math.floor(index * b.length / root.bandCount))
              return b[i]
            }
            // Contrast curve: quiet bands sink to an ember, loud ones flare.
            readonly property real glow: root.visPlaying ? Math.min(1, 0.06 + 1.05 * Math.pow(level, 1.35)) : 0.12

            x: index * vis.step
            width: vis.sliceW
            height: vis.sliceH

            // Glow fill; only its opacity changes per frame.
            Shape {
              anchors.fill: parent
              antialiasing: true
              preferredRendererType: Shape.CurveRenderer
              opacity: slice.glow
              Behavior on opacity {
                // Constant motion between frames: linear, about one frame long.
                NumberAnimation { duration: Style.duration(Math.round(1000 / root.fps)); easing.type: Easing.Linear }
              }
              ShapePath {
                strokeColor: "transparent"
                fillGradient: LinearGradient {
                  x1: 0; y1: 0; x2: 0; y2: vis.sliceH
                  GradientStop { position: 0.0; color: Qt.lighter(Commons.Color.accent, 1.25) }
                  GradientStop { position: 1.0; color: Commons.Color.accent }
                }
                startX: vis.skew; startY: 0
                PathLine { x: vis.sliceW; y: 0 }
                PathLine { x: vis.sliceW - vis.skew; y: vis.sliceH }
                PathLine { x: 0; y: vis.sliceH }
                PathLine { x: vis.skew; y: 0 }
              }
            }

            // Outline, as the switcher's unselected cards; it takes the
            // selected border when its band peaks.
            Shape {
              anchors.fill: parent
              antialiasing: true
              preferredRendererType: Shape.CurveRenderer
              ShapePath {
                fillColor: "transparent"
                strokeColor: slice.level > 0.72 && root.visPlaying
                  ? Commons.Color.imagePicker.selectedBorder
                  : Commons.Color.imagePicker.unselectedBorder
                strokeWidth: 1
                joinStyle: ShapePath.MiterJoin
                startX: vis.edgeLeft(vis.inL); startY: vis.inL
                PathLine { x: vis.edgeRight(vis.inL); y: vis.inL }
                PathLine { x: vis.edgeRight(vis.sliceH - vis.inL); y: vis.sliceH - vis.inL }
                PathLine { x: vis.edgeLeft(vis.sliceH - vis.inL); y: vis.sliceH - vis.inL }
                PathLine { x: vis.edgeLeft(vis.inL); y: vis.inL }
              }
            }
          }
        }
      }

      // The single slice: one slanted slice like the deck's, lit from inside
      // by a soft glowing arc, like a horizon seen from orbit. The arc rises
      // and falls with the sound and drifts slowly side to side; above it
      // the glow fades out, below it a faint haze. The outline lights at a peak.
      Item {
        id: solo
        scale: root.pressScale
        visible: !root.vertical && vis.single
        x: Math.round((vis.width - width) / 2)
        y: Math.round((vis.height - height) / 2)
        width: vis.soloW
        height: vis.soloH
        readonly property real skew: vis.soloSkew
        readonly property color glowColor: root.bar ? root.bar.barForeground : Commons.Color.foreground
        readonly property real peak: {
          var b = root.bands, m = 0
          if (!b) return 0
          for (var i = 0; i < b.length; i++) m = Math.max(m, b[i])
          return m
        }
        // Loudness: mostly the loudest band, some of the average, so the arc
        // follows the beat without jittering on a single band.
        readonly property real energy: {
          var b = root.bands
          if (!root.visPlaying || !b || b.length === 0) return 0
          var sum = 0
          for (var i = 0; i < b.length; i++) sum += b[i]
          return Math.min(1, 0.65 * peak + 0.35 * sum / b.length)
        }
        property real level: energy
        Behavior on level {
          NumberAnimation { duration: Style.duration(Math.round(2000 / root.fps)); easing.type: Easing.Linear }
        }
        function edgeLeft(y) { return skew * (1 - y / height) + vis.inL }
        function edgeRight(y) { return width - skew * y / height - vis.inL }

        // The arc is the rim of a large circle below the slice. Its top sits
        // at `surface`; the circle's centre drifts sideways, tilting the arc.
        readonly property real surface: height * (0.92 - 0.82 * level)
        readonly property real bend: width * 1.6           // centre this far below the floor
        readonly property real cy: height + bend
        readonly property real radius: cy - surface
        readonly property real halo: Math.max(3, height * 0.3)
        readonly property real outer: radius + halo
        readonly property real rim: Math.max(1.5, height * 0.08)
        property real drift: 0.5
        SequentialAnimation on drift {
          running: root.visualizing && root.visStyle === "single"
          loops: Animation.Infinite
          NumberAnimation { from: 0.5; to: 1.4; duration: 3200; easing.type: Easing.InOutSine }
          NumberAnimation { from: 1.4; to: -0.4; duration: 6400; easing.type: Easing.InOutSine }
          NumberAnimation { from: -0.4; to: 0.5; duration: 3200; easing.type: Easing.InOutSine }
        }
        readonly property real cx: width * drift

        // A dim fill of the whole slice, so it reads as a slice at rest.
        Shape {
          visible: root.visStyle === "single"
          anchors.fill: parent
          antialiasing: true
          preferredRendererType: Shape.CurveRenderer
          opacity: 0.10
          ShapePath {
            strokeColor: "transparent"
            fillColor: solo.glowColor
            startX: solo.skew; startY: 0
            PathLine { x: solo.width; y: 0 }
            PathLine { x: solo.width - solo.skew; y: solo.height }
            PathLine { x: 0; y: solo.height }
            PathLine { x: solo.skew; y: 0 }
          }
        }

        // The glow, filling the slice's own shape so it never spills out.
        Shape {
          anchors.fill: parent
          antialiasing: true
          preferredRendererType: Shape.CurveRenderer
          visible: root.visPlaying && root.visStyle === "single"
          opacity: Math.min(1, 0.35 + 0.9 * solo.level)
          ShapePath {
            strokeColor: "transparent"
            fillGradient: RadialGradient {
              centerX: solo.cx; centerY: solo.cy; centerRadius: solo.outer
              focalX: solo.cx; focalY: solo.cy; focalRadius: 0
              GradientStop { position: 0.0; color: Qt.rgba(solo.glowColor.r, solo.glowColor.g, solo.glowColor.b, 0.10) }
              GradientStop { position: Math.max(0, (solo.radius - solo.rim * 4) / solo.outer); color: Qt.rgba(solo.glowColor.r, solo.glowColor.g, solo.glowColor.b, 0.22) }
              GradientStop { position: Math.max(0, (solo.radius - solo.rim) / solo.outer); color: Qt.rgba(solo.glowColor.r, solo.glowColor.g, solo.glowColor.b, 0.6) }
              GradientStop { position: solo.radius / solo.outer; color: Qt.rgba(solo.glowColor.r, solo.glowColor.g, solo.glowColor.b, 1.0) }
              GradientStop { position: Math.min(1, (solo.radius + solo.halo * 0.35) / solo.outer); color: Qt.rgba(solo.glowColor.r, solo.glowColor.g, solo.glowColor.b, 0.3) }
              GradientStop { position: 1.0; color: Qt.rgba(solo.glowColor.r, solo.glowColor.g, solo.glowColor.b, 0) }
            }
            startX: solo.skew; startY: 0
            PathLine { x: solo.width; y: 0 }
            PathLine { x: solo.width - solo.skew; y: solo.height }
            PathLine { x: 0; y: solo.height }
            PathLine { x: solo.skew; y: 0 }
          }
        }

        Shape {
          visible: root.visStyle === "single"
          anchors.fill: parent
          antialiasing: true
          preferredRendererType: Shape.CurveRenderer
          ShapePath {
            fillColor: "transparent"
            strokeColor: solo.peak > 0.72 && root.visPlaying
              ? Commons.Color.imagePicker.selectedBorder
              : Commons.Color.imagePicker.unselectedBorder
            strokeWidth: 1
            joinStyle: ShapePath.MiterJoin
            startX: solo.edgeLeft(vis.inL); startY: vis.inL
            PathLine { x: solo.edgeRight(vis.inL); y: vis.inL }
            PathLine { x: solo.edgeRight(solo.height - vis.inL); y: solo.height - vis.inL }
            PathLine { x: solo.edgeLeft(solo.height - vis.inL); y: solo.height - vis.inL }
            PathLine { x: solo.edgeLeft(vis.inL); y: vis.inL }
          }
        }

        // Split: the slice cut across into top, middle and bottom, solid in
        // the bar's text colour. While sound plays the top (treble) and the
        // bottom (bass) flash to the theme accent on their beats; when the
        // sound stops they settle back to solid.
        Item {
          id: split
          visible: root.visStyle === "split"
          anchors.fill: parent
          // Whole-pixel pieces of equal height (see vis.soloH): every
          // horizontal edge lands on a pixel boundary, and the three pieces
          // share one pair of slanted edges, so their sides line up.
          readonly property real gap: vis.soloGap
          readonly property real piece: vis.soloPiece
          readonly property real midH: piece
          readonly property color solid: solo.glowColor
          readonly property color accent: Commons.Color.accent
          function bandLevel(from, to) {
            var b = root.bands
            if (!root.visPlaying || !b || b.length === 0) return 0
            var n = b.length, m = 0
            for (var i = Math.floor(from * n); i < Math.max(Math.floor(from * n) + 1, Math.floor(to * n)) && i < n; i++) m = Math.max(m, b[i])
            return m
          }
          // How far each piece is lit: a beat over the threshold lights it.
          function lit(level) { return Math.max(0, Math.min(1, (level - 0.3) / 0.35)) }
          function mix(t) {
            return Qt.rgba(solid.r + (accent.r - solid.r) * t, solid.g + (accent.g - solid.g) * t,
                           solid.b + (accent.b - solid.b) * t, 1)
          }
          property real topLit: lit(bandLevel(0.55, 1))
          property real bottomLit: lit(bandLevel(0, 0.3))
          Behavior on topLit { NumberAnimation { duration: Style.duration(90); easing.type: Easing.OutCubic } }
          Behavior on bottomLit { NumberAnimation { duration: Style.duration(90); easing.type: Easing.OutCubic } }

          Repeater {
            model: 3
            Shape {
              id: pc
              required property int index
              readonly property real y0: index === 0 ? 0 : index === 1 ? split.piece + split.gap : split.piece + split.midH + 2 * split.gap
              readonly property real y1: index === 0 ? split.piece : index === 1 ? y0 + split.midH : solo.height
              function lx(y) { return solo.skew * (1 - y / solo.height) }
              function rx(y) { return solo.width - solo.skew * y / solo.height }
              anchors.fill: parent
              antialiasing: true
              preferredRendererType: Shape.CurveRenderer
              ShapePath {
                strokeColor: "transparent"
                fillColor: pc.index === 0 ? split.mix(split.topLit)
                  : pc.index === 2 ? split.mix(split.bottomLit)
                  : split.solid
                startX: pc.lx(pc.y0); startY: pc.y0
                PathLine { x: pc.rx(pc.y0); y: pc.y0 }
                PathLine { x: pc.rx(pc.y1); y: pc.y1 }
                PathLine { x: pc.lx(pc.y1); y: pc.y1 }
                PathLine { x: pc.lx(pc.y0); y: pc.y0 }
              }
            }
          }
        }
      }

      Text {
        id: idleGlyph
        scale: root.pressScale
        visible: root.vertical
        anchors.centerIn: parent
        textFormat: Text.PlainText
        text: "\u{F075A}"
        color: root.bar ? root.bar.barForeground : Commons.Color.foreground
        opacity: root.connected ? 1 : 0.5
        font.family: root.bar ? root.bar.fontFamily : Style.font.family
        font.pixelSize: Style.font.body
      }

      MouseArea {
        id: visArea
        anchors.fill: parent
        hoverEnabled: true
        cursorShape: Qt.PointingHandCursor
        acceptedButtons: Qt.LeftButton | Qt.RightButton | Qt.MiddleButton
        onClicked: function(mouse) {
          if (mouse.button === Qt.MiddleButton) root.control("toggle")
          else root.popupOpen = !root.popupOpen
        }
        onWheel: function(wheel) {
          if (!root.connected) return
          root.cliamp(["volume", wheel.angleDelta.y > 0 ? "up" : "down"])
        }
        onEntered: if (root.bar) root.bar.showTooltip(vis, root.browserTarget
          ? root.clean(root.browserTarget.trackTitle, 200) + (root.browserTarget.trackArtist ? " — " + root.clean(root.browserTarget.trackArtist, 120) : "")
          : root.hasTrack
          ? root.title + (root.artist ? " — " + root.artist : "")
          : strings.t(root.connected ? "tooltip.open" : "tooltip.launch"))
        onExited: if (root.bar) root.bar.hideTooltip(vis)
      }
    }

    // The name of what plays (cliamp or the browser), revealed on hover:
    // click it to pause or resume, scroll on it to skip. Dimmed while
    // paused; a long name rotates round, rests and goes again.
    Item {
      id: nowName
      visible: (root.connected || root.browserTarget !== null) && !root.vertical && width > 0
      anchors.verticalCenter: parent.verticalCenter
      readonly property string label: root.targetTitle !== "" ? root.targetTitle : strings.t("card.nothing")
      // Fixed slot: the bar does not shift when the song changes. Short
      // names sit centred in it; long ones rotate inside it.
      readonly property real slot: root.titleMaxWidth + Style.space(12)
      width: root.nameOut ? slot : 0
      height: root.barSize
      clip: true
      opacity: root.nameOut ? 1 : 0
      Behavior on width { NumberAnimation { duration: Style.duration(root.nameOut ? 200 : 140); easing.type: Easing.OutCubic } }
      Behavior on opacity { NumberAnimation { duration: Style.duration(root.nameOut ? 200 : 140); easing.type: Easing.OutCubic } }

      // Full-size content that the growing slot uncovers, so the name does
      // not reflow while it opens.
      Item {
        id: nameInner
        width: nowName.slot
        height: parent.height
        enabled: root.nameOut

      Marquee {
        id: nameMarquee
        anchors.centerIn: parent
        width: Math.min(parent.width - Style.space(12), contentWidth)
        height: parent.height
        text: nowName.label
        sliceEdges: true
        color: root.bar ? root.bar.barForeground : Commons.Color.foreground
        fontFamily: root.bar ? root.bar.fontFamily : Style.font.family
        pixelSize: Style.font.body
        // Scrolls only while it is open, something plays and the bar shows.
        active: root.nameOut && root.targetPlaying && root.onScreen && !root.popupOpen
        opacity: root.targetPlaying ? 1 : 0.55
        scale: root.nameHeld ? 0.9 : 1
        Behavior on opacity { NumberAnimation { duration: Style.duration(160); easing.type: Easing.OutCubic } }
        Behavior on scale { NumberAnimation { duration: Style.duration(160); easing.type: Easing.Bezier; easing.bezierCurve: Style.easeOut } }
      }

      MouseArea {
        id: nameArea
        anchors.fill: parent
        hoverEnabled: true
        cursorShape: Qt.PointingHandCursor
        acceptedButtons: Qt.LeftButton | Qt.RightButton
        onClicked: function(mouse) {
          if (mouse.button === Qt.RightButton) root.popupOpen = !root.popupOpen
          else root.control("toggle")
        }
        onWheel: function(wheel) { root.skipScroll(wheel.angleDelta.y) }
        onEntered: if (root.bar) root.bar.showTooltip(nowName, root.targetTitle !== ""
          ? root.targetTitle + (root.targetArtist ? " — " + root.targetArtist : "") + "\n" + strings.t("tooltip.toggle") + "\n" + strings.t("tooltip.skip")
          : strings.t("tooltip.toggle") + "\n" + strings.t("tooltip.skip"))
        onExited: if (root.bar) root.bar.hideTooltip(nowName)
      }
      }
    }
    // On a vertical bar there is no room for the name: keep the glyph.
    WidgetButton {
      visible: (root.connected || root.browserTarget !== null) && root.vertical
      bar: root.bar
      text: root.targetPlaying ? "\u{F03E4}" : "\u{F040A}"
      horizontalMargin: 5
      tooltipText: strings.t("tooltip.toggle")
      onPressed: function(b) { root.control("toggle") }
    }
  }

  // ---- Esc ---------------------------------------------------------------
  readonly property var barScreen: root.QsWindow.window ? root.QsWindow.window.screen : null
  // The card hangs off the bar, which never takes the keyboard, so Esc
  // cannot reach it. While the card is open, a 1px see-through layer on the
  // same screen takes the keyboard instead, closes the card on Esc, and lets
  // every click through (empty input mask).
  PanelWindow {
    id: escLayer
    screen: root.barScreen
    visible: root.popupOpen && root.barScreen !== null
    color: "transparent"
    implicitWidth: 1
    implicitHeight: 1
    anchors.top: true
    anchors.left: true
    exclusionMode: ExclusionMode.Ignore
    mask: Region {}
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.namespace: "mavrick-player-esc"
    WlrLayershell.keyboardFocus: WlrKeyboardFocus.Exclusive

    Item {
      id: escCatcher
      anchors.fill: parent
      focus: true
      Keys.onPressed: function(event) {
        if (root.searchKey(event)) { event.accepted = true; return }
        if (event.key === Qt.Key_Escape) { event.accepted = true; root.close() }
      }
    }
    onVisibleChanged: if (visible) escCatcher.forceActiveFocus()
  }

  // Click-outside dismissal, done here rather than by the card so the Esc
  // layer can be on the list: a click anywhere but the card, the bar or the
  // Esc layer closes the card.
  HyprlandFocusGrab {
    active: root.popupOpen && escLayer.visible
    windows: root.QsWindow.window ? [popup, root.QsWindow.window, escLayer] : [popup, escLayer]
    onCleared: root.close()
  }

  // ---- card ------------------------------------------------------------
  PopupCard {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    triggerMode: "manual"   // outside clicks: see the HyprlandFocusGrab above
    contentWidth: popup.fittedContentWidth(Style.space(380))
    contentHeight: popup.fittedContentHeight(column.implicitHeight)


    Column {
      id: column
      width: parent.width
      spacing: Style.space(10)

      // Header: the player's mark, name and state, and its three actions:
      // open cliamp, settings, and start or quit cliamp.
      Item {
        id: header
        width: parent.width
        height: Math.max(headMark.height, headActions.implicitHeight)

        BorderSurface {
          id: headMark
          width: Style.space(38)
          height: Style.space(38)
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          radius: Style.cornerRadius
          color: Style.normalFillFor(Commons.Color.popups.text, root.accent1)
          borderSpec: Border.controlSpec("normal", Commons.Color.popups.text, root.accent1)
          Text {
            anchors.centerIn: parent
            textFormat: Text.PlainText
            text: "\u{F075A}"
            color: root.accent1
            font.family: Style.font.family
            font.pixelSize: Style.font.iconLarge
          }
        }

        Column {
          anchors.left: headMark.right
          anchors.leftMargin: Style.space(10)
          anchors.right: headActions.left
          anchors.rightMargin: Style.space(8)
          anchors.verticalCenter: parent.verticalCenter
          spacing: Style.space(1)

          Row {
            spacing: Style.space(8)
            Text {
              textFormat: Text.PlainText
              text: root.settingsOpen ? strings.t("settings.title") : strings.t("card.title")
              color: Commons.Color.popups.text
              font.family: Style.font.family
              font.pixelSize: Style.font.subtitle
              font.bold: true
            }
            // State dot: accent while playing, dim otherwise.
            Rectangle {
              anchors.verticalCenter: parent.verticalCenter
              width: Style.space(7)
              height: width
              radius: width / 2
              color: root.playing ? root.accent1
                : Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.3)
            }
          }
          Text {
            width: parent.width
            elide: Text.ElideRight
            textFormat: Text.PlainText
            text: root.starting ? strings.t("card.starting")
              : !root.connected ? strings.t(root.terminalRunning ? "card.outside" : "card.notRunning")
              : root.playerState === "playing" ? strings.t("card.playing")
              : root.playerState === "paused" ? strings.t("card.paused")
              : strings.t("card.stopped")
            color: Qt.darker(Commons.Color.popups.text, 1.4)
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }
        }

        Row {
          id: headActions
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          spacing: Style.space(2)

          Button {
            iconText: "\u{F018D}"
            tooltipText: strings.t("tooltip.openCliamp")
            foreground: Commons.Color.popups.text
            accent: root.accent1
            // Not while a cliamp outside the Player holds the music.
            visible: root.connected || !root.terminalRunning
            onClicked: { root.close(); root.openUi() }
          }
          Button {
            iconText: "\u{F0493}"
            tooltipText: strings.t(root.settingsOpen ? "tooltip.settingsBack" : "tooltip.settings")
            foreground: root.settingsOpen ? root.accent1 : Commons.Color.popups.text
            accent: root.accent1
            selected: root.settingsOpen
            onClicked: root.settingsOpen = !root.settingsOpen
          }
          Button {
            iconText: "\u{F011}"
            tooltipText: strings.t(root.connected ? "tooltip.quit" : "tooltip.start")
            foreground: Commons.Color.popups.text
            accent: root.accent1
            enabled: root.connected || (!root.starting && !root.terminalRunning)
            opacity: enabled ? 1 : 0.4
            onClicked: root.connected ? root.cliamp(["quit"]) : root.launch(false)
          }
        }
      }

      PanelSeparator {
        foreground: Commons.Color.popups.text
      }

      // ---- settings page ------------------------------------------------
      Column {
        id: settingsPage
        visible: root.settingsOpen
        width: parent.width
        spacing: Style.space(12)

        Setting {
          label: strings.t("settings.visualizer")
          Choice {
            value: root.visStyle
            options: [
              { value: "slices", label: strings.t("settings.vis.slices") },
              { value: "single", label: strings.t("settings.vis.single") },
              { value: "split", label: strings.t("settings.vis.split") }
            ]
            onPicked: function(v) { root.setOpt("visualizer", v) }
          }
        }
        Setting {
          visible: root.visStyle === "slices"
          label: strings.t("settings.bands")
          Choice {
            value: String(root.bandCount)
            options: ["6", "8", "10", "12", "16"]
            onPicked: function(v) { root.setOpt("bands", Number(v)) }
          }
        }
        Setting {
          label: strings.t("settings.trackName")
          Choice {
            value: root.nameMode
            options: [
              { value: "hover", label: strings.t("settings.name.hover") },
              { value: "always", label: strings.t("settings.name.always") },
              { value: "hidden", label: strings.t("settings.name.hidden") }
            ]
            onPicked: function(v) { root.setOpt("trackName", v) }
          }
        }
        Setting {
          visible: root.nameMode !== "hidden"
          label: strings.t("settings.nameWidth")
          Choice {
            value: String(Math.round(Number(root.opt("titleWidth", 130))))
            options: [
              { value: "100", label: strings.t("settings.width.narrow") },
              { value: "130", label: strings.t("settings.width.medium") },
              { value: "170", label: strings.t("settings.width.wide") },
              { value: "220", label: strings.t("settings.width.wider") }
            ]
            onPicked: function(v) { root.setOpt("titleWidth", Number(v)) }
          }
        }
        Setting {
          label: strings.t("settings.fps")
          Choice {
            value: String(root.fps)
            options: [
              { value: "20", label: strings.t("settings.fps.low") },
              { value: "30", label: strings.t("settings.fps.normal") },
              { value: "60", label: strings.t("settings.fps.smooth") }
            ]
            onPicked: function(v) { root.setOpt("fps", Number(v)) }
          }
        }
        Toggle {
          width: parent.width
          label: strings.t("settings.browserVis")
          description: strings.t("settings.browserVis.help")
          checked: root.browserVis
          foreground: Commons.Color.popups.text
          accent: root.accent1
          titleSize: Style.font.body
          onClicked: root.setOpt("browserVisualizer", !root.browserVis)
        }
      }

      // ---- player page --------------------------------------------------
      Column {
        id: mainPage
        visible: !root.settingsOpen
        width: parent.width
        spacing: Style.space(10)

      // Browser media: only while a browser tab is playing or paused. The
      // tab's thumbnail covers the whole block, under a scrim for legibility.
      Repeater {
        model: root.browserPlayers

        Column {
          id: bblock
          required property var modelData
          readonly property var player: modelData
          readonly property real len: player && player.lengthSupported ? Math.max(0, player.length) : 0
          width: column.width
          spacing: Style.space(10)

          Row {
            width: parent.width
            spacing: Style.space(10)

            BorderSurface {
              id: artBox
              width: Style.space(48)
              height: Style.space(48)
              anchors.verticalCenter: parent.verticalCenter
              radius: Style.cornerRadius
              color: Style.normalFillFor(Commons.Color.popups.text, root.accent1)
              borderSpec: Border.controlSpec("normal", Commons.Color.popups.text, root.accent1)

              // Only while the card is open, decoded at the drawn size.
              SizedImage {
                id: bart
                anchors.fill: parent
                anchors.margins: Style.space(2)
                crop: true
                cache: false
                url: popup.visible && bblock.player && /^(https|file):/.test(String(bblock.player.trackArtUrl || ""))
                  ? bblock.player.trackArtUrl : ""
                visible: String(url) !== ""
              }
              Text {
                anchors.centerIn: parent
                visible: bart.status !== Image.Ready
                textFormat: Text.PlainText
                text: "\u{F059F}"
                color: root.accent3
                font.family: Style.font.family
                font.pixelSize: Style.font.iconLarge
              }
            }

            Column {
              width: parent.width - artBox.width - parent.spacing
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(2)

              Text {
                width: parent.width
                elide: Text.ElideRight
                textFormat: Text.PlainText
                text: (bblock.player.isPlaying ? "\u{F040A}  " : "\u{F03E4}  ") + root.browserLabel(bblock.player)
                color: root.accent3
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                font.bold: true
              }
              Marquee {
                width: parent.width
                text: root.clean(bblock.player.trackTitle, 300)
                pixelSize: Style.font.subtitle
                bold: true
                active: popup.visible
              }
              Text {
                width: parent.width
                elide: Text.ElideRight
                visible: text !== ""
                textFormat: Text.PlainText
                text: root.clean(bblock.player.trackArtist, 120)
                color: Qt.darker(Commons.Color.popups.text, 1.35)
                font.family: Style.font.family
                font.pixelSize: Style.font.bodySmall
              }
            }
          }

          // Progress (sites that report a length, such as YouTube).
          Column {
            visible: bblock.len > 0
            width: parent.width
            spacing: Style.space(4)

            ProgressTrack {
              width: parent.width
              fraction: bblock.len > 0 ? bblock.player.position / bblock.len : 0
              MouseArea {
                anchors.fill: parent
                anchors.margins: -Style.space(4)
                enabled: bblock.player.canSeek && bblock.len > 0
                cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
                onClicked: function(mouse) {
                  bblock.player.position = Math.max(0, Math.min(1, mouse.x / width)) * bblock.len
                }
              }
            }
            Item {
              width: parent.width
              height: bpos.implicitHeight
              Text {
                id: bpos
                textFormat: Text.PlainText
                text: root.clock(bblock.player.position)
                color: Qt.darker(Commons.Color.popups.text, 1.3)
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }
              Text {
                anchors.right: parent.right
                textFormat: Text.PlainText
                text: root.clock(bblock.len)
                color: Qt.darker(Commons.Color.popups.text, 1.3)
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }
            }
          }

          RowLayout {
            width: parent.width
            spacing: Style.space(6)
            LayoutMirroring.enabled: false
            LayoutMirroring.childrenInherit: true

            Ctl {
              iconText: "\u{F04AE}"
              tooltipText: strings.t("tooltip.prev")
              enabled: bblock.player.canGoPrevious
              opacity: enabled ? 1 : 0.4
              onClicked: bblock.player.previous()
            }
            Ctl {
              primary: true
              iconText: bblock.player.isPlaying ? "\u{F03E4}" : "\u{F040A}"
              tooltipText: strings.t("tooltip.toggle")
              enabled: bblock.player.canTogglePlaying
              opacity: enabled ? 1 : 0.4
              onClicked: bblock.player.togglePlaying()
            }
            Ctl {
              iconText: "\u{F04AD}"
              tooltipText: strings.t("tooltip.next")
              enabled: bblock.player.canGoNext
              opacity: enabled ? 1 : 0.4
              onClicked: bblock.player.next()
            }
          }

          PanelSeparator {
            foreground: Commons.Color.popups.text
          }
        }
      }

      // Track. Shown with cliamp off too: play starts it.
      Column {
        width: parent.width
        spacing: Style.space(3)

        Marquee {
          width: parent.width
          text: root.title || strings.t("card.nothing")
          pixelSize: Style.font.subtitle
          bold: true
          active: popup.visible
        }
        Text {
          textFormat: Text.PlainText
          width: parent.width
          elide: Text.ElideRight
          visible: root.soundVerb !== ""
          // Styled like the Audio card's volume mood ("EASY LISTENING").
          text: root.soundVerb.toUpperCase()
          color: Qt.darker(Commons.Color.popups.text, 1.4)
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
          font.bold: true
          font.letterSpacing: 1.2
        }
        Text {
          textFormat: Text.PlainText
          width: parent.width
          elide: Text.ElideRight
          visible: text !== ""
          text: [root.artist, root.album].filter(function(s) { return s !== "" }).join("  ·  ")
          color: Qt.darker(Commons.Color.popups.text, 1.35)
          font.family: Style.font.family
          font.pixelSize: Style.font.bodySmall
        }
      }

      // Progress.
      Column {
        visible: root.hasTrack
        width: parent.width
        spacing: Style.space(4)

        ProgressTrack {
          width: parent.width
          fraction: root.duration > 0 ? root.position / root.duration : 0
          MouseArea {
            anchors.fill: parent
            anchors.margins: -Style.space(4)
            enabled: root.duration > 0
            cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
            onClicked: function(mouse) {
              var pct = Math.max(0, Math.min(100, mouse.x / width * 100))
              Quickshell.execDetached(["cliamp", "remote", "call", "player.seek", "percent=" + pct.toFixed(1)])
            }
          }
        }
        Item {
          width: parent.width
          height: posText.implicitHeight
          Text {
            id: posText
            textFormat: Text.PlainText
            text: root.clock(root.position)
            color: Qt.darker(Commons.Color.popups.text, 1.5)
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }
          Text {
            anchors.right: parent.right
            textFormat: Text.PlainText
            text: root.playerState === "paused" ? strings.t("card.paused")
              : root.playerState === "stopped" ? strings.t("card.stopped")
              : root.duration > 0 ? root.clock(root.duration) : strings.t("card.live")
            color: Qt.darker(Commons.Color.popups.text, 1.5)
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }
        }
      }

      // Controls: equal-width buttons spanning the card, one line, so the
      // glyphs and the toggles' fills all line up with the card's edges.
      // With cliamp off, play starts it in the background and plays; the
      // others wait for it.
      RowLayout {
        id: controls
        width: parent.width
        spacing: Style.space(6)
        LayoutMirroring.enabled: false
        LayoutMirroring.childrenInherit: true

        Ctl {
          iconText: root.shuffleOn ? "\u{F049D}" : "\u{F049E}"
          tooltipText: strings.t("card.shuffle")
          lit: root.shuffleOn
          opacity: !enabled ? 0.4 : root.shuffleOn ? 1 : 0.55
          enabled: root.connected
          onClicked: root.cliamp(["shuffle", "toggle"])
        }
        Ctl {
          iconText: "\u{F04AE}"
          tooltipText: strings.t("tooltip.prev")
          enabled: root.connected
          opacity: enabled ? 1 : 0.4
          onClicked: root.cliamp(["prev"])
        }
        Ctl {
          primary: true
          iconText: root.playing ? "\u{F03E4}" : "\u{F040A}"
          tooltipText: strings.t(root.connected ? "tooltip.toggle" : "tooltip.startPlay")
          enabled: root.connected || (!root.starting && !root.terminalRunning)
          onClicked: root.connected ? root.cliamp(["toggle"]) : root.launch()
        }
        Ctl {
          iconText: "\u{F04DB}"
          tooltipText: strings.t("card.stop")
          enabled: root.connected
          opacity: enabled ? 1 : 0.4
          onClicked: root.cliamp(["stop"])
        }
        Ctl {
          iconText: "\u{F04AD}"
          tooltipText: strings.t("tooltip.next")
          enabled: root.connected
          opacity: enabled ? 1 : 0.4
          onClicked: root.cliamp(["next"])
        }
        Ctl {
          iconText: root.repeatMode === "one" ? "\u{F0458}" : root.repeatMode === "all" ? "\u{F0456}" : "\u{F0457}"
          tooltipText: strings.t("card.repeat")
          lit: root.repeatMode !== "off"
          opacity: !enabled ? 0.4 : root.repeatMode !== "off" ? 1 : 0.55
          enabled: root.connected
          onClicked: root.cliamp(["repeat"])
        }
      }

      PanelSeparator {
        visible: root.connected
        foreground: Commons.Color.popups.text
      }

      // Source: one chip per cliamp provider. A chip unfolds that provider's
      // playlists; picking one replaces the queue, and the queue below
      // follows on cliamp's next state event.
      Column {
        id: sourceSection
        visible: root.connected && root.providers.length > 0
        width: parent.width
        spacing: Style.space(6)

        Row {
          spacing: Style.space(8)
          Text {
            textFormat: Text.PlainText
            text: strings.t("card.source")
            color: root.accent1
            font.family: Style.font.family
            font.pixelSize: Style.font.body
            font.bold: true
          }
          Text {
            anchors.verticalCenter: parent.verticalCenter
            textFormat: Text.PlainText
            text: root.activeSource === "" ? ""
              : root.providerName(root.activeSource) + (root.activePlaylist ? "  ·  " + root.activePlaylist : "")
            color: Qt.darker(Commons.Color.popups.text, 1.5)
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
            elide: Text.ElideRight
            width: Math.min(implicitWidth, sourceSection.width - Style.space(80))
          }
        }

        // Chips keep their natural text size and are stretched evenly so the
        // line spans the card's full width; both ends sit on the separator
        // lines. If they cannot fit on one line, they go two to a line.
        Item {
          id: chipBox
          width: parent.width
          height: chipFlow.height
          readonly property real gap: Style.space(4)
          property int tick: 0
          readonly property real naturalSum: {
            tick
            var sum = 0
            for (var i = 0; i < chipRepeater.count; i++) {
              var it = chipRepeater.itemAt(i)
              if (it) sum += it.implicitWidth
            }
            return sum
          }
          readonly property int n: chipRepeater.count
          readonly property bool oneLine: n > 0 && naturalSum + (n - 1) * gap <= width
          readonly property real extra: oneLine ? (width - naturalSum - (n - 1) * gap) / n : 0

          function widthFor(index, natural) {
            if (oneLine) {
              if (index < n - 1) return Math.floor(natural + extra)
              var used = 0
              for (var i = 0; i < n - 1; i++) {
                var it = chipRepeater.itemAt(i)
                if (it) used += Math.floor(it.implicitWidth + extra)
              }
              return width - used - (n - 1) * gap
            }
            var half = Math.floor((width - gap) / 2)
            return index % 2 === 0 ? half : width - gap - half
          }

          Flow {
            id: chipFlow
            width: parent.width
            spacing: chipBox.gap

            Repeater {
              id: chipRepeater
              model: root.providers
              onItemAdded: chipBox.tick++
              onItemRemoved: chipBox.tick++

              Button {
                required property var modelData
                required property int index
                width: chipBox.widthFor(index, implicitWidth)
              text: modelData.name
              fontSize: Style.font.bodySmall
              accent: root.accent1
              foreground: modelData.key === root.activeSource ? root.accent1 : Commons.Color.popups.text
              selected: modelData.key === root.activeSource
              bordered: true
              active: modelData.key === root.browseProvider
              onClicked: root.browse(modelData.key)
              }
            }
          }
        }

        Text {
          visible: root.browseProvider !== "" && (root.playlistsLoading || root.playlists.length === 0)
          textFormat: Text.PlainText
          text: root.playlistsLoading ? strings.t("card.loading") : strings.t("card.noPlaylists")
          color: Qt.darker(Commons.Color.popups.text, 1.5)
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
          leftPadding: Style.space(4)
        }

        ListView {
          id: playlistList
          visible: root.browseProvider !== "" && !root.playlistsLoading && count > 0
          width: parent.width
          readonly property real rowH: Style.space(32)
          height: visible ? Math.min(6, count) * rowH : 0
          clip: true
          boundsBehavior: Flickable.StopAtBounds
          model: root.playlists

          delegate: BorderSurface {
            id: prow
            required property var modelData
            readonly property bool current: root.browseProvider === root.activeSource
              && modelData.name === root.activePlaylist
            width: playlistList.width
            height: playlistList.rowH
            radius: Style.cornerRadius
            color: current ? Style.selectedFillFor(Commons.Color.popups.text, Commons.Color.accent)
              : phover.containsMouse ? Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.07)
              : "transparent"
            borderSpec: Border.none()

            Text {
              id: pcount
              anchors.right: parent.right
              anchors.rightMargin: Style.space(8)
              anchors.verticalCenter: parent.verticalCenter
              visible: prow.modelData.count >= 0
              textFormat: Text.PlainText
              text: strings.tn("card.tracks", prow.modelData.count).arg(Commons.I18n.formatNumber(prow.modelData.count))
              color: Qt.darker(Commons.Color.popups.text, 1.6)
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
            }
            Text {
              anchors.left: parent.left
              anchors.leftMargin: Style.space(8)
              anchors.right: pcount.visible ? pcount.left : parent.right
              anchors.rightMargin: Style.space(8)
              anchors.verticalCenter: parent.verticalCenter
              elide: Text.ElideRight
              textFormat: Text.PlainText
              text: (prow.modelData.folder ? "\u{F024B}  " : "\u{F0CB8}  ") + prow.modelData.name
              color: Commons.Color.popups.text
              font.family: Style.font.family
              font.pixelSize: Style.font.bodySmall
              font.bold: prow.current
            }
            MouseArea {
              id: phover
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: root.loadPlaylist(root.browseProvider, prow.modelData)
            }
          }
        }
      }

      PanelSeparator {
        visible: root.connected && sourceSection.visible
        foreground: Commons.Color.popups.text
      }

      // Search: "/" (or a click) starts it; results play on click or Enter.
      BorderSurface {
        id: searchBar
        visible: root.connected
        width: parent.width
        height: Style.space(32)
        radius: Style.cornerRadius
        color: root.searchActive ? Style.normalFillFor(Commons.Color.popups.text, root.accent1) : "transparent"
        borderSpec: Border.controlSpec(root.searchActive ? "focus" : (searchMouse.containsMouse ? "hover-cursor" : "normal"),
                                       Commons.Color.popups.text, root.accent1)

        Text {
          id: searchIcon
          anchors.left: parent.left
          anchors.leftMargin: Style.space(10)
          anchors.verticalCenter: parent.verticalCenter
          textFormat: Text.PlainText
          text: "\u{F0349}"
          color: root.searchActive ? root.accent1 : Qt.darker(Commons.Color.popups.text, 1.5)
          font.family: Style.font.family
          font.pixelSize: Style.font.body
        }
        Item {
          id: searchTextBox
          anchors.left: searchIcon.right
          anchors.leftMargin: Style.space(8)
          anchors.right: searchKeyHint.left
          anchors.rightMargin: Style.space(8)
          anchors.verticalCenter: parent.verticalCenter
          height: searchText.implicitHeight
          clip: true
          Text {
            id: searchText
            // Keep the end in view while typing a long query.
            x: Math.min(0, searchTextBox.width - implicitWidth - searchCaret.width - 1)
            textFormat: Text.PlainText
            text: root.searchQuery !== "" ? root.searchQuery
              : strings.t("search.placeholder").arg(root.searchScope)
            color: root.searchQuery !== "" ? Commons.Color.popups.text : Qt.darker(Commons.Color.popups.text, 1.6)
            font.family: Style.font.family
            font.pixelSize: Style.font.bodySmall
          }
          Rectangle {
            id: searchCaret
            visible: root.searchActive
            x: root.searchQuery !== "" ? searchText.x + searchText.implicitWidth + 1 : 0
            anchors.verticalCenter: parent.verticalCenter
            width: Math.max(1, Style.space(1.5))
            height: searchText.implicitHeight
            color: root.accent1
            SequentialAnimation on opacity {
              running: root.searchActive && root.popupOpen
              loops: Animation.Infinite
              PropertyAction { value: 1 }
              PauseAnimation { duration: 530 }
              PropertyAction { value: 0 }
              PauseAnimation { duration: 530 }
              onRunningChanged: if (!running) searchCaret.opacity = 1
            }
          }
        }
        // Right end: the "/" key while idle; while searching, a spinner
        // glyph while waiting, else a clear button.
        Text {
          id: searchKeyHint
          anchors.right: parent.right
          anchors.rightMargin: Style.space(10)
          anchors.verticalCenter: parent.verticalCenter
          textFormat: Text.PlainText
          text: !root.searchActive ? "/" : root.searching ? "\u{F0453}" : "\u{F0156}"
          color: Qt.darker(Commons.Color.popups.text, 1.5)
          font.family: Style.font.family
          font.pixelSize: Style.font.bodySmall
          font.bold: !root.searchActive
          MouseArea {
            anchors.fill: parent
            anchors.margins: -Style.space(6)
            enabled: root.searchActive && !root.searching
            cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
            onClicked: root.endSearch()
          }
        }
        MouseArea {
          id: searchMouse
          anchors.fill: parent
          anchors.rightMargin: Style.space(28)
          hoverEnabled: true
          cursorShape: Qt.IBeamCursor
          onClicked: root.startSearch()
        }
      }

      Text {
        visible: root.searchActive && root.searchQuery.trim() !== "" && !root.searching && root.searchResults.length === 0
        width: parent.width
        textFormat: Text.PlainText
        text: strings.t("search.none")
        color: Qt.darker(Commons.Color.popups.text, 1.5)
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
      }

      ListView {
        id: resultList
        visible: root.searchActive && root.searchResults.length > 0
        width: parent.width
        readonly property real rowH: Style.space(38)
        height: visible ? Math.min(7, count) * rowH : 0
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        model: root.searchResults
        currentIndex: root.searchCursor
        onCurrentIndexChanged: if (currentIndex >= 0) positionViewAtIndex(currentIndex, ListView.Contain)

        delegate: BorderSurface {
          id: rrow
          required property var modelData
          required property int index
          readonly property bool hot: index === root.searchCursor
          width: resultList.width
          height: resultList.rowH
          radius: Style.cornerRadius
          color: hot ? Style.selectedFillFor(Commons.Color.popups.text, root.accent1) : "transparent"
          borderSpec: hot ? Border.controlSpec("normal", Commons.Color.popups.text, root.accent1) : Border.none()

          Text {
            id: rtime
            anchors.right: parent.right
            anchors.rightMargin: Style.space(8)
            anchors.verticalCenter: parent.verticalCenter
            textFormat: Text.PlainText
            text: rrow.modelData.inQueue ? strings.t("search.inQueue") : (rrow.modelData.time || "")
            color: Qt.darker(Commons.Color.popups.text, 1.6)
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }
          Column {
            anchors.left: parent.left
            anchors.leftMargin: Style.space(10)
            anchors.right: rtime.left
            anchors.rightMargin: Style.space(8)
            anchors.verticalCenter: parent.verticalCenter
            Text {
              width: parent.width
              elide: Text.ElideRight
              textFormat: Text.PlainText
              text: rrow.modelData.title
              color: Commons.Color.popups.text
              font.family: Style.font.family
              font.pixelSize: Style.font.bodySmall
              font.bold: rrow.hot
            }
            Text {
              width: parent.width
              elide: Text.ElideRight
              visible: text !== ""
              textFormat: Text.PlainText
              text: rrow.modelData.sub || ""
              color: Qt.darker(Commons.Color.popups.text, 1.5)
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
            }
          }
          MouseArea {
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onEntered: root.searchCursor = rrow.index
            onClicked: root.playResult(rrow.modelData)
          }
        }
      }

      // Queue header: unfolds the list only when asked.
      Item {
        id: queueHeader
        visible: root.connected && root.queueLength > 0
        width: parent.width
        height: headerRow.implicitHeight + Style.space(6)

        Row {
          id: headerRow
          anchors.verticalCenter: parent.verticalCenter
          spacing: Style.space(8)
          Text {
            textFormat: Text.PlainText
            text: root.queueOpen ? "\u{F0140}" : (Commons.I18n.rightToLeft ? "\u{F0141}" : "\u{F0142}")
            color: root.accent1
            font.family: Style.font.family
            font.pixelSize: Style.font.body
          }
          Text {
            textFormat: Text.PlainText
            text: strings.t("card.queue")
            color: root.accent1
            font.family: Style.font.family
            font.pixelSize: Style.font.body
            font.bold: true
          }
          Text {
            textFormat: Text.PlainText
            text: root.trackIndex >= 0
              ? strings.t("card.position").arg(Commons.I18n.formatNumber(root.trackIndex + 1)).arg(Commons.I18n.formatNumber(root.queueLength))
              : strings.tn("card.tracks", root.queueLength).arg(Commons.I18n.formatNumber(root.queueLength))
            color: Qt.darker(Commons.Color.popups.text, 1.5)
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
            anchors.verticalCenter: parent.verticalCenter
          }
        }
        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.PointingHandCursor
          onClicked: root.queueOpen = !root.queueOpen
        }
      }

      ListView {
        id: queueList
        visible: root.connected && root.queueOpen && root.queueLength > 0 && !resultList.visible
        width: parent.width
        readonly property real rowH: Style.space(38)
        height: visible ? Math.min(8, Math.max(1, count)) * rowH : 0
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        model: root.queueItems
        currentIndex: -1
        onCountChanged: if (visible) Qt.callLater(scrollToCurrent)
        onVisibleChanged: if (visible) Qt.callLater(scrollToCurrent)
        function scrollToCurrent() {
          for (var i = 0; i < root.queueItems.length; i++) {
            if (root.queueItems[i].index === root.trackIndex) { positionViewAtIndex(i, ListView.Center); return }
          }
        }

        delegate: BorderSurface {
          id: qrow
          required property var modelData
          readonly property bool current: modelData.index === root.trackIndex
          width: queueList.width
          height: queueList.rowH
          radius: Style.cornerRadius
          color: current ? Style.selectedFillFor(Commons.Color.popups.text, Commons.Color.accent)
            : qhover.containsMouse ? Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.07)
            : "transparent"
          borderSpec: current ? Border.controlSpec("normal", Commons.Color.popups.text, Commons.Color.accent) : Border.none()

          Row {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: Style.space(8)
            anchors.rightMargin: Style.space(8)
            spacing: Style.space(8)

            Text {
              id: qnum
              width: Style.space(26)
              anchors.verticalCenter: parent.verticalCenter
              horizontalAlignment: Text.AlignRight
              textFormat: Text.PlainText
              text: qrow.current ? (root.playing ? "\u{F040A}" : "\u{F03E4}") : Commons.I18n.formatNumber(qrow.modelData.index + 1)
              color: qrow.current ? Commons.Color.accent : Qt.darker(Commons.Color.popups.text, 1.6)
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
            }
            Column {
              width: parent.width - qnum.width - parent.spacing
              anchors.verticalCenter: parent.verticalCenter
              Text {
                width: parent.width
                elide: Text.ElideRight
                textFormat: Text.PlainText
                text: qrow.modelData.title
                color: qrow.current ? root.accent1 : Commons.Color.popups.text
                font.family: Style.font.family
                font.pixelSize: Style.font.bodySmall
                font.bold: qrow.current
              }
              Text {
                width: parent.width
                elide: Text.ElideRight
                visible: text !== ""
                textFormat: Text.PlainText
                text: qrow.modelData.artist
                color: Qt.darker(Commons.Color.popups.text, 1.5)
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }
            }
          }

          MouseArea {
            id: qhover
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: Quickshell.execDetached(["cliamp", "remote", "call", "queue.play", "index=" + qrow.modelData.index])
          }
        }
      }
      }
    }
  }
}
