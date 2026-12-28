# syntax=docker/dockerfile:1.29@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

############################
# Component versions
############################
# Global so the runtime stage can label the image with them. Each stage that
# uses one redeclares it (bare ARG), so each stage's cache only
# depends on its own versions.
#
# The image's own version (git tag vX.Y.Z) is independent of all of these:
# see "Versioning" in README.md.

# Components with no usable release tags are built from a branch, pinned to a
# full commit SHA. An unpinned branch HEAD would reach the weekly release
# unvetted, and infra deploys this image. Renovate's custom.github-commits
# datasource (renovate.json) lists the branch's commits with their committer
# dates: version=1.0.<date> sorts them in time, so each new commit is held 7
# days like any release before one weekly PR moves version and SHA together
# and automerges on green CI. branch= documents the branch and must be the
# repository's default branch, the one the datasource reads.
# Not tracked by Renovate (no release since 3.6): the tarball is checked
# against this SHA-256. Bump both together.
ARG BITLBEE_VERSION=3.6
ARG BITLBEE_SHA256=9f15de46f29b46bf1e39fc50bdf4515e71b17f551f3955094c5da792d962107e
# renovate: datasource=github-releases depName=just-containers/s6-overlay
ARG S6_OVERLAY_VERSION=3.2.3.0
# Matrix homeserver
# renovate: datasource=github-releases depName=matrix-construct/tuwunel
ARG TUWUNEL_VERSION=2.1.1
# Facebook Messenger and Instagram bridges (one release, two binaries)
# renovate: datasource=github-releases depName=mautrix/meta
ARG MAUTRIX_META_VERSION=0.2611.0
# Telegram bridge (needs the user's own API keys, see README.md)
# renovate: datasource=github-releases depName=mautrix/telegram
ARG MAUTRIX_TELEGRAM_VERSION=0.2611.0
# renovate: datasource=github-releases depName=mautrix/signal
ARG MAUTRIX_SIGNAL_VERSION=0.2611.0
# renovate: datasource=github-releases depName=mautrix/slack
ARG MAUTRIX_SLACK_VERSION=0.2611.0
# matrix2051 (Matrix client exposed as an IRC server) has no release tags;
# built from main, pinned as above
# renovate: datasource=custom.github-commits depName=progval/matrix2051 branch=main version=1.0.20260811200138
ARG MATRIX2051_VERSION=ef7f1ea7f6a036b0cb34f36fd41d4bdde5d71a7b

# Plugin versions — tracked by Renovate where release tags are available.
# EionRobb plugins (discord, teams, googlechat) only publish nightly-HASH tags, not semver,
# so they are built from master, pinned to a commit SHA as above.
# renovate: datasource=custom.github-commits depName=EionRobb/purple-discord branch=master version=1.0.20261204220543
ARG PURPLE_DISCORD_VERSION=b1e606e4c187f5aa9d89fd7d70254289a4f7e511
# renovate: datasource=custom.github-commits depName=EionRobb/purple-teams branch=master version=1.0.20261217031547
ARG PURPLE_TEAMS_VERSION=840530fbcb7acac22a4120fac44229c91f969944
# renovate: datasource=custom.github-commits depName=EionRobb/purple-googlechat branch=master version=1.0.20261204220119
ARG PURPLE_GOOGLECHAT_VERSION=ed160654c8f3d57cc88d65fd62ae1fd1e8cda91a
# renovate: datasource=github-tags depName=kensanata/bitlbee-mastodon
ARG BITLBEE_MASTODON_VERSION=v1.4.5
# renovate: datasource=github-releases depName=hoehermann/purple-gowhatsapp
ARG PURPLE_WHATSMEOW_VERSION=v1.28.0

############################
# build-base stage
############################
# Toolchain and -dev packages for every compiled component. No version ARG
# is in scope here, so a component bump never re-runs this layer. Each
# component below builds in its own stage, which declares only its own
# version ARGs (an ARG change invalidates every RUN after it in a stage), and
# installs into /out. A Renovate bump then rebuilds one stage, and
# independent stages build in parallel.
#
# Every stage builds for the platform it runs on: CI builds each arch on a
# native runner; a local build for another arch runs under QEMU.
#
# Every stage starts from debian:13-slim, a version tag, not a codename or
# stable-*: Renovate dates a version tag's builds (Docker Hub), so even a
# digest update waits out its age gate, and Debian 14 arrives as a major
# update, 30 days after Debian's release (endoflife.date, renovate.json),
# instead of a silent switch. The packages the build stages
# took from buildpack-deps (git, xz-utils, ...) are installed below.
FROM debian:13-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS build-base

