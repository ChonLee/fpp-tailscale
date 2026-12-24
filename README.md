# FPP Tailscale Plugin

Manage a Tailscale VPN connection from the Falcon Player (FPP) web interface, for secure remote access to your show controller.

Works on FPP 7.x through 10.x.

## Features

- **Web login**: click Connect and open the login link. The page notices when you're done.
- **Auto-connect** when FPP starts
- **Subnet routes**: optionally accept routes advertised on your tailnet
- **Custom device name**, or use the system hostname
- **Live status**: Tailscale IP, hostname, MagicDNS name, and the tailnet and account it's signed in to
- **Force re-authenticate** for devices that were removed or expired in the admin console
- **Automatic Tailscale updates**, optional
- **Keeps your own Tailscale settings**: things you set with the `tailscale` command, such as Tailscale SSH or an exit node, survive connects and reboots
- **Log viewer** for the plugin's recent activity

## Installation

### From FPP Plugin Manager

1. Open the FPP web interface.
2. Go to **Content Setup** → **Plugin Manager**.
3. Paste this into the plugin URL box and click **Get Plugin Info**:
   `https://raw.githubusercontent.com/ChonLee/fpp-tailscale/main/pluginInfo.json`
4. Click **Install**.

The install script installs Tailscale from Tailscale's own apt source, pkgs.tailscale.com, so the FPP device needs internet access. The plugin adds that source with Tailscale's signing key (shipped in `apt/`), and pins it so it can only supply the `tailscale` package. Tailscale stays stopped until you click **Connect**.

### Manual Installation

```bash
cd /home/fpp/media/plugins
git clone https://github.com/ChonLee/fpp-tailscale.git
sudo fpp-tailscale/scripts/fpp_install.sh
```

## Usage

### First-time setup

1. Open **Content Setup** → **Tailscale VPN**.
2. Click **Connect**. This starts Tailscale, and a login link appears within a few seconds.
3. Open the link and sign in to your Tailscale account.
4. The page switches to **Connected** by itself. It shows the device's Tailscale IP, and the tailnet and account it joined. Check that they're yours: anyone who can open the plugin page while the login link is showing could use the link first.

If your tailnet requires device approval, the page shows **Waiting for approval** until an admin approves the device in the Tailscale admin console.

Once you've clicked Connect, Tailscale's service (`tailscaled`) starts at every boot and keeps running while FPP is stopped, until you uninstall the plugin. **Disconnect** leaves the service running but disconnected. It isn't stopped with FPP, so restarting FPP remotely doesn't cut off the person who restarted it.

### Who can reach FPP over Tailscale

Every device on your tailnet, and anyone you share this device with, can open FPP's full web interface without logging in, the same as someone on your show network. To limit that, use [Tailscale's access controls](https://tailscale.com/kb/1018/acls), or turn on a UI password in **FPP Settings → UI**.

FPP doesn't ask for that password when a connection comes from the player itself. If you set up `tailscale serve` or `tailscale funnel` for FPP yourself, its visitors look that way too and get in without the password. The plugin uses neither.

### FPP in Docker

Tailscale needs a real network interface, so start FPP's container with `--device /dev/net/tun --cap-add NET_ADMIN` (in a compose file: `devices: [/dev/net/tun]` and `cap_add: [NET_ADMIN]`). Without them the plugin doesn't connect, and its page says why. Tailscale's other mode, userspace networking, would work without them, but FPP's UI password wouldn't apply to visitors from your tailnet there, so the plugin doesn't use it.

### DNS

While connected, this FPP uses your tailnet's DNS settings (Tailscale's default). With MagicDNS, that's what makes names like `my-fpp.example.ts.net` work. If your tailnet sets its own DNS servers and overrides local DNS, all of this FPP's lookups go to those servers. To keep the FPP on its own DNS, run `sudo tailscale set --accept-dns=false`; the plugin leaves that setting alone.

### Auto-connect

With **Auto-connect when FPP starts** checked, the plugin runs `tailscale up` every time FPP starts. This happens in the background, so it doesn't slow FPP's startup.

With it unchecked, the plugin doesn't force a connection. Tailscale itself still remembers whether it was connected or disconnected, and restores that state on boot.

### Subnet routes and device name

