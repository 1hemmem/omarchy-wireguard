// Run: node tests/model.test.mjs
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"

// Same realm as the asserts, so deepEqual compares arrays by value.
const src = readFileSync(new URL("../Model.js", import.meta.url), "utf8")
const M = new Function(src + "\nreturn { splitTerse, validDevice, parseConnections, pickPrimary, parseCounters, formatBytes, shortError, " +
  "parseDetails, parseCidr, cidrInside, parseLocalSubnets, findOverlaps, rate, escapeMarkup, parseActiveNetworks, onDemandAction, " +
  "parseRules, parseConf, validIpv4, validDomain, validRoute, parseInputList, setAllowedIps, pushHistory, splitDuration, parseSavedNetworks }")()

const U1 = "0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e"
const U2 = "11111111-2222-3333-4444-555555555555"
const K1 = "TestPeerKeyOneAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
const K2 = "TestPeerKeyTwoBBBBBBBBBBBBBBBBBBBBBBBBBBBBB="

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
  `wireguard.peers:${K1} allowed-ips=10.9.0.0/24;192.168.1.0/24 endpoint=vpn.example.net:51820 persistent-keepalive=25, ${K2} allowed-ips=10.8.0.0/24 endpoint=[2001:db8::1]\\:51820`,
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
  dns: [], dnsSearch: [], mtu: 0, peers: 2, routesKnown: true,
})
assert.deepEqual(det[U2], { autoconnect: true, addresses: ["10.1.0.2/32", "10.1.0.3/32"], allowedIps: [], endpoints: [],
  dns: [], dnsSearch: [], mtu: 0, peers: 0, routesKnown: true })   // empty peers line: really no routes
assert.equal(Object.keys(det).length, 2)
// routes only "known" when the peers line was read and nothing was cut
assert.equal(M.parseDetails(`connection.uuid:${U1}\nipv4.addresses:10.9.0.2/32`)[U1].routesKnown, false)
const routeList = (n) => Array.from({ length: n }, (_, i) => `10.${i >> 8}.${i & 255}.0/24`)
const big = M.parseDetails(`connection.uuid:${U1}\nwireguard.peers:${K1} allowed-ips=${routeList(1500).join(";")}`)[U1]
assert.equal(big.routesKnown, false)
assert.equal(M.parseDetails(`connection.uuid:${U1}\nwireguard.peers:${K1} allowed-ips=${routeList(100).join(";")}`)[U1].allowedIps.length, 100)

// cidr
assert.deepEqual(M.parseCidr("192.168.1.77/24"), { net: 0xC0A80100, len: 24 })
assert.deepEqual(M.parseCidr("10.0.0.1"), { net: 0x0A000001, len: 32 })
for (const bad of ["256.1.1.1/24", "1.2.3.4/33", "", "1.2.3/24"]) assert.equal(M.parseCidr(bad), null, bad)
assert.deepEqual(M.parseCidr("fd00:1:2:3::77/64"), { net: [0xfd00, 1, 2, 3, 0, 0, 0, 0], len: 64 })
assert.deepEqual(M.parseCidr("::1"), { net: [0, 0, 0, 0, 0, 0, 0, 1], len: 128 })
assert.deepEqual(M.parseCidr("::/0"), { net: [0, 0, 0, 0, 0, 0, 0, 0], len: 0 })
assert.deepEqual(M.parseCidr("fd00:abcd::/20").net, [0xfd00, 0xa000, 0, 0, 0, 0, 0, 0])
for (const bad of ["fd00::/129", "1::2::3", "1:2:3:4:5:6:7:8:9", "1:2:3:4:5:6:7", "1:2:3:4:5:6:7::8", "fd00::g/64", ":::", "::ffff:1.2.3.4", "fe80::1%wlan0"])
  assert.equal(M.parseCidr(bad), null, bad)

// overlaps: only tunnel routes as or more specific than a local subnet count
const lan = [{ subnet: "192.168.1.0/24", dev: "wlp1s0" }]
const ov = (ips) => M.findOverlaps(ips, lan).map(o => o.prefix)
assert.deepEqual(ov(["192.168.1.0/24"]), ["192.168.1.0/24"])     // equal
assert.deepEqual(ov(["192.168.1.1/32"]), ["192.168.1.1/32"])     // inside
assert.deepEqual(ov(["192.168.0.0/16"]), [])                     // wider: local wins
assert.deepEqual(ov(["0.0.0.0/0"]), [])                          // full tunnel: local wins
assert.deepEqual(ov(["10.9.0.0/24", "garbage", "fd00::/8"]), []) // unrelated / other family
const lan6 = [{ subnet: "fd55:7f02:cecc::/64", dev: "wlp1s0" }]
const ov6 = (ips) => M.findOverlaps(ips, lan6).map(o => o.prefix)
assert.deepEqual(ov6(["fd55:7f02:cecc::/64"]), ["fd55:7f02:cecc::/64"])   // equal
assert.deepEqual(ov6(["fd55:7f02:cecc:0:1::/80"]), ["fd55:7f02:cecc:0:1::/80"]) // inside
assert.deepEqual(ov6(["fd55:7f02:cecc::/48", "::/0", "fd55:7f02:cecd::/64", "192.168.1.0/24"]), []) // wider / beside / other family
assert.deepEqual(M.findOverlaps(["192.168.1.0/24"], lan)[0], { prefix: "192.168.1.0/24", subnet: "192.168.1.0/24", dev: "wlp1s0" })

