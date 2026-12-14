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
// Routes kept for the overlap check. Past this the check can't be complete, so it reads as "unknown".
var MAX_ROUTES = 1024
// A peer's public key at the start of each peer in a wireguard.peers value.
var PEER_KEY_RE = /(?:^|,\s*)[A-Za-z0-9+\/]{43}=/g

function splitList(s) {
  return String(s || "").split(/[,;\s]+/).filter(Boolean).slice(0, MAX_LIST)
}

// `nmcli -t -f connection.uuid,connection.autoconnect,ipv4.addresses,ipv4.dns,ipv4.dns-search,wireguard.mtu,wireguard.peers
//  connection show uuid A uuid B` → { uuid: { autoconnect, addresses[], allowedIps[], endpoints[], dns[], dnsSearch[], mtu, peers,
//  routesKnown } }. A block starts at each connection.uuid line. routesKnown: a peers line was read and allowedIps
//  is complete, so the overlap check can trust it.
function parseDetails(text) {
  var out = {}, cur = null
  var lines = String(text || "").split("\n")
  for (var i = 0; i < lines.length; i++) {
    var at = lines[i].indexOf(":")
    if (at < 0) continue
    var key = lines[i].slice(0, at), value = lines[i].slice(at + 1).replace(/\\(.)/g, "$1")
    if (key === "connection.uuid") {
      cur = UUID_RE.test(value) ? (out[value] = { autoconnect: false, addresses: [], allowedIps: [], endpoints: [], dns: [], dnsSearch: [], mtu: 0, peers: 0, routesKnown: false }) : null
    } else if (!cur) {
      continue
    } else if (key === "connection.autoconnect") {
      cur.autoconnect = value === "yes"
    } else if (key === "ipv4.addresses") {
      cur.addresses = splitList(value)
    } else if (key === "ipv4.dns") {
      cur.dns = splitList(value)
    } else if (key === "ipv4.dns-search") {
      cur.dnsSearch = splitList(value)
    } else if (key === "wireguard.mtu") {
      cur.mtu = Number(value) || 0
    } else if (key === "wireguard.peers") {
      cur.peers = (value.match(PEER_KEY_RE) || []).length
      var m, re = /(allowed-ips|endpoint)=([^\s,]+)/g
      while ((m = re.exec(value)) !== null) {
        if (m[1] === "endpoint") cur.endpoints.push(m[2].slice(0, 255))
        else cur.allowedIps = cur.allowedIps.concat(m[2].split(/[;\s]+/).filter(Boolean))
      }
      cur.routesKnown = cur.allowedIps.length <= MAX_ROUTES
      cur.allowedIps = cur.allowedIps.slice(0, MAX_ROUTES)
      cur.endpoints = cur.endpoints.slice(0, MAX_LIST)
    }
  }
  return out
}

// "a.b.c.d/n" or "x:y::z/n" (a bare address = /32 or /128) → { net, len } with net masked, or null.
// IPv4 net is a number, IPv6 net is 8 16-bit groups. No zone ids or embedded IPv4.
function parseCidr(s) {
  s = String(s || "")
  if (s.indexOf(":") >= 0) return parseCidr6(s)
  var m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?:\/(\d{1,2}))?$/.exec(s)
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

function parseCidr6(s) {
  var m = /^([0-9A-Fa-f:]{2,39})(?:\/(\d{1,3}))?$/.exec(s)
  if (!m) return null
  var len = m[2] === undefined ? 128 : Number(m[2]), halves = m[1].split("::")
  if (len > 128 || halves.length > 2) return null
  var head = halves[0] ? halves[0].split(":") : [], tail = halves.length === 2 && halves[1] ? halves[1].split(":") : []
  var gap = 8 - head.length - tail.length
  if (halves.length === 2 ? gap < 1 : gap !== 0) return null
  for (var i = 0; i < gap; i++) head.push("0")
  var groups = head.concat(tail), net = []
  for (i = 0; i < 8; i++) {
    if (!/^[0-9A-Fa-f]{1,4}$/.test(groups[i])) return null
    net.push(parseInt(groups[i], 16))
  }
  return { net: mask6(net, len), len: len }
}