**Accept subnet routes** saves as soon as you change it; for the device name, click **Save name**. If Tailscale is connected, the change applies right away. Leave the device name blank to use the system hostname.

You don't need subnet routes to open this FPP remotely. They're only for reaching devices on your other networks from this FPP.

The plugin won't accept them when another device shares addresses that this FPP's own network uses, because traffic for your controllers would then go through Tailscale. The plugin page names the device and the addresses. To fix it, stop sharing those addresses from that device, then click **Check subnet routes again**. If both places use the same addresses, such as 192.168.1.x, one of them has to change before the FPP can reach devices at the other.

The plugin checks when you turn the setting on, each time the FPP connects, and each time FPP starts; if a route then covers the FPP's network, it turns subnet routes off and says so in the plugin log. It also turns them off if Tailscale hasn't connected within about 10 minutes, for example when the internet is still down after a power cut, because the routes can't be checked. Once Tailscale connects, the plugin checks them again by itself (it watches for a day). Whenever the setting is on but the routes are off, the plugin page says so and shows a **Check subnet routes again** button.

While subnet routes are on, the plugin also checks every 30 seconds, because someone can start sharing a network at any time. If a new route covers this FPP's own network, the FPP can lose its local connection, including to its controllers, for up to about half a minute, until the plugin turns subnet routes off. They stay off until you click **Check subnet routes again**, or the next time the FPP connects and it's safe.

MultiSync between two houses doesn't need subnet routes, so leave the setting off there, especially if both houses use the same network (often 192.168.1.0/24).

The plugin only manages the device name and subnet routes. Anything else you set with the `tailscale` command (Tailscale SSH, an exit node, advertised routes, ...) is left alone when the plugin connects.

### Automatic updates

**Keep Tailscale up to date automatically** turns on Tailscale's own updater, which installs new versions from pkgs.tailscale.com. An update restarts the Tailscale connection for a few seconds; FPP and your show keep running. This is Tailscale's own setting, so the box shows what Tailscale is actually set to, even if it was changed elsewhere.

### Re-authenticating

If the device was removed or its key expired in the Tailscale admin console, click **Force re-authenticate**. This logs the device out and gives you a new login link.

### Syncing two FPPs over Tailscale

FPP's MultiSync normally uses multicast, which doesn't cross Tailscale. To sync a remote at another house, use FPP's own unicast settings on the player's **MultiSync** page, with the remote's Tailscale IP (the 100.x address on its Tailscale VPN page). See FPP's manual for MultiSync itself. Sync packets then travel over the internet, so the remote runs slightly behind the player.

## Configuration

Settings are stored in `/home/fpp/media/config/plugin.fpp-tailscale`:

```ini
auto_connect = "true"
accept_routes = "false"
hostname = "my-fpp-display"
```

## Troubleshooting

