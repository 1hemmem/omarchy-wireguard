# WireGuard widget for Omarchy

A bar widget for the WireGuard tunnels NetworkManager knows about: switch them, watch them, add and edit them, and have them connect on their own when you're away from home.

![The card: traffic graph and Auto Start](preview.webp)

It only uses `nmcli`, `ip` and `/sys` as your own user. It needs no root and never runs `wg-quick`.

## Features

- **The WireGuard logo in the bar** follows your theme: the accent color when a tunnel is on, dimmed when all are off, and the warning color when an active tunnel overlaps your network.
- **Instant updates.** It listens to `nmcli monitor`, so tunnels switched on or off anywhere (terminal, scripts, other apps) show up within a second. It doesn't poll.
- **Left click** opens a card with every WireGuard tunnel:
  - an on/off switch and live speed on each row
  - a warning when a tunnel overlaps the network you're on (see below)
  - click a tunnel to open it, with four tabs:

| Tab | What's in it |
|---|---|
| **Overview** | traffic graph (download up, upload down, last minute), received/sent, uptime, last received, address, endpoint |
| **Auto Start** | **Off**, **Always** (NetworkManager's autoconnect), or **Away from…** a list of your saved networks |
| **DNS** | DNS servers, used for **all lookups** or **only these domains** (split DNS, e.g. `home.lan`) |
| **Routes** | **route all traffic**, and the networks reached through the tunnel |

  - **Reconnect** and **Delete** sit in the open tunnel's header. Delete asks first.
- **+** adds a tunnel: paste its config, or **Import file…** for a `.conf` file.
- **Right click** turns your main tunnel on or off.
- **Notifications** for connected, disconnected, failed, imported, and overlaps.

## Auto Start: Away from…

Pick the networks where you *don't* need the tunnel, usually your home Wi-Fi. The tunnel then turns **off** on those networks and **on** everywhere else. **Add network…** lists every Wi-Fi and wired network your laptop has saved, with a search box.

- It acts when you **change networks** (and when you edit the list). If you switch the tunnel by hand, that sticks until you move to another network.
- It **never** turns on a tunnel that would overlap the network you're on.
- It runs inside the bar, so it works while you're logged in. Choosing **Away from…** turns NetworkManager's own autoconnect off for that tunnel, so the two don't fight.
- The lists are stored in `~/.local/state/hemmem.wireguard/rules.json`.

## The overlap warning

A tunnel overlaps when one of its routes (allowed IPs) is **inside or equal to** a network you're connected to. Example: the tunnel routes `192.168.1.0/24` while you sit on a `192.168.1.0/24` Wi-Fi. That route is as specific as your local one or more, so it wins, and traffic meant for your local network (often your router and DNS) goes into the tunnel instead. The usual symptom is "limited connectivity".

Wider routes such as `0.0.0.0/0` (a full tunnel) or `192.168.0.0/16` are fine: your local `/24` is more specific and still wins.

- The card warns about overlaps for tunnels that are **on or off**, so you see it before switching one on.
- A notification fires when an **active** tunnel overlaps. It fires once, and again only if the overlap clears and comes back.
- IPv4 and IPv6. Auto Start won't switch on a tunnel whose routes it can't read or parse.

## Your keys stay private

- A **pasted config** goes into a temporary folder in RAM that only you can read (`$XDG_RUNTIME_DIR`). It is imported, then the folder is deleted, even if the import fails. The paste box is cleared when it closes. The preview never shows the private key.
- **Editing routes** has to rewrite the peer, which includes its preshared key. The widget reads the peer with its secrets and writes it back through `nmcli`'s editor **on stdin**. Command lines are visible to every user on the machine; stdin isn't. Only `allowed-ips` changes, and everything else is kept as it was.
- Route editing is only offered for tunnels with **exactly one peer**.

## Requirements

- NetworkManager (`nmcli`) with WireGuard support (built into NetworkManager)
- Omarchy (uses `omarchy-file-select` and `omarchy-notification-send`)
- "Only these domains" DNS needs `systemd-resolved` (Omarchy's default)

## Install

```sh
omarchy plugin add https://github.com/1hemmem/omarchy-wireguard.git --enable
```

It lands on the right of the bar. Move it with `omarchy bar move hemmem.wireguard --section <section>`.

## Remove

```sh
omarchy plugin remove hemmem.wireguard
rm -rf ~/.local/state/hemmem.wireguard    # Auto Start lists
```

Your tunnels stay in NetworkManager.

## Settings

| Setting | Default | Meaning |
|---|---|---|
| `primaryConnection` | empty | the connection name right-click toggles. Empty means the first one |
| `notifications` | `All` | `All`, `Problems only` (failures and overlaps), or `Off` |

## Good to know

- **New tunnels connect right away and start automatically.** That's NetworkManager's default. Change it in **Auto Start**.
- **The interface name is at most 15 characters.** When importing a file, it comes from the file name (`home.conf` becomes `home`), so rename long files first.
- **An imported `.conf` file is left where it was.** NetworkManager has its own copy now, and the file still holds your private key, so delete it yourself once the tunnel works.
- **Text fields save on Enter.** A tunnel that is on reconnects to apply DNS or route changes.
- **Uptime** counts from when the widget saw the tunnel connect. A tunnel that was already on when the shell started shows "—".
- **Handshakes and peer status aren't shown,** because reading them needs root.
- **Only one bar sends notifications and runs Auto Start,** even with several monitors.

## Development

```sh
node tests/model.test.mjs                      # logic self-check
omarchy plugin validate .
omarchy agent look plugin .
omarchy-restart-shell                          # needed after editing; the automatic reload can keep the old code
```

`Model.js` holds all parsing and decisions (pure JS, tested in node). `BarWidget.qml` is the UI and runs the commands. `TrafficBars.qml` draws the graph, `WireGuardIcon.qml` the logo.

## Credits

WireGuard and the WireGuard logo are registered trademarks of Jason A. Donenfeld. The icon is drawn from the official logo's paths.
