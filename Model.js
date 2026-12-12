// Pure logic for the WireGuard widget: no QML, so tests/model.test.mjs can run it in node.

var MAX_TUNNELS = 50
var MAX_NAME = 64
var UUID_RE = /^[0-9a-fA-F-]{36}$/
// Linux interface names: at most 15 chars, no "/" (they become a /sys path).
var DEVICE_RE = /^[A-Za-z0-9_.-]{1,15}$/

// One `nmcli -t` line into fields. ":" separates fields; "\:" and "\\" are escaped literals.
function splitTerse(line) {
  var fields = [], cur = ""
  for (var i = 0; i < line.length; i++) {
    var c = line[i]
    if (c === "\\" && i + 1 < line.length) { cur += line[++i]; continue }
    if (c === ":") { fields.push(cur); cur = ""; continue }
    cur += c
  }
  fields.push(cur)
  return fields
}

function validDevice(dev) {
  return typeof dev === "string" && DEVICE_RE.test(dev) && dev !== "." && dev !== ".."
}

// Output of `nmcli -t -f NAME,UUID,TYPE,DEVICE,ACTIVE connection show` → WireGuard tunnels only.
function parseConnections(text) {
  var out = []
  var lines = String(text || "").split("\n")
  for (var i = 0; i < lines.length && out.length < MAX_TUNNELS; i++) {
    if (lines[i] === "") continue
    var f = splitTerse(lines[i])
    if (f.length !== 5 || f[2] !== "wireguard" || !UUID_RE.test(f[1])) continue
    out.push({
      name: f[0].slice(0, MAX_NAME),
      uuid: f[1],
      device: validDevice(f[3]) ? f[3] : "",
      active: f[4] === "yes"
    })
  }
  return out
}

// The tunnel right-click toggles: the one named in settings, else the first.
function pickPrimary(tunnels, name) {
  if (!tunnels || tunnels.length === 0) return null
  for (var i = 0; i < tunnels.length; i++) if (name && tunnels[i].name === name) return tunnels[i]
  return tunnels[0]
}

// `cat rx tx rx tx ...` output for `devices` → { dev: { rx, tx } }.
function parseCounters(text, devices) {
  var nums = String(text || "").split("\n").filter(function(s) { return s !== "" }).map(Number)
  var out = {}
  for (var i = 0; i < devices.length; i++) {
    var rx = nums[i * 2], tx = nums[i * 2 + 1]
    if (isFinite(rx) && isFinite(tx)) out[devices[i]] = { rx: rx, tx: tx }
  }
  return out
}

// Bytes → { value, unit, decimals } for the caller to format in the user's language.
function formatBytes(n) {
  var units = ["B", "KiB", "MiB", "GiB", "TiB"]
  var v = Math.max(0, Number(n) || 0), u = 0
  while (v >= 1024 && u < units.length - 1) { v /= 1024; u++ }
  return { value: v, unit: units[u], decimals: u === 0 || v >= 100 ? 0 : 1 }
}

var MAX_LIST = 64

function splitList(s) {
  return String(s || "").split(/[,;\s]+/).filter(Boolean).slice(0, MAX_LIST)
}

// `nmcli -t -f connection.uuid,connection.autoconnect,ipv4.addresses,wireguard.peers connection show uuid A uuid B`
// → { uuid: { autoconnect, addresses[], allowedIps[], endpoints[] } }. A block starts at each connection.uuid line.
function parseDetails(text) {
  var out = {}, cur = null
  var lines = String(text || "").split("\n")
  for (var i = 0; i < lines.length; i++) {
    var at = lines[i].indexOf(":")
    if (at < 0) continue
    var key = lines[i].slice(0, at), value = lines[i].slice(at + 1).replace(/\\(.)/g, "$1")
    if (key === "connection.uuid") {
      cur = UUID_RE.test(value) ? (out[value] = { autoconnect: false, addresses: [], allowedIps: [], endpoints: [] }) : null
    } else if (!cur) {
      continue
    } else if (key === "connection.autoconnect") {
      cur.autoconnect = value === "yes"
    } else if (key === "ipv4.addresses") {
      cur.addresses = splitList(value)
    } else if (key === "wireguard.peers") {
      var m, re = /(allowed-ips|endpoint)=([^\s,]+)/g
      while ((m = re.exec(value)) !== null) {
        if (m[1] === "endpoint") cur.endpoints.push(m[2].slice(0, 255))
        else cur.allowedIps = cur.allowedIps.concat(splitList(m[2]))
      }
      cur.allowedIps = cur.allowedIps.slice(0, MAX_LIST)
      cur.endpoints = cur.endpoints.slice(0, MAX_LIST)
    }
  }
  return out
}

