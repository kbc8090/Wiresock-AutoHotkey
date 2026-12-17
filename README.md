# WireSock Tray

<p align="center">
  <img src="icons/ovpn-green.svg" width="48" alt="Connected">&nbsp;&nbsp;&nbsp;
  <img src="icons/ovpn-yellow.svg" width="48" alt="Connecting">&nbsp;&nbsp;&nbsp;
  <img src="icons/ovpn-red.svg" width="48" alt="Disconnected">
</p>

A minimal system-tray controller for [WireSock](https://wiresock.net/) VPN profiles, written in [AutoHotkey v2](https://www.autohotkey.com/). It's the smallest setup I could come up with for switching between WireGuard profiles and tunneling only the apps I care about.

## How I got here

- I have a few VPN configs: Mullvad, Proton and Cloudflare WARP. I only really care about tunneling browser traffic, so I use WireSock, which splits traffic per application. I also like that WireSock runs WireGuard in **transparent mode**, without creating a new virtual network adapter.
- The full WireSock app uses about 110 MB of RAM. That's fine, but it seemed unnecessary for what I use it for.
- WireSock also ships an **SDK**, so you can run a WireSock config from the command line. That's cool.
- I asked AI for the lightest way to control that, and it pointed me to **AutoHotkey v2**. It worked very well.
- So I built a tray app with a red/green icon. It connects, disconnects, auto-connects at startup, reconnects when the tunnel drops, lets you pick a profile, watches the connection, and sends a notification when something goes wrong. In the first version, which started `wiresock-client.exe`, the script took about 2 MB of RAM and the whole setup about 12 MB. The current version runs WireSock inside the script's own process, so everything shows up as one process in Task Manager.

I only split-tunnel `msedge.exe`, `chrome.exe`, `firefox.exe` and `qbittorrent.exe`. Everything else goes out normally, and I don't really care about it.

## Features

- **Tray icon that shows the real state**
  - 🟢 green: connected. It only turns green once the server has answered the WireGuard handshake, so green means the tunnel actually works, not just that something started.
  - 🟡 yellow: connecting (optional icon).
  - 🔴 red: disconnected.
- **Profiles menu** built from WireSock's profile folder, plus an **Edit Configs** menu that opens a `.conf` in your editor.
- **Connect / Disconnect**, **Auto Connect on Startup**, and **automatic reconnect** if the tunnel drops. Reconnect attempts wait longer each time: 2 s, 4 s, and so on, up to 60 s.
- **Kill switch:** while the tunnel should be up but isn't (a crash, a drop, a failed connect at login), the apps you choose are blocked in Windows Firewall, so they can't fall back to your real IP. The block is removed as soon as the tunnel is back, or when you disconnect on purpose.
- **Traffic meter** in the tray tooltip: download and upload through the tunnel for today, this month and this session.

  ```
  WireSock: WARP
  ─────────────────────
  Today ↓4.0 GB ↑48.9 MB
  Month ↓7.9 GB ↑154.1 MB
  Session ↓15.7 KB ↑36.9 KB
  ```

  Totals are saved to `settings.ini` every 10 minutes, but only if there was traffic, and on exit or shutdown.
- **Quiet notifications** when a connection is made, drops, reconnects or fails. No sound. The automatic connect at startup is silent.
- **Light/dark tray menu** that follows your Windows theme.
- **Light on resources:** the only regular work is one quick check every 2 seconds, which uses effectively no CPU.

## How it works

The script runs the tunnel itself through the WireSock SDK's `wgbooster.dll`, instead of starting `wiresock-client.exe`. That's what makes the traffic meter and the handshake check possible: only the program running the tunnel can read its counters.

- **Connect:** load the profile's `.conf`, start the tunnel, then wait up to 15 seconds for a completed handshake before showing green.
- **Watch:** every 2 seconds, check that the tunnel is still active and add the bytes moved since the last check to the totals.
- **Drop:** turn the kill switch on, notify, and reconnect with increasing waits.
- **Exit:** stop the tunnel, save the totals and remove the kill switch, unless Windows is shutting down and Auto Connect is on. Then the block stays until the script connects again at the next login.

The script also turns off the SDK's crash reporting (Sentry).

## Requirements

- Windows 10 or 11
- [AutoHotkey v2](https://www.autohotkey.com/), **64-bit**
- [WireSock Secure Connect](https://wiresock.net/) installed. The script uses its SDK DLL and its profile folder.
- Administrator rights. The script restarts itself elevated, since WireSock's driver and the firewall rules need them.
- Windows Firewall turned on, if you want the kill switch.

## Setup

1. Install WireSock Secure Connect and put your WireGuard `.conf` files in its profile folder:
   ```
   C:\ProgramData\WireSock Foundation\WireSock Secure Connect\Profiles
   ```
2. Choose which apps go through the tunnel with WireSock's `AllowedApps` line in each config's `[Peer]` section:
   ```ini
   #@ws:AllowedApps = msedge.exe,chrome.exe,firefox.exe,qbittorrent.exe
   ```
3. Put `wiresock.ahk` in a folder with the tray icons (`ovpn-red.ico`, `ovpn-green.ico`, and optionally `ovpn-yellow.ico`). The SVG sources are in [`icons/`](icons/). Without the `.ico` files, the script falls back to standard Windows icons.
4. Run `wiresock.ahk`, pick a profile from **Profiles**, and turn on **Auto Connect on Startup** if you want it.
5. To start it at login, put a shortcut to the script in `shell:startup`. Or use a Task Scheduler task set to *Run with highest privileges*, which also skips the UAC prompt.

If the SDK lives somewhere other than `C:\Program Files\WireSock Secure Connect\sdk\`, change `DllPath` at the top of the script.

## Configuration

`settings.ini` is created next to the script. Most of it is set from the tray menu.

```ini
[Settings]
LastProfile=WARP
AutoConnect=1

[KillSwitch]
Enabled=1
; Full paths, separated by |
Apps=C:\Program Files\Mozilla Firefox\firefox.exe|C:\Program Files\qBittorrent\qbittorrent.exe

[Usage]
; Written by the script: today's and this month's totals in bytes
```

The kill switch only blocks the apps listed in `Apps`. That defaults to Firefox only, so add every app from your `AllowedApps` that matters. A torrent client is the obvious one.

## Limitations

- **One tunnel at a time.** That's a limit of WireSock's driver. I tested running two `wiresock-client.exe` instances, and the SDK's second set of tunnel functions (`wgbp_*`). In both cases, starting the second tunnel stopped the first.
- **Apps are matched by process name.** `chrome.exe` matches every Chromium-based browser whose exe has that name, Helium for example.
- **The tunnel lives inside the script.** If the script crashes or is killed, the tunnel stops. The kill switch only reacts while the script is running, so tunneled apps go direct until you start it again.
- **Transparent mode costs some CPU on busy connections.** WireSock checks every packet on your network adapter, including traffic it doesn't tunnel. It's negligible when browsing and noticeable on very large downloads.
- **WARP is not an anonymity service.** Cloudflare sees your real IP. Unofficial WARP clients aren't sanctioned by Cloudflare's terms, so keep it to personal use.

## Files

```
wiresock.ahk          the tray app
settings.ini          created on first run
ovpn-*.ico            tray icons (optional)
icons/ovpn-*.svg      icon sources
```

## Disclaimer

This is a personal project, not affiliated with WireSock or NT Kernel Resources. WireSock and its SDK are their own software under their own license and aren't included in this repo. Use it at your own risk, and after changing anything, check for leaks: your IP at [ipinfo.io](https://ipinfo.io/), DNS, and WebRTC at [browserleaks.com](https://browserleaks.com/).