// local subnets: skips tunnel devices and bad rows; bad output is unknown (null), not "none"
assert.deepEqual(M.parseLocalSubnets(JSON.stringify([
  { dst: "192.168.1.0/24", dev: "wlp1s0" },
  { dst: "10.9.0.0/24", dev: "wg-home" },
  { dst: "nope", dev: "eth0" },
  { dst: "10.0.0.0/8", dev: "../x" },
]), ["wg-home"]), [{ subnet: "192.168.1.0/24", dev: "wlp1s0" }])
assert.deepEqual(M.parseLocalSubnets(JSON.stringify([   // one array per family, as the widget runs it
  [{ dst: "192.168.1.0/24", dev: "wlp1s0" }],
  [{ dst: "fd55:7f02:cecc::/64", dev: "wlp1s0", protocol: "ra" },
   { dst: "fd55:7f02:cecc::/48", gateway: "fe80::1", dev: "wlp1s0" },
   { dst: "fd00::/96", dev: "lo", type: "unreachable" }],
]), []), [{ subnet: "192.168.1.0/24", dev: "wlp1s0" }, { subnet: "fd55:7f02:cecc::/64", dev: "wlp1s0" }])
assert.equal(M.parseLocalSubnets("[[],", []), null)   // second family failed mid-way
assert.equal(M.parseLocalSubnets("{oops", []), null)
assert.equal(M.parseLocalSubnets('{"a":1}', []), null)
assert.equal(M.parseLocalSubnets("", []), null)
assert.deepEqual(M.parseLocalSubnets("[]\n", []), [])   // really no routes
assert.equal(M.parseLocalSubnets(JSON.stringify(Array.from({ length: 1500 }, () => ({ dst: "10.0.0.0/24", dev: "eth0" }))), []), null)

// rate
assert.deepEqual(M.rate({ rx: 0, tx: 0, t: 0 }, { rx: 2048, tx: 1024, t: 2000 }), { rx: 1024, tx: 512 })
assert.equal(M.rate({ rx: 500, tx: 0, t: 0 }, { rx: 100, tx: 0, t: 1000 }), null) // counter reset
assert.equal(M.rate(undefined, { rx: 1, tx: 1, t: 1 }), null)

// markup
assert.equal(M.escapeMarkup(`<b>x</b> & "y" 'z'`), "&lt;b&gt;x&lt;/b&gt; &amp; &quot;y&quot; &#39;z&#39;")

// dns, dns-search, mtu
const d2 = M.parseDetails(`connection.uuid:${U1}\nipv4.dns:192.168.1.1,1.1.1.1\nipv4.dns-search:~home.lan,~lan\nwireguard.mtu:1420\nwireguard.peers:${K1} allowed-ips=0.0.0.0/0`)[U1]
assert.deepEqual([d2.dns, d2.dnsSearch, d2.mtu, d2.peers], [["192.168.1.1", "1.1.1.1"], ["~home.lan", "~lan"], 1420, 1])

// where am I: active Wi-Fi / ethernet only
assert.deepEqual(M.parseActiveNetworks([
  `HomeWifi:${U2}:802-11-wireless:wlp1s0:yes`,
  `Cafe:${U2}:802-11-wireless::no`,
  `Wired connection 1:${U2}:802-3-ethernet:eth0:yes`,
  `wg-home:${U1}:wireguard:wg-home:yes`,
].join("\n")), ["HomeWifi", "Wired connection 1"])

// saved networks: current first, then A-Z, deduplicated, no tunnels
assert.deepEqual(M.parseSavedNetworks([
  `Zeta:${U2}:802-11-wireless::no`,
  `alpha:${U2}:802-11-wireless::no`,
  `CafeWifi:${U2}:802-11-wireless:wlp1s0:yes`,
  `alpha:${U1}:802-11-wireless::no`,
  `wg-home:${U1}:wireguard:wg-home:yes`,
  `Wired connection 1:${U2}:802-3-ethernet::no`,
].join("\n")), [
  { name: "CafeWifi", active: true }, { name: "alpha", active: false },
  { name: "Wired connection 1", active: false }, { name: "Zeta", active: false },
])

// on-demand
const away = { mode: "away", networks: ["HomeWifi"] }
assert.equal(M.onDemandAction(away, ["Cafe"], false, false), "up")
assert.equal(M.onDemandAction(away, ["Cafe"], true, false), null)       // already on
assert.equal(M.onDemandAction(away, ["Cafe"], false, true), null)       // would overlap: never
assert.equal(M.onDemandAction(away, ["Cafe"], false, undefined), null)  // overlap not checked yet: wait
assert.equal(M.onDemandAction(away, ["HomeWifi"], true, undefined), "down")  // going down needs no check
assert.equal(M.onDemandAction(away, ["HomeWifi"], true, false), "down")   // home
assert.equal(M.onDemandAction(away, ["HomeWifi"], false, false), null)
assert.equal(M.onDemandAction(away, [], false, false), null)            // offline: leave it
assert.equal(M.onDemandAction({ mode: "none", networks: [] }, ["Cafe"], false, false), null)
assert.equal(M.onDemandAction(undefined, ["Cafe"], false, false), null)

