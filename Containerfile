# syntax=docker/dockerfile:1
#
# Bitfocus Buttons — headless, containerized.
#
# The upstream tarball is a Debian/Ubuntu build: the Go/Node binaries are linked
# against Debian glibc/libstdc++ and processes.json hardcodes the PostgreSQL path
# /usr/lib/postgresql/17/bin/. So the base image MUST be Debian, and PostgreSQL
# must come from the official PGDG repo (matching that path exactly).
#
# The app bundles its own Node 18 + Node 22 runtimes and every Go microservice;
# from the OS it only needs: PostgreSQL 17, Redis, and a couple of shared libs.

FROM debian:bookworm-slim

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=en_US.UTF-8 \
    HOME=/home/buttons \
    PORT=4440 \
    LISTEN_ADDRESS=0.0.0.0

# --- OS dependencies -------------------------------------------------------
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        ca-certificates curl gnupg gosu locales \
        libudev1 libstdc++6 libgcc-s1; \
    # PostgreSQL 17 from the official PGDG repository (Debian default is older)
    install -d /usr/share/postgresql-common/pgdg; \
    curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
        -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc; \
    echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] http://apt.postgresql.org/pub/repos/apt bookworm-pgdg main" \
        > /etc/apt/sources.list.d/pgdg.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends postgresql-17 redis-server; \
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
RUN set -eux; \
    tar xzf /tmp/*.tar.gz --strip-components=1 -C /opt/bitfocus-buttons; \
    rm -f /tmp/*.tar.gz; \
    chown -R buttons:buttons /opt/bitfocus-buttons

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

# Persisted config, database, logs and downloaded modules live here.
VOLUME ["/home/buttons/.config/bitfocus-buttons"]

# HTTP editor + HTTPS (HTTP port + 3)
EXPOSE 4440 4443

# The systemd unit shipped upstream stops the app with SIGINT; match that so
# `docker stop` shuts PostgreSQL/Redis down cleanly instead of SIGKILL.
STOPSIGNAL SIGINT

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
