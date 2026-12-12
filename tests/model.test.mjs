// Run: node tests/model.test.mjs
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"

// Same realm as the asserts, so deepEqual compares arrays by value.
const src = readFileSync(new URL("../Model.js", import.meta.url), "utf8")
const M = new Function(src + "\nreturn { splitTerse, validDevice, parseConnections, pickPrimary, parseCounters, formatBytes, shortError }")()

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

console.log("ok")
