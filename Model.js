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

// nmcli's error text, trimmed to one short line for the card.
function shortError(text) {
  var lines = String(text || "").split("\n").map(function(s) { return s.trim() }).filter(Boolean)
  var line = lines.length ? lines[lines.length - 1] : ""
  return line.replace(/^Error:\s*/, "").slice(0, 200)
}
