# Bitfocus Buttons — Containerized

A portable OCI/Docker image for the headless **Bitfocus Buttons 1.6.7** build.
Build once, push to any registry, run anywhere Docker or Podman runs.

## What's in here

| File | Purpose |
|------|---------|
| `Containerfile` | The image definition (Dockerfile syntax). |
| `entrypoint.sh` | Startup script: fixes volume permissions, provides a stable machine-id, handles first-run init, drops privileges, runs the app. |
| `docker-compose.yml` | One-command deploy with a persistent volume. |
| `.dockerignore` | Keeps the build context to just the app tarball. |
| `bitfocus-buttons-linux-x64-*.tar.gz` | The upstream app payload (build input). |

## How it works (and why these choices)

Bitfocus Buttons ships as a bundle of Go microservices + two Node runtimes
orchestrated by `watchdog-cli`. It is **self-contained except for two things it
expects from the OS**: PostgreSQL 17 and Redis.

- **Base image is Debian (bookworm).** The upstream binaries are Debian/Ubuntu
  builds and `processes.json` hardcodes the PostgreSQL path
  `/usr/lib/postgresql/17/bin/`. A RHEL/Rocky base would mismatch both. Debian +
  the official PGDG PostgreSQL 17 package line up exactly.
- **PostgreSQL 17 from the PGDG repo**, not Debian's default (which is older).
  Buttons runs and manages its *own* PostgreSQL instance on port 15432; we only
  need the binaries present at the expected path.
- **Runs as an unprivileged `buttons` user.** PostgreSQL refuses to run as root,
  and `watchdog-cli` spawns it, so the whole stack runs unprivileged. The
  entrypoint starts as root only to fix volume ownership, then drops down via
  `gosu`.
- **A stable machine-id** is generated on first run and persisted in the config
  volume (Debian slim ships none, and the app requires one).
- **Stale PostgreSQL socket locks are cleared on startup**, so an ungraceful stop
  (crash, force-kill, host reboot) can't wedge the database (see *Always stop the
  container gracefully* below).
- **`STOPSIGNAL SIGINT`** matches the upstream systemd unit so `docker stop`
  shuts PostgreSQL/Redis down cleanly.

All state — config, the PostgreSQL database, logs, downloaded modules — lives in
`/home/buttons/.config/bitfocus-buttons`, exposed as a volume.

## Build

Keep exactly one `*.tar.gz` in this directory, then:

```bash
podman build -t bitfocus-buttons:1.6.7 -f Containerfile .
# or, with Docker:
docker build -t bitfocus-buttons:1.6.7 -f Containerfile .
```

Resulting image is ~2.5 GB (the app payload alone is 1.5 GB).

## Run

### With compose (recommended)

```bash
docker compose up -d          # or: podman-compose up -d
```

Then open **http://<host>:4440** (HTTPS on 4443). First boot takes ~30 s while
PostgreSQL initializes.

### With plain docker/podman

```bash
docker volume create buttons-config
docker run -d --name bitfocus-buttons \
  --restart unless-stopped \
  --stop-signal SIGINT --stop-timeout 60 \
  -p 4440:4440 -p 4443:4443 \
  -v buttons-config:/home/buttons/.config/bitfocus-buttons \
  bitfocus-buttons:1.6.7
```

### Options

- **Change the port:** set `-e PORT=8000` (HTTPS becomes `PORT+3`). Remember to
  map the matching host ports.
- **Extra `watchdog-cli` flags** go as the command, e.g.
  `... bitfocus-buttons:1.7.1 --publicHostname buttons.example.com`.
- **Pick a configuration to import:** set `-e MIGRATE=<number>` for one boot —
  see [Upgrading to a new version](#upgrading-to-a-new-version).

### Using a host bind mount instead of a named volume

A named volume (above) is the simplest option. If you'd rather keep the data in
a specific host directory — e.g. to back it up in place — bind-mount that
directory to `/home/buttons/.config/bitfocus-buttons`:

```bash
mkdir -p /srv/buttons-data
docker run -d --name bitfocus-buttons \
  --restart unless-stopped \
  --stop-signal SIGINT --stop-timeout 60 \
  -p 4440:4440 -p 4443:4443 \
  -v /srv/buttons-data:/home/buttons/.config/bitfocus-buttons \
  bitfocus-buttons:1.6.7
```

In **Cockpit's Podman UI**, add a volume row with **Container path** exactly
`/home/buttons/.config/bitfocus-buttons` (setting it to `/` overmounts the whole
container root filesystem and the container dies with a `/dev/null` error), and a
dedicated **Host path** (not your whole `$HOME`).

Things to know about bind mounts:

- **Container path must be exactly `/home/buttons/.config/bitfocus-buttons`.**
  That is the only directory the app persists.
- **SELinux:** on an Enforcing system, add `:z` to the mount
  (`-v /srv/buttons-data:/home/buttons/.config/bitfocus-buttons:z`), or set the
  SELinux option to *shared* in Cockpit. Without it the container gets
  "Permission denied" and can't even read the directory. Not needed if SELinux
  is Permissive/Disabled.
- **Rootless ownership:** under rootless Podman the app's `buttons` user (UID
  1000 in the container) maps to a high host subuid (e.g. `525287`), so the files
  in your host directory show up owned by that number, not your user. That's
  normal. To read or back them up from the host, use
  `podman unshare ls /srv/buttons-data` (or `sudo`). If you need the files owned
  by your own host user instead, run the container with `--userns=keep-id`
  (Cockpit's dialog doesn't expose this — use the CLI or a Quadlet unit).

