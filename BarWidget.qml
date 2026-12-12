import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// WireGuard tunnels known to NetworkManager: on/off, traffic, overlap warning, import.
// Everything goes through nmcli as the user (no root), always as argv arrays.
BarWidget {
  id: root
  moduleName: "hemmem.wireguard"
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  property var tunnels: []
  property var details: ({})        // uuid -> { autoconnect, addresses, allowedIps, endpoints }
  property var localSubnets: []     // [{ subnet, dev }] of the networks you're on
  property var overlaps: ({})       // uuid -> [{ prefix, subnet, dev }]
  property var samples: ({})        // device -> { rx, tx, t }
  property var speeds: ({})         // device -> { rx, tx } bytes/s
  property string expandedUuid: ""
  property string busyUuid: ""      // tunnel whose switch waits on nmcli
  property string lastError: ""
  property bool popupOpen: false

  property bool _loaded: false
  property var _prevActive: ({})    // uuid -> bool, to notice connects/disconnects
  property var _overlapNotified: ({})

  readonly property string primaryName: String(setting("primaryConnection", ""))
  readonly property string notifyMode: String(setting("notifications", "All"))
  readonly property var activeTunnels: tunnels.filter(function(t) { return t.active })
  readonly property bool anyActive: activeTunnels.length > 0
  readonly property bool activeOverlap: activeTunnels.some(function(t) { return (root.overlaps[t.uuid] || []).length > 0 })
  readonly property bool actionBusy: actionProc.running || pickProc.running
  readonly property color barForeground: bar ? bar.barForeground : Commons.Color.foreground
  // Card colors, as the Tailscale panel derives them.
  readonly property color fg: Commons.Color.popups.text
  readonly property color dim: Qt.darker(fg, 1.55)
  property string hoverUuid: ""     // the one row drawn highlighted

  function close() { popupOpen = false }

  // Start a Process, or queue one more run if it's busy, so the last change is never missed.
  function start(proc, argv) {
    if (proc.running) { proc.again = argv; return }
    proc.command = argv
    proc.running = true
  }
  function finish(proc) {
    if (proc.again === null) return
    var argv = proc.again
    proc.again = null
    start(proc, argv)
  }

  function refresh() { start(listProc, ["nmcli", "-t", "-f", "NAME,UUID,TYPE,DEVICE,ACTIVE", "connection", "show"]) }

  function refreshDetails() {
    var argv = ["nmcli", "-t", "-f", "connection.uuid,connection.autoconnect,ipv4.addresses,wireguard.peers", "connection", "show"]
    for (var i = 0; i < tunnels.length; i++) argv.push("uuid", tunnels[i].uuid)
    if (tunnels.length > 0) start(detailsProc, argv)
    else details = {}
    start(routeProc, ["ip", "-j", "-4", "route", "show", "scope", "link", "proto", "kernel"])
  }

  function computeOverlaps() {
    var map = {}, seen = {}
    for (var i = 0; i < tunnels.length; i++) {
      var t = tunnels[i], d = details[t.uuid]
      var list = d ? Model.findOverlaps(d.allowedIps, localSubnets) : []
      map[t.uuid] = list
      if (!t.active) continue
      for (var j = 0; j < list.length; j++) {
        var key = t.uuid + "|" + list[j].subnet
        seen[key] = true
        if (!_overlapNotified[key])
          notify(true, "critical", strings.t("notify.overlap").arg(t.name),
            strings.t("overlap").arg(list[j].subnet).arg(list[j].dev))
      }
    }
    overlaps = map
    _overlapNotified = seen   // a cleared overlap can warn again if it comes back
  }

  // Only one bar instance speaks, or every monitor would repeat each notification.
  function isNotifier() {
    if (!bar || typeof bar.moduleWidgets !== "function") return true
    var items = bar.moduleWidgets(moduleName)
    return !items || items.length === 0 || items[0] === root
  }

  function notify(problem, urgency, headline, body) {
    if (notifyMode === "Off" || (notifyMode === "Problems only" && !problem) || !isNotifier()) return
    var argv = ["omarchy-notification-send", "--app-name", "WireGuard", "-g", "\u{F099D}", "-u", urgency, headline]
    if (body) argv.push(Model.escapeMarkup(body))   // the body renders markup; the headline is plain
    Quickshell.execDetached(argv)
  }

  function runAction(kind, argv, uuid) {
    if (actionBusy) return
    lastError = ""
    busyUuid = uuid || ""
    actionProc.kind = kind
    actionProc.command = argv
    actionProc.running = true
  }

  function toggle(t) {
    if (t) runAction("toggle", ["nmcli", "-w", "20", "connection", t.active ? "down" : "up", "uuid", t.uuid], t.uuid)
  }

  function setAutoconnect(uuid, on) {
    runAction("autoconnect", ["nmcli", "connection", "modify", "uuid", uuid, "connection.autoconnect", on ? "yes" : "no"], "")
  }

  function pickFile() {
    if (actionBusy) return
    lastError = ""
    popupOpen = false   // the chooser is its own window
    pickProc.command = ["omarchy-file-select", "--title", strings.t("import.title"), "--extensions", "conf"]
    pickProc.running = true
  }

  function readCounters() {
    var devs = [], paths = []
    for (var i = 0; i < activeTunnels.length; i++) {
      var d = activeTunnels[i].device
      if (!Model.validDevice(d)) continue
      devs.push(d)
      paths.push("/sys/class/net/" + d + "/statistics/rx_bytes", "/sys/class/net/" + d + "/statistics/tx_bytes")
    }
    if (devs.length === 0) { samples = {}; speeds = {}; return }
    if (counterProc.running) return
    counterProc.devices = devs
    counterProc.command = ["cat"].concat(paths)
    counterProc.running = true
  }

  function bytes(n) {
    var b = Model.formatBytes(n)
    return Commons.I18n.formatNumber(b.value, b.decimals) + " " + b.unit
  }

  function trafficText(t) {
    if (!t.active) return strings.t("off")
    var s = samples[t.device], v = speeds[t.device]
    if (!s) return t.device
    var totals = strings.t("traffic").arg(bytes(s.rx)).arg(bytes(s.tx))
    return v ? strings.t("speed").arg(bytes(v.rx)).arg(bytes(v.tx)) + "  ·  " + totals : totals
  }

  onPopupOpenChanged: if (popupOpen) refresh()
  Component.onCompleted: refresh()

  Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  // nmcli monitor prints a line on every NetworkManager change (tunnels, Wi-Fi, cables).
  // The content is ignored; it only says "look again".
  Process {
    id: monitorProc
    command: ["nmcli", "monitor"]
    running: true
    stdout: SplitParser { onRead: debounce.restart() }
    onExited: monitorRestart.start()
  }
  Timer { id: monitorRestart; interval: 5000; onTriggered: monitorProc.running = true }
  Timer { id: debounce; interval: 300; onTriggered: root.refresh() }

  // Traffic only while someone is looking at it.
  Timer {
    interval: 2000
    running: root.popupOpen && root.anyActive
    repeat: true
    triggeredOnStart: true
    onTriggered: root.readCounters()
  }

  Process {
    id: listProc
    property var again: null
    stdout: StdioCollector { id: listOut }
    onExited: function(code) {
      if (code === 0) {
        var list = Model.parseConnections(listOut.text), prev = root._prevActive, now = {}
        for (var i = 0; i < list.length; i++) {
          var t = list[i]
          now[t.uuid] = t.active
          if (root._loaded && prev[t.uuid] !== undefined && prev[t.uuid] !== t.active)
            root.notify(false, "low", strings.t(t.active ? "notify.connected" : "notify.disconnected").arg(t.name), "")
        }
        root._prevActive = now
        root._loaded = true
        root.tunnels = list
        root.refreshDetails()
      }
      root.finish(listProc)
    }
  }

  Process {
    id: detailsProc
    property var again: null
    stdout: StdioCollector { id: detailsOut }
    onExited: function(code) {
      if (code === 0) { root.details = Model.parseDetails(detailsOut.text); root.computeOverlaps() }
      root.finish(detailsProc)
    }
  }

  Process {
    id: routeProc
    property var again: null
    stdout: StdioCollector { id: routeOut }
    onExited: function(code) {
      if (code === 0) {
        root.localSubnets = Model.parseLocalSubnets(routeOut.text, root.tunnels.map(function(t) { return t.device }).filter(Boolean))
        root.computeOverlaps()
      }
      root.finish(routeProc)
    }
  }

  Process {
    id: actionProc
    property string kind: ""
    stderr: StdioCollector { id: actionErr }
    onExited: function(code) {
      root.busyUuid = ""
      if (code !== 0) {
        root.lastError = Model.shortError(actionErr.text)
        root.notify(true, "normal", strings.t("notify.failed"), root.lastError)
      } else if (kind === "import") {
        root.notify(false, "low", strings.t("notify.imported"), strings.t("notify.importedBody"))
      }
      root.refresh()
    }
  }

  Process {
    id: pickProc
    stdout: StdioCollector { id: pickOut }
    onExited: function(code) {
      var path = String(pickOut.text || "").split("\n")[0]
      if (code === 0 && path !== "") root.runAction("import", ["nmcli", "connection", "import", "type", "wireguard", "file", path], "")
      else if (code === 2) root.lastError = strings.t("import.failed")
      // 1 = nothing picked: a decision, not an error.
    }
  }

  Process {
    id: counterProc
    property var devices: []
    stdout: StdioCollector { id: counterOut }
    onExited: function(code) {
      if (code !== 0) { root.samples = {}; root.speeds = {}; return }
      var now = Date.now(), raw = Model.parseCounters(counterOut.text, devices), next = {}, sp = {}
      for (var dev in raw) {
        next[dev] = { rx: raw[dev].rx, tx: raw[dev].tx, t: now }
        var r = Model.rate(root.samples[dev], next[dev])
        if (r) sp[dev] = r
      }
      root.samples = next
      root.speeds = sp
    }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    tooltipText: root.popupOpen ? ""
      : root.anyActive ? strings.t("tooltip.active").arg(root.activeTunnels.map(function(t) { return t.name }).join(", "))
      : strings.t("tooltip.none")
    iconComponent: Component {
      Item {
        WireGuardIcon {
          x: (parent.width - width) / 2
          y: (parent.height - height) / 2
          iconSize: button.iconSize
          color: root.activeOverlap ? Commons.Color.urgent : root.anyActive ? Commons.Color.accent : root.barForeground
          opacity: root.anyActive ? 1 : 0.6
        }
      }
    }
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.RightButton) root.toggle(Model.pickPrimary(root.tunnels, root.primaryName))
      else root.popupOpen = !root.popupOpen
    }
  }

  PopupCard {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    contentWidth: popup.fittedContentWidth(Style.space(360))
    contentHeight: popup.fittedContentHeight(column.implicitHeight)

    Column {
      id: column
      width: parent.width
      spacing: Style.space(12)

      PanelHero {
        id: hero
        width: parent.width
        title: strings.t("title")
        meta: root.anyActive ? strings.tn("hero.on", root.activeTunnels.length).arg(Commons.I18n.formatNumber(root.activeTunnels.length, 0))
          : strings.t("hero.off")
        foreground: root.fg
        fontFamily: Style.font.family
        iconOpacity: root.anyActive ? 1 : 0.5
        iconComponent: Component {
          WireGuardIcon {
            iconSize: Style.font.display
            color: root.activeOverlap ? Commons.Color.urgent : root.anyActive ? Commons.Color.accent : root.fg
          }
        }
        trailingControl: Component {
          PanelActionButton {
            iconText: "\u{F02FA}"   // md-import
            tooltipText: strings.t("import")
            foreground: root.fg
            fontFamily: Style.font.family
            fontSize: Style.font.iconLarge
            enabled: !root.actionBusy
            onClicked: root.pickFile()
          }
        }
      }

      Text {
        visible: root.lastError !== ""
        width: parent.width
        textFormat: Text.PlainText
        text: root.lastError
        wrapMode: Text.Wrap
        color: Commons.Color.urgent
        font.family: Style.font.family
        font.pixelSize: Style.font.bodySmall
      }

      PanelSeparator { foreground: root.fg }

      Column {
        width: parent.width
        spacing: Style.space(10)

        PanelSectionHeader {
          text: strings.t("section.tunnels").arg(Commons.I18n.formatNumber(root.tunnels.length, 0))
          foreground: root.fg
          font.capitalization: Font.AllUppercase
          fontFamily: Style.font.family
        }

        Text {
          visible: root.tunnels.length === 0
          width: parent.width
          textFormat: Text.PlainText
          text: strings.t("empty")
          wrapMode: Text.Wrap
          color: root.dim
          font.family: Style.font.family
          font.pixelSize: Style.font.body
        }

        Column {
          id: rows
          width: parent.width
          spacing: Style.space(6)

          Repeater {
            model: root.tunnels
            TunnelRow {
              required property var modelData
              width: rows.width
              tunnel: modelData
            }
          }
        }
      }
    }
  }

  component TunnelRow: Column {
    id: tr
    property var tunnel: ({})
    readonly property var info: root.details[tunnel.uuid]
    readonly property var clash: root.overlaps[tunnel.uuid] || []
    readonly property bool expanded: root.expandedUuid === tunnel.uuid
    // Where the name starts, so details line up under it.
    readonly property real textInset: Style.space(10) + Style.font.icon + Style.space(10)
    spacing: Style.space(6)

    CursorSurface {
      width: parent.width
      implicitHeight: content.implicitHeight + Style.spacing.rowPaddingX
      foreground: root.fg
      hasCursor: root.hoverUuid === tr.tunnel.uuid
      current: tr.expanded

      MouseArea {
        anchors.fill: parent
        hoverEnabled: true
        cursorShape: Qt.PointingHandCursor
        onContainsMouseChanged: {
          if (containsMouse) root.hoverUuid = tr.tunnel.uuid
          else if (root.hoverUuid === tr.tunnel.uuid) root.hoverUuid = ""
        }
        onClicked: root.expandedUuid = tr.expanded ? "" : tr.tunnel.uuid
      }

      RowLayout {
        id: content
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        anchors.leftMargin: Style.space(10)
        anchors.rightMargin: Style.space(8)
        spacing: Style.space(10)

        WireGuardIcon {
          Layout.alignment: Qt.AlignVCenter
          iconSize: Style.font.icon
          color: tr.tunnel.active && tr.clash.length > 0 ? Commons.Color.urgent : tr.tunnel.active ? Commons.Color.accent : root.dim
        }

        ColumnLayout {
          Layout.fillWidth: true
          spacing: Style.space(1)

          Text {
            Layout.fillWidth: true
            textFormat: Text.PlainText
            text: tr.tunnel.name
            elide: Text.ElideRight
            color: root.fg
            font.family: Style.font.family
            font.pixelSize: Style.font.body
          }
          Text {
            Layout.fillWidth: true
            textFormat: Text.PlainText
            text: root.trafficText(tr.tunnel)
            elide: Text.ElideRight
            color: root.dim
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }
          Text {
            Layout.fillWidth: true
            visible: tr.clash.length > 0
            textFormat: Text.PlainText
            text: tr.clash.length > 0 ? "\u{F0026} " + strings.t("overlap").arg(tr.clash[0].subnet).arg(tr.clash[0].dev) : ""   // md-alert
            wrapMode: Text.Wrap
            color: Commons.Color.urgent
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }
        }

        Text {
          Layout.alignment: Qt.AlignVCenter
          textFormat: Text.PlainText
          // md-chevron_up / md-chevron_down
          text: tr.expanded ? "\u{F0143}" : "\u{F0140}"
          color: root.dim
          font.family: Style.font.family
          font.pixelSize: Style.font.iconSmall
        }

        ToggleSwitch {
          Layout.alignment: Qt.AlignVCenter
          // Optimistic: flip the knob while nmcli works.
          checked: root.busyUuid === tr.tunnel.uuid ? !tr.tunnel.active : tr.tunnel.active
          busy: root.actionBusy
          foreground: root.fg
          onToggled: root.toggle(tr.tunnel)
        }
      }
    }

    GridLayout {
      visible: tr.expanded && !!tr.info
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.leftMargin: tr.textInset
      anchors.rightMargin: Style.space(8)
      columns: 2
      columnSpacing: Style.space(14)
      rowSpacing: Style.space(6)

      Text { textFormat: Text.PlainText; text: strings.t("details.address"); color: root.dim; font.family: Style.font.family; font.pixelSize: Style.font.caption }
      DetailValue { value: tr.info ? tr.info.addresses.join(", ") : "" }
      Text { textFormat: Text.PlainText; text: strings.t("details.endpoint"); color: root.dim; font.family: Style.font.family; font.pixelSize: Style.font.caption }
      DetailValue { value: tr.info ? tr.info.endpoints.join(", ") : "" }
      Text { textFormat: Text.PlainText; text: strings.t("details.routes"); color: root.dim; font.family: Style.font.family; font.pixelSize: Style.font.caption }
      DetailValue { value: tr.info ? tr.info.allowedIps.join(", ") : "" }

      Text {
        Layout.alignment: Qt.AlignVCenter
        textFormat: Text.PlainText
        text: strings.t("details.autoconnect")
        color: root.dim
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
      }
      ToggleSwitch {
        Layout.alignment: Qt.AlignRight | Qt.AlignVCenter
        checked: tr.info ? tr.info.autoconnect : false
        busy: root.actionBusy
        foreground: root.fg
        onToggled: root.setAutoconnect(tr.tunnel.uuid, !checked)
      }
    }
  }

  component DetailValue: Text {
    Layout.fillWidth: true
    textFormat: Text.PlainText
    wrapMode: Text.WrapAtWordBoundaryOrAnywhere   // break at ", ", split an address only if it alone is too long
    color: root.fg
    font.family: Style.font.family
    font.pixelSize: Style.font.caption
    property string value: ""
    text: value !== "" ? value : "—"
  }
}