ENV DEBIAN_FRONTEND=noninteractive
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
WORKDIR /build

# hadolint ignore=DL3008
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    apt-get update && apt-get install -y --no-install-recommends \
    # Build tools
    autoconf automake build-essential cmake gcc git libtool libtool-bin make pkg-config \
    # Protocol libraries
    libglib2.0-dev libotr5-dev libpurple-dev \
    libgnutls28-dev libjson-glib-dev libnss3-dev libssl-dev libgcrypt20-dev libgcrypt-dev \
    # Media libraries
    libpng-dev libwebp-dev libgdk-pixbuf-xlib-2.0-dev libopusfile-dev \
    librsvg2-bin imagemagick \
    # Additional dependencies
    libolm-dev libprotobuf-c-dev protobuf-c-compiler libqrencode-dev \
    libmarkdown2-dev libsqlite3-dev \
    # Utilities (jq reads the release digest the tuwunel download is checked against)
    curl ca-certificates golang gettext zstd jq \
    # The s6-overlay tarballs are .tar.xz
    xz-utils

# Every download in the stages built on this one retries any failure, HTTP
# errors included: GitHub's release downloads fail now and then with an HTTP
# 618, which curl's plain --retry doesn't retry.
COPY <<'EOF' /root/.curlrc
retry = 5
retry-all-errors
retry-delay = 10
EOF

# fetch-commit DIR URL SHA checks out one pinned commit (git clone --branch
# takes no SHA). A pinned SHA that vanished (upstream force-push) fails here.
COPY --chmod=755 <<'EOF' /usr/local/bin/fetch-commit
#!/bin/sh
set -e
git init -q "$1"
git -C "$1" fetch -q --depth=1 "$2" "$3"
git -C "$1" -c advice.detachedHead=false checkout -q FETCH_HEAD
EOF

############################
# matrix2051-builder stage
############################
# The release bundles ERTS and OTP's crypto NIF, which are arch-specific.
FROM debian:13-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS matrix2051-builder

ARG MATRIX2051_VERSION

ENV DEBIAN_FRONTEND=noninteractive \
    MIX_ENV=prod
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
WORKDIR /build

# hadolint ignore=DL3008
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    apt-get update && apt-get install -y --no-install-recommends \
      elixir erlang-nox erlang-dev ca-certificates git

RUN git init -q matrix2051 && \
    git -C matrix2051 fetch -q --depth=1 \
      https://github.com/progval/matrix2051.git "${MATRIX2051_VERSION}" && \
    git -C matrix2051 -c advice.detachedHead=false checkout -q FETCH_HEAD

WORKDIR /build/matrix2051
# Fixes carried in this image (git apply fails the build if upstream changes
# that code):
# - backlog-timeline-state: on connect, also read state events from the sync
#   timeline, where spec-compliant servers such as tuwunel put a small room's
#   alias and members.
# - temporary-connections: a closed client's connection supervisor is never
#   restarted; restarting it on the dead socket made matrix2051 drop every
#   other client (upstream: progval/matrix2051#100).
# - device-id: a device-id=ID option in the GECOS logs in with that device_id,
#   so the homeserver reuses one device instead of creating one per connection
#   (upstream: progval/matrix2051#101).
COPY patches/matrix2051-*.patch /build/patches/
RUN git apply /build/patches/matrix2051-*.patch

# Listen on 127.0.0.1 only (upstream binds every interface): stunnel is the
# only way in, so plaintext IRC is never exposed, same as BitlBee. Guarded so
# an upstream change fails the build instead of silently exposing the port.
RUN grep -q '^      :inet6,$' lib/irc_server.ex && \
    sed -i 's/^      :inet6,$/      ip: {127, 0, 0, 1},/' lib/irc_server.ex && \
    mix local.hex --force && \
    mix local.rebar --force && \
    mix deps.get --only prod && \
    mix release --path /opt/matrix2051

############################
# bitlbee stage
############################
FROM build-base AS bitlbee

