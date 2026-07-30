# OVPN Client

A small macOS menu bar app for connecting to OpenVPN servers. Drag an `.ovpn` file onto it to
add a server, then connect from the menu bar in one click.

- **Menu bar only.** No Dock icon, no window in your way. The icon shows whether you are
  connected; the menu lists your servers.
- **Drag and drop.** Drop an `.ovpn` file (or a folder's worth of `.ovpn` + `.crt` + `.key`)
  onto the Servers window and it becomes a saved server.
- **One password prompt, ever.** Administrator rights are needed once, to install a small
  background helper. After that, connecting and disconnecting never asks again.
- **Self-contained.** OpenVPN 2.7 and its libraries are bundled inside the app. Nothing to
  install with Homebrew, nothing to configure.
- **Passwords in the Keychain.** Never written next to the profile.

## Requirements

- macOS 13 or later
- Xcode command line tools (to build)
- Homebrew `openvpn` **only at build time**, so the binary can be copied into the app bundle

## Building

```sh
brew install openvpn          # build-time source for the bundled binary
./Scripts/build-app.sh
open "dist/OVPN Client.app"
```

The build script compiles both targets, assembles `dist/OVPN Client.app`, copies the `openvpn`
binary plus every non-system library it needs into `Contents/Helpers`, rewrites those
libraries' load paths to `@loader_path` so they resolve from inside the bundle, and ad-hoc
signs the result.

Move the app to `/Applications` if you want "Open at Login" to work — macOS only registers
login items for apps in a stable location.

## First run

1. Launch the app. The Servers window opens because you have no servers yet.
2. Drag your `.ovpn` file onto the drop zone.
3. Click **Connect**. The app asks to install the background helper — approve it with your
   administrator password. This happens once.
4. If your provider uses a username and password, you are asked for them and can save them to
   your Keychain.

After that: click the menu bar icon, click a server. Done.

## How it works

Two processes:

| | |
|---|---|
| `OVPNClient` | The menu bar app. Runs as you, never privileged. Stores profiles in `~/Library/Application Support/OVPNClient`. |
| `ovpnhelper` | A launchd daemon running as root. Starts and supervises `openvpn`, applies DNS, and reports status. |

They talk over a unix socket at `/var/run/ovpnclient.sock` using newline-delimited JSON.

OpenVPN needs root because it creates a `utun` interface and edits the routing table. Rather
than asking for your password on every connection, the app installs the helper once into
`/Library/Application Support/OVPNClient` (root-owned) and registers it with launchd.

The helper drives `openvpn` through its **management interface**, which is how the app gets
live state, byte counters and log lines, and how credentials are answered — so passwords are
passed over a socket instead of being written to a file on disk.

### Security notes

An OpenVPN config file can name scripts to run on connect (`up`, `down`, `plugin`, …). Since
the helper runs OpenVPN as root, an unchecked config would turn "can drop a file into the app"
into "can run code as root". So:

- The helper strips every directive that executes something, and passes `--script-security 1`
  on the command line where a profile cannot override it. Level 1 lets OpenVPN run its own
  `ifconfig` and `route` helpers — without which a `utun` interface cannot be configured at
  all on macOS — while still refusing user-defined scripts.
- The app sends profile *text* over the socket. The helper never opens a file path chosen by
  a non-root process, and writes the config it will actually use into a root-only directory.
- The socket is `root:admin` mode `0660`, and each connection's peer uid is re-checked against
  the admin group.
- DNS is left to OpenVPN. Its built-in `dns-updown` hook counts as a built-in executable, so
  it still runs at `--script-security 1`, and it converts pushed `dhcp-option DNS` values into
  the same mechanism. An earlier version of this app set DNS itself with `networksetup`; that
  was both redundant and harmful — OpenVPN then refused to restore the original settings
  ("not restoring global DNS configuration, server addresses have changed"), which could leave
  DNS pointing at a dead resolver after disconnecting.

The trade-off: profiles that genuinely depend on custom `up`/`down` scripts will not work.
Nothing in a normal provider-issued profile needs them.

### Profiles that reference separate files

Providers ship configs in two shapes: one `.ovpn` with `<ca>…</ca>` blocks inlined, or a
folder of `client.ovpn` plus `ca.crt`, `client.key` and friends. On import, the app reads the
referenced files from the same folder and rewrites them into inline blocks, so what it stores
is always a single self-contained profile. If a referenced file is missing you get an error
naming it, rather than a confusing failure at connect time.

## Uninstalling

```sh
./Scripts/uninstall.sh          # removes the helper and its files
./Scripts/uninstall.sh --all    # also removes your saved profiles
```

Or use **Advanced ▸ Remove Helper…** in the menu. Saved profiles are kept either way unless
you pass `--all`.

## Layout

```
Sources/
  OVPNShared/      IPC protocol and unix socket transport, shared by both processes
  OVPNClient/      the menu bar app
  ovpnhelper/      the root daemon: process supervision, management interface, DNS
Scripts/
  build-app.sh     builds and assembles dist/OVPN Client.app
  make-icon.swift  draws the app icon at every size
  uninstall.sh     removes the helper (and optionally your profiles)
Resources/
  Info.plist       app bundle metadata (LSUIElement, .ovpn document type)
```

## The icon

`Scripts/make-icon.swift` draws the icon with CoreGraphics and writes a `.iconset` that
`build-app.sh` turns into `AppIcon.icns`. It is geometry rather than a bitmap, so each size is
drawn at its own resolution instead of being downscaled from one master — and the arms of the
mark thicken automatically at 16pt and 32pt, where a thin ring would turn to mush.

To adjust the logo, edit the palette and the `outerPoints` / `innerScale` values near the top
of that file and rebuild. To preview without a full build:

```sh
swift Scripts/make-icon.swift /tmp/AppIcon.iconset && open /tmp/AppIcon.iconset
```

The menu bar deliberately does **not** use this mark. A menu bar icon has to say
connected-or-not at a glance, which a single brand glyph cannot do, so it stays with SF
Symbols (`lock.shield.fill` when connected, `lock.open` when not) as a template image that
adapts to light and dark menu bars.

## Known limitations

- **Profiles needing `up`/`down` scripts are not supported**, by design — see above.
- **No auto-reconnect on network change.** OpenVPN's own retry handles a flaky link, but
  moving between Wi-Fi networks may need a manual reconnect.
- **A crashed OpenVPN can leave a `utun` interface behind**, and the next connection attempt
  may then fail once, silently, before succeeding. OpenVPN tries to clear a stale interface
  itself on the next run. If connections keep failing straight away, check `ifconfig -l` for
  an orphaned `utun` and reboot or remove it.
- **Not notarised.** The app is ad-hoc signed, so a copy transferred to another Mac will be
  blocked by Gatekeeper until you allow it in System Settings ▸ Privacy & Security.