// "a.b.c.d/n" (or a bare address = /32) → { net, len } with net masked, or null. IPv4 only.
function parseCidr(s) {
  var m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?:\/(\d{1,2}))?$/.exec(String(s || ""))
  if (!m) return null
  var len = m[5] === undefined ? 32 : Number(m[5]), ip = 0
  if (len > 32) return null
  for (var i = 1; i <= 4; i++) {
    var o = Number(m[i])
    if (o > 255) return null
    ip = ip * 256 + o
  }
  return { net: (ip & maskOf(len)) >>> 0, len: len }
}

function maskOf(len) { return len === 0 ? 0 : (0xFFFFFFFF << (32 - len)) >>> 0 }

function cidrInside(inner, outer) {
  return inner.len >= outer.len && ((inner.net & maskOf(outer.len)) >>> 0) === outer.net
}

// `ip -j -4 route show scope link proto kernel` → [{ subnet, dev }], minus the tunnels' own devices.
function parseLocalSubnets(json, skipDevices) {
  var routes
  try { routes = JSON.parse(String(json || "[]")) } catch (e) { return [] }
  if (!Array.isArray(routes)) return []
  var out = []
  for (var i = 0; i < routes.length && out.length < MAX_LIST; i++) {
    var r = routes[i] || {}
    if (!validDevice(r.dev) || (skipDevices || []).indexOf(r.dev) >= 0 || !parseCidr(r.dst)) continue
    out.push({ subnet: String(r.dst), dev: r.dev })
  }
  return out
}

// Tunnel routes that are inside (or equal to) a network you're on: being as or more specific,
// they win over the local route and pull that traffic into the tunnel. Wider ones (0.0.0.0/0) lose to it.
function findOverlaps(allowedIps, localSubnets) {
  var out = []
  for (var i = 0; i < (allowedIps || []).length; i++) {
    var a = parseCidr(allowedIps[i])
    if (!a) continue
    for (var j = 0; j < (localSubnets || []).length; j++) {
      var l = parseCidr(localSubnets[j].subnet)
      if (l && cidrInside(a, l)) out.push({ prefix: allowedIps[i], subnet: localSubnets[j].subnet, dev: localSubnets[j].dev })
    }
  }
  return out
}

// Two { rx, tx, t(ms) } samples → bytes per second, or null (first sample, clock or counter went back).
function rate(prev, cur) {
  if (!prev || !cur || cur.t <= prev.t || cur.rx < prev.rx || cur.tx < prev.tx) return null
  var dt = (cur.t - prev.t) / 1000
  return { rx: (cur.rx - prev.rx) / dt, tx: (cur.tx - prev.tx) / dt }
}

// For notification bodies, which render markup. Not for PlainText sinks (they would show the entities).
function escapeMarkup(s) {
  return String(s || "").replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;").replace(/'/g, "&#39;")
}

// nmcli's error text, trimmed to one short line for the card.
function shortError(text) {
  var lines = String(text || "").split("\n").map(function(s) { return s.trim() }).filter(Boolean)
  var line = lines.length ? lines[lines.length - 1] : ""
  return line.replace(/^Error:\s*/, "").slice(0, 200)
}