# Inherited from build-base; repeated for hadolint, which doesn't follow FROM
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ARG BITLBEE_VERSION
ARG BITLBEE_SHA256
RUN curl -fsSL -o bitlbee.tar.gz "https://get.bitlbee.org/src/bitlbee-${BITLBEE_VERSION}.tar.gz" && \
    echo "${BITLBEE_SHA256}  bitlbee.tar.gz" | sha256sum -c - && \
    tar xf bitlbee.tar.gz

# Installed twice: into /usr/local, where the mastodon stage builds against
# its headers, and into /out for the image.
WORKDIR /build/bitlbee-${BITLBEE_VERSION}
RUN LDFLAGS="-lgcrypt" ./configure \
      --jabber=1 \
      --otr=1 \
      --purple=1 \
      --strip=1 \
      --ssl=gnutls \
      --systemdsystemunitdir=no && \
    make -j"$(nproc)" && \
    make install install-bin install-doc install-dev install-etc install-plugin-otr && \
    make install install-bin install-doc install-etc install-plugin-otr DESTDIR=/out

############################
# mastodon stage
############################
FROM bitlbee AS mastodon

ARG BITLBEE_MASTODON_VERSION
WORKDIR /build
RUN git clone -q --depth=1 --single-branch --branch "${BITLBEE_MASTODON_VERSION}" \
      https://github.com/kensanata/bitlbee-mastodon.git

# /out still holds BitlBee from the parent stage: start it empty
WORKDIR /build/bitlbee-mastodon
RUN rm -rf /out && \
    ./autogen.sh && \
    ./configure && \
    make -j"$(nproc)" && \
    make install DESTDIR=/out

############################
# EionRobb plugin stages
############################
FROM build-base AS purple-discord
ARG PURPLE_DISCORD_VERSION
RUN fetch-commit purple-discord https://github.com/EionRobb/purple-discord.git "${PURPLE_DISCORD_VERSION}" && \
    make -C purple-discord -j"$(nproc)" && \
    make -C purple-discord install DESTDIR=/out

FROM build-base AS purple-teams
ARG PURPLE_TEAMS_VERSION
RUN fetch-commit purple-teams https://github.com/EionRobb/purple-teams.git "${PURPLE_TEAMS_VERSION}" && \
    make -C purple-teams -j"$(nproc)" && \
    make -C purple-teams install DESTDIR=/out

FROM build-base AS purple-googlechat
ARG PURPLE_GOOGLECHAT_VERSION
RUN fetch-commit purple-googlechat https://github.com/EionRobb/purple-googlechat.git "${PURPLE_GOOGLECHAT_VERSION}" && \
    make -C purple-googlechat -j"$(nproc)" && \
    make -C purple-googlechat install DESTDIR=/out

############################
# whatsmeow stage
############################
FROM build-base AS whatsmeow

ARG PURPLE_WHATSMEOW_VERSION
RUN git clone -q --depth=1 --single-branch --recurse-submodules --shallow-submodules \
      --branch "${PURPLE_WHATSMEOW_VERSION}" https://github.com/hoehermann/purple-gowhatsapp.git purple-whatsmeow

# The build asks for whatsmeow "latest", whose API moves ahead of the plugin.
# Use the version the release was made with instead, from its committed go.mod.
# Guarded so a changed go.mod or go.mod.in fails the build.
RUN whatsmeow=$(awk '$1 == "go.mau.fi/whatsmeow" && $2 ~ /^v/ { print $2 }' purple-whatsmeow/go.mod) && \
    [ -n "${whatsmeow}" ] && \
    grep -q '^\s*go.mau.fi/whatsmeow latest$' purple-whatsmeow/go.mod.in && \
    sed -i "s|^\(\s*go.mau.fi/whatsmeow\) latest$|\1 ${whatsmeow}|" purple-whatsmeow/go.mod.in && \
    grep -q "go.mau.fi/whatsmeow ${whatsmeow}" purple-whatsmeow/go.mod.in && \
    echo "whatsmeow ${whatsmeow}"

RUN --mount=type=cache,target=/root/.cache/go-build \
    --mount=type=cache,target=/root/go/pkg/mod \
    cmake -S purple-whatsmeow -B whatsapp-build -DCMAKE_BUILD_TYPE=Release && \
    cmake --build whatsapp-build && \
    DESTDIR=/out cmake --install whatsapp-build --strip

