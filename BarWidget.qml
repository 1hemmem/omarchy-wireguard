import QtQuick
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// WireGuard tunnels known to NetworkManager: on/off, traffic, import.
// Everything goes through nmcli as the user (no root), always as argv arrays.
BarWidget {
  id: root
  moduleName: "hemmem.wireguard"
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  property var tunnels: []
  property var counters: ({})       // device -> { rx, tx }
  property string busyUuid: ""      // tunnel whose switch waits on nmcli
  property string lastError: ""
  property bool popupOpen: false

  readonly property int refreshIntervalSec: Math.max(5, Math.min(3600, Number(setting("refreshIntervalSec", 15)) || 15))
  readonly property string primaryName: String(setting("primaryConnection", ""))
  readonly property var activeTunnels: tunnels.filter(function(t) { return t.active })
  readonly property bool anyActive: activeTunnels.length > 0
  readonly property bool actionBusy: actionProc.running || pickProc.running

  function close() { popupOpen = false }
  function refresh() { if (!listProc.running) listProc.running = true }

  function runAction(argv, uuid) {
    if (actionBusy) return
    lastError = ""
    busyUuid = uuid || ""
    actionProc.command = argv
    actionProc.running = true
  }

  function toggle(t) {
    if (t) runAction(["nmcli", "-w", "20", "connection", t.active ? "down" : "up", "uuid", t.uuid], t.uuid)
  }

  function pickFile() {
    if (actionBusy) return
    lastError = ""
    popupOpen = false   // the chooser is its own window
    pickProc.command = ["omarchy-file-select", "--title", strings.t("import.title"), "--extensions", "conf"]
    pickProc.running = true
  }

  function readCounters() {
    if (counterProc.running) return
    var devs = [], paths = []
    for (var i = 0; i < activeTunnels.length; i++) {
      var d = activeTunnels[i].device
      if (!Model.validDevice(d)) continue
      devs.push(d)
      paths.push("/sys/class/net/" + d + "/statistics/rx_bytes", "/sys/class/net/" + d + "/statistics/tx_bytes")
    }
    if (devs.length === 0) { counters = {}; return }
    counterProc.devices = devs
    counterProc.command = ["cat"].concat(paths)
    counterProc.running = true
  }

  function bytes(n) {
    var b = Model.formatBytes(n)
    return Commons.I18n.formatNumber(b.value, b.decimals) + " " + b.unit
  }

  onPopupOpenChanged: if (popupOpen) refresh()

  Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  Timer {
    interval: root.refreshIntervalSec * 1000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }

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
    command: ["nmcli", "-t", "-f", "NAME,UUID,TYPE,DEVICE,ACTIVE", "connection", "show"]
    stdout: StdioCollector { id: listOut }
    onExited: function(code) { if (code === 0) root.tunnels = Model.parseConnections(listOut.text) }
  }

  Process {
    id: actionProc
    stderr: StdioCollector { id: actionErr }
    onExited: function(code) {
      root.busyUuid = ""
      if (code !== 0) root.lastError = Model.shortError(actionErr.text)
      root.refresh()
    }
  }

  Process {
    id: pickProc
    stdout: StdioCollector { id: pickOut }
    onExited: function(code) {
      var path = String(pickOut.text || "").split("\n")[0]
      if (code === 0 && path !== "") root.runAction(["nmcli", "connection", "import", "type", "wireguard", "file", path], "")
      else if (code === 2) root.lastError = strings.t("import.failed")
      // 1 = nothing picked: a decision, not an error.
    }
  }

  Process {
    id: counterProc
    property var devices: []
    stdout: StdioCollector { id: counterOut }
    onExited: function(code) { root.counters = code === 0 ? Model.parseCounters(counterOut.text, devices) : {} }
  }

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.anyActive ? "\u{F099D}" : "\u{F099C}"   // md-shield_lock / md-shield_off_outline
    foreground: root.anyActive ? Commons.Color.accent : (root.bar ? root.bar.barForeground : Commons.Color.foreground)
    tooltipText: root.popupOpen ? ""
      : root.anyActive ? strings.t("tooltip.active").arg(root.activeTunnels.map(function(t) { return t.name }).join(", "))
      : strings.t("tooltip.none")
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
    contentWidth: popup.fittedContentWidth(Style.space(300))
    contentHeight: popup.fittedContentHeight(column.implicitHeight)

    Column {
      id: column
      width: parent.width
      spacing: Style.space(10)

      Text {
        textFormat: Text.PlainText
        text: strings.t("title")
        color: Commons.Color.popups.text
        font.family: Style.font.family
        font.pixelSize: Style.font.subtitle
        font.bold: true
      }

      Text {
        visible: root.tunnels.length === 0
        textFormat: Text.PlainText
        text: strings.t("empty")
        color: Commons.Color.muted
        font.family: Style.font.family
        font.pixelSize: Style.font.body
      }

      Repeater {
        model: root.tunnels

        Item {
          id: row
          required property var modelData
          readonly property var traffic: root.counters[modelData.device]
          width: column.width
          implicitHeight: Math.max(labels.implicitHeight, toggle.implicitHeight)

          Column {
            id: labels
            anchors.left: parent.left
            anchors.right: toggle.left
            anchors.rightMargin: Style.space(8)
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(2)

            Text {
              width: parent.width
              textFormat: Text.PlainText
              text: row.modelData.name
              elide: Text.ElideRight
              color: Commons.Color.popups.text
              font.family: Style.font.family
              font.pixelSize: Style.font.body
            }
            Text {
              width: parent.width
              textFormat: Text.PlainText
              text: !row.modelData.active ? strings.t("off")
                : row.traffic ? strings.t("traffic").arg(root.bytes(row.traffic.rx)).arg(root.bytes(row.traffic.tx))
                : row.modelData.device
              elide: Text.ElideRight
              color: Commons.Color.muted
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
            }
          }

          ToggleSwitch {
            id: toggle
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            // Optimistic: flip the knob while nmcli works.
            checked: root.busyUuid === row.modelData.uuid ? !row.modelData.active : row.modelData.active
            busy: root.actionBusy
            onToggled: root.toggle(row.modelData)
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
        font.pixelSize: Style.font.caption
      }

      Button {
        text: strings.t("import")
        iconText: "\u{F02FA}"   // md-import
        bordered: true
        onClicked: root.pickFile()
      }
    }
  }
}
