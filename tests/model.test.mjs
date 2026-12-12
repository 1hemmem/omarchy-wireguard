// Run: node tests/model.test.mjs
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"

// Same realm as the asserts, so deepEqual compares arrays by value.
const src = readFileSync(new URL("../Model.js", import.meta.url), "utf8")
const M = new Function(src + "\nreturn { splitTerse, validDevice, parseConnections, pickPrimary, parseCounters, formatBytes, shortError, " +
  "parseDetails, parseCidr, cidrInside, parseLocalSubnets, findOverlaps, rate, escapeMarkup }")()

const U1 = "0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e"
const U2 = "11111111-2222-3333-4444-555555555555"

// escapes
assert.deepEqual(M.splitTerse("a\\:b:c\\\\d:e"), ["a:b", "c\\d", "e"])

// parsing: keeps WireGuard only, handles ":" in names, inactive rows, bad devices
const out = M.parseConnections([
  `HomeWifi 1:${U2}:802-11-wireless:wlp1s0:yes`,
  `wg-home:${U1}:wireguard:wg-home:yes`,
  `work\\: vpn:${U2}:wireguard::no`,
  `evil:${U2}:wireguard:../../etc:yes`,
  `bad-uuid:nope:wireguard::no`,
  ``,
].join("\n"))
assert.deepEqual(out, [
  { name: "wg-home", uuid: U1, device: "wg-home", active: true },
  { name: "work: vpn", uuid: U2, device: "", active: false },
  { name: "evil", uuid: U2, device: "", active: true },
])
assert.deepEqual(M.parseConnections(""), [])

// markup-shaped names pass through unchanged (the QML shows them as PlainText)
assert.equal(M.parseConnections(`<img src=x>:${U1}:wireguard::no`)[0].name, "<img src=x>")

// caps
const many = Array.from({ length: 80 }, (_, i) => `t${i}:${U1}:wireguard::no`).join("\n")
assert.equal(M.parseConnections(many).length, 50)
assert.equal(M.parseConnections(`${"x".repeat(500)}:${U1}:wireguard::no`)[0].name.length, 64)

// device names
assert.ok(M.validDevice("wg-home"))
for (const d of ["", "..", "a/b", "x".repeat(16), null]) assert.ok(!M.validDevice(d), String(d))

// primary
const ts = [{ name: "a" }, { name: "b" }]
assert.equal(M.pickPrimary(ts, "b").name, "b")
assert.equal(M.pickPrimary(ts, "").name, "a")
assert.equal(M.pickPrimary(ts, "missing").name, "a")
assert.equal(M.pickPrimary([], "a"), null)

// counters
assert.deepEqual(M.parseCounters("10\n20\n30\n40\n", ["a", "b"]), { a: { rx: 10, tx: 20 }, b: { rx: 30, tx: 40 } })
assert.deepEqual(M.parseCounters("10\n", ["a"]), {})

// bytes
assert.deepEqual(M.formatBytes(512), { value: 512, unit: "B", decimals: 0 })
assert.deepEqual(M.formatBytes(1536), { value: 1.5, unit: "KiB", decimals: 1 })
assert.equal(M.formatBytes(200 * 1024 * 1024).decimals, 0)
assert.equal(M.formatBytes(-5).value, 0)

// errors
assert.equal(M.shortError("Warning: x\nError: Connection activation failed.\n"), "Connection activation failed.")
assert.equal(M.shortError(""), "")

// details: two tunnels, multi-peer, endpoint with ":", escaped ":", missing peers, junk uuid block
const det = M.parseDetails([
  `connection.uuid:${U1}`,
  `connection.autoconnect:no`,
  `ipv4.addresses:10.9.0.2/32`,
  `wireguard.peers:KEY1= allowed-ips=10.9.0.0/24;192.168.1.0/24 endpoint=vpn.example.net:51820 persistent-keepalive=25, KEY2= allowed-ips=10.8.0.0/24 endpoint=[2001:db8::1]\\:51820`,
  ``,
  `connection.uuid:${U2}`,
  `connection.autoconnect:yes`,
  `ipv4.addresses:10.1.0.2/32, 10.1.0.3/32`,
  `wireguard.peers:`,
  `connection.uuid:not-a-uuid`,
  `connection.autoconnect:yes`,
].join("\n"))
assert.deepEqual(det[U1], {
  autoconnect: false, addresses: ["10.9.0.2/32"],
  allowedIps: ["10.9.0.0/24", "192.168.1.0/24", "10.8.0.0/24"],
  endpoints: ["vpn.example.net:51820", "[2001:db8::1]:51820"],
})
assert.deepEqual(det[U2], { autoconnect: true, addresses: ["10.1.0.2/32", "10.1.0.3/32"], allowedIps: [], endpoints: [] })
assert.equal(Object.keys(det).length, 2)

// cidr
assert.deepEqual(M.parseCidr("192.168.1.77/24"), { net: 0xC0A80100, len: 24 })
assert.deepEqual(M.parseCidr("10.0.0.1"), { net: 0x0A000001, len: 32 })
for (const bad of ["256.1.1.1/24", "1.2.3.4/33", "fd00::/8", "", "1.2.3/24"]) assert.equal(M.parseCidr(bad), null, bad)

// overlaps: only tunnel routes as or more specific than a local subnet count
const lan = [{ subnet: "192.168.1.0/24", dev: "wlp1s0" }]
const ov = (ips) => M.findOverlaps(ips, lan).map(o => o.prefix)
assert.deepEqual(ov(["192.168.1.0/24"]), ["192.168.1.0/24"])     // equal
assert.deepEqual(ov(["192.168.1.1/32"]), ["192.168.1.1/32"])     // inside
assert.deepEqual(ov(["192.168.0.0/16"]), [])                     // wider: local wins
assert.deepEqual(ov(["0.0.0.0/0"]), [])                          // full tunnel: local wins
assert.deepEqual(ov(["10.9.0.0/24", "garbage", "fd00::/8"]), []) // unrelated / not IPv4
assert.deepEqual(M.findOverlaps(["192.168.1.0/24"], lan)[0], { prefix: "192.168.1.0/24", subnet: "192.168.1.0/24", dev: "wlp1s0" })

// local subnets: skips tunnel devices and bad rows, survives bad JSON
assert.deepEqual(M.parseLocalSubnets(JSON.stringify([
  { dst: "192.168.1.0/24", dev: "wlp1s0" },
  { dst: "10.9.0.0/24", dev: "wg-home" },
  { dst: "nope", dev: "eth0" },
  { dst: "10.0.0.0/8", dev: "../x" },
]), ["wg-home"]), [{ subnet: "192.168.1.0/24", dev: "wlp1s0" }])
assert.deepEqual(M.parseLocalSubnets("{oops", []), [])
assert.deepEqual(M.parseLocalSubnets('{"a":1}', []), [])

// rate
assert.deepEqual(M.rate({ rx: 0, tx: 0, t: 0 }, { rx: 2048, tx: 1024, t: 2000 }), { rx: 1024, tx: 512 })
assert.equal(M.rate({ rx: 500, tx: 0, t: 0 }, { rx: 100, tx: 0, t: 1000 }), null) // counter reset
assert.equal(M.rate(undefined, { rx: 1, tx: 1, t: 1 }), null)

// markup
assert.equal(M.escapeMarkup(`<b>x</b> & "y" 'z'`), "&lt;b&gt;x&lt;/b&gt; &amp; &quot;y&quot; &#39;z&#39;")

console.log("ok")
