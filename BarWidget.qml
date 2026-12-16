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

  // ---- visualizer ------------------------------------------------------
  readonly property int bandCount: Math.max(4, Math.min(24, Number(root.setting("bands", 10))))
  readonly property int fps: Math.max(5, Math.min(60, Number(root.setting("fps", 30))))
  property var bands: []
  readonly property bool onScreen: visible && !!bar && !bar.barHidden && !underFullscreen && !bar.sessionLocked
  // The visualizer follows what the bar follows: the browser's own audio
  // (browser-vis.py taps just its PipeWire stream) while a browser is the
  // target and playing, cliamp otherwise.
  readonly property bool visFromBrowser: browserTarget !== null && browserTarget.isPlaying && browserToken !== ""
  readonly property bool visPlaying: playing || visFromBrowser
  readonly property bool visualizing: visPlaying && onScreen && !bar.vertical
  // A plain lowercase word naming the browser ("brave", "firefox"), matched
  // against PipeWire stream names. Never anything shell-like.
  readonly property string browserToken: {
    var p = browserTarget
    if (!p) return ""
    var src = String(p.identity || p.desktopEntry || "").toLowerCase()
    var m = src.match(/[a-z0-9]+/)
    return m && m[0].length <= 40 ? m[0] : ""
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

  function loadPlaylist(key, item) {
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

  // cliamp runs headless (--daemon): no terminal window, music plays in
  // the background and the widget talks to it over its IPC socket.
  property bool starting: false
  function launch() {
    if (root.connected || root.starting) return
    root.starting = true
    startGuard.restart()
    Quickshell.execDetached(["cliamp", "--daemon", "--auto-play"])
  }
  onConnectedChanged: if (connected) starting = false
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
            artist: root.clean(it.artist, 120)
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
          out.push({ key: key, name: root.clean(it.name || key, 40) })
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
    }
  }
  onQueueOpenChanged: if (queueOpen && popupOpen) refreshQueue()

  // ---- browser media (MPRIS) ---------------------------------------------
  // Browsers publish the tab that last played media as one MPRIS player per
  // browser. Only players that have a track and are playing or paused count;
  // a stopped or closed tab drops out and the card section disappears.
  readonly property var browserNames: ["brave", "chrome", "chromium", "firefox", "vivaldi", "edge",
    "opera", "zen", "librewolf", "floorp", "waterfox", "epiphany", "qutebrowser", "falkon", "helium"]

  function isBrowser(p) {
    if (!p) return false
    var id = (String(p.dbusName || "") + " " + String(p.desktopEntry || "") + " " + String(p.identity || "")).toLowerCase()
    if (id.indexOf("cliamp") !== -1 || id.indexOf("playerctld") !== -1) return false
    for (var i = 0; i < browserNames.length; i++) if (id.indexOf(browserNames[i]) !== -1) return true
    return false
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
  readonly property real titleMaxWidth: Style.space(Math.max(60, Math.min(600, Number(root.setting("titleWidth", 130)))))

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
  }

  // ---- bar layout ------------------------------------------------------
  // At rest the widget is just the visualizer. Hovering it slides the name
  // of what plays open beside it; leaving closes it again after a short
  // delay, so it does not flicker when the pointer crosses a gap.
  property bool controlsShown: false
  readonly property bool nameOut: controlsShown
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
      width: !root.vertical
        ? deckW + Style.space(12)
        : idleGlyph.implicitWidth + Style.space(12)
      height: root.barSize

      Item {
        id: barsRow
        // Always drawn on a horizontal bar: stopped, between sources or with
        // cliamp closed, the deck rests dim instead of being swapped out.
        visible: !root.vertical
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

      Text {
        id: idleGlyph
        visible: !barsRow.visible
        anchors.centerIn: parent
        textFormat: Text.PlainText
        text: "\u{F075A}"
        color: root.bar ? root.bar.barForeground : Commons.Color.foreground
        opacity: root.connected ? 1 : 0.5
        font.family: root.bar ? root.bar.fontFamily : Style.font.family
        font.pixelSize: Style.font.body
      }

      MouseArea {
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
        scale: nameArea.pressed ? 0.95 : 1
        Behavior on opacity { NumberAnimation { duration: Style.duration(160); easing.type: Easing.OutCubic } }
        Behavior on scale { NumberAnimation { duration: Style.duration(120); easing.type: Easing.OutCubic } }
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
      Keys.onEscapePressed: function(event) { event.accepted = true; root.close() }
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
    contentWidth: popup.fittedContentWidth(Style.space(340))
    contentHeight: popup.fittedContentHeight(column.implicitHeight)


    Column {
      id: column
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

      // Not running.
      Column {
        visible: !root.connected
        width: parent.width
        spacing: Style.space(8)
        Text {
          textFormat: Text.PlainText
          text: strings.t("card.notRunning")
          color: Commons.Color.popups.text
          font.family: Style.font.family
          font.pixelSize: Style.font.body
        }
        Button {
          text: strings.t("card.launch")
          iconText: "\u{F075A}"
          foreground: Commons.Color.popups.text
          bordered: true
          enabled: !root.starting
          onClicked: root.launch()
        }
      }

      // Track.
      Column {
        visible: root.connected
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
      RowLayout {
        id: controls
        visible: root.connected
        width: parent.width
        spacing: Style.space(6)
        LayoutMirroring.enabled: false
        LayoutMirroring.childrenInherit: true

        Ctl {
          iconText: root.shuffleOn ? "\u{F049D}" : "\u{F049E}"
          tooltipText: strings.t("card.shuffle")
          lit: root.shuffleOn
          opacity: root.shuffleOn ? 1 : 0.55
          onClicked: root.cliamp(["shuffle", "toggle"])
        }
        Ctl {
          iconText: "\u{F04AE}"
          tooltipText: strings.t("tooltip.prev")
          onClicked: root.cliamp(["prev"])
        }
        Ctl {
          primary: true
          iconText: root.playing ? "\u{F03E4}" : "\u{F040A}"
          tooltipText: strings.t("tooltip.toggle")
          onClicked: root.cliamp(["toggle"])
        }
        Ctl {
          iconText: "\u{F04DB}"
          tooltipText: strings.t("card.stop")
          onClicked: root.cliamp(["stop"])
        }
        Ctl {
          iconText: "\u{F04AD}"
          tooltipText: strings.t("tooltip.next")
          onClicked: root.cliamp(["next"])
        }
        Ctl {
          iconText: root.repeatMode === "one" ? "\u{F0458}" : root.repeatMode === "all" ? "\u{F0456}" : "\u{F0457}"
          tooltipText: strings.t("card.repeat")
          lit: root.repeatMode !== "off"
          opacity: root.repeatMode !== "off" ? 1 : 0.55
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
            readonly property bool current: root.sourceFromWidget && root.browseProvider === root.activeSource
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
              text: "\u{F0CB8}  " + prow.modelData.name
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
        visible: root.connected && root.queueLength > 0 && sourceSection.visible
        foreground: Commons.Color.popups.text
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
        visible: root.connected && root.queueOpen && root.queueLength > 0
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
