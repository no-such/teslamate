# Easy TeslaMate

Quickly deploy a hardened [TeslaMate](https://github.com/teslamate-org/teslamate) stack (tested on Ubuntu and macOS):

- automatic HTTPS for `localhost` and public domains with Zstd/Gzip compression,
- automatic 30-character password with optional 2FA (TOTP) via [Lock](https://github.com/no-such/lock),
- minimal hardened containers (MQTT disabled, dropped capabilities, `no-new-privileges`, isolated internal DB network, log rotation),
- optional Cloudflare tunnel (no public IP or open ports 80/443 required),
- support for Chinese market vehicles and rollback-safe Postgres major upgrades.

| Access mode       | Domain required  | Open ports | Requirements                                                                               |
|-------------------|------------------|------------|--------------------------------------------------------------------------------------------|
| Localhost         | No               | 80, 443¹   | Linux with Docker Engine, or macOS with Docker Desktop (privileged ports enabled) / Colima |
| Public direct     | Yes (DNS A/AAAA) | 80, 443    | Public server with DNS record pointing to its IP                                           |
| Cloudflare tunnel | Yes (in CF)      | None       | Domain in Cloudflare², tunnel token                                                        |

*¹ Bound to `127.0.0.1` only.*
*² Free Cloudflare Universal SSL certificates cover one subdomain level (`teslamate.example.com`, not `a.b.example.com`).*

## Installation

1. On macOS, install and start Docker Desktop (enable *Settings → Advanced → Allow privileged port mapping* for `localhost` ports 80/443) or Colima. On Linux, Docker Engine is installed automatically if missing.

2. Create a directory for the stack:
   ```bash
   mkdir -p ~/teslamate
   ```

3. *(Optional, Cloudflare tunnel)* In Cloudflare Zero Trust (*Networks → Connectors*), create a `Cloudflared` tunnel and copy only its token (after `--token`). Do not run the shown command or add a public hostname yet.

4. Run the installer from the stack directory (to migrate a backup from another host, copy its `settings.env` and the backup as `~/teslamate/database.tmp` first):
   ```bash
   cd ~/teslamate
   bash -c "$(curl -fsSL https://github.com/no-such/teslamate/raw/master/install.sh)"
   ```

5. *(Optional, Cloudflare tunnel)* Once the connector appears online in Cloudflare, add a public hostname for your domain pointing to HTTP service `caddy:80`.

> **Localhost HTTPS:** Caddy signs `localhost` with an internal CA. If your browser blocks WebSockets (`wss://localhost`), export and trust it:
> ```bash
> docker compose --file services.yml cp caddy:/data/caddy/pki/authorities/local/root.crt ./caddy-local-root.crt
> ```
> On macOS: `sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain ./caddy-local-root.crt` and restart the browser.

## Under the hood

The installer creates two owner-only (`0600`) files in `~/teslamate/`: `settings.env` (configuration and secrets; `TIMEZONE` defaults to the host timezone or `UTC`) and `services.yml` (Docker Compose stack).

```mermaid
flowchart LR
    U[Browser] -->|Direct HTTPS| C[caddy + lock]
    U -->|Cloudflare Tunnel| CF[cloudflared] --> C
    C -->|/| TM[teslamate]
    C -->|/grafana/| G[grafana]
    TM --> DB[(postgres)]
    G --> DB
```

`database` and `grafana` run on an isolated `internal: true` Docker network with no outbound internet access. Named volumes (`caddy-data`, `grafana`, `database`) store all state. During database restores, backups are loaded into a staging database before atomically swapping over (leaving the live database untouched on error); during Postgres major upgrades, existing cluster files and `services.yml` are preserved for automatic rollback if restore fails.

## Maintenance

- **Upgrade the stack:** re-run step 4 and confirm `Keep these settings?`, or run non-interactively:
  ```bash
  bash -c "$(curl -fsSL https://github.com/no-such/teslamate/raw/master/install.sh)" _ --yes
  ```
  Existing password and 2FA are preserved, and active browser sessions stay valid unless the `caddy` container or Lock image is updated.
- **Change settings or rotate credentials:** re-run step 4 and answer `n` to `Keep these settings?` (or edit `settings.env` — e.g., `TIMEZONE`, `TOTP`, or clear `PASSWORD_HASH=` — then re-run step 4). `ENCRYPTION_SECRET` and `DATABASE_PASSWORD` are preserved. Rotating password or 2FA invalidates active sessions.
- **Custom 2FA secret:** set `TOTP` in `settings.env` to a Base32 secret (>=128 bits, e.g., `openssl rand -base64 96 | tr -dc 'A-Z2-7' | head -c 32`) or leave it empty to disable 2FA, then re-run step 4.
- **View logs:**
  ```bash
  docker compose --file services.yml logs --tail 100 --follow
  ```
- **Backup the database** (keep the backup and a copy of `settings.env` together — OAuth tokens are encrypted with `ENCRYPTION_SECRET`):
  ```bash
  (umask 077; docker compose --file services.yml exec -T database pg_dump -U teslamate teslamate > ./database.bck.tmp && mv -f ./database.bck.tmp ./database.bck)
  ```
- **Restore a backup:** copy it to `~/teslamate/database.tmp` and re-run step 4 (`database.tmp` is deleted after a successful restore).

## Uninstallation / Purge

Stop and remove containers (keeping data volumes):

```bash
docker compose --file services.yml down --remove-orphans
```

Purge everything (containers, volumes, and local files):

```bash
docker compose --file services.yml down --volumes --remove-orphans
cd ~ && rm -rf -- ~/teslamate
```

If you used a Cloudflare tunnel, delete it in the Cloudflare dashboard as well.
