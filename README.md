# SHIP Directory

A home directory in one container: a **Samba Active Directory** domain controller with the **SHIP broker** inside, already set
up for a home lab. Your apps sign people in against it over secure LDAP, [SHIP](https://github.com/joshlove007/SHIP) manages the
accounts and passwords, and you start it with one small compose file.

> **Not released yet.** The first image goes to Docker Hub after SHIP 1.6.0. Until then, build it yourself
> (`docker build -t joshlove007/ship-directory:latest --build-arg SHIP_REF=feature/linux-broker-ci .`).

## Quick start

```yaml
services:
  ship-directory:
    image: joshlove007/ship-directory:latest
    container_name: ship-directory
    hostname: dc1
    restart: unless-stopped
    environment:
      SD_REALM: home.lan          # your directory's name; it can't be changed later
      SD_FIRST_USER: alice        # optional: a first person, who is also a SHIP admin
    ports: ["389:389", "636:636"]  # if your NAS uses these, publish others, like "3890:389" and "6360:636"
    volumes: ["ship-directory:/data"]
volumes:
  ship-directory:
```

1. `docker compose up -d`. The first start makes the domain (about a minute). `docker logs ship-directory` says when it's up.
2. In SHIP's setup, choose the broker, copy the pairing command and run it where the container runs:
   `docker exec ship-directory ship-broker enroll <token from SHIP>`. SHIP shows the directory as connected within seconds.
3. Alice's first password is in the container: `docker exec ship-directory cat /data/secrets/users/alice.password`. She
   must change it when she first signs in to SHIP.

That's the default, **Directory for apps**: it publishes only LDAP and LDAPS, needs no special network, and Windows PCs
can't join it. If you want Windows PCs to join, and Group Policy, see [the full domain controller](#full-domain-controller).

## What you get

| | |
|---|---|
| **Samba AD** | A real Active Directory domain: accounts, groups, passwords and Kerberos, run by Samba 4 |
| **LDAPS on 636** (and StartTLS on 389) | With a certificate made on first start (a private CA you copy out and trust), or your own. Plain LDAP passwords are refused unless you turn that on |
| **The SHIP broker** | Pairs with SHIP like the Windows broker does, so SHIP's portal holds no directory password. It also holds the signing key for "Sign in with SHIP", so apps like HomePort can sign in through SHIP |
| **A starting structure** | OUs `People`, `Groups`, `SHIP Apps` and `Service Accounts`; the groups `SHIP Admins` and HomePort's six levels (`HomePort Admins`, `Co-Admins`, `Super Users`, `Power Users`, `Users`, `Guests`); a group `SHIP App Readers` for app accounts; a service account, `svc-ship`, for the broker |
| **One volume** | `/data` holds the domain, certificates, the broker's state and every secret. Back it up like you would a password manager |
| **A health check** | Samba answers LDAP, LDAPS has a certificate its CA vouches for, and the broker is running |

## Day to day

```sh
docker exec ship-directory ship-directory info                  # how apps connect to it
docker exec ship-directory ship-directory add-user bob          # a person; add --admin to make them a SHIP admin
docker exec ship-directory ship-directory add-app-account jellyfin   # a read-only account for an app
docker exec ship-directory ship-directory set-password bob      # a new random password they must change at next sign-in
docker cp ship-directory:/data/tls/ca.pem .                     # the certificate authority your apps and PCs trust
```

Most of the time you'll use SHIP's admin console instead of these.

### Connecting an app

`ship-directory add-app-account <app>` (or SHIP's own *Connect an app* page) makes `CN=app-<app>,OU=SHIP Apps,DC=home,DC=lan` with a random password in
`/data/secrets/apps/<app>.password`. Give the app:

- **LDAP URL:** `ldaps://<your server's address>:636`. The address must be one of the certificate's names: add it with
  `SD_LDAPS_NAMES` (for example `nas.lan,192.168.1.10`) and restart.
- **Base DN:** `DC=home,DC=lan` (yours follows `SD_REALM`). **Users:** `(&(objectClass=user)(sAMAccountName=%s))`.
- **The CA certificate** (`ca.pem`, above), so the app trusts the directory's certificate.

An app account can read the directory like any signed-in person can, and can't change anyone else's account. To let only some
people in, point the app at a group (HomePort uses `HomePort Users`).

SHIP refuses to sign app accounts in. The container tells its broker which OU and group hold them, by their objectGUIDs, in the
`AppAccounts` section of `/data/broker/policy.json`; if you delete and recreate either, put the new objectGUID there yourself.

## Settings

All optional. Set them as environment variables.

| Variable | Default | Meaning |
|---|---|---|
| `SD_REALM` | `home.lan` | The directory's DNS name, such as `home.lan` or `ad.example.com`. Needs two parts. **Can't be changed after the first start** |
| `SD_DOMAIN` | from the realm | The short (NetBIOS) name, up to 15 letters and digits |
| `SD_HOSTNAME` | `dc1` | This server's name in the directory. Set the container's `hostname` to match |
| `SD_PROFILE` | `apps` | `apps`: directory for apps. `dc`: full domain controller |
| `SD_FIRST_USER` | none | Makes this person on the first start, in the SHIP admin group, with a random password in `/data/secrets/users` |
| `SD_SHIP_ADMIN_GROUP` | `SHIP Admins` | The group whose members are SHIP admins (written into the broker's first `policy.json`) |
| `SD_SHIP_PUBLIC_URL` | none | SHIP's public address, if you want "Sign in with SHIP" set up in the first `policy.json` (it can be set later in SHIP) |
| `SD_LDAPS_NAMES` | none | More names or addresses for the certificate, comma separated: how apps reach the directory |
| `SD_TLS_CERT_FILE`, `SD_TLS_KEY_FILE`, `SD_TLS_CA_FILE` | none | Your own certificate for LDAPS (all three, as files in the container). Otherwise one is made and kept in `/data/tls` |
| `SD_ADMIN_PASSWORD_FILE` | none | The Administrator's password for the first start (a Docker secret). Otherwise a random one is in `/data/secrets/administrator.password` |
| `SD_ALLOW_PLAIN_LDAP_BIND` | `false` | `true` lets apps send passwords over plain LDAP on 389. Only on a network you trust |
| `SD_DNS_FORWARDER` | the container's resolver | Where names the directory doesn't own are looked up |
| `SD_HOST_IP` | detected | The directory's own address (full domain controller) |

The volume's file system must support extended attributes and ACLs (Docker's own volumes, ext4, xfs and btrfs do; NFS and
some network mounts don't). `TZ` sets the time zone for logs.

## Full domain controller

The default publishes two ports and keeps out of your network's way. **Full domain controller** also serves DNS, Kerberos, file
sharing (SMB), the global catalog and the rest, so Windows PCs can join the domain, people sign in to them with their SHIP
password, and Group Policy works.

What it costs: it needs **its own IP address**, because those ports (53, 88, 445 and more) are ones your server already uses.
That means a Docker *macvlan* network, and your server itself can't reach a macvlan container (or the other way round, which is
where SHIP's broker connects) until you add a small shim. You can switch later in either direction; the accounts stay.

You provide four things: an **IP address** for the directory, your **network** (subnet), your **router's address** and the
server's **network connection** (parent interface). [docs/full-domain-controller.md](docs/full-domain-controller.md) has the
compose file, the shim and joining a PC.

The same text SHIP's setup page shows is in [`shared/setup-profiles.json`](shared/setup-profiles.json).

## Is this safe?

It's built for a home lab, and honest about its limits:

- **Keep it away from the SHIP portal's own host if you can.** SHIP's design is that the web container holds no directory
  password, because a broker sits next to the directory. If the directory, the broker and the portal all run on one Docker host,
  someone who takes over that host gets all three. A separate small machine (a Raspberry Pi works) for this container is better.
  On one host it still keeps the portal credential-free; it just doesn't protect against the host being taken over.
- **The data volume is the secret.** It holds the domain database (password hashes), the CA key and the broker's keys, all with
  restrictive permissions, but anyone who can read the volume can read everything. Don't put it on a share others can read.
- The broker's service account `svc-ship` (in `Service Accounts`, which SHIP never signs anyone in from) is delegated exactly what
  SHIP does through it: in `People`, `Groups` and `SHIP Apps`, create and delete users and groups, reset passwords, change
  account attributes and group members; and in `CN=Users`, create groups (SHIP's Quick group box makes them there). It can't
  touch the Administrator, Domain Admins, other groups there, or anything else (the smoke test checks that). So **don't move
  administrators into `People`**. SHIP also limits where its console may act (`DirectLdap:AdminOus`, set to those three OUs).
- LDAP passwords are only accepted over TLS unless you turn that off.

## Updating

Pull a newer image and recreate the container: `docker compose pull && docker compose up -d`. The volume keeps everything.
SHIP and this image should be upgraded together (the broker and the portal must be the same version). The image's tags don't say
which SHIP it carries: `docker exec ship-directory cat /usr/share/ship-directory/ship-commit.txt` shows the commit its broker was
built from.

## Building it yourself

`docker build -t ship-directory .` builds the broker from SHIP's `main`, then adds Samba. `--build-arg SHIP_REF=<branch, tag or
commit>` picks another. Until the Linux broker is merged into `main`, use `--build-arg SHIP_REF=feature/linux-broker-ci`.
[`.github/workflows/image.yml`](.github/workflows/image.yml) builds and tests it, and publishes `joshlove007/ship-directory` to Docker
Hub for amd64 and arm64.

Only a `v*` tag publishes. A published image carries the SHIP release named by `SHIP_RELEASE` in the workflow.

## License

Apache 2.0, like SHIP. Samba is GPL-3.0 and is installed from the Debian packages.