############################
# downloads stage: prebuilt binaries
############################
# tuwunel ships zstd-compressed static binaries; x86_64-v1 runs on any x86_64 CPU.
# Every download is checked before use. Renovate bumps these versions, and a
# checksum pinned here would go stale with each bump, so each file is checked
# against what its release publishes: the mautrix bridges' sha256sums.txt, and
# for tuwunel, which publishes no checksum file, the SHA-256 GitHub records
# for the release asset (release API).
FROM build-base AS downloads

# Inherited from build-base; repeated for hadolint, which doesn't follow FROM
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ARG TARGETARCH
WORKDIR /build/dl
RUN mkdir -p /out/usr/local/bin

# fetch-mautrix REPO VERSION BINARY ARCH installs mautrix/REPO's release
# binary BINARY-ARCH as /out/usr/local/bin/BINARY, checked against the
# release's sha256sums.txt.
COPY --chmod=755 <<'EOF' /usr/local/bin/fetch-mautrix
#!/bin/sh
set -e
url="https://github.com/mautrix/$1/releases/download/v$2"
asset="$3-$4"
curl -fsSL -o "${asset}" "${url}/${asset}"
curl -fsSL -o "${asset}.sha256sums" "${url}/sha256sums.txt"
grep -E "  ${asset}\$" "${asset}.sha256sums" | sha256sum -c -
install -m 0755 "${asset}" "/out/usr/local/bin/$3"
EOF

ARG TUWUNEL_VERSION
RUN case "${TARGETARCH}" in \
      amd64) TUWUNEL_ARCH="x86_64-v1" ;; \
      arm64) TUWUNEL_ARCH="aarch64-v8" ;; \
      *) echo "Unsupported arch: ${TARGETARCH}"; exit 1 ;; \
    esac && \
    tuwunel_asset="v${TUWUNEL_VERSION}-release-default-${TUWUNEL_ARCH}-linux-gnu-tuwunel.zst" && \
    curl -fsSL -o "${tuwunel_asset}" \
      "https://github.com/matrix-construct/tuwunel/releases/download/v${TUWUNEL_VERSION}/${tuwunel_asset}" && \
    tuwunel_sha256=$(curl -fsSL -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/matrix-construct/tuwunel/releases/tags/v${TUWUNEL_VERSION}" \
      | jq -er --arg name "${tuwunel_asset}" \
          '.assets[] | select(.name == $name) | .digest | select(startswith("sha256:")) | ltrimstr("sha256:")') && \
    echo "${tuwunel_sha256}  ${tuwunel_asset}" | sha256sum -c - && \
    zstd -q -d "${tuwunel_asset}" -o /out/usr/local/bin/tuwunel && \
    chmod 755 /out/usr/local/bin/tuwunel

ARG MAUTRIX_META_VERSION
RUN fetch-mautrix meta "${MAUTRIX_META_VERSION}" mautrix-meta "${TARGETARCH}" && \
    fetch-mautrix meta "${MAUTRIX_META_VERSION}" mautrix-instagram "${TARGETARCH}"

ARG MAUTRIX_TELEGRAM_VERSION
RUN fetch-mautrix telegram "${MAUTRIX_TELEGRAM_VERSION}" mautrix-telegram "${TARGETARCH}"

ARG MAUTRIX_SIGNAL_VERSION
RUN fetch-mautrix signal "${MAUTRIX_SIGNAL_VERSION}" mautrix-signal "${TARGETARCH}"

ARG MAUTRIX_SLACK_VERSION
RUN fetch-mautrix slack "${MAUTRIX_SLACK_VERSION}" mautrix-slack "${TARGETARCH}"

############################
# s6 stage: s6-overlay (noarch + arch-specific)
############################
# Extracted here so the runtime stage doesn't need xz-utils. Each tarball is
# checked against the .sha256 file its release publishes.
FROM build-base AS s6

ARG TARGETARCH
ARG S6_OVERLAY_VERSION
WORKDIR /build/s6
RUN case "${TARGETARCH}" in \
      amd64) S6_ARCH="x86_64"  ;; \
      arm64) S6_ARCH="aarch64" ;; \
      *) echo "Unsupported arch: ${TARGETARCH}"; exit 1 ;; \
    esac && \
    mkdir /out && \
    for f in s6-overlay-noarch.tar.xz "s6-overlay-${S6_ARCH}.tar.xz"; do \
      url="https://github.com/just-containers/s6-overlay/releases/download/v${S6_OVERLAY_VERSION}/${f}" && \
      curl -fsSL -o "${f}" "${url}" && \
      curl -fsSL -o "${f}.sha256" "${url}.sha256" && \
      sha256sum -c "${f}.sha256" && \
      tar -C /out -Jxpf "${f}" || exit 1; \
    done

