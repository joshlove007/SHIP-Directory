# Full domain controller

The default **Directory for apps** only needs ports 389 and 636. The **Full domain controller** profile also serves what Windows
needs, so Windows PCs can join `home.lan` and Group Policy works. This page is the plain-language version of what SHIP's setup shows
(the same text is in [`shared/setup-profiles.json`](../shared/setup-profiles.json)).

## What it adds

- Windows PCs can join the domain and people sign in to them with their SHIP account.
- Group Policy, and shared folders (SMB).
- Its own DNS for your home domain.

## What it costs

- **It needs its own IP address.** It serves DNS (53), Kerberos (88, 464), SMB (445), RPC (135, 139 and a high range), LDAP
  (389, 636) and the global catalog (3268, 3269). Your server already uses several of those, so the directory can't share its
  address.
- **That takes a Docker macvlan network**, which makes the container appear on your network as its own device.
- **Your server can't reach it, and it can't reach your server, until you add a shim** (below). This matters: SHIP's broker is in the
  container and connects out to the SHIP portal, which usually runs on the server.
- Your PCs must use the directory's address as their DNS server.
- It's a real domain controller. Keep the volume backed up, and don't run a second one by accident.

You can switch later, in either direction. Accounts, groups and passwords live in `/data` and don't change.

## What you provide

| You give | In `.env` | Example | What it is |
|---|---|---|---|
| An IP address | `SD_IP` | `192.168.1.53` | A free address outside the range your router hands out. It stays the directory's address |
| Your network | `SD_SUBNET` | `192.168.1.0/24` | The address range of your home network |
| Your router | `SD_GATEWAY` | `192.168.1.1` | Also where the directory sends names it doesn't own, unless you set `SD_DNS_FORWARDER` |
| The server's network connection | `SD_PARENT` | `eth0` | The interface on that network. `ip link` lists them (a Synology often has `eth0`, or `ovs_eth0` with Open vSwitch) |

Copy [`.env.example`](../.env.example) to `.env`, fill it in and start with
`docker compose -f compose.full-dc.yaml up -d`.

## The shim: letting your server reach the directory

On the server (as root), with your own interface name and addresses. The shim address must be free and different from the
directory's:

```sh
ip link add ship-shim link eth0 type macvlan mode bridge
ip addr add 192.168.1.54/32 dev ship-shim
ip link set ship-shim up
ip route add 192.168.1.53/32 dev ship-shim
ping -c 1 192.168.1.53
```

This is lost at a reboot. Make it run at boot: on a **Synology**, DSM's *Task Scheduler* runs a *triggered task* at boot with the
commands above (run as root); on a normal Linux server, a small systemd unit that runs them after the network is up.

When it works, `docker exec ship-directory ship-broker enroll <token>` pairs, and the broker can reach the portal at the server's
usual address.

## Joining a Windows PC

1. Set the PC's DNS server to the directory's address (`SD_IP`), either on the PC or by giving your router's DHCP the same
   DNS (then the PC finds the domain on its own).
2. *Settings > Accounts > Access work or school > Connect > Join this device to a local Active Directory domain*, and enter the
   realm (`home.lan`). Sign in as `Administrator` with the password in `/data/secrets/administrator.password`
   (`docker exec ship-directory cat /data/secrets/administrator.password`).
3. Restart, and sign in as a person from the directory (for example `HOME\alice`).

Windows Home editions can't join a domain; Pro and above can.

## Switching back to the directory for apps

Use `compose.yaml` instead (publish 389 and 636, no macvlan network) with the same volume. The directory registers its address
in its own DNS, so apps should use the server's address again.

## Switching from apps to full domain controller

Start with `compose.full-dc.yaml` and the same volume. The directory updates its DNS records to its new address on its own within
a few minutes. Point your PCs' DNS at it, then join them.