// rules file
assert.deepEqual(M.parseRules(JSON.stringify({ [U1]: { mode: "away", networks: ["HomeWifi", 5, ""] }, bad: { mode: "away" }, [U2]: { mode: "evil" } })),
  { [U1]: { mode: "away", networks: ["HomeWifi"] } })
assert.deepEqual(M.parseRules("nope"), {})
assert.deepEqual(M.parseRules("[1]"), {})

// pasted config: preview without keys, comments, multi-peer, errors
const conf = `# from the router
[Interface]
PrivateKey = SECRETSECRET=
Address = 10.9.0.2/32
DNS = 192.168.1.1

[Peer]
PublicKey = ${K1}
PresharedKey = ALSOSECRET=
AllowedIPs = 10.9.0.0/24, 192.168.1.0/24  # lan
Endpoint = vpn.example.net:51820
[Peer]
PublicKey = ${K2}
AllowedIPs = 10.8.0.0/24`
const pc = M.parseConf(conf)
assert.deepEqual(pc, { ok: true, error: "", addresses: ["10.9.0.2/32"], dns: ["192.168.1.1"], endpoints: ["vpn.example.net:51820"],
  allowedIps: ["10.9.0.0/24", "192.168.1.0/24", "10.8.0.0/24"], peers: 2 })
assert.ok(!JSON.stringify(pc).includes("SECRET"))
assert.equal(M.parseConf("[Interface]\nAddress=1.2.3.4/32\n[Peer]\nPublicKey=x").error, "no-private-key")
assert.equal(M.parseConf("[Interface]\nPrivateKey=x\n").error, "no-peer")
assert.equal(M.parseConf("[Interface]\nPrivateKey=x\n[Peer]\nEndpoint=h:1").error, "no-peer")
assert.equal(M.parseConf("x".repeat(20000)).error, "too-long")
assert.equal(M.parseConf("  ").ok, false)

// input validation
assert.deepEqual(M.parseInputList("1.1.1.1, 8.8.8.8", M.validIpv4), ["1.1.1.1", "8.8.8.8"])
assert.equal(M.parseInputList("1.1.1.1, evil;rm", M.validIpv4), null)
assert.equal(M.parseInputList("10.0.0.0/8", M.validIpv4), null)
assert.deepEqual(M.parseInputList("", M.validIpv4), [])
assert.deepEqual(M.parseInputList("home.lan lan", M.validDomain), ["home.lan", "lan"])
assert.equal(M.parseInputList(routeList(100).join(", "), M.validRoute).length, 100)   // never cut silently
assert.equal(M.parseInputList(routeList(1500).join(", "), M.validRoute), null)
for (const bad of ["-x", "a..b", "b/c", "~lan", "x-", ""]) assert.ok(!M.validDomain(bad), bad)
assert.ok(M.validRoute("192.168.1.0/24") && M.validRoute("fd00::/8") && M.validRoute("::/0"))
for (const bad of ["192.168.1.0", "300.1.1.1/24", "x/24", "1.2.3.4/40"]) assert.ok(!M.validRoute(bad), bad)

// route edit: only allowed-ips changes, the preshared key and the rest survive
const peer = `${K1} allowed-ips=10.255.254.0/24 endpoint=example.invalid\\:51820 preshared-key=PSKPSKPSK= preshared-key-flags=0 persistent-keepalive=25`
assert.equal(M.setAllowedIps(peer, ["10.255.254.0/24", "0.0.0.0/0"]),
  `${K1} allowed-ips=10.255.254.0/24;0.0.0.0/0 endpoint=example.invalid:51820 preshared-key=PSKPSKPSK= preshared-key-flags=0 persistent-keepalive=25`)
assert.equal(M.setAllowedIps(`${K1} endpoint=h:1`, ["10.0.0.0/8"]), `${K1} allowed-ips=10.0.0.0/8 endpoint=h:1`)
assert.equal(M.setAllowedIps(peer, []), `${K1} endpoint=example.invalid:51820 preshared-key=PSKPSKPSK= preshared-key-flags=0 persistent-keepalive=25`)
assert.equal(M.setAllowedIps(`${K1} allowed-ips=1.0.0.0/8, ${K2} allowed-ips=2.0.0.0/8`, ["10.0.0.0/8"]), null) // two peers
assert.equal(M.setAllowedIps("", ["10.0.0.0/8"]), null)

// history, durations
assert.deepEqual(M.pushHistory([1, 2, 3], 4, 3), [2, 3, 4])
assert.deepEqual(M.pushHistory(undefined, 7, 3), [0, 0, 7])
assert.deepEqual(M.splitDuration(3723000), { h: 1, m: 2, s: 3 })

console.log("ok")