############################
# rootfs stage: every component's /out, merged
############################
FROM build-base AS rootfs

COPY --from=s6 /out/ /rootfs/
COPY --from=bitlbee /out/ /rootfs/
COPY --from=mastodon /out/ /rootfs/
COPY --from=purple-discord /out/ /rootfs/
COPY --from=purple-teams /out/ /rootfs/
COPY --from=purple-googlechat /out/ /rootfs/
COPY --from=whatsmeow /out/ /rootfs/
COPY --from=downloads /out/ /rootfs/

# Drop what only a build reads (pkg-config files, headers, libtool archives;
# BitlBee loads plugins by their .so), the man pages, and the plugins' Pidgin
# icons, which BitlBee never shows.
RUN rm -rf /rootfs/usr/local/lib/pkgconfig /rootfs/usr/local/include \
      /rootfs/usr/local/share/man /rootfs/usr/share/pixmaps && \
    find /rootfs -name '*.la' -delete

############################
# Runtime stage
############################
FROM debian:13-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979

SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ENV DEBIAN_FRONTEND=noninteractive
# s6-overlay clears the environment for services by default: keep it, so
# they see TZ and the other variables the container was started with
ENV S6_KEEP_ENV=1
# The root filesystem may be mounted read-only (compose and k8s do): s6-overlay
# then works in /run only, which must be a writable tmpfs
ENV S6_READ_ONLY_ROOT=1

# Install runtime dependencies with cache mount, after applying the
# distribution's security fixes published since the base image was built
# (Docker's official images are rebuilt only every week or few)
# hadolint ignore=DL3008
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    apt-get update && \
    apt-get upgrade -y && \
    apt-get install -y --no-install-recommends \
      libpurple0 libotr5 libssl3 libgnutls30 libgcrypt20 \
      libglib2.0-0 libjson-glib-1.0-0 libprotobuf-c1 \
      libsqlite3-0 libopusfile0 \
      libwebp7 libolm3 libqrencode4 \
      libpng16-16 libgdk-pixbuf-2.0-0 \
      libstdc++6 zlib1g ca-certificates \
      # curl + jq: matrix-register (Matrix API calls)
      curl jq \
      # stunnel4 + openssl: TLS termination in front of BitlBee's loopback-only plaintext socket
      stunnel4 openssl \
      netcat-openbsd && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*

# s6-overlay, BitlBee, its plugins and the prebuilt binaries
COPY --from=rootfs /rootfs/ /

