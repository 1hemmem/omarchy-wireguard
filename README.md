# WireGuard widget for Omarchy

A bar widget for the WireGuard tunnels NetworkManager knows about.

- **The WireGuard logo in the bar** follows your theme: the accent color when a tunnel is on, dimmed when all are off, and the warning color when an active tunnel overlaps your network.
- **Instant updates.** It listens to `nmcli monitor`, so tunnels switched on or off anywhere (terminal, scripts, other apps) show up within a second. It doesn't poll.
- **Left click** opens a card listing every WireGuard connection:
  - an on/off switch
  - live speed and totals while a tunnel is on
  - a warning when a tunnel overlaps the network you're on (see below)
  - click a name for details: address, endpoint, routes, and **Start automatically** (NetworkManager's autoconnect)
- **Right click** turns your main tunnel on or off.
- **Import .conf…** adds a tunnel from a standard WireGuard `.conf` file.
- **Notifications** for connected, disconnected, failed, imported, and overlaps.

It only uses `nmcli`, `ip` and `/sys` as your own user. It needs no root and never runs `wg-quick`.

## The overlap warning

A tunnel overlaps when one of its routes (allowed IPs) is **inside or equal to** a network you're connected to. Example: the tunnel routes `192.168.1.0/24` while you sit on a `192.168.1.0/24` Wi-Fi. That route is as specific as your local one or more, so it wins, and traffic meant for your local network (often your router and DNS) goes into the tunnel instead. The usual symptom is "limited connectivity".

Wider routes such as `0.0.0.0/0` (a full tunnel) or `192.168.0.0/16` are fine: your local `/24` is more specific and still wins.

- The card warns about overlaps for tunnels that are **on or off**, so you see it before switching one on.
- A notification fires when an **active** tunnel overlaps. It fires once, and again only if the overlap clears and comes back.
- IPv4 only for now.

## Requirements

- NetworkManager (`nmcli`) with WireGuard support (built into NetworkManager)
- Omarchy (uses `omarchy-file-select` and `omarchy-notification-send`)

## Install

```sh
omarchy plugin add <git-url> --enable
omarchy bar put hemmem.wireguard --section right
```

## Settings

| Setting | Default | Meaning |
|---|---|---|
| `primaryConnection` | empty | the connection name right-click toggles. Empty means the first one |
| `notifications` | `All` | `All`, `Problems only` (failures and overlaps), or `Off` |

## Good to know

- **Imported tunnels start automatically.** That's NetworkManager's default. Turn it off in the tunnel's details (**Start automatically**).
- **The interface name comes from the file name.** `home.conf` becomes `home`. Linux allows at most 15 characters, so rename long files before importing.
- **The `.conf` file is left where it was.** NetworkManager has its own copy now, and the file still holds your private key, so delete it yourself once the tunnel works.
- **Handshakes and peer status aren't shown,** because reading them needs root.
- **Only one bar sends notifications,** even with several monitors.

## Development

```sh
node tests/model.test.mjs                      # logic self-check
omarchy plugin validate .
omarchy agent look plugin .
omarchy-restart-shell                          # needed after editing; the automatic reload can keep the old code
```

## Credits

WireGuard and the WireGuard logo are registered trademarks of Jason A. Donenfeld. The icon is drawn from the official logo's paths.