### Always stop the container gracefully

Stop with Cockpit's **Stop** button or `docker stop` / `podman stop` — these send
`SIGINT`, which lets PostgreSQL and Redis shut down cleanly. **Avoid Force-kill.**
A hard kill leaves PostgreSQL's socket lock file (`.s.PGSQL.15432.lock`) behind in
the data directory; because that file lives on the persistent volume/bind mount
and records a PID, a restart (where PIDs reset) can collide with an unrelated live
PID and PostgreSQL refuses to start with *"lock file already exists"*. The
entrypoint now clears these stale socket files on every startup so this is
self-healing, but a clean stop is still the right habit.

## Distribute

The image is a standard OCI image — push it to any registry and it runs under
Docker or Podman on any x86-64 host:

```bash
podman tag bitfocus-buttons:1.6.7 registry.example.com/av/bitfocus-buttons:1.6.7
podman push registry.example.com/av/bitfocus-buttons:1.6.7
```

Or ship it as a file (no registry needed):

```bash
podman save bitfocus-buttons:1.6.7 | gzip > bitfocus-buttons-1.6.7.tar.gz
# on the target host:
docker load < bitfocus-buttons-1.6.7.tar.gz
```

## Maintaining future versions

The build is intentionally version-agnostic: the `Containerfile` copies whatever
single `*.tar.gz` is present. **To ship a new Buttons release:**

1. Drop the new `bitfocus-buttons-linux-x64-*.tar.gz` in this directory and
   remove the old one (keep exactly one tarball).
2. **Check the hardcoded PostgreSQL version.** Peek at `processes.json` inside
   the tarball:
   ```bash
   tar xzOf bitfocus-buttons-linux-x64-*.tar.gz bitfocus-buttons-linux-x64/processes.json | grep POSTGRES_PATH
   ```
   If it still says `.../postgresql/17/bin/`, no change needed. If the major
   version bumped (e.g. 18), change `postgresql-17` in the `Containerfile` to
   match.
3. Rebuild with the new version tag, and bump the `image:` tag in
   `docker-compose.yml`:
   ```bash
   podman build -t bitfocus-buttons:<new-version> -f Containerfile .
   ```
4. Deploy: stop the old container, start the new image against the **same
   volume**, then follow *Upgrading to a new version* below.

### Upgrading to a new version

From 1.7.x on, Buttons keeps a **separate master database per version**
(`database-1_7_1`, `database-1_6_7`, …) and will not guess which one to carry
forward. The first boot of a new version against an existing volume therefore
stops with:

```
Configurations you can import (use --migrate <number> with the number shown):
 * 1: database-1_6_7 (v1.6.7+5637-stable-cab608da)
This is your first time running version 1.7.1+... of Buttons.
Inhibiting further progress due to SQL migration or config options to be set
```

The container exits 0 and (with `restart: unless-stopped`) loops on that message.
That is expected — it's waiting for you to choose. To answer it:

1. Read the numbered list from the logs (`podman logs bitfocus-buttons`).
2. Start the container once with `MIGRATE` set to that number — `MIGRATE=0`
   starts the new version with an empty configuration instead:

   ```bash
   podman run -d --name bitfocus-buttons \
     --restart unless-stopped \
     --stop-signal SIGINT --stop-timeout 60 \
     -p 4440:4440 -p 4443:4443 \
     -e MIGRATE=1 \
     -v buttons-config:/home/buttons/.config/bitfocus-buttons \
     bitfocus-buttons:1.7.1
   ```

   With compose, uncomment `MIGRATE:` under `environment:` and `up -d`.
3. Once it boots and the import looks right, **remove `MIGRATE`** and recreate
   the container. The flag is only consulted while a choice is pending, but a
   stale number left in place means the *next* upgrade would silently
   auto-import whatever lands at that position in its list.

The importing is non-destructive — the older version's database is copied, not
moved — so rolling back to the previous image tag still finds its own data.

> The entrypoint only injects `--migrate 0` by itself on a genuinely empty
> volume (no `.docker-initialized` marker), so an upgrade never wipes data
> without you asking for it.

> **Tip:** Always keep the source `.tar.gz` for each version you've deployed, so
> you can rebuild or roll back. Rollback = run the previous image tag against the
> volume (do this cautiously if the newer version already migrated the DB
> schema; back the volume up first — see below).

## Backups

Back up the single volume and you've backed up everything:

```bash
docker run --rm -v buttons-config:/data -v "$PWD":/backup alpine \
  tar czf /backup/buttons-config-backup.tar.gz -C /data .
```

## Known limitations

- **No physical Stream Deck / USB surface support.** USB passthrough into a
  container is host-specific and not portable, so this image is meant for
  network use: the web editor, Satellite surfaces, Companion Satellite, and
  network-controlled devices. (If you ever need local USB on a single fixed
  host, add `--device` mappings and the udev rules — but that defeats "deploy
  anywhere.")
- **mDNS/Bonjour discovery** is limited inside containers. Reaching devices by
  IP works; auto-discovery across the container boundary may not.
- **x86-64 only** — the upstream tarball is `linux-x64`.