# Copy s6-rc.d service definitions; run scripts must be executable
COPY s6-overlay/s6-rc.d /etc/s6-overlay/s6-rc.d
RUN chmod 755 /etc/s6-overlay/s6-rc.d/*/run

# matrix2051: self-contained Elixir release (bundles ERTS)
COPY --from=matrix2051-builder /opt/matrix2051 /opt/matrix2051
COPY --chmod=755 scripts/matrix-register /usr/local/bin/matrix-register
COPY --chmod=755 scripts/run-as /usr/local/bin/run-as
COPY --chmod=755 scripts/run-bridge /usr/local/bin/run-bridge

# One user per service, uid and gid 1000 upwards, each owning its directory
# in /var/lib/bitlbee (entrypoint.sh), so a compromised service can't read
# the others' data. Started as root, s6-overlay runs each service as its user.
#
# Started as uid 1000 instead (docker run --user), every service runs as that
# user, in a /run and a /var/lib/bitlbee it owns; the entrypoint takes the
# latter back for root on a root start.
#
# No file keeps a setuid or setgid bit (s6-overlay-suexec, su, passwd, ...):
# a root start doesn't need them, and a uid 1000 start has /run already.
RUN uid=1000 && \
    for name in bitlbee tuwunel matrix2051 stunnel \
        mautrix-meta mautrix-instagram mautrix-signal mautrix-slack mautrix-telegram; do \
      groupadd --system --gid "${uid}" "${name}" && \
      useradd --system --uid "${uid}" --gid "${uid}" --no-create-home \
        --home-dir /nonexistent --shell /usr/sbin/nologin "${name}" && \
      uid=$((uid + 1)) || exit 1; \
    done && \
    mkdir -p /var/lib/bitlbee && \
    chown 1000:1000 /var/lib/bitlbee /run && \
    find / -xdev -type f -perm /6000 -exec chmod a-s {} +

# Health check script: every service is listening (stunnel on the TLS ports 6697
# and 6698, BitlBee on 6667 and matrix2051 on 2051 behind it). It reads the
# kernel's socket table instead of connecting: a bare TCP connect to a TLS port
# made stunnel log an SSL_accept error on every probe (every 10-30 s).
COPY --chmod=755 <<'EOF' /usr/local/bin/healthcheck.sh
#!/bin/sh
# Ports in hex as /proc/net/tcp{,6} shows them; state 0A is LISTEN.
for port in 1A29 1A2A 1A0B 0803; do
  grep -qE "^ *[0-9]+: [0-9A-F]+:${port} [0-9A-F]+:[0-9A-F]+ 0A " /proc/net/tcp /proc/net/tcp6 2>/dev/null || exit 1
done
EOF

# Entrypoint: first-run init script, run by s6-overlay before services start
COPY --chmod=755 entrypoint.sh /etc/cont-init.d/10-init.sh

VOLUME ["/var/lib/bitlbee"]

WORKDIR /var/lib/bitlbee

EXPOSE 6697 6698

HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=5 \
  CMD ["/usr/local/bin/healthcheck.sh"]

# Bundled component versions, readable with:
#   docker inspect -f '{{json .Config.Labels}}' mbologna/bitlbee:<tag>
# Declared here, at the end, so a version bump doesn't invalidate the layers above.
ARG BITLBEE_VERSION
ARG S6_OVERLAY_VERSION
ARG TUWUNEL_VERSION
ARG MAUTRIX_META_VERSION
ARG MAUTRIX_TELEGRAM_VERSION
ARG MAUTRIX_SIGNAL_VERSION
ARG MAUTRIX_SLACK_VERSION
ARG MATRIX2051_VERSION
ARG PURPLE_DISCORD_VERSION
ARG PURPLE_TEAMS_VERSION
ARG PURPLE_GOOGLECHAT_VERSION
ARG BITLBEE_MASTODON_VERSION
ARG PURPLE_WHATSMEOW_VERSION
LABEL org.opencontainers.image.title="BitlBee container" \
      org.opencontainers.image.description="A containerized version of BitlBee with additional plugins." \
      org.opencontainers.image.url="https://github.com/mbologna/bitlbee-container" \
      org.opencontainers.image.licenses="MIT" \
      io.github.mbologna.bitlbee-container.bitlbee.version="${BITLBEE_VERSION}" \
      io.github.mbologna.bitlbee-container.s6-overlay.version="${S6_OVERLAY_VERSION}" \
      io.github.mbologna.bitlbee-container.tuwunel.version="${TUWUNEL_VERSION}" \
      io.github.mbologna.bitlbee-container.mautrix-meta.version="${MAUTRIX_META_VERSION}" \
      io.github.mbologna.bitlbee-container.mautrix-telegram.version="${MAUTRIX_TELEGRAM_VERSION}" \
      io.github.mbologna.bitlbee-container.mautrix-signal.version="${MAUTRIX_SIGNAL_VERSION}" \
      io.github.mbologna.bitlbee-container.mautrix-slack.version="${MAUTRIX_SLACK_VERSION}" \
      io.github.mbologna.bitlbee-container.matrix2051.version="${MATRIX2051_VERSION}" \
      io.github.mbologna.bitlbee-container.purple-discord.version="${PURPLE_DISCORD_VERSION}" \
      io.github.mbologna.bitlbee-container.purple-teams.version="${PURPLE_TEAMS_VERSION}" \
      io.github.mbologna.bitlbee-container.purple-googlechat.version="${PURPLE_GOOGLECHAT_VERSION}" \
      io.github.mbologna.bitlbee-container.bitlbee-mastodon.version="${BITLBEE_MASTODON_VERSION}" \
      io.github.mbologna.bitlbee-container.purple-whatsmeow.version="${PURPLE_WHATSMEOW_VERSION}"

# s6-overlay is PID 1 — handles init, zombie reaping, and service supervision
ENTRYPOINT ["/init"]
