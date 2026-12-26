# syntax=docker/dockerfile:1
#
# Bitfocus Buttons — headless, containerized.
#
# The upstream tarball needs glibc >= 2.34 and PostgreSQL 17. watchdog-cli looks
# for PostgreSQL in its standard location (/usr/lib/postgresql/17/bin on Debian);
# we also set POSTGRES_PATH explicitly so a future change in that lookup can't
# silently break the container. PostgreSQL must come from the official PGDG repo.
#
# The app bundles its own Node 22 + Node 26 runtimes and every Go microservice;
# from the OS it only needs: PostgreSQL 17, Valkey, and a few shared libs
# (Node 26 additionally links libatomic.so.1).

FROM debian:trixie-slim

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=en_US.UTF-8 \
    HOME=/home/buttons \
    PORT=4440 \
    LISTEN_ADDRESS=0.0.0.0 \
    POSTGRES_PATH=/usr/lib/postgresql/17/bin

# --- OS dependencies -------------------------------------------------------
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        ca-certificates curl gnupg gosu locales \
        libudev1 libstdc++6 libgcc-s1 libatomic1; \
    # PostgreSQL 17 from the official PGDG repository (Debian default is older)
    install -d /usr/share/postgresql-common/pgdg; \
    curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
        -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc; \
    echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] http://apt.postgresql.org/pub/repos/apt trixie-pgdg main" \
        > /etc/apt/sources.list.d/pgdg.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends postgresql-17 valkey-server; \
    # Generate the UTF-8 locale PostgreSQL's initdb needs
    sed -i 's/^# *\(en_US.UTF-8\)/\1/' /etc/locale.gen; \
    locale-gen; \
    # Stop Debian from auto-creating/starting its own PG cluster (Buttons runs its own)
    rm -rf /var/lib/postgresql/17/main; \
    apt-get clean; \
    rm -rf /var/lib/apt/lists/*

# --- Unprivileged runtime user --------------------------------------------
# PostgreSQL refuses to run as root, and watchdog-cli spawns it, so the whole
# stack runs as this user.
RUN useradd --create-home --home-dir /home/buttons --shell /bin/bash buttons

# --- Application payload ----------------------------------------------------
WORKDIR /opt/bitfocus-buttons
# .dockerignore keeps everything except the single *.tar.gz out of the context.
COPY *.tar.gz /tmp/
# From 1.10, Buttons ships a self-updater (app-updater in processes.json) that
# downloads new builds into <prefix>/versions/ and flips a <prefix>/current
# symlink — the layout upstream's install.sh creates for systemd installs. In a
# container the image is the unit of deployment: an in-place update would be
# lost on recreate and would drift the running app away from the image tag. So
# it's removed from processes.json by default; build with
# --build-arg ENABLE_UPDATER=1 to keep it. The edit uses the bundled Node 22.
ARG ENABLE_UPDATER=0
RUN set -eux; \
    # BuildKit lets the COPY wildcard above match nothing, so check here.
    set -- /tmp/*.tar.gz; \
    if [ "$#" -ne 1 ] || [ ! -f "$1" ]; then \
        echo "ERROR: put exactly one bitfocus-buttons-linux-x64-*.tar.gz next to the Containerfile (found: $*)" >&2; \
        exit 1; \
    fi; \
    tar xzf "$1" --strip-components=1 -C /opt/bitfocus-buttons; \
    rm -f "$1"; \
    if [ "$ENABLE_UPDATER" != "1" ]; then \
        ./runtimes/node22/bin/node -e ' \
            const fs = require("fs"); \
            const f = "processes.json"; \
            const d = JSON.parse(fs.readFileSync(f, "utf8")); \
            const n = d.processes.length; \
            d.processes = d.processes.filter(p => p.id !== "app-updater"); \
            fs.writeFileSync(f, JSON.stringify(d, null, "\t") + "\n"); \
            console.log(`processes.json: removed ${n - d.processes.length} updater entry`); \
        '; \
    fi; \
    chown -R buttons:buttons /opt/bitfocus-buttons

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

# Persisted config, database, logs and downloaded modules live here.
VOLUME ["/home/buttons/.config/bitfocus-buttons"]

# HTTP editor + HTTPS (HTTP port + 3), NMOS
EXPOSE 4440 4443 19004

# The systemd unit shipped upstream stops the app with SIGINT; match that so
# `docker stop` shuts PostgreSQL/Valkey down cleanly instead of SIGKILL.
STOPSIGNAL SIGINT

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]