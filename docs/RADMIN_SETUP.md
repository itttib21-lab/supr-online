# Radmin VPN setup

Radmin VPN creates a **virtual LAN** between you and your friends. Every member
gets a `26.x.x.x` address and can reach the others directly — exactly like being
on the same home network. That is why this mod can use plain TCP with no port
forwarding, NAT punch-through, or relay servers.

## 1. Install Radmin VPN

1. Download **Radmin VPN** from the official Radmin site and install it on every
   player's PC.
2. Create a free account / open the app.

## 2. Create a network (host)

1. In Radmin VPN: **Network → Create network**.
2. Set a **network name** and **password** (share these with friends).
3. After creating it, your PC shows an IPv4 address like **`26.12.34.56`** in the
   Radmin window. **This is the address friends will join in-game.**

## 3. Join the network (friends)

1. **Network → Join network**.
2. Enter the host's network name + password.
3. You should see the host (and others) listed as online. Each member has their
   own `26.x.x.x` address.

## 4. Verify connectivity

From a friend's PC, ping the host's Radmin IP:
```
ping 26.12.34.56
```
Replies mean the virtual LAN works. (If ping is blocked but the game connects,
that's fine — ICMP can be filtered while TCP works.)

## 5. Windows Firewall (important)

The **bridge** listens on TCP **27015** (configurable). Allow it through the
firewall on the **host** PC:

- When you first run `run_bridge.bat`, Windows may prompt to allow `lua.exe` —
  choose **Allow** on **Private** networks (Radmin is treated as a network).
- Or add an inbound rule manually (admin PowerShell):
  ```powershell
  New-NetFirewallRule -DisplayName "Supraland Online Bridge" -Direction Inbound `
    -Protocol TCP -LocalPort 27015 -Action Allow
  ```
- Make sure the Radmin network adapter is classified as **Private**, not Public.

Friends (clients) only make **outbound** connections, so they usually need no
inbound rule.

## 6. Host / join in-game

1. Everyone starts `run_bridge.bat` and launches Supraland into their save.
2. Host: `so.host` (or F7). The bridge logs `HOSTING on 0.0.0.0:27015`.
3. Friends: `so.join 26.12.34.56` (the host's Radmin IP), or F8 if you set
   `default_host_ip` in `config.lua`.

## Changing the port

Edit `Scripts/config.lua` (`host_port`) and restart the bridge + session. If you
change it, update the firewall rule and tell friends to `so.join <ip> <port>`.

## Notes & alternatives

- **Same physical LAN?** You can skip Radmin and use the host's normal LAN IP
  (e.g. `192.168.1.50`). Everything else is identical.
- **Other VPNs** that provide a virtual LAN (ZeroTier, Hamachi, Tailscale with
  subnet routing) work the same way — use the host's virtual IP.
- **Over the internet without a VPN** is not supported by default (no NAT
  traversal). Use a virtual LAN as above.
- Keep player counts small (2–6). This is co-op, not a dedicated server.