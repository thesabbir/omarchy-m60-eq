import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.Pipewire
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Software EQ for the Edifier M60 (driven by the bundled bin/m60-eq).
// Left click: panel with the response curve (drag a band's dot up or down,
// scroll over it, right-click to reset), presets, loudness compensation, the
// Bluetooth sub (sabbir.bt-sub's script), volume and signal-path details.
// Right click: bypass on/off. Scroll: sub band +/- 1 dB.
// Shown while the "M60 EQ" sink is loaded.
Panel {
  id: root
  moduleName: "sabbir.m60-eq"
  ipcTarget: "sabbir.m60-eq"

  readonly property string script: decodeURIComponent(Qt.resolvedUrl("bin/m60-eq").toString().replace(/^file:\/\//, ""))
  readonly property var nodes: Pipewire.nodes ? Pipewire.nodes.values : []
  function findNode(pred) {
    for (var i = 0; i < nodes.length; i++)
      if (nodes[i] && pred(nodes[i])) return nodes[i]
    return null
  }
  readonly property var eqSink: findNode(function(n) { return n.name === "omarchy_speaker_tuning_m60_eq" })
  // Bluetooth sub (bt-sub): its sink feeds the EQ and holds the listening
  // volume while it's on; the BT speaker's own volume is the bass level.
  readonly property string subScript: decodeURIComponent(Qt.resolvedUrl("../sabbir.bt-sub/bin/bt-sub").toString().replace(/^file:\/\//, ""))
  readonly property var subSink: findNode(function(n) { return n.name === "bt_sub" })
  readonly property var btSink: findNode(function(n) {
    return n.isSink && !n.isStream && String(n.name).indexOf("bluez_output.") === 0
  })
  readonly property bool subOn: subSink !== null
  readonly property string btName: btSink ? String(btSink.description || btSink.nickname || strings.t("sub.speaker")) : ""
  readonly property real bassVolume: btSink && btSink.audio ? btSink.audio.volume : 0
  readonly property bool bassMuted: btSink && btSink.audio ? btSink.audio.muted : false
  property real subDelay: 0.12
  property int subCrossover: 200
  property bool subBusy: false
  property bool calibrating: false
  // The M60's own output is hidden (see 50-tidy-audio.conf), so volume lives
  // on the EQ sink, as it does for Omarchy's volume keys, or on BT Sub's
  // sink while that's on (it becomes the default output).
  readonly property var speaker: subOn ? subSink : eqSink
  readonly property real volume: speaker && speaker.audio ? speaker.audio.volume : 0
  readonly property bool muted: speaker && speaker.audio ? speaker.audio.muted : false

  // Band layout comes from the script; this matches it until the first read.
  property var bandDefs: [
    { name: "sub", type: "peaking", freq: 60, q: 0.8 },
    { name: "bass", type: "peaking", freq: 150, q: 0.9 },
    { name: "mid", type: "peaking", freq: 1000, q: 0.9 },
    { name: "presence", type: "peaking", freq: 3000, q: 1.0 },
    { name: "treble", type: "highshelf", freq: 10000, q: 0.707 }
  ]
  property var presets: ["flat", "bass", "warm", "vocal", "bright", "rock", "edm", "movie", "night", "custom"]
  property var stats: null
  property var gains: [0, 0, 0, 0, 0]
  property bool eqOn: true
  property string preset: "flat"
  property bool busy: false
  property int hotBand: -1
  // Loudness compensation: shelves that lift bass/treble as the volume drops.
  // The script computes the gains for the current volume.
  property bool loudOn: false
  property int loudStrength: 70
  property var loudGains: [0, 0]
  readonly property var loudDefs: [
    { type: "lowshelf", freq: 100, q: 0.6 },
    { type: "highshelf", freq: 10000, q: 0.707 }
  ]

  readonly property real maxDb: 12
  readonly property color accent: Commons.Color.accent
  readonly property color fg: root.bar ? root.bar.foreground : Commons.Color.foreground

  PwObjectTracker { objects: [root.eqSink, root.subSink, root.btSink].filter(function(n) { return n !== null }) }

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  function pct(v) { return Commons.I18n.formatNumber(Math.round(v * 100), 0) + "%" }
  function db(v) { return (v > 0 ? "+" : "") + Commons.I18n.formatNumber(v, 1) }
  function hz(f) { return f >= 1000 ? Commons.I18n.formatNumber(f / 1000, 0) + "k" : Commons.I18n.formatNumber(f, 0) }
  function presetLabel(p) { return strings.t("preset." + p) }

  function refresh() { if (!jsonProc.running) jsonProc.running = true }
  function refreshSub() { if (!subSettingsProc.running) subSettingsProc.running = true }
  function refreshStats() { if (!statsProc.running) statsProc.running = true }
  function toggleSub() { if (!subToggleProc.running) { subBusy = true; subToggleProc.running = true } }
  function setNodeVolume(node, v) { if (node && node.audio) node.audio.volume = Math.max(0, Math.min(1, v)) }
  // Signal-path formatting: terse, technical, for the curious.
  function khz(r) { return Commons.I18n.formatNumber(r / 1000, r % 1000 === 0 ? 0 : 1) + "k" }
  function ms(frames, rate) { return rate > 0 ? Commons.I18n.formatNumber(frames / rate * 1000, 1) + " ms" : "—" }
  // ALSA/SPA sample formats: S24_3LE -> s24 (3-byte), F32LE -> f32.
  function sampleFormat(f) {
    var m = /^([SUF])(\d+)(_3)?(LE|BE|P)?$/.exec(String(f))
    if (!m) return String(f).slice(0, 12).toLowerCase()
    return m[1].toLowerCase() + m[2] + (m[3] ? " " + strings.t("stats.packed") : "")
  }
  // Signal-path rows: [label, value], all plain text.
  readonly property var statRows: {
    var s = stats, rows = []
    if (!s) return rows
    var g = s.graph || {}, d = s.device || {}, p = s.dsp || {}
    var feeds = Array.isArray(s.feeds) ? s.feeds.slice(0, 4) : []
    if (feeds.length === 0) rows.push([strings.t("stats.source"), strings.t("stats.idle")])
    for (var i = 0; i < feeds.length; i++) {
      var f = feeds[i], r = Number(f.rate) || 0
      var line = String(f.name).slice(0, 20) + "  " + (r ? khz(r) : "—") + " " + sampleFormat(f.format)
      if (r && g.rate && r !== g.rate) line += " → " + khz(g.rate) + " " + strings.t("stats.resampled").arg(Number(p.resampler) || 0)
      rows.push([i === 0 ? strings.t("stats.source") : "", line])
    }
    if (g.rate) rows.push([strings.t("stats.graph"), [khz(g.rate) + "Hz", "q" + g.quantum, ms(g.quantum, g.rate), strings.tn("stats.xruns", g.xruns).arg(g.xruns)].join(" · ")])
    rows.push([strings.t("stats.dsp"), ["f32", strings.tn("stats.biquads", p.filters).arg(p.filters), strings.t("stats.preamp").arg(db(Number(p.preamp) || 0))].join(" · ")])
    if (Array.isArray(p.loudness) && (p.loudness[0] || p.loudness[1]))
      rows.push([strings.t("stats.loudness"), strings.t("stats.loudnessValue").arg(db(p.loudness[0])).arg(db(p.loudness[1])).arg(db(-(Number(p.volume_cut) || 0)))])
    if (d.open) {
      rows.push([strings.t("stats.output"), [String(d.link).toLowerCase().replace(" speed", "-speed"), sampleFormat(d.format), khz(d.rate) + "Hz", d.channels + "ch"].join(" · ")])
      rows.push([strings.t("stats.buffer"), strings.t("stats.bufferValue").arg(d.period).arg(d.buffer).arg(ms(d.buffer, d.rate))])
    } else {
      rows.push([strings.t("stats.output"), String(d.link).toLowerCase() + " · " + strings.t("stats.closed")])
    }
    var bt = s.btsub
    if (bt && bt.on) rows.push([strings.t("stats.sub"), [String(bt.name).slice(0, 18), String(bt.codec || "").toLowerCase().slice(0, 12), Math.round(bt.delay * 1000) + " ms", bt.crossover + " Hz"].filter(function(x) { return x !== "" }).join(" · ")])
    return rows
  }
  function run(args) {
    busy = true
    runProc.command = [root.script].concat(args)
    runProc.running = true
  }
  function toggleEq() { if (!runProc.running) { eqOn = !eqOn; run([eqOn ? "on" : "off"]) } }
  function toggleLoudness() { if (!runProc.running) { loudOn = !loudOn; run(["loudness", loudOn ? "on" : "off"]) } }
  function setGain(i, v) {
    if (i < 0 || i >= gains.length) return
    v = Math.max(-maxDb, Math.min(maxDb, Math.round(v * 2) / 2))
    if (v === gains[i]) return
    var g = gains.slice()
    g[i] = v
    gains = g
    preset = "custom"
    gainsApply.restart()
  }

  // RBJ biquad magnitude in dB, the same filters PipeWire runs.
  function bandDb(b, gain, f) {
    if (gain === 0) return 0
    var fs = 48000, A = Math.pow(10, gain / 40), w0 = 2 * Math.PI * b.freq / fs
    var al = Math.sin(w0) / (2 * b.q), k = Math.cos(w0), s = 2 * Math.sqrt(A) * al
    var b0, b1, b2, a0, a1, a2
    if (b.type === "peaking") {
      b0 = 1 + al * A; b1 = -2 * k; b2 = 1 - al * A; a0 = 1 + al / A; a1 = -2 * k; a2 = 1 - al / A
    } else if (b.type === "lowshelf") {
      b0 = A * ((A + 1) - (A - 1) * k + s); b1 = 2 * A * ((A - 1) - (A + 1) * k); b2 = A * ((A + 1) - (A - 1) * k - s)
      a0 = (A + 1) + (A - 1) * k + s; a1 = -2 * ((A - 1) + (A + 1) * k); a2 = (A + 1) + (A - 1) * k - s
    } else {
      b0 = A * ((A + 1) + (A - 1) * k + s); b1 = -2 * A * ((A - 1) + (A + 1) * k); b2 = A * ((A + 1) + (A - 1) * k - s)
      a0 = (A + 1) - (A - 1) * k + s; a1 = 2 * ((A - 1) - (A + 1) * k); a2 = (A + 1) - (A - 1) * k - s
    }
    var w = 2 * Math.PI * f / fs, c1 = Math.cos(w), c2 = Math.cos(2 * w), s1 = Math.sin(w), s2 = Math.sin(2 * w)
    var br = b0 + b1 * c1 + b2 * c2, bi = b1 * s1 + b2 * s2
    var ar = a0 + a1 * c1 + a2 * c2, ai = a1 * s1 + a2 * s2
    return 10 * Math.log((br * br + bi * bi) / (ar * ar + ai * ai)) / Math.LN10
  }
  function responseDb(f) {
    var sum = 0
    for (var i = 0; i < bandDefs.length; i++) sum += bandDb(bandDefs[i], gains[i] || 0, f)
    return sum
  }
  function loudDb(f) {
    var sum = 0
    for (var i = 0; i < loudDefs.length; i++) sum += bandDb(loudDefs[i], loudGains[i] || 0, f)
    return sum
  }
  readonly property bool loudActive: eqOn && loudOn && (loudGains[0] !== 0 || loudGains[1] !== 0)

  Component.onCompleted: refresh()
  onOpenedChanged: if (opened) { refresh(); refreshSub(); refreshStats() }

  // Signal-path details refresh only while the panel is open.
  Timer { interval: 2000; repeat: true; running: root.opened; onTriggered: root.refreshStats() }
  Process {
    id: statsProc
    command: [root.script, "stats"]
    stdout: StdioCollector {
      onStreamFinished: {
        try { var s = JSON.parse(String(text)); if (s && typeof s === "object") root.stats = s } catch (e) {}
      }
    }
  }

  Process {
    id: subToggleProc
    command: [root.subScript, "toggle"]
    onExited: { root.subBusy = false; root.refresh(); root.refreshStats() }
  }
  Process {
    id: calibrateProc
    command: [root.subScript, "calibrate"]
    onExited: { root.calibrating = false; root.refreshSub() }
  }
  Process {
    id: subSettingsProc
    command: ["sh", "-c", "\"$0\" delay; \"$0\" crossover", root.subScript]
    stdout: StdioCollector {
      onStreamFinished: {
        var lines = String(text).trim().split("\n")
        var d = parseFloat(lines[0]), c = parseInt(lines[1])
        if (!isNaN(d)) root.subDelay = Math.max(0, Math.min(1, d))
        if (!isNaN(c)) root.subCrossover = Math.max(20, Math.min(500, c))
      }
    }
  }
  Timer {
    id: delayApply
    interval: 120
    onTriggered: Quickshell.execDetached([root.subScript, "delay", root.subDelay.toFixed(3)])
  }
  Timer {
    id: crossoverApply
    interval: 120
    onTriggered: Quickshell.execDetached([root.subScript, "crossover", String(root.subCrossover)])
  }

  Process {
    id: jsonProc
    command: [root.script, "json"]
    stdout: StdioCollector {
      onStreamFinished: {
        var s
        try { s = JSON.parse(String(text)) } catch (e) { return }
        if (!s || !Array.isArray(s.bands) || s.bands.length === 0 || s.bands.length > 10) return
        var defs = [], g = []
        for (var i = 0; i < s.bands.length; i++) {
          var b = s.bands[i]
          defs.push({ name: String(b.name), type: String(b.type), freq: Number(b.freq) || 1000, q: Number(b.q) || 0.7 })
          g.push(Math.max(-root.maxDb, Math.min(root.maxDb, Number(b.gain) || 0)))
        }
        root.bandDefs = defs
        root.gains = g
        root.eqOn = s.enabled === true
        if (Array.isArray(s.presets)) root.presets = s.presets.slice(0, 15).map(String)
        root.preset = root.presets.indexOf(String(s.preset)) >= 0 ? String(s.preset) : "custom"
        var l = s.loudness
        if (l && typeof l === "object") {
          root.loudOn = l.enabled === true
          root.loudStrength = Math.max(0, Math.min(100, Math.round(Number(l.strength) || 0)))
          root.loudGains = [Math.max(0, Math.min(12, Number(l.bass) || 0)), Math.max(0, Math.min(12, Number(l.treble) || 0))]
        }
      }
    }
  }

  Process {
    id: runProc
    onExited: { root.busy = false; root.refresh() }
  }

  // Debounce drags into one m60-eq call.
  Timer {
    id: gainsApply
    interval: 90
    onTriggered: Quickshell.execDetached([root.script, "gains"].concat(root.gains.map(String)))
  }
  Timer {
    id: strengthApply
    interval: 120
    onTriggered: root.run(["loudness", String(root.loudStrength)])
  }
  // The loudness lift follows the volume: re-read it once the volume settles.
  Timer { id: loudRefresh; interval: 250; onTriggered: root.refresh() }
  onVolumeChanged: if (opened && loudOn) loudRefresh.restart()

  visible: eqSink !== null
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.eqOn ? "󰺢" : "󰺣"
    active: root.eqOn && root.preset !== "flat"
    activeColor: root.accent
    dimmed: !root.eqOn
    tooltipText: root.opened ? "" : (root.eqOn
      ? strings.t("tooltip.on").arg(root.presetLabel(root.preset))
      : strings.t("tooltip.off"))
    onPressed: function(b) {
      if (b === Qt.RightButton) root.toggleEq()
      else root.toggle()
    }
    onWheelMoved: function(delta) { root.setGain(0, root.gains[0] + (delta > 0 ? 1 : -1)) }
  }

  component Label: Text {
    textFormat: Text.PlainText
    color: root.fg
    font.family: root.bar ? root.bar.fontFamily : Style.font.family
    font.pixelSize: Style.font.body
    elide: Text.ElideRight
  }

  component Section: Column {
    id: section
    property string title
    property string value
    width: parent.width
    spacing: Style.space(6)
    Item {
      width: parent.width
      height: header.implicitHeight
      PanelSectionHeader {
        id: header
        text: section.title
        foreground: root.fg
        fontFamily: root.bar.fontFamily
      }
      PanelSectionHeader {
        anchors.right: parent.right
        text: section.value
        foreground: root.fg
        fontFamily: root.bar.fontFamily
      }
    }
  }

  // Section title (small caps) with an optional note under it and a switch or
  // value on the right, so every group reads the same way.
  component GroupHeader: Item {
    id: gh
    property string title
    property string note
    property string value
    property bool switchable: false
    property bool checked: false
    property bool busy: false
    property bool interactive: true
    signal toggled()
    width: parent.width
    height: Math.max(ghText.implicitHeight, switchable ? ghSwitch.implicitHeight : 0)
    Column {
      id: ghText
      anchors.left: parent.left
      anchors.right: gh.switchable ? ghSwitch.left : ghValue.left
      anchors.rightMargin: Style.space(10)
      anchors.verticalCenter: parent.verticalCenter
      spacing: Style.space(1)
      PanelSectionHeader {
        width: parent.width
        text: gh.title
        foreground: root.fg
        fontFamily: root.bar.fontFamily
        elide: Text.ElideRight
      }
      Text {
        visible: gh.note !== ""
        width: parent.width
        textFormat: Text.PlainText
        text: gh.note
        color: root.fg
        opacity: 0.55
        font.family: root.bar ? root.bar.fontFamily : Style.font.family
        font.pixelSize: Style.font.caption
        elide: Text.ElideRight
      }
    }
    PanelSectionHeader {
      id: ghValue
      visible: !gh.switchable
      anchors.right: parent.right
      anchors.top: parent.top
      text: gh.value
      foreground: root.fg
      fontFamily: root.bar.fontFamily
    }
    ToggleSwitch {
      id: ghSwitch
      visible: gh.switchable
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      checked: gh.checked
      busy: gh.busy
      interactive: gh.interactive
      foreground: root.fg
      onToggled: gh.toggled()
    }
  }

  component SubSlider: Column {
    id: ss
    property string label
    property string value
    default property alias content: ssBody.data
    width: parent.width
    spacing: Style.space(2)
    Item {
      width: parent.width
      height: ssLabel.implicitHeight
      Text {
        id: ssLabel
        textFormat: Text.PlainText
        text: ss.label
        color: root.fg
        opacity: 0.7
        font.family: root.bar ? root.bar.fontFamily : Style.font.family
        font.pixelSize: Style.font.caption
      }
      Text {
        anchors.right: parent.right
        textFormat: Text.PlainText
        text: ss.value
        color: root.fg
        opacity: 0.7
        font.family: root.bar ? root.bar.fontFamily : Style.font.family
        font.pixelSize: Style.font.caption
      }
    }
    Column { id: ssBody; width: parent.width; spacing: Style.space(6) }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(Style.space(380))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight)

    content: PanelKeyCatcher {
      anchors.fill: parent
      implicitHeight: column.implicitHeight
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      Column {
        id: column
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        spacing: Style.space(14)

        // Title, state, bypass switch.
        Item {
          width: parent.width
          height: Math.max(titleCol.implicitHeight, powerSwitch.implicitHeight)
          Column {
            id: titleCol
            anchors.left: parent.left
            anchors.right: powerSwitch.left
            anchors.rightMargin: Style.space(10)
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(2)
            Label { width: parent.width; text: strings.t("title"); font.bold: true }
            Label {
              width: parent.width
              opacity: 0.6
              font.pixelSize: Style.font.bodySmall
              text: !root.eqSink ? strings.t("status.missing")
                : !root.eqOn ? strings.t("status.off")
                : root.presetLabel(root.preset)
            }
          }
          ToggleSwitch {
            id: powerSwitch
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            checked: root.eqOn
            busy: root.busy
            interactive: !root.busy
            foreground: root.fg
            onToggled: root.toggleEq()
          }
        }

        // Response curve with a draggable dot per band.
        Item {
          id: graph
          width: parent.width
          height: Style.space(170)
          opacity: root.eqOn ? 1 : 0.45
          Behavior on opacity { NumberAnimation { duration: Style.duration(160); easing.type: Easing.OutCubic } }

          readonly property real fMin: 20
          readonly property real fMax: 20000
          readonly property real pad: Style.space(10)
          readonly property real plotH: height - labelRow.height - Style.space(4)
          readonly property int dragBand: drag.pressed ? drag.band : -1

          function xOf(f) { return width * Math.log(f / fMin) / Math.log(fMax / fMin) }
          function fOf(x) { return fMin * Math.pow(fMax / fMin, Math.max(0, Math.min(1, x / width))) }
          function yOf(d) { return plotH / 2 - d / root.maxDb * (plotH / 2 - pad) }
          function dbOf(y) { return (plotH / 2 - y) / (plotH / 2 - pad) * root.maxDb }
          function nearestBand(x) {
            var best = -1, bestDist = 1e9
            for (var i = 0; i < root.bandDefs.length; i++) {
              var d = Math.abs(xOf(root.bandDefs[i].freq) - x)
              if (d < bestDist) { bestDist = d; best = i }
            }
            return best
          }

          Rectangle {
            width: parent.width
            height: graph.plotH
            radius: Style.space(6)
            color: Qt.alpha(root.fg, 0.04)
          }

          Canvas {
            id: curve
            width: parent.width
            height: graph.plotH
            antialiasing: true

            function rgba(c, a) { return "rgba(" + Math.round(c.r * 255) + "," + Math.round(c.g * 255) + "," + Math.round(c.b * 255) + "," + a + ")" }

            onPaint: {
              var ctx = getContext("2d")
              ctx.reset()
              var w = width, h = height, i, x, y

              // Grid: decades, and 6 dB steps.
              ctx.lineWidth = 1
              var freqs = [50, 100, 200, 500, 1000, 2000, 5000, 10000]
              for (i = 0; i < freqs.length; i++) {
                x = Math.round(graph.xOf(freqs[i])) + 0.5
                ctx.strokeStyle = rgba(root.fg, (freqs[i] === 100 || freqs[i] === 1000 || freqs[i] === 10000) ? 0.09 : 0.04)
                ctx.beginPath(); ctx.moveTo(x, 0); ctx.lineTo(x, h); ctx.stroke()
              }
              var steps = [-12, -6, 6, 12]
              ctx.strokeStyle = rgba(root.fg, 0.05)
              for (i = 0; i < steps.length; i++) {
                y = Math.round(graph.yOf(steps[i])) + 0.5
                ctx.beginPath(); ctx.moveTo(0, y); ctx.lineTo(w, y); ctx.stroke()
              }
              var zero = Math.round(graph.yOf(0)) + 0.5
              ctx.strokeStyle = rgba(root.fg, 0.18)
              ctx.beginPath(); ctx.moveTo(0, zero); ctx.lineTo(w, zero); ctx.stroke()

              // Curve and its fill against 0 dB.
              var pts = []
              var n = Math.max(80, Math.round(w / 2))
              for (i = 0; i <= n; i++) {
                x = w * i / n
                pts.push([x, graph.yOf(Math.max(-root.maxDb - 2, Math.min(root.maxDb + 2, root.responseDb(graph.fOf(x)))))])
              }
              ctx.beginPath()
              ctx.moveTo(0, zero)
              for (i = 0; i < pts.length; i++) ctx.lineTo(pts[i][0], pts[i][1])
              ctx.lineTo(w, zero)
              ctx.closePath()
              ctx.fillStyle = rgba(root.accent, 0.14)
              ctx.fill()

              ctx.beginPath()
              for (i = 0; i < pts.length; i++) i === 0 ? ctx.moveTo(pts[i][0], pts[i][1]) : ctx.lineTo(pts[i][0], pts[i][1])
              ctx.lineWidth = Math.max(1.5, Style.space(2))
              ctx.lineJoin = "round"
              ctx.strokeStyle = rgba(root.accent, 1)
              ctx.stroke()

              // What plays at this volume: the EQ plus the loudness lift.
              if (root.loudActive) {
                ctx.beginPath()
                for (i = 0; i <= n; i++) {
                  x = w * i / n
                  var f = graph.fOf(x)
                  y = graph.yOf(Math.max(-root.maxDb - 2, Math.min(root.maxDb + 2, root.responseDb(f) + root.loudDb(f))))
                  i === 0 ? ctx.moveTo(x, y) : ctx.lineTo(x, y)
                }
                ctx.lineWidth = Math.max(1, Style.space(1.5))
                ctx.strokeStyle = rgba(root.accent, 0.4)
                ctx.stroke()
              }
            }

            Connections {
              target: root
              function onGainsChanged() { curve.requestPaint() }
              function onBandDefsChanged() { curve.requestPaint() }
              function onLoudGainsChanged() { curve.requestPaint() }
              function onLoudActiveChanged() { curve.requestPaint() }
              function onAccentChanged() { curve.requestPaint() }
              function onFgChanged() { curve.requestPaint() }
            }
            onWidthChanged: requestPaint()
            onHeightChanged: requestPaint()
          }

          // dB scale.
          Repeater {
            model: [12, 0, -12]
            Text {
              required property int modelData
              textFormat: Text.PlainText
              x: Style.space(4)
              y: modelData < 0 ? graph.yOf(modelData) - height : graph.yOf(modelData) + (modelData > 0 ? 0 : 1)
              text: (modelData > 0 ? "+" : "") + modelData
              color: root.fg
              opacity: 0.35
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              font.pixelSize: Style.font.caption
            }
          }

          // Band dots.
          Repeater {
            model: root.bandDefs.length
            Rectangle {
              required property int index
              readonly property bool hot: root.hotBand === index || graph.dragBand === index
              property real dot: Style.space(hot ? 14 : 11)
              x: graph.xOf(root.bandDefs[index].freq) - dot / 2
              y: graph.yOf(root.gains[index] || 0) - dot / 2
              width: dot
              height: dot
              radius: dot / 2
              color: hot ? root.accent : (root.bar ? root.bar.background : Commons.Color.background)
              border.width: Math.max(1.5, Style.space(2))
              border.color: root.accent
              Behavior on dot { NumberAnimation { duration: Style.duration(120); easing.type: Easing.OutCubic } }
            }
          }

          MouseArea {
            id: drag
            property int band: -1
            width: parent.width
            height: graph.plotH
            hoverEnabled: true
            acceptedButtons: Qt.LeftButton | Qt.RightButton
            cursorShape: pressed ? Qt.ClosedHandCursor : Qt.SizeVerCursor
            onPositionChanged: function(mouse) {
              if (pressed && band >= 0) root.setGain(band, graph.dbOf(mouse.y))
              else root.hotBand = graph.nearestBand(mouse.x)
            }
            onPressed: function(mouse) {
              band = graph.nearestBand(mouse.x)
              root.hotBand = band
              if (mouse.button === Qt.RightButton) root.setGain(band, 0)
              else root.setGain(band, graph.dbOf(mouse.y))
            }
            onDoubleClicked: function(mouse) { root.setGain(graph.nearestBand(mouse.x), 0) }
            onExited: if (!pressed) root.hotBand = -1
            onWheel: function(wheel) {
              var b = graph.nearestBand(wheel.x)
              root.hotBand = b
              root.setGain(b, root.gains[b] + (wheel.angleDelta.y > 0 ? 0.5 : -0.5))
            }
          }

          // Band names and values, each under its dot.
          Item {
            id: labelRow
            anchors.bottom: parent.bottom
            width: parent.width
            height: Style.font.caption + Style.font.bodySmall + Style.space(6)
            Repeater {
              model: root.bandDefs.length
              Column {
                required property int index
                readonly property bool hot: root.hotBand === index || graph.dragBand === index
                x: Math.max(0, Math.min(labelRow.width - width, graph.xOf(root.bandDefs[index].freq) - width / 2))
                width: Style.space(52)
                spacing: Style.space(1)
                Text {
                  width: parent.width
                  horizontalAlignment: Text.AlignHCenter
                  textFormat: Text.PlainText
                  text: strings.t("band." + root.bandDefs[index].name)
                  color: parent.hot ? root.accent : root.fg
                  opacity: parent.hot ? 1 : 0.55
                  font.family: root.bar ? root.bar.fontFamily : Style.font.family
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                }
                Text {
                  width: parent.width
                  horizontalAlignment: Text.AlignHCenter
                  textFormat: Text.PlainText
                  text: parent.hot ? root.hz(root.bandDefs[index].freq) + " · " + root.db(root.gains[index] || 0) : root.db(root.gains[index] || 0)
                  color: parent.hot ? root.accent : root.fg
                  font.family: root.bar ? root.bar.fontFamily : Style.font.family
                  font.pixelSize: Style.font.bodySmall
                  font.bold: parent.hot
                }
              }
            }
          }
        }

        Section {
          title: strings.t("presets")
          Grid {
            id: presetGrid
            width: parent.width
            columns: 5
            spacing: Style.space(5)
            Repeater {
              model: root.presets
              Button {
                required property string modelData
                width: (presetGrid.width - presetGrid.spacing * (presetGrid.columns - 1)) / presetGrid.columns
                text: root.presetLabel(modelData)
                bordered: true
                selected: root.eqOn && root.preset === modelData
                active: selected
                foreground: root.fg
                accent: root.accent
                fontFamily: root.bar.fontFamily
                fontSize: Style.font.bodySmall
                verticalPadding: Style.space(4)
                onClicked: { root.preset = modelData; root.eqOn = true; root.run(["preset", modelData]) }
              }
            }
          }
        }

        PanelSeparator { foreground: root.fg }

        // Volume first: loudness and the sub both follow it.
        Column {
          width: parent.width
          spacing: Style.space(6)
          GroupHeader {
            title: strings.t("volume")
            value: root.muted ? strings.t("muted") : root.pct(root.volume)
          }
          PanelSlider {
            bar: root.bar
            width: parent.width
            value: root.volume
            opacity: root.muted ? 0.5 : 1
            onMoved: function(v) { if (root.speaker && root.speaker.audio) root.speaker.audio.volume = Math.max(0, Math.min(1, v)) }
            onRightClicked: if (root.speaker && root.speaker.audio) root.speaker.audio.muted = !root.muted
          }
        }

        // Loudness compensation.
        Column {
          width: parent.width
          spacing: Style.space(8)
          opacity: root.eqOn ? 1 : 0.5
          GroupHeader {
            title: strings.t("loudness")
            note: !root.loudOn ? strings.t("loudness.off")
              : !root.eqOn ? strings.t("status.off")
              : strings.t("loudness.now").arg(root.db(root.loudGains[0])).arg(root.db(root.loudGains[1]))
            switchable: true
            checked: root.loudOn
            busy: root.busy
            interactive: !root.busy
            onToggled: root.toggleLoudness()
          }
          SubSlider {
            visible: root.loudOn
            label: strings.t("loudness.strength")
            value: Commons.I18n.formatNumber(root.loudStrength, 0) + "%"
            PanelSlider {
              bar: root.bar
              width: parent.width
              value: root.loudStrength / 100
              onMoved: function(v) {
                root.loudStrength = Math.round(Math.max(0, Math.min(1, v)) * 20) * 5
                strengthApply.restart()
              }
            }
          }
        }

        // Bluetooth sub: shown while a Bluetooth speaker is connected.
        PanelSeparator { visible: subGroup.visible; foreground: root.fg }
        Column {
          id: subGroup
          visible: root.btSink !== null || root.subOn
          width: parent.width
          spacing: Style.space(8)
          GroupHeader {
            title: strings.t("sub.title")
            note: root.btName !== "" ? root.btName : strings.t("sub.none")
            switchable: true
            checked: root.subOn
            busy: root.subBusy
            interactive: !root.subBusy && (root.subOn || root.btSink !== null)
            onToggled: root.toggleSub()
          }
          SubSlider {
            visible: root.subOn
            label: strings.t("sub.bass")
            value: root.bassMuted ? strings.t("muted") : root.pct(root.bassVolume)
            PanelSlider {
              bar: root.bar
              width: parent.width
              value: root.bassVolume
              opacity: root.bassMuted ? 0.5 : 1
              onMoved: function(v) { root.setNodeVolume(root.btSink, v) }
              onRightClicked: if (root.btSink && root.btSink.audio) root.btSink.audio.muted = !root.bassMuted
            }
          }
          SubSlider {
            visible: root.subOn
            label: strings.t("sub.crossover")
            value: Commons.I18n.formatNumber(root.subCrossover, 0) + " Hz"
            PanelSlider {
              bar: root.bar
              width: parent.width
              minimum: 50
              maximum: 200
              step: 5
              value: root.subCrossover
              onMoved: function(v) { root.subCrossover = Math.round(v / 5) * 5; crossoverApply.restart() }
            }
          }
          SubSlider {
            visible: root.subOn
            label: strings.t("sub.delay")
            value: Commons.I18n.formatNumber(Math.round(root.subDelay * 1000), 0) + " ms"
            PanelSlider {
              bar: root.bar
              width: parent.width
              minimum: 0
              maximum: 0.5
              step: 0.005
              value: root.subDelay
              onMoved: function(v) { root.subDelay = Math.round(v * 200) / 200; delayApply.restart() }
            }
            Button {
              width: parent.width
              text: root.calibrating ? strings.t("sub.listening") : strings.t("sub.autosync")
              iconText: "󰍬"
              bordered: true
              enabled: root.subOn && !root.calibrating
              opacity: enabled ? 1 : 0.5
              foreground: root.fg
              fontFamily: root.bar.fontFamily
              fontSize: Style.font.caption
              verticalPadding: Style.space(3)
            onClicked: { root.calibrating = true; calibrateProc.running = true }
            }
          }
        }

        // Signal path, for the curious: small, dim, monospace.
        Rectangle {
          visible: root.statRows.length > 0
          width: parent.width
          height: statGrid.implicitHeight + Style.space(14)
          radius: Style.space(6)
          color: Qt.alpha(root.fg, 0.035)
          Grid {
            id: statGrid
            readonly property real keyWidth: Style.space(46)
            readonly property int size: Math.max(8, Style.font.caption - 1)
            x: Style.space(8)
            y: Style.space(7)
            width: parent.width - Style.space(16)
            columns: 2
            columnSpacing: Style.space(8)
            rowSpacing: Style.space(2)
            Repeater {
              model: root.statRows.length * 2
              Text {
                required property int index
                readonly property bool isKey: index % 2 === 0
                readonly property var row: root.statRows[Math.floor(index / 2)] || ["", ""]
                width: isKey ? statGrid.keyWidth : statGrid.width - statGrid.keyWidth - statGrid.columnSpacing
                textFormat: Text.PlainText
                text: isKey ? row[0] : row[1]
                elide: Text.ElideRight
                color: root.fg
                opacity: isKey ? 0.4 : 0.7
                font.family: root.bar ? root.bar.fontFamily : Style.font.family
                font.pixelSize: statGrid.size
                font.capitalization: isKey ? Font.AllLowercase : Font.MixedCase
              }
            }
          }
        }
      }
    }
  }
}