- **Plugin log:** `/home/fpp/media/logs/plugin-fpp-tailscale.log`. It's also shown at the bottom of the plugin page. FPP rotates it. Sign-in links are left out of it, because they work like a one-time password until used.
- **Daemon log:** `sudo journalctl -u tailscaled -n 50` where systemd runs tailscaled (FPP on a Pi or BeagleBone). Where the plugin has to start tailscaled itself (no systemd), tailscaled's output goes to the plugin log instead.
- **Page won't load:** `tail /home/fpp/media/logs/apache2-error.log`
- **After an FPP OS upgrade:** the upgrade replaces the system, which removes Tailscale. If the FPP was signed in through the plugin, the plugin installs Tailscale again the next time FPP starts. If the download fails (no internet yet, or a clock that isn't set yet), it keeps trying for about 20 minutes, then again at the next start. With auto-connect on, it also reconnects; otherwise, click **Connect** on the plugin page. Either way, the FPP stays the same device in your Tailscale network, with no new sign-in (see "Where the sign-in is kept" below).
- **Several devices named fpp, fpp-1, fpp-2:** older versions of the plugin signed in as a new device after each FPP OS upgrade, and Tailscale numbers a new device whose name is already taken. Remove the old ones in the Tailscale admin console (they show as offline), then rename the current one there.

## Uninstallation

Delete the plugin from **Content Setup** → **Plugin Manager**. This logs the device out of Tailscale, removes the Tailscale package and its apt source, signing key and pin, removes any tailscale0 settings saved on FPP's Network page (FPP 10.1 and later), and deletes the plugin's config, data and log. `iptables`, which Tailscale needs, is removed too if it came with the plugin's install, unless something else still uses it.

If Tailscale was already installed before you installed the plugin, uninstalling leaves it installed and signed in, and puts back what the plugin changed: the device name, subnet routes, automatic updates, whether it was connected, tailscaled's flags, and whether its service was enabled and running. The plugin notes those before it first changes them.

**Reinstall** in the Plugin Manager keeps the plugin's settings and Tailscale's sign-in, on FPP 10.4 and later. Tailscale itself is removed and installed again, so the device disconnects: click **Connect** afterwards (no new sign-in is needed), or, with auto-connect on, it reconnects the next time FPP starts. If Tailscale was installed before the plugin, a Reinstall puts back what the plugin changed, as uninstalling does. On FPP 10.3 and earlier, a Reinstall removes everything like an uninstall, so you'll need to sign in again. (FPP 7–9 have no Reinstall.)

If you're connected to the FPP device through Tailscale, you'll lose that connection.

### Where the sign-in is kept

Tailscale keeps this device's identity and keys in `/var/lib/tailscale`. An FPP OS upgrade replaces that folder, and a Reinstall removes Tailscale, so the plugin keeps a copy in `/home/fpp/media/plugindata/fpp-tailscale/`, readable only by FPP's own user (`fpp`, mode 0600), as FPP's plugin guidelines ask for credentials. Tailscale's own copy is readable only by root, but FPP sets its whole media folder to the `fpp` user at every start, so nothing there can be root-only. It's updated each time the FPP connects or starts, and when the plugin is updated while signed in, and puts the sign-in back after an OS upgrade or a Reinstall, so the FPP doesn't sign in again as a new device. The copy is tied to this FPP: if FPP's storage copy moves it to another player, it isn't used there. Uninstalling deletes it.

## Development

```
fpp-tailscale/
├── scripts/
│   ├── common.sh          # Shared helpers: config, logging, install/start tailscaled
│   ├── ts-ctl.sh          # Privileged actions: up / down / reauth / auto-update / check-routes (run via sudo)
│   ├── postStart.sh       # FPP boot hook (backgrounds its work)
│   ├── postStop.sh        # FPP stop hook (stops the regular subnet-route check)
│   ├── fpp_install.sh     # Install; FPP 10 re-runs it on every plugin update
│   └── fpp_uninstall.sh   # Uninstall
├── apt/
│   └── tailscale-archive-keyring.gpg  # Tailscale's apt signing key (fingerprint 2596 A99E AAB3 3821 893C 0A79 458C A832 957F 5868)
├── api-handler.php        # JSON API used by the page
├── lan-routes.php         # Refuses subnet routes that overlap this FPP's own LAN
├── tailscale.php          # UI (an HTML fragment inside FPP's page)
├── menu.inc               # Adds the page to FPP's Content Setup menu
└── pluginInfo.json        # Plugin metadata and FPP version → branch mapping
```

Compatibility rules (checked against FPP source at 7.0, 8.0, 9.5, 10.2 and 10.4):

- **PHP 7.4 syntax only.** FPP 7 runs PHP 7.4; FPP 10 runs 8.4.
- **jQuery calls must work in both 3.7 and 4.0.** FPP 10 ships jQuery 4.
- **Bootstrap 5.3 color variables, not utility classes.** FPP's Bootstrap build is trimmed and varies by version (FPP 7 has no `d-none`, and `table` only exists from 10.3), so the page styles itself with rules scoped to `#tailscalePlugin`, plus FPP's `buttons` class.
- **Scripts use LF line endings** and are committed executable: `git update-index --chmod=+x scripts/*.sh`.
- **`postStart.sh` must return immediately.** It runs inside fppd's startup.

## Credits

- Built for [Falcon Player (FPP)](https://github.com/FalconChristmas/fpp)
- Uses [Tailscale](https://tailscale.com/) for VPN connectivity
- Created by [ChonLee](https://github.com/ChonLee)

## Support

- **Issues**: [GitHub Issues](https://github.com/ChonLee/fpp-tailscale/issues)
- **FPP Forums**: [FPP Community](https://falconchristmas.com)
