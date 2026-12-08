# docker-fog

A single-container [FOG Project](https://github.com/FOGProject/fogproject) imaging server (FOG 1.6.x on Debian trixie), served over **HTTPS only**.

Everything FOG needs runs inside the container under [supervisord](http://supervisord.org/): MariaDB, Apache + PHP-FPM, TFTP, FTP, NFS and the FOG services (multicast, replication, scheduler...).

- **No privileged mode by default**: images are exported with [unfs3](https://github.com/unfs3/unfs3), a userland NFS server.
- **Self-configuring**: the FOG installer runs inside the container with your hostname and address. It creates a CA and certificates, and builds iPXE with that CA.
- **Persistent**: the database, images, boot files, snapins and certificates are stored in volumes.
- **Unique secrets**: no key is shipped in the image. The CA, certificates and SSH keys are generated for each deployment.
- **Upgrade-safe**: a new image keeps your CA and migrates the database automatically.

DHCP is **not** provided: configure your existing DHCP server as described in [Boot files](#boot-files).

## Contents

- [Quick start](#quick-start)
- [Boot files](#boot-files)
- [Configuration](#configuration)
- [Upgrading](#upgrading)
- [Networking](#networking)
- [NFS server](#nfs-server)
- [Building](#building)
- [Troubleshooting](#troubleshooting)

---

## Quick start

```sh
curl -O https://raw.githubusercontent.com/Cpasjuste/docker-fog/main/compose.yaml
# set HOST_ADDRESS and the passwords, in compose.yaml or in a .env file next to it
docker compose up -d
docker compose logs -f   # wait for "[docker-fog] all done, fog is ready"
```

Then open `https://<HOST_NAME>/fog/` and log in as `fog` / `WEB_PASSWORD`.

The first start of a new container takes a few minutes: the installer runs and iPXE is built. Restarting the same container is fast.

Example `.env`:

```env
HOST_NAME=fog
HOST_ADDRESS=192.168.1.10
INTERFACE_NAME=eth0
WEB_PASSWORD=changeme
MYSQL_PASSWORD=changemeSql
STORAGE_PASSWORD=changemeStorage
```

---

## Boot files

Point your DHCP server at the FOG server:

| DHCP option | Value |
|-------------|-------|
| 66 (`next-server`) | `HOST_ADDRESS` |
| 67 (`filename`), UEFI clients, with or without Secure Boot | `snponly.efi` (or `ipxe.efi`) |
| 67 (`filename`), BIOS / legacy clients | `undionly.kpxe` |

These are FOG's own iPXE builds, with your CA embedded, so they can boot over HTTPS.

> **Do not use the `secureboot/*-shim*.efi` files** (for example `secureboot/snponly-shimx64.efi`). They load upstream's signed iPXE, which cannot trust FOG's private CA, and the boot fails at `boot.php` with `Operation not supported (https://ipxe.org/3c16e283)`.

**Secure Boot**: `snponly.efi` is signed with FOG's own Secure Boot key, stored in the `pki` volume. Enroll that key once on each client, see [FOG Secure Boot netboot](https://docs.fogproject.org/en/latest/secure-boot-netboot). Clients without Secure Boot ignore the signature.

---

## Configuration

### Environment variables

| Variable           | Default            | Description |
|--------------------|--------------------|-------------|
| `HOST_NAME`        | `fog`              | Server hostname, used for the web UI URL and in the certificates. Clients must be able to resolve it. |
| `HOST_ADDRESS`     | `192.168.0.1`      | Server LAN IP address, used for TFTP, FTP, NFS and in the certificates. |
| `INTERFACE_NAME`   | `eth0`             | Network interface used for multicast, WOL and NFS monitoring. With host networking, this is the **host** interface name. |
| `WEB_PASSWORD`     | `password`         | Password of the `fog` web UI user. |
| `MYSQL_PASSWORD`   | `dockerfogsql`     | Password of the `fogmaster` MariaDB user. |
| `STORAGE_PASSWORD` | `dockerfogstorage` | Password of the `fogproject` system user (storage node: FTP, SSH, NFS). **Alphanumeric only.** |
| `USE_UNFS3`        | `true`             | `true`: userland NFS server (unfs3). `false`: `nfs-kernel-server`, see [NFS server](#nfs-server). |

These values are applied to the FOG configuration and database on every start: to change one, edit it and restart the container.

> `HOST_NAME` and `HOST_ADDRESS` are written into the certificates when the CA is created. To change them later, empty the `pki` volume: a new CA is created and iPXE is rebuilt. Clients that trust the old CA must then be updated.

### Volumes

| Path               | Content |
|--------------------|---------|
| `/var/lib/mysql`   | FOG database |
| `/images`          | Captured and deployed images (a bind mount is recommended) |
| `/tftpboot`        | Boot files, including the iPXE builds with your CA |
| `/opt/fog/snapins` | Snapins |
| `/etc/fog/pki`     | CA, web, client and Secure Boot certificates, and FOG's SSH key. **Back it up.** |

Empty `/var/lib/mysql` and `/images` volumes are filled with the default content of the image. An empty `/etc/fog/pki` volume starts a new installation with a new CA.

Logs of all services are written to `/opt/fog/log` inside the container.

### Reverse proxy

The web UI can be published through a reverse proxy with **TLS passthrough**: the clients must see FOG's own certificate. Example Traefik labels are included, commented out, in [`compose.yaml`](compose.yaml).

---

## Upgrading

```sh
docker compose pull
docker compose up -d
```

When a container starts for the first time on existing volumes (after an upgrade or any recreation), or when the FOG version differs from the one recorded in the `pki` volume, the installer runs again **with the existing CA**:

- clients keep trusting the same CA, and the certificates published to them are refreshed from the `pki` volume;
- the database schema is migrated;
- iPXE is rebuilt with your CA, and the Secure Boot files are signed again with your key.

This takes a few minutes. Restarting the same container skips it.

`docker stop` shuts the services down cleanly, MariaDB last. The compose files allow 60 seconds for this (`stop_grace_period`). With `docker run`, use `--stop-timeout 60`.

---

## Networking

| Mode | Multicast | Notes |
|------|:---------:|-------|
| **host** | ✅ | The container uses the host network stack: the ports below must be free on the host. See [`compose.debug-host.yaml`](compose.debug-host.yaml). |
| **macvlan** | ✅ | The container gets its own IP and MAC address on the LAN. |
| **bridge** | ❌ | Only the published ports are reachable. See [`compose.yaml`](compose.yaml). |

### Host

```yaml
services:
  fog:
    image: cpasjuste/fog:latest
    network_mode: host
    # environment and volumes: same as compose.yaml, no "ports" section
```

### Macvlan

```yaml
services:
  fog:
    image: cpasjuste/fog:latest
    # environment and volumes: same as compose.yaml, no "ports" section
    # HOST_ADDRESS must be the ipv4_address below
    networks:
      lan:
        ipv4_address: 192.168.1.10

networks:
  lan:
    driver: macvlan
    driver_opts:
      parent: eth0          # host interface
    ipam:
      config:
        - subnet: 192.168.1.0/24
          gateway: 192.168.1.1
```

> With macvlan, the Docker host itself cannot reach the container's address (a Linux macvlan limitation). Other machines on the LAN are not affected.

### Ports

| Port            | Service | Bridge | Notes |
|-----------------|---------|:------:|-------|
| 443/tcp         | HTTPS (web UI, iPXE) | ✅ | |
| 21/tcp          | FTP | ✅ | |
| 69/udp          | TFTP | ✅ | |
| 111/tcp         | rpcbind | ✅ | |
| 2049/tcp        | NFS | ✅ | |
| 20048/tcp       | mountd | ✅ | unfs3 only |
| 32765, 32767    | statd / mountd | — | nfs-kernel-server only |
| 55000-60000/udp | udpcast (multicast) | ❌ | host / macvlan only |

FOG also uses SSH internally to manage its storage node. The container's sshd only listens on `127.0.0.1:2222`, so port 22 stays free for the host.

---

## NFS server

| Mode | `USE_UNFS3` | Privileged | Notes |
|------|-------------|------------|-------|
| **unfs3** (default) | `true` | no | Userland server: NFS on 2049/tcp, mountd on 20048/tcp. |
| **nfs-kernel-server** | `false` | **yes** | The standard FOG setup. Needs `privileged: true` and the `/lib/modules:/lib/modules:ro` volume to load the kernel modules. mountd on 32767, statd on 32765. |

`/images` is exported read-only (deploy) and `/images/dev` read-write (capture).

---

## Building

```sh
# development image (cpasjuste/fog:dev), host networking
docker compose -f compose.debug-host.yaml up -d --build

# development image, bridge networking
docker compose -f compose.debug-bridge.yaml up -d --build

# plain build, optionally choosing the FOG release
docker build --build-arg FOG_VERSION=1.6.1 -t cpasjuste/fog:dev .
```

For local settings, copy [`.env.example`](.env.example) to `.env` (ignored by git) and uncomment what you need. Docker compose loads it automatically. The debug compose files also read these build settings from it:

| Variable        | Default             | Description |
|-----------------|---------------------|-------------|
| `IMAGE_NAME`    | `cpasjuste/fog:dev` | Tag of the built image |
| `FOG_VERSION`   | `1.6.1`             | [FOG release tag](https://github.com/FOGProject/fogproject/tags) to build |
| `UNFS3_VERSION` | `0.11.0`            | [unfs3 release](https://github.com/unfs3/unfs3/releases) to build |

### How the image works

```
build : install dependencies → build unfs3 → download FOG
        → installfog.sh with placeholder settings
        → delete generated secrets (PKI, SSH keys) → snapshot database and /images

start : restore empty volumes (database, /images)
        write the settings into .fogsettings
        installfog.sh, when needed:
          empty pki volume           → new CA, iPXE built with it
          new container / new FOG    → existing CA kept, schema migrated, iPXE rebuilt
        apply the settings to config.class.php and the database
        supervisord → NFS server → FOG services
```

| File | Role |
|------|------|
| [`Dockerfile`](Dockerfile) | Image build |
| [`resources/entry.sh`](resources/entry.sh) | Entrypoint: installer runs, runtime configuration, service start and stop |
| [`resources/supervisord.conf`](resources/supervisord.conf) | Service definitions |
| [`resources/fogsettings`](resources/fogsettings) | FOG installer answers, with placeholders replaced at start |
| [`resources/sshd.conf`](resources/sshd.conf) | Internal sshd settings (`127.0.0.1:2222`) |
| [`resources/systemctl`](resources/systemctl) | No-op `systemctl` stub, so the FOG installer runs without systemd |

---

## Troubleshooting

| Problem | Solution |
|---------|----------|
| Certificate errors on clients | Check that `HOST_NAME` resolves to `HOST_ADDRESS` from the clients. If either value changed after the CA was created, empty the `pki` volume. |
| iPXE fails at `boot.php` with `Operation not supported (https://ipxe.org/3c16e283)` | The client booted a `secureboot/*-shim*.efi` file: set DHCP option 67 to `snponly.efi`, see [Boot files](#boot-files). |
| Multicast does not start | Use host or macvlan networking, and check `INTERFACE_NAME`. |

Useful commands:

```sh
docker exec fog supervisorctl status          # service status
docker exec fog ls /opt/fog/log               # available logs
docker exec fog tail -f /opt/fog/log/<file>   # follow a log
```
