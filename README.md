# WireGuard widget for Omarchy

A bar widget for the WireGuard tunnels NetworkManager knows about.

- The shield in the bar lights up when any tunnel is on. The tooltip names the tunnels that are on.
- **Left click** opens a card: every WireGuard connection with an on/off switch, and the data received and sent for the ones that are on.
- **Right click** turns your main tunnel on or off.
- **Import .conf…** adds a tunnel from a standard WireGuard `.conf` file.

It only uses `nmcli` as your own user. It needs no root and never runs `wg-quick`.

## Requirements

- NetworkManager (`nmcli`) with WireGuard support (built into NetworkManager)
- Omarchy (uses `omarchy-file-select` for the import dialog)

## Install

```sh
omarchy plugin add <git-url> --enable
omarchy bar put hemmem.wireguard --section right
```

## Settings

| Setting | Default | Meaning |
|---|---|---|
| `refreshIntervalSec` | 15 | how often the bar re-reads the tunnel list |
| `primaryConnection` | empty | the connection name right-click toggles. Empty means the first one |

## Good to know

- **Imported tunnels start automatically.** NetworkManager's default is to bring them up on its own. To make one start only when you switch it on: `nmcli connection modify <name> connection.autoconnect no`.
- **The interface name comes from the file name.** `home.conf` becomes `home`. Linux allows at most 15 characters, so rename long files before importing.
- **The `.conf` file is left where it was.** NetworkManager has its own copy now, and the file still holds your private key, so delete it yourself once the tunnel works.
- **Handshakes and peer lists aren't shown,** because reading them needs root.

## Development

```sh
node tests/model.test.mjs                      # logic self-check
omarchy plugin validate .
omarchy agent look plugin .
```
