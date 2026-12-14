import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// WireGuard tunnels known to NetworkManager: on/off, traffic, overlap warning, paste/import,
// connect-when-away, DNS and routes. Everything goes through nmcli as the user (no root), always as
// argv arrays; secrets (pasted configs, preshared keys) only ever travel over stdin.
BarWidget {
  id: root
  moduleName: "hemmem.wireguard"
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  property var tunnels: []
  property var networks: []         // active Wi-Fi / ethernet profile names: "where am I"
  property var savedNetworks: []    // every saved Wi-Fi / ethernet profile: [{ name, active }]
  property var details: ({})        // uuid -> Model.parseDetails entry
  property var localSubnets: []     // [{ subnet, dev }] of the networks you're on
  property var overlaps: ({})       // uuid -> [{ prefix, subnet, dev }]
  property var rules: ({})          // uuid -> { mode: "away"|"none", networks: [] }
  property var samples: ({})        // device -> { rx, tx, t }
  property var speeds: ({})         // device -> { rx, tx } bytes/s
  property var history: ({})        // device -> { rx: [60], tx: [60] } bytes/s, one per second
  property var rxAt: ({})           // device -> ms when rx last went up
  property var upSince: ({})        // uuid -> ms when we saw it connect
  property real now: Date.now()
  property string expandedUuid: ""
  property string busyUuid: ""      // tunnel whose switch waits on nmcli
  property string confirmDeleteUuid: ""
  property string lastError: ""
  property bool popupOpen: false
  property bool pasteOpen: false
  property string hoverUuid: ""     // the one row drawn highlighted

  property bool _loaded: false
  property bool _rulesLoaded: false
  property string _networkKey: "\u0000"   // never a real key, so the first look always applies rules
  // Each refresh gets a number; every lookup remembers the refresh it belongs to. Auto Start only acts
  // when the list, details and routes all succeeded for the latest one.
  property int _gen: 0
  property int _listGen: -1
  property int _detailsGen: -1
  property int _routesGen: -1
  property var _prevActive: ({})    // uuid -> bool, to notice connects/disconnects
  property var _overlapNotified: ({})

  readonly property int historyLength: 60
  readonly property string primaryName: String(setting("primaryConnection", ""))
  readonly property string notifyMode: String(setting("notifications", "All"))
  readonly property var activeTunnels: tunnels.filter(function(t) { return t.active })
  readonly property bool anyActive: activeTunnels.length > 0
  readonly property bool activeOverlap: activeTunnels.some(function(t) { return (root.overlaps[t.uuid] || []).length > 0 })
  readonly property bool actionBusy: actionProc.running || pickProc.running || pasteProc.running || peersProc.running || editProc.running
  readonly property color barForeground: bar ? bar.barForeground : Commons.Color.foreground
  // Card colors, as the Tailscale panel derives them.
  readonly property color fg: Commons.Color.popups.text
  readonly property color dim: Qt.darker(fg, 1.55)
  readonly property string rulesPath: (Quickshell.env("XDG_STATE_HOME") || Quickshell.env("HOME") + "/.local/state") + "/hemmem.wireguard/rules.json"

  function close() { popupOpen = false }

  // Hotkey summon, like the native panels: `omarchy-shell shell toggle hemmem.wireguard` calls these.
  readonly property bool opened: popupOpen
  function open() {
    popupOpen = true
    cursorActive = true
    cursorKey = tunnels.length > 0 ? "t:" + tunnels[0].uuid : "add"
  }

  // ---- Keyboard: the native panels' keys (j/k, h/l, arrows, Enter, Space, x, Tab, Esc) ----
  // Every stop registers under a key ("t:<uuid>", "dns.servers:<uuid>", …); navRows() orders them as they
  // appear and keeps only the visible, enabled ones, so the cursor always follows what's on screen.
  property bool cursorActive: false
  property string cursorKey: ""
  property var focusOwner: null     // a text field that has the keys right now
  property bool dropdownOpen: false
  property bool _viaReturn: false
  property var navItems: ({})
  property var tabs: ({})           // uuid -> open tab; kept here so a refresh doesn't reset it
  readonly property var tabNames: ["overview", "auto", "dns", "routes"]

  function reg(key, item) { if (key) navItems[key] = item }
  function unreg(key, item) { if (navItems[key] === item) delete navItems[key] }
  function cursorOn(key) { return cursorActive && cursorKey === key }
  function kindOf(key) { var i = key.indexOf(":"); return i < 0 ? key : key.slice(0, i) }
  function uuidOf(key) { var i = key.indexOf(":"); return i < 0 ? "" : key.slice(i + 1, i + 37) }
  function chipName(key) { return key.slice(key.indexOf(":") + 38) }
  function tabOf(uuid) { return tabs[uuid] || "overview" }
  function setTab(uuid, t) { var m = Object.assign({}, tabs); m[uuid] = t; tabs = m }
  function tunnelOf(uuid) { return tunnels.filter(function(t) { return t.uuid === uuid })[0] }

  function noteFocus(item, has) {
    if (has) focusOwner = item
    else if (focusOwner === item) focusOwner = null
  }
  function noteDropdown(key, isOpen) {
    dropdownOpen = isOpen
    if (!isOpen) releaseKeys(key)
  }
  // Give the keys back to the panel, with the cursor on the field or dropdown you just left.
  function releaseKeys(key) {
    focusOwner = null
    if (key) { cursorActive = true; cursorKey = key }
    keyCatcher.forceActiveFocus()
  }
  // A field that got hidden (paste box closed, other tab) must not keep the keys.
  function dropHiddenFocus() { if (focusOwner && !focusOwner.visible) releaseKeys("") }
  onPasteOpenChanged: Qt.callLater(dropHiddenFocus)
  onExpandedUuidChanged: Qt.callLater(dropHiddenFocus)
  onTabsChanged: Qt.callLater(dropHiddenFocus)

  function navRows() {
    var rows = [["add"]]
    if (pasteOpen) rows.push(["paste.name"], ["paste.area"], ["paste.import", "paste.cancel", "paste.add"])
    for (var i = 0; i < tunnels.length; i++) {
      var u = tunnels[i].uuid
      rows.push(["t:" + u])
      if (expandedUuid !== u) continue
      rows.push(["del.cancel:" + u, "del.yes:" + u])
      rows.push(tabNames.map(function(t) { return "tab." + t + ":" + u }))
      rows.push(["auto.mode:" + u])
      var r = rules[u]
      if (r && r.networks.length > 0) rows.push(r.networks.map(function(n) { return "chip:" + u + ":" + n }))
      rows.push(["auto.add:" + u], ["dns.servers:" + u], ["dns.usefor:" + u], ["dns.domains:" + u], ["routes.all:" + u], ["routes.field:" + u])
    }
    return rows.map(function(row) {
      return row.filter(function(k) { var it = navItems[k]; return !!it && it.visible && it.enabled })
    }).filter(function(row) { return row.length > 0 })
  }

  function setCursor(key) {
    cursorActive = true
    cursorKey = key
    if (kindOf(key).indexOf("tab.") === 0) setTab(uuidOf(key), kindOf(key).slice(4))
    Qt.callLater(scrollToCursor)
  }

  function scrollToCursor() {
    var it = navItems[cursorKey]
    if (!it || !it.visible) return
    var y = it.mapToItem(column, 0, 0).y, pad = Style.space(8)
    var maxY = Math.max(0, flick.contentHeight - flick.height)
    if (y - pad < flick.contentY) flick.contentY = Math.max(0, y - pad)
    else if (y + it.height + pad > flick.contentY + flick.height) flick.contentY = Math.min(maxY, y + it.height + pad - flick.height)
  }

  function moveCursor(dx, dy) {
    var rows = navRows()
    if (rows.length === 0) return
    var r = -1, c = 0
    for (var i = 0; i < rows.length && r < 0; i++) {
      var j = rows[i].indexOf(cursorKey)
      if (j >= 0) { r = i; c = j }
    }
    if (!cursorActive || r < 0) { setCursor(r < 0 ? rows[0][0] : cursorKey); return }   // first key shows the cursor
    if (dy !== 0) {
      var nr = Math.max(0, Math.min(rows.length - 1, r + dy))
      setCursor(rows[nr][Math.min(c, rows[nr].length - 1)])
      return
    }
    if (kindOf(cursorKey) === "t") {   // l opens a tunnel, h closes it
      var u = uuidOf(cursorKey)
      if (dx > 0) expandedUuid = u
      else if (expandedUuid === u) expandedUuid = ""
      return
    }
    var nc = c + dx
    if (nc >= 0 && nc < rows[r].length) setCursor(rows[r][nc])
  }

  // Enter opens / activates; Space switches a tunnel. Fields and dropdowns take the keys until Enter or Esc.
  function activateCursor() {
    if (!cursorActive) { moveCursor(0, 0); return }
    var k = cursorKey, kind = kindOf(k), u = uuidOf(k), it = navItems[k]
    if (!it || !it.visible || !it.enabled) return
    if (kind === "add") pasteOpen = !pasteOpen
    else if (kind === "t") {
      if (_viaReturn) expandedUuid = expandedUuid === u ? "" : u
      else toggle(tunnelOf(u))
    }
    else if (kind === "chip") removeNetwork(u, chipName(k))
    else if (kind === "routes.all") it.toggled()
    else if (kind === "auto.mode" || kind === "auto.add" || kind === "dns.usefor") { it.forceActiveFocus(); it.open() }
    else if (kind === "paste.name" || kind === "paste.area" || kind === "dns.servers" || kind === "dns.domains" || kind === "routes.field") it.forceActiveFocus()
    else if (kind.indexOf("tab.") === 0) setTab(u, kind.slice(4))
    else if (typeof it.clicked === "function") it.clicked()
  }

  function deleteAtCursor() {
    if (!cursorActive) return
    var k = cursorKey, u = uuidOf(k)
    if (kindOf(k) === "chip") { removeNetwork(u, chipName(k)); return }
    if (!u || actionBusy) return
    expandedUuid = u
    confirmDeleteUuid = u
    Qt.callLater(function() { root.setCursor("del.cancel:" + u) })
  }

  function cycleTab(dir) {
    var u = expandedUuid
    if (!u) return
    var i = tabNames.indexOf(tabOf(u))
    setCursor("tab." + tabNames[(i + dir + tabNames.length) % tabNames.length] + ":" + u)
  }

  function escapeKey() {
    if (confirmDeleteUuid !== "") { var u = confirmDeleteUuid; confirmDeleteUuid = ""; setCursor("t:" + u) }
    else if (pasteOpen) { pasteOpen = false; setCursor("add") }
    else close()
  }

  function letterKey(t) {
    var tn = tunnelOf(uuidOf(cursorKey))
    if (t === "r" && tn && tn.active) runAction("reconnect", [upArgv(tn.uuid)], tn.uuid)
    else if (t === "a" || t === "+") { pasteOpen = true }
    else if (t === "i") pickFile()
  }

  // Start a Process for refresh number gen, or queue one more run if it's busy, so the last change
  // is never missed. proc.gen is always the refresh the running command belongs to.
  function start(proc, argv, gen) {
    if (proc.running) { proc.again = argv; proc.againGen = gen; return }
    proc.command = argv
    proc.gen = gen
    proc.running = true
  }
  function finish(proc) {
    if (proc.again === null) return
    var argv = proc.again
    proc.again = null
    start(proc, argv, proc.againGen)
  }

  // A new number makes every earlier result stale at once, whatever is still running or fails later.
  function refresh() {
    _gen++
    start(listProc, ["nmcli", "-t", "-f", "NAME,UUID,TYPE,DEVICE,ACTIVE", "connection", "show"], _gen)
  }

  function refreshDetails(gen) {
    var argv = ["nmcli", "-t", "-f", "connection.uuid,connection.autoconnect,ipv4.addresses,ipv4.dns,ipv4.dns-search,wireguard.mtu,wireguard.peers", "connection", "show"]
    for (var i = 0; i < tunnels.length; i++) argv.push("uuid", tunnels[i].uuid)
    if (tunnels.length > 0) start(detailsProc, argv, gen)
    else { details = {}; _detailsGen = gen }
    // Both families as one JSON array. IPv6 on-link prefixes usually come from router adverts, not the
    // kernel, so take all of main and let the parser drop gatewayed routes. No IPv6 in the kernel: none.
    start(routeProc, ["sh", "-c", "set -e; printf '['; ip -j -4 route show scope link proto kernel; printf ','; " +
      "if [ -e /proc/net/if_inet6 ]; then ip -j -6 route show table main; else printf '[]'; fi; printf ']'"], gen)
  }

  // The latest refresh's list, details and routes all succeeded.
  function inputsFresh() { return _listGen === _gen && _detailsGen === _gen && _routesGen === _gen }

  // Called as each lookup lands; Auto Start waits until both are in.
  function lookupsDone() {
    computeOverlaps()
    if (!inputsFresh()) return
    applyOnDemand(false)
    runAuto()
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

  // Only one bar instance speaks (and acts on rules), or every monitor would repeat it.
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

  function fail(message) {
    lastError = message
    notify(true, "normal", strings.t("notify.failed"), message)
  }

  // Runs argv steps one after another; stops at the first failure.
  function runAction(kind, steps, uuid) {
    if (actionBusy || steps.length === 0) return
    lastError = ""
    busyUuid = uuid || ""
    actionProc.kind = kind
    actionProc.steps = steps.slice(1)
    actionProc.command = steps[0]
    actionProc.running = true
  }

  function upArgv(uuid) { return ["nmcli", "-w", "20", "connection", "up", "uuid", uuid] }

  function toggle(t) {
    if (t) runAction("toggle", [["nmcli", "-w", "20", "connection", t.active ? "down" : "up", "uuid", t.uuid]], t.uuid)
  }

  function pickFile() {
    if (actionBusy) return
    lastError = ""
    popupOpen = false   // the chooser is its own window
    pickProc.command = ["omarchy-file-select", "--title", strings.t("import.title"), "--extensions", "conf"]
    pickProc.running = true
  }

  // ---- Connect automatically: Off (NM autoconnect no), Always (yes), Away from… (no + our rule) ----

  function connectMode(uuid) {
    var r = rules[uuid], d = details[uuid]
    return r && r.mode === "away" ? "away" : d && d.autoconnect ? "always" : "off"
  }

  function saveRules(map) {
    rules = map
    rulesFile.setText(JSON.stringify(map, null, 2) + "\n")
  }

  function setRule(uuid, mode, nets) {
    var map = Object.assign({}, rules)
    map[uuid] = { mode: mode, networks: nets }
    saveRules(map)
  }

  function setConnectMode(t, mode) {
    var nets = rules[t.uuid] ? rules[t.uuid].networks : []
    setRule(t.uuid, mode === "away" ? "away" : "none", nets)
    var wantAuto = mode === "always"
    if (!details[t.uuid] || details[t.uuid].autoconnect !== wantAuto)
      runAction("autoconnect", [["nmcli", "connection", "modify", "uuid", t.uuid, "connection.autoconnect", wantAuto ? "yes" : "no"]], "")
    applyOnDemand(true)
  }

  function addNetwork(uuid, name) {
    var r = rules[uuid] || { mode: "away", networks: [] }
    if (name === "" || r.networks.indexOf(name) >= 0) return
    setRule(uuid, r.mode, r.networks.concat([name]))
    applyOnDemand(true)
  }

  function removeNetwork(uuid, name) {
    var r = rules[uuid]
    if (!r) return
    setRule(uuid, r.mode, r.networks.filter(function(n) { return n !== name }))
    applyOnDemand(true)
  }

  // Acts when the set of networks you're on changes (or a rule does), never in between,
  // so switching a tunnel by hand sticks until you move.
  function applyOnDemand(force) {
    if (!_loaded || !_rulesLoaded || !isNotifier()) return
    if (!force && !inputsFresh()) return   // lookupsDone() calls again once both are in
    var key = networks.slice().sort().join("\n")
    if (!force && key === _networkKey) return
    _networkKey = key
    // Queue tunnels, not commands: each one is decided only when it's its turn, on fresh state.
    var queue = autoProc.queue.slice()
    for (var i = 0; i < tunnels.length; i++)
      if (rules[tunnels[i].uuid] && queue.indexOf(tunnels[i].uuid) < 0) queue.push(tunnels[i].uuid)
    autoProc.queue = queue
    runAuto()
  }

  function runAuto() {
    // Waits for the refresh that follows the previous action, so "active" and overlaps are current.
    if (autoProc.running || !inputsFresh()) return
    while (autoProc.queue.length > 0) {
      var uuid = autoProc.queue[0]
      autoProc.queue = autoProc.queue.slice(1)
      var t = tunnels.filter(function(x) { return x.uuid === uuid })[0]
      if (!t) continue
      var d = details[uuid]   // routes not (fully) read or not parseable: overlap unknown, so don't start it
      var known = d && d.routesKnown && d.allowedIps.every(function(r) { return Model.parseCidr(r) !== null })
      var overlapping = known ? (overlaps[uuid] || []).length > 0 : undefined
      var action = Model.onDemandAction(rules[uuid], networks, t.active, overlapping)
      if (!action) continue
      autoProc.command = ["nmcli", "-w", "20", "connection", action, "uuid", uuid]
      autoProc.running = true
      return
    }
  }

  // ---- Paste a config ----

  function addPasted(name, text) {
    if (actionBusy || !Model.validDevice(name) || !Model.parseConf(text).ok) return
    lastError = ""
    pasteProc.secret = text
    pasteProc.stdinEnabled = true
    // mktemp -d is 0700 in RAM ($XDG_RUNTIME_DIR); the trap removes it even when the import fails.
    pasteProc.command = ["sh", "-c",
      'set -e; d=$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/wg-paste.XXXXXX"); trap \'rm -rf "$d"\' EXIT; ' +
      'umask 077; cat > "$d/$1.conf"; nmcli connection import type wireguard file "$d/$1.conf" >/dev/null',
      "sh", name]
    pasteProc.running = true
  }

  // ---- DNS and routes ----

  function dnsMode(d) {
    return d && d.dnsSearch.some(function(s) { return s.length > 1 && s.charAt(0) === "~" }) ? "only" : "all"
  }

  function saveDns(t, serversText, mode, domainsText) {
    var servers = Model.parseInputList(serversText, Model.validIpv4)
    if (servers === null) { lastError = strings.t("error.dns"); return }
    var search = ["~"]
    if (mode === "only") {
      var domains = Model.parseInputList(String(domainsText).replace(/~/g, ""), Model.validDomain)
      if (domains === null) { lastError = strings.t("error.domains"); return }
      if (domains.length === 0) { lastError = strings.t("error.domainsEmpty"); return }
      search = domains.map(function(d) { return "~" + d })
    }
    var steps = [["nmcli", "connection", "modify", "uuid", t.uuid, "ipv4.dns", servers.join(","), "ipv4.dns-search", search.join(",")]]
    if (t.active) steps.push(upArgv(t.uuid))
    runAction("dns", steps, t.uuid)
  }

  function saveRoutes(t, all, extraText) {
    var d = details[t.uuid]
    if (actionBusy || !d) return
    if (d.peers !== 1) { lastError = strings.t("routes.multiPeer"); return }
    if (!d.routesKnown) { lastError = strings.t("routes.tooMany"); return }
    var extra = Model.parseInputList(extraText, Model.validRoute)
    if (extra === null) { lastError = strings.t("error.routes"); return }
    extra = extra.filter(function(r) { return r !== "0.0.0.0/0" && r !== "::/0" })
    var routes = (all ? ["0.0.0.0/0"].concat(d.allowedIps.indexOf("::/0") >= 0 ? ["::/0"] : []) : []).concat(extra)
    if (routes.length === 0) { lastError = strings.t("error.routesEmpty"); return }
    lastError = ""
    busyUuid = t.uuid
    peersProc.uuid = t.uuid
    peersProc.routes = routes
    peersProc.reconnect = t.active
    // -s: the preshared key is part of the peer; reading without it and writing back would drop it.
    peersProc.command = ["nmcli", "-s", "-g", "wireguard.peers", "connection", "show", "uuid", t.uuid]
    peersProc.running = true
  }

  // ---- Traffic ----

  function readCounters() {
    var devs = [], paths = []
    for (var i = 0; i < activeTunnels.length; i++) {
      var d = activeTunnels[i].device
      if (!Model.validDevice(d)) continue
      devs.push(d)
      paths.push("/sys/class/net/" + d + "/statistics/rx_bytes", "/sys/class/net/" + d + "/statistics/tx_bytes")
    }
    if (devs.length === 0) { samples = {}; speeds = {}; history = {}; return }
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
    var tag = connectMode(t.uuid)
    tag = tag === "off" ? "" : "  ·  " + strings.t("tag." + tag)
    if (!t.active) return strings.t("off") + tag
    var s = samples[t.device], v = speeds[t.device]
    if (!s) return t.device + tag
    var totals = strings.t("traffic").arg(bytes(s.rx)).arg(bytes(s.tx))
    return (v ? strings.t("speed").arg(bytes(v.rx)).arg(bytes(v.tx)) + "  ·  " + totals : totals) + tag
  }

  function agoText(ms) {
    if (!ms) return ""
    var s = Math.max(0, Math.round((now - ms) / 1000))
    if (s < 5) return strings.t("ago.now")
    if (s < 120) return strings.t("ago.seconds").arg(Commons.I18n.formatNumber(s, 0))
    return strings.t("ago.minutes").arg(Commons.I18n.formatNumber(Math.floor(s / 60), 0))
  }

  function durationText(ms) {
    if (!ms) return ""
    var d = Model.splitDuration(now - ms)
    function two(n) { return (n < 10 ? "0" : "") + n }
    if (d.h > 0) return strings.t("duration.hm").arg(d.h).arg(two(d.m))
    if (d.m > 0) return strings.t("duration.ms").arg(d.m).arg(two(d.s))
    return strings.t("duration.s").arg(d.s)
  }

  onPopupOpenChanged: {
    if (popupOpen) refresh()
    else { pasteOpen = false; confirmDeleteUuid = ""; cursorActive = false; cursorKey = ""; focusOwner = null }
  }
  Component.onCompleted: refresh()

  Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  FileView {
    id: rulesFile
    path: root.rulesPath
    atomicWrites: true
    printErrors: false
    onLoaded: { root.rules = Model.parseRules(text()); root._rulesLoaded = true; root.applyOnDemand(false) }
    onLoadFailed: { root.rules = {}; root._rulesLoaded = true; root.applyOnDemand(false) }
  }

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

  // Counters while any tunnel is on, so the graph has history when the card opens.
  Timer {
    interval: 1000
    running: root.anyActive
    repeat: true
    triggeredOnStart: true
    onTriggered: root.readCounters()
  }

  Process {
    id: listProc
    property var again: null
    property int gen: 0
    property int againGen: 0
    stdout: StdioCollector { id: listOut }
    onExited: function(code) {
      if (code === 0) {
        var list = Model.parseConnections(listOut.text), prev = root._prevActive, now = {}, since = {}
        for (var i = 0; i < list.length; i++) {
          var t = list[i]
          now[t.uuid] = t.active
          var changed = root._loaded && prev[t.uuid] !== undefined && prev[t.uuid] !== t.active
          if (changed) root.notify(false, "low", strings.t(t.active ? "notify.connected" : "notify.disconnected").arg(t.name), "")
          // shortcut: uptime counts from when the widget saw it connect; on before the shell started shows "—".
          // A tunnel added while the shell runs shows up already on: that's a connect too.
          if (t.active) since[t.uuid] = root._loaded && prev[t.uuid] !== true ? Date.now() : root.upSince[t.uuid]
        }
        root._prevActive = now
        root.upSince = since
        if (JSON.stringify(list) !== JSON.stringify(root.tunnels)) root.tunnels = list   // unchanged: keep the rows alive
        root.networks = Model.parseActiveNetworks(listOut.text)
        root.savedNetworks = Model.parseSavedNetworks(listOut.text)
        root._loaded = true
        // Forget rules of tunnels that are gone.
        if (root._rulesLoaded && Object.keys(root.rules).some(function(u) { return now[u] === undefined })) {
          var kept = {}
          for (var u in root.rules) if (now[u] !== undefined) kept[u] = root.rules[u]
          root.saveRules(kept)
        }
        root._listGen = listProc.gen
        root.refreshDetails(listProc.gen)
      }
      root.finish(listProc)
    }
  }

  Process {
    id: detailsProc
    property var again: null
    property int gen: 0
    property int againGen: 0
    stdout: StdioCollector { id: detailsOut }
    onExited: function(code) {
      if (code === 0) { root.details = Model.parseDetails(detailsOut.text); root._detailsGen = detailsProc.gen }
      root.lookupsDone()
      root.finish(detailsProc)
    }
  }

  Process {
    id: routeProc
    property var again: null
    property int gen: 0
    property int againGen: 0
    stdout: StdioCollector { id: routeOut }
    onExited: function(code) {
      var subnets = code === 0 ? Model.parseLocalSubnets(routeOut.text, root.tunnels.map(function(t) { return t.device }).filter(Boolean)) : null
      if (subnets) {   // unreadable output keeps the old list on screen but never counts as fresh
        root.localSubnets = subnets
        root._routesGen = routeProc.gen
      }
      root.lookupsDone()
      root.finish(routeProc)
    }
  }

  Process {
    id: actionProc
    property string kind: ""
    property var steps: []
    stderr: StdioCollector { id: actionErr }
    onExited: function(code) {
      if (code === 0 && steps.length > 0) {
        command = steps[0]
        steps = steps.slice(1)
        running = true
        return
      }
      steps = []
      root.busyUuid = ""
      if (code !== 0) root.fail(Model.shortError(actionErr.text))
      else if (kind === "import") root.notify(false, "low", strings.t("notify.imported"), strings.t("notify.importedBody"))
      else if (kind === "delete") root.confirmDeleteUuid = ""
      root.refresh()
    }
  }

  Process {
    id: autoProc
    property var queue: []
    stderr: StdioCollector { id: autoErr }
    onExited: function(code) {
      if (code !== 0) root.fail(Model.shortError(autoErr.text))
      root.refresh()   // the next queued tunnel is decided after this, on the new state
    }
  }

  Process {
    id: pickProc
    stdout: StdioCollector { id: pickOut }
    onExited: function(code) {
      var path = String(pickOut.text || "").split("\n")[0]
      if (code === 0 && path !== "") root.runAction("import", [["nmcli", "connection", "import", "type", "wireguard", "file", path]], "")
      else if (code === 2) root.lastError = strings.t("import.failed")
      // 1 = nothing picked: a decision, not an error.
    }
  }

  Process {
    id: pasteProc
    property string secret: ""
    stderr: StdioCollector { id: pasteErr }
    onStarted: {
      write(secret)
      secret = ""
      stdinEnabled = false   // EOF for `cat`
    }
    onExited: function(code) {
      secret = ""
      if (code !== 0) { root.fail(Model.shortError(pasteErr.text)); return }
      root.notify(false, "low", strings.t("notify.imported"), strings.t("notify.importedBody"))
      root.pasteOpen = false
      root.refresh()
    }
  }

  // Route edits, step 1: read the one peer including its preshared key.
  Process {
    id: peersProc
    property string uuid: ""
    property var routes: []
    property bool reconnect: false
    stdout: StdioCollector { id: peersOut }
    onExited: function(code) {
      var line = code === 0 ? Model.setAllowedIps(peersOut.text, routes) : null
      if (!line || line.indexOf("\n") >= 0) {
        root.busyUuid = ""
        root.lastError = strings.t("routes.multiPeer")
        return
      }
      editProc.uuid = uuid
      editProc.reconnect = reconnect
      editProc.secret = "set wireguard.peers " + line + "\nsave persistent\nquit\n"
      editProc.stdinEnabled = true
      editProc.command = ["nmcli", "connection", "edit", "uuid", uuid]
      editProc.running = true
    }
  }

  // Step 2: write it back through nmcli's editor on stdin (argv is visible to every user; stdin isn't).
  // The editor echoes commands on stdout, so stdout is not collected. It exits 0 even when `set` fails,
  // so failure is an "Error:" line on stderr.
  Process {
    id: editProc
    property string uuid: ""
    property string secret: ""
    property bool reconnect: false
    stderr: StdioCollector { id: editErr }
    onStarted: {
      write(secret)
      secret = ""
      stdinEnabled = false
    }
    onExited: function(code) {
      secret = ""
      root.busyUuid = ""
      var err = String(editErr.text || "").split("\n").filter(function(l) { return /^Error:/.test(l) })
      if (code !== 0 || err.length > 0) root.fail(Model.shortError(err.length ? err[0] : editErr.text))
      else if (reconnect) root.runAction("reconnect", [root.upArgv(uuid)], uuid)
      root.refresh()
    }
  }

  Process {
    id: counterProc
    property var devices: []
    stdout: StdioCollector { id: counterOut }
    onExited: function(code) {
      if (code !== 0) { root.samples = {}; root.speeds = {}; return }
      var now = Date.now(), raw = Model.parseCounters(counterOut.text, devices), next = {}, sp = {}, hist = {}, at = {}
      for (var dev in raw) {
        next[dev] = { rx: raw[dev].rx, tx: raw[dev].tx, t: now }
        var prev = root.samples[dev], old = root.history[dev] || {}
        var r = Model.rate(prev, next[dev])
        if (r) sp[dev] = r
        hist[dev] = r ? { rx: Model.pushHistory(old.rx, r.rx, root.historyLength), tx: Model.pushHistory(old.tx, r.tx, root.historyLength) }
          : { rx: old.rx || [], tx: old.tx || [] }
        at[dev] = prev && next[dev].rx > prev.rx ? now : root.rxAt[dev]
      }
      root.samples = next
      root.speeds = sp
      root.history = hist
      root.rxAt = at
      root.now = now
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

  // KeyboardPanel, not PopupCard: an xdg-popup never gets keyboard focus, and pasting needs it.
  KeyboardPanel {
    id: popup
    focusTarget: keyCatcher
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    contentWidth: popup.fittedContentWidth(Style.space(360))
    contentHeight: popup.fittedContentHeight(column.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: root.focusOwner !== null || root.dropdownOpen
      onMoveRequested: function(dx, dy) { root.moveCursor(dx, dy) }
      onReturnRequested: root._viaReturn = true
      onActivateRequested: function(mods) { root.activateCursor(); root._viaReturn = false }
      onCloseRequested: root.escapeKey()
      onDeleteRequested: root.deleteAtCursor()
      onTabRequested: function(dir) { root.cycleTab(dir) }
      onTextKey: function(t, mods) { if (mods === Qt.NoModifier || mods === Qt.ShiftModifier) root.letterKey(t) }

    Flickable {
      id: flick
      anchors.fill: parent
      contentWidth: width
      contentHeight: column.implicitHeight
      clip: true
      boundsBehavior: Flickable.StopAtBounds
      interactive: contentHeight > height

      Column {
        id: column
        width: parent.width
        spacing: Style.space(12)

        PanelHero {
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
              iconText: "\u{F0415}"   // md-plus
              tooltipText: strings.t("add")
              foreground: root.pasteOpen ? Commons.Color.accent : root.fg
              fontFamily: Style.font.family
              fontSize: Style.font.iconLarge
              enabled: !root.actionBusy
              hasCursor: root.cursorOn("add")
              Component.onCompleted: root.reg("add", this)
              Component.onDestruction: root.unreg("add", this)
              onClicked: root.pasteOpen = !root.pasteOpen
            }
          }
        }

        PasteBox {
          visible: root.pasteOpen
          width: parent.width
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
    }
  }

  // ---- Components ----

  component PasteBox: Column {
    id: pb
    readonly property var conf: Model.parseConf(area.text)
    readonly property bool nameOk: Model.validDevice(nameField.text)
    spacing: Style.space(8)

    onVisibleChanged: {
      if (visible) { Qt.callLater(function() { nameField.forceActiveFocus() }); return }
      area.text = ""   // don't keep a private key around
      nameField.text = ""
    }

    Text {
      textFormat: Text.PlainText
      text: strings.t("add.title")
      color: root.fg
      font.family: Style.font.family
      font.pixelSize: Style.font.body
    }

    TextField {
      id: nameField
      width: parent.width
      foreground: root.fg
      placeholderText: strings.t("paste.name")
      maximumLength: 15
      hasCursor: root.cursorOn("paste.name")
      Component.onCompleted: root.reg("paste.name", this)
      Component.onDestruction: root.unreg("paste.name", this)
      onActiveFocusChanged: root.noteFocus(this, activeFocus)
      onAccepted: area.forceActiveFocus()
      Keys.onEscapePressed: root.releaseKeys("paste.name")
    }

    QQC.ScrollView {
      width: parent.width
      height: Style.space(130)
      QQC.TextArea {
        id: area
        placeholderText: strings.t("paste.placeholder")
        placeholderTextColor: root.dim
        color: root.fg
        selectionColor: Commons.Color.accent
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
        wrapMode: TextEdit.WrapAnywhere
        background: Rectangle {
          color: "transparent"
          radius: Style.cornerRadius
          border.width: 1
          border.color: area.activeFocus || root.cursorOn("paste.area") ? Commons.Color.accent : Qt.darker(root.fg, 2.2)
        }
        Component.onCompleted: root.reg("paste.area", this)
        Component.onDestruction: root.unreg("paste.area", this)
        onActiveFocusChanged: root.noteFocus(this, activeFocus)
        // Esc hands the keys back; Ctrl+Enter adds (plain Enter is a new line).
        Keys.onPressed: function(event) {
          if (event.key === Qt.Key_Escape) { root.releaseKeys("paste.area"); event.accepted = true }
          else if ((event.key === Qt.Key_Return || event.key === Qt.Key_Enter) && (event.modifiers & Qt.ControlModifier)) {
            if (pb.conf.ok && pb.nameOk) root.addPasted(nameField.text, area.text)
            event.accepted = true
          }
        }
      }
    }

    Text {
      width: parent.width
      visible: text !== ""
      textFormat: Text.PlainText
      wrapMode: Text.WrapAtWordBoundaryOrAnywhere
      color: pb.conf.ok && (pb.nameOk || nameField.text === "") ? root.dim : Commons.Color.urgent
      font.family: Style.font.family
      font.pixelSize: Style.font.caption
      text: pb.conf.error !== "" ? strings.t("paste.error." + pb.conf.error)
        : !pb.conf.ok ? ""
        : nameField.text !== "" && !pb.nameOk ? strings.t("paste.error.name")
        : strings.t("paste.preview").arg(pb.conf.addresses.join(", ") || "—").arg(pb.conf.endpoints.join(", ") || "—").arg(pb.conf.allowedIps.join(", ") || "—")
    }

    RowLayout {
      width: parent.width
      spacing: Style.space(6)
      Button {
        text: "\u{F02FA}  " + strings.t("import")   // md-import
        foreground: root.fg
        enabled: !root.actionBusy
        hasCursor: root.cursorOn("paste.import")
        Component.onCompleted: root.reg("paste.import", this)
        Component.onDestruction: root.unreg("paste.import", this)
        onClicked: root.pickFile()
      }
      Item { Layout.fillWidth: true }
      Button {
        text: strings.t("cancel")
        foreground: root.fg
        bordered: true
        hasCursor: root.cursorOn("paste.cancel")
        Component.onCompleted: root.reg("paste.cancel", this)
        Component.onDestruction: root.unreg("paste.cancel", this)
        onClicked: root.pasteOpen = false
      }
      Button {
        text: strings.t("paste.add")
        foreground: root.fg
        bordered: true
        enabled: pb.conf.ok && pb.nameOk && !root.actionBusy
        hasCursor: root.cursorOn("paste.add")
        Component.onCompleted: root.reg("paste.add", this)
        Component.onDestruction: root.unreg("paste.add", this)
        onClicked: root.addPasted(nameField.text, area.text)
      }
    }
  }

  component TunnelRow: Column {
    id: tr
    property var tunnel: ({})
    readonly property var info: root.details[tunnel.uuid]
    readonly property var clash: root.overlaps[tunnel.uuid] || []
    readonly property bool expanded: root.expandedUuid === tunnel.uuid
    readonly property var hist: root.history[tunnel.device] || ({ rx: [], tx: [] })
    readonly property var rule: root.rules[tunnel.uuid] || ({ mode: "none", networks: [] })
    readonly property string mode: root.connectMode(tunnel.uuid)
    readonly property bool routeAll: !!info && info.allowedIps.indexOf("0.0.0.0/0") >= 0
    // One peer, and its full route list was read: saving can't drop routes it never saw.
    readonly property bool routesEditable: !!info && info.peers === 1 && info.routesKnown
    readonly property string tab: root.tabOf(tunnel.uuid)
    readonly property string u: tunnel.uuid
    property string dnsModeEdit: ""   // the DNS choice while its domains aren't saved yet
    readonly property string dnsModeShown: dnsModeEdit !== "" ? dnsModeEdit : root.dnsMode(info)
    // Where the name starts, so details line up under it.
    readonly property real textInset: Style.space(10) + Style.font.icon + Style.space(10)
    spacing: Style.space(6)

    onExpandedChanged: dnsModeEdit = ""

    CursorSurface {
      width: parent.width
      implicitHeight: content.implicitHeight + Style.spacing.rowPaddingX
      foreground: root.fg
      hasCursor: root.hoverUuid === tr.tunnel.uuid || root.cursorOn("t:" + tr.u)
      current: tr.expanded
      Component.onCompleted: root.reg("t:" + tr.u, this)
      Component.onDestruction: root.unreg("t:" + tr.u, this)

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

        // Only on the open row, so closed rows stay calm.
        PanelActionButton {
          visible: tr.expanded && tr.tunnel.active
          Layout.alignment: Qt.AlignVCenter
          iconText: "\u{F0450}"   // md-refresh
          tooltipText: strings.t("reconnect")
          foreground: root.fg
          fontFamily: Style.font.family
          enabled: !root.actionBusy
          onClicked: root.runAction("reconnect", [root.upArgv(tr.tunnel.uuid)], tr.tunnel.uuid)
        }
        PanelActionButton {
          visible: tr.expanded
          Layout.alignment: Qt.AlignVCenter
          iconText: "\u{F01B4}"   // md-delete
          tooltipText: strings.t("delete")
          foreground: root.fg
          hoverColor: Commons.Color.urgent
          fontFamily: Style.font.family
          enabled: !root.actionBusy
          onClicked: root.confirmDeleteUuid = tr.tunnel.uuid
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

    Column {
      visible: tr.expanded && !!tr.info
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(8)
      spacing: Style.space(10)

      RowLayout {
        visible: root.confirmDeleteUuid === tr.tunnel.uuid
        width: parent.width
        spacing: Style.space(6)
        Text {
          Layout.fillWidth: true
          textFormat: Text.PlainText
          text: strings.t("delete.confirm").arg(tr.tunnel.name)
          elide: Text.ElideRight
          color: Commons.Color.urgent
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
        }
        Button {
          text: strings.t("cancel")
          foreground: root.fg
          bordered: true
          fontSize: Style.font.caption
          hasCursor: root.cursorOn("del.cancel:" + tr.u)
          Component.onCompleted: root.reg("del.cancel:" + tr.u, this)
          Component.onDestruction: root.unreg("del.cancel:" + tr.u, this)
          onClicked: { root.confirmDeleteUuid = ""; if (root.cursorActive) root.setCursor("t:" + tr.u) }
        }
        Button {
          text: strings.t("delete")
          foreground: Commons.Color.urgent
          bordered: true
          fontSize: Style.font.caption
          enabled: !root.actionBusy
          hasCursor: root.cursorOn("del.yes:" + tr.u)
          Component.onCompleted: root.reg("del.yes:" + tr.u, this)
          Component.onDestruction: root.unreg("del.yes:" + tr.u, this)
          onClicked: root.runAction("delete", [["nmcli", "connection", "delete", "uuid", tr.tunnel.uuid]], tr.tunnel.uuid)
        }
      }

      ButtonGroup {
        anchors.horizontalCenter: parent.horizontalCenter
        options: [
          { value: "overview", label: strings.t("tab.overview") },
          { value: "auto", label: strings.t("tab.auto") },
          { value: "dns", label: strings.t("tab.dns") },
          { value: "routes", label: strings.t("tab.routes") }
        ]
        value: tr.tab
        foreground: root.fg
        cursorIndex: root.cursorActive && root.uuidOf(root.cursorKey) === tr.u && root.kindOf(root.cursorKey).indexOf("tab.") === 0
          ? root.tabNames.indexOf(root.kindOf(root.cursorKey).slice(4)) : -1
        onChanged: function(v) { root.setTab(tr.u, v) }
        Component.onCompleted: { for (var i = 0; i < root.tabNames.length; i++) root.reg("tab." + root.tabNames[i] + ":" + tr.u, this) }
        Component.onDestruction: { for (var i = 0; i < root.tabNames.length; i++) root.unreg("tab." + root.tabNames[i] + ":" + tr.u, this) }
      }

      // Overview: graph, counters, where it goes.
      Column {
        visible: tr.tab === "overview"
        width: parent.width
        spacing: Style.space(10)

        TrafficBars {
          visible: tr.tunnel.active
          width: parent.width
          rx: tr.hist.rx
          tx: tr.hist.tx
          color: Commons.Color.accent
        }
        GridLayout {
          visible: tr.tunnel.active
          width: parent.width
          columns: 4
          columnSpacing: Style.space(10)
          rowSpacing: Style.space(4)
          Caption { text: strings.t("details.received") }
          Value { value: root.samples[tr.tunnel.device] ? root.bytes(root.samples[tr.tunnel.device].rx) : "" }
          Caption { text: strings.t("details.sent") }
          Value { value: root.samples[tr.tunnel.device] ? root.bytes(root.samples[tr.tunnel.device].tx) : "" }
          Caption { text: strings.t("details.uptime") }
          Value { value: root.durationText(root.upSince[tr.tunnel.uuid]) }
          Caption { text: strings.t("details.lastReceived") }
          Value { value: root.agoText(root.rxAt[tr.tunnel.device]) }
        }
        GridLayout {
          width: parent.width
          columns: 2
          columnSpacing: Style.space(14)
          rowSpacing: Style.space(4)
          Caption { text: strings.t("details.address") }
          Value { value: tr.info ? tr.info.addresses.join(", ") : "" }
          Caption { text: strings.t("details.endpoint") }
          Value { value: tr.info ? tr.info.endpoints.join(", ") : "" }
          Caption { visible: !!tr.info && tr.info.mtu > 0; text: strings.t("details.mtu") }
          Value { visible: !!tr.info && tr.info.mtu > 0; value: tr.info ? String(tr.info.mtu) : "" }
        }
      }

      // Auto: Off / Always / Away from…
      Column {
        visible: tr.tab === "auto"
        width: parent.width
        spacing: Style.space(8)

        RowLayout {
          width: parent.width
          spacing: Style.space(10)
          Caption { text: strings.t("connect.label") }
          Dropdown {
            Layout.fillWidth: true
            showLabel: false
            options: [
              { value: "off", label: strings.t("connect.off") },
              { value: "always", label: strings.t("connect.always") },
              { value: "away", label: strings.t("connect.away") }
            ]
            value: tr.mode
            foreground: root.fg
            fontFamily: Style.font.family
            enabled: !root.actionBusy
            hasCursor: root.cursorOn("auto.mode:" + tr.u)
            Component.onCompleted: root.reg("auto.mode:" + tr.u, this)
            Component.onDestruction: root.unreg("auto.mode:" + tr.u, this)
            onPopupOpenChanged: root.noteDropdown("auto.mode:" + tr.u, popupOpen)
            onChanged: function(v) { if (v !== tr.mode) root.setConnectMode(tr.tunnel, v) }
          }
        }
        Flow {
          visible: tr.mode === "away" && tr.rule.networks.length > 0
          width: parent.width
          spacing: Style.space(6)
          Repeater {
            model: tr.rule.networks
            Button {
              required property string modelData
              text: modelData + "  \u{F0156}"   // md-close
              tooltipText: strings.t("connect.remove").arg(modelData)
              foreground: root.fg
              bordered: true
              fontSize: Style.font.caption
              hasCursor: root.cursorOn("chip:" + tr.u + ":" + modelData)
              Component.onCompleted: root.reg("chip:" + tr.u + ":" + modelData, this)
              Component.onDestruction: root.unreg("chip:" + tr.u + ":" + modelData, this)
              onClicked: root.removeNetwork(tr.tunnel.uuid, modelData)
            }
          }
        }
        SearchableDropdown {
          visible: tr.mode === "away"
          width: parent.width
          showLabel: false
          triggerLabel: strings.t("connect.add")
          placeholderText: strings.t("connect.search")
          emptyText: strings.t("connect.none")
          foreground: root.fg
          fontFamily: Style.font.family
          options: root.savedNetworks.filter(function(n) { return tr.rule.networks.indexOf(n.name) < 0 }).map(function(n) {
            return { value: n.name, label: n.name, description: n.active ? strings.t("connect.current") : "" }
          })
          hasCursor: root.cursorOn("auto.add:" + tr.u)
          Component.onCompleted: root.reg("auto.add:" + tr.u, this)
          Component.onDestruction: root.unreg("auto.add:" + tr.u, this)
          onPopupOpenChanged: root.noteDropdown("auto.add:" + tr.u, popupOpen)
          onChanged: function(v) { root.addNetwork(tr.tunnel.uuid, v); value = "" }
        }
        Hint { text: strings.t("connect.hint." + tr.mode) }
      }

      // DNS
      GridLayout {
        visible: tr.tab === "dns"
        width: parent.width
        columns: 2
        columnSpacing: Style.space(10)
        rowSpacing: Style.space(8)

        Caption { text: strings.t("dns.label.servers") }
        InputField {
          id: dnsField
          navKey: "dns.servers:" + tr.u
          Layout.fillWidth: true
          placeholderText: strings.t("dns.servers")
          source: tr.info ? tr.info.dns.join(", ") : ""
          onAccepted: root.saveDns(tr.tunnel, text, tr.dnsModeShown, domainsField.text)
        }
        Caption { text: strings.t("dns.label.useFor") }
        Dropdown {
          Layout.fillWidth: true
          showLabel: false
          options: [
            { value: "all", label: strings.t("dns.useFor.all") },
            { value: "only", label: strings.t("dns.useFor.only") }
          ]
          value: tr.dnsModeShown
          foreground: root.fg
          fontFamily: Style.font.family
          enabled: !root.actionBusy
          hasCursor: root.cursorOn("dns.usefor:" + tr.u)
          Component.onCompleted: root.reg("dns.usefor:" + tr.u, this)
          Component.onDestruction: root.unreg("dns.usefor:" + tr.u, this)
          onPopupOpenChanged: root.noteDropdown("dns.usefor:" + tr.u, popupOpen)
          onChanged: function(v) {
            if (v === "all") { tr.dnsModeEdit = ""; root.saveDns(tr.tunnel, dnsField.text, "all", "") }
            else { tr.dnsModeEdit = "only"; Qt.callLater(function() { domainsField.forceActiveFocus() }) }
          }
        }
        Caption { visible: tr.dnsModeShown === "only"; text: strings.t("dns.label.domains") }
        InputField {
          id: domainsField
          navKey: "dns.domains:" + tr.u
          visible: tr.dnsModeShown === "only"
          Layout.fillWidth: true
          placeholderText: strings.t("dns.domains")
          source: tr.info ? tr.info.dnsSearch.filter(function(s) { return s !== "~" }).map(function(s) { return s.replace(/^~/, "") }).join(", ") : ""
          onAccepted: root.saveDns(tr.tunnel, dnsField.text, "only", text)
        }
      }

      // Routes
      Column {
        visible: tr.tab === "routes"
        width: parent.width
        spacing: Style.space(8)

        Hint { visible: !!tr.info && !tr.routesEditable; text: strings.t(tr.info && tr.info.peers !== 1 ? "routes.multiPeer" : "routes.tooMany") }
        RowLayout {
          width: parent.width
          enabled: tr.routesEditable
          Text {
            Layout.fillWidth: true
            textFormat: Text.PlainText
            text: strings.t("routes.all")
            color: root.fg
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }
          ToggleSwitch {
            checked: tr.routeAll
            busy: root.actionBusy
            foreground: root.fg
            hasCursor: root.cursorOn("routes.all:" + tr.u)
            Component.onCompleted: root.reg("routes.all:" + tr.u, this)
            Component.onDestruction: root.unreg("routes.all:" + tr.u, this)
            onToggled: root.saveRoutes(tr.tunnel, !tr.routeAll, routesField.text)
          }
        }
        Caption { text: strings.t("routes.label") }
        InputField {
          id: routesField
          navKey: "routes.field:" + tr.u
          enabled: tr.routesEditable && !root.actionBusy
          placeholderText: strings.t("routes.extra")
          source: tr.info ? tr.info.allowedIps.filter(function(r) { return r !== "0.0.0.0/0" && r !== "::/0" }).join(", ") : ""
          onAccepted: root.saveRoutes(tr.tunnel, tr.routeAll, text)
        }
      }

      Hint { visible: tr.tab === "dns" || tr.tab === "routes"; text: strings.t("saveHint") }
    }
  }

  // A text field that shows the saved value until you start editing it. Saved on Enter.
  component InputField: TextField {
    id: inf
    property string source: ""
    property string navKey: ""
    hasCursor: root.cursorOn(navKey)
    Component.onCompleted: root.reg(navKey, this)
    Component.onDestruction: root.unreg(navKey, this)
    onActiveFocusChanged: root.noteFocus(this, activeFocus)
    Keys.onReturnPressed: { inf.accepted(); root.releaseKeys(navKey) }
    Keys.onEnterPressed: { inf.accepted(); root.releaseKeys(navKey) }
    Keys.onEscapePressed: root.releaseKeys(navKey)   // the saved value comes back
    width: parent ? parent.width : 0
    foreground: root.fg
    font.pixelSize: Style.font.caption
    enabled: !root.actionBusy
    Binding on text { value: inf.source; when: !inf.activeFocus; restoreMode: Binding.RestoreNone }
  }

  component Hint: Text {
    width: parent ? parent.width : 0
    textFormat: Text.PlainText
    wrapMode: Text.Wrap
    color: root.dim
    font.family: Style.font.family
    font.pixelSize: Style.font.caption
  }

  component Caption: Text {
    textFormat: Text.PlainText
    color: root.dim
    font.family: Style.font.family
    font.pixelSize: Style.font.caption
  }

  component Value: Text {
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