function mask6(net, len) {
  return net.map(function(g, i) { return g & (0xFFFF << (16 - Math.min(16, Math.max(0, len - 16 * i)))) & 0xFFFF })
}

// false across families.
function cidrInside(inner, outer) {
  if (typeof inner.net !== typeof outer.net || inner.len < outer.len) return false
  if (typeof inner.net === "number") return ((inner.net & maskOf(outer.len)) >>> 0) === outer.net
  return mask6(inner.net, outer.len).join() === outer.net.join()
}

// `ip -j route` output, or an array of several (one per family) → on-link [{ subnet, dev }], minus the
// tunnels' own devices. Routes via a gateway or of a special type (unreachable, …) aren't networks you're on.
// null when the output isn't a JSON array (no routes prints "[]") or has too many to check: unknown, not "no networks".
function parseLocalSubnets(json, skipDevices) {
  var routes
  try { routes = JSON.parse(String(json || "")) } catch (e) { return null }
  if (!Array.isArray(routes)) return null
  routes = Array.prototype.concat.apply([], routes)
  var out = []
  if (routes.length > MAX_ROUTES) return null
  for (var i = 0; i < routes.length; i++) {
    var r = routes[i] || {}
    if (r.gateway || r.type || !validDevice(r.dev) || (skipDevices || []).indexOf(r.dev) >= 0 || !parseCidr(r.dst)) continue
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

// Active Wi-Fi / ethernet profile names from the same `connection show` output: "where am I".
function parseActiveNetworks(text) {
  var out = []
  var lines = String(text || "").split("\n")
  for (var i = 0; i < lines.length && out.length < MAX_LIST; i++) {
    var f = splitTerse(lines[i])
    if (f.length !== 5 || f[4] !== "yes" || (f[2] !== "802-11-wireless" && f[2] !== "802-3-ethernet")) continue
    out.push(f[0].slice(0, MAX_NAME))
  }
  return out
}

// Every saved Wi-Fi / ethernet profile, for the "away from" picker: [{ name, active }], current first, then A-Z.
function parseSavedNetworks(text) {
  var byName = {}
  var lines = String(text || "").split("\n")
  for (var i = 0; i < lines.length; i++) {
    var f = splitTerse(lines[i])
    if (f.length !== 5 || (f[2] !== "802-11-wireless" && f[2] !== "802-3-ethernet") || f[0] === "") continue
    var name = f[0].slice(0, MAX_NAME)
    byName[name] = byName[name] || f[4] === "yes"
  }
  return Object.keys(byName).map(function(n) { return { name: n, active: byName[n] } }).sort(function(a, b) {
    return a.active !== b.active ? (a.active ? -1 : 1) : a.name.localeCompare(b.name)
  }).slice(0, 200)
}

// What a tunnel's "away from" rule wants now: "up", "down" or null (leave it).
// rule = { mode: "away", networks: [names] }. Never brings up a tunnel that would overlap the local network;
// overlapping must be exactly false to go up (undefined = not checked yet, so wait).
function onDemandAction(rule, networks, active, overlapping) {
  if (!rule || rule.mode !== "away" || !networks || networks.length === 0) return null
  var home = networks.some(function(n) { return (rule.networks || []).indexOf(n) >= 0 })
  if (home) return active ? "down" : null
  return !active && overlapping === false ? "up" : null
}

// Rules file content → { uuid: { mode, networks[] } }, dropping anything malformed.
function parseRules(text) {
  var raw
  try { raw = JSON.parse(String(text || "{}")) } catch (e) { return {} }
  var out = {}
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return out
  for (var uuid in raw) {
    var r = raw[uuid]
    if (!UUID_RE.test(uuid) || !r || (r.mode !== "away" && r.mode !== "none")) continue
    var nets = Array.isArray(r.networks) ? r.networks.filter(function(n) { return typeof n === "string" && n !== "" }) : []
    out[uuid] = { mode: r.mode, networks: nets.map(function(n) { return n.slice(0, MAX_NAME) }).slice(0, MAX_LIST) }
  }
  return out
}

var MAX_CONF = 16384

// A pasted wg-quick .conf → a preview. Keys are never returned, only whether they're there.
function parseConf(text) {
  var out = { ok: false, error: "", addresses: [], dns: [], endpoints: [], allowedIps: [], peers: 0 }
  var s = String(text || "")
  if (s.trim() === "") return out
  if (s.length > MAX_CONF) { out.error = "too-long"; return out }
  var section = "", hasPrivate = false, peerKeys = 0
  var lines = s.split(/\r?\n/)
  for (var i = 0; i < lines.length; i++) {
    var line = lines[i].replace(/#.*/, "").trim()
    if (line === "") continue
    var sec = /^\[(\w+)\]$/.exec(line)
    if (sec) {
      section = sec[1].toLowerCase()
      if (section === "peer") out.peers++
      continue
    }
    var at = line.indexOf("=")
    if (at < 0) continue
    var key = line.slice(0, at).trim().toLowerCase(), value = line.slice(at + 1).trim()
    if (section === "interface") {
      if (key === "privatekey") hasPrivate = value !== ""
      else if (key === "address") out.addresses = out.addresses.concat(splitList(value))
      else if (key === "dns") out.dns = out.dns.concat(splitList(value))
    } else if (section === "peer") {
      if (key === "publickey" && value !== "") peerKeys++
      else if (key === "endpoint") out.endpoints.push(value.slice(0, 255))
      else if (key === "allowedips") out.allowedIps = out.allowedIps.concat(splitList(value))
    }
  }
  out.addresses = out.addresses.slice(0, MAX_LIST)
  out.dns = out.dns.slice(0, MAX_LIST)
  out.allowedIps = out.allowedIps.slice(0, MAX_LIST)
  out.endpoints = out.endpoints.slice(0, MAX_LIST)
  if (!hasPrivate) out.error = "no-private-key"
  else if (out.peers === 0 || peerKeys < out.peers) out.error = "no-peer"
  else out.ok = true
  return out
}

function validIpv4(s) { return /^\d{1,3}(\.\d{1,3}){3}$/.test(String(s)) && parseCidr(s) !== null }
function validDomain(s) {
  s = String(s)
  return s.length <= 253 && s.split(".").every(function(l) { return l.length <= 63 && /^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$/.test(l) })
}
// Both families checked properly; anything IPv6-shaped also passes, so an existing odd v6 route survives an edit.
function validRoute(s) {
  s = String(s)
  return parseCidr(s) !== null && s.indexOf("/") > 0 || /^[0-9A-Fa-f:]+:[0-9A-Fa-f:]*\/\d{1,3}$/.test(s)
}

// "a, b c" → list if every item passes `check`, else null.
// null when any item fails check, or when there are more than anything here should hold (never silently cut).
function parseInputList(text, check) {
  var items = String(text || "").split(/[,;\s]+/).filter(Boolean)
  if (items.length > MAX_ROUTES) return null
  for (var i = 0; i < items.length; i++) if (!check(items[i])) return null
  return items
}

// One peer from `nmcli -s -g wireguard.peers` (":" escaped as "\:") → the line to `set` with allowed-ips replaced.
// Everything else (endpoint, keepalive, preshared key) is kept as-is. null when there isn't exactly one peer.
function setAllowedIps(peersLine, routes) {
  var line = String(peersLine || "").trim().replace(/\\(.)/g, "$1")
  if ((line.match(PEER_KEY_RE) || []).length !== 1 || line.indexOf(",") >= 0) return null
  var parts = line.split(/\s+/).filter(function(p) { return p.indexOf("allowed-ips=") !== 0 })
  if (routes.length > 0) parts.splice(1, 0, "allowed-ips=" + routes.join(";"))
  return parts.join(" ")
}

// Last `n` values with `v` appended, padded with zeros on the left.
function pushHistory(list, v, n) {
  var out = (list || []).concat([v]).slice(-n)
  while (out.length < n) out.unshift(0)
  return out
}

// Milliseconds → { h, m, s } for the caller to format.
function splitDuration(ms) {
  var t = Math.max(0, Math.floor((Number(ms) || 0) / 1000))
  return { h: Math.floor(t / 3600), m: Math.floor(t / 60) % 60, s: t % 60 }
}
