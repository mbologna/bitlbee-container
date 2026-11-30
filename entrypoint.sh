#!/command/with-contenv bash
# shellcheck shell=bash
# entrypoint.sh — first-run initialization for tuwunel, the mautrix bridges and bitlbee
#
# Installed as /etc/cont-init.d/10-init.sh; s6-overlay runs it before starting
# any services. On first run it writes, into the persistent volume:
#   1. a conduwuit.toml for the local Matrix homeserver (tuwunel)
#   2. each mautrix bridge's config and appservice registration, linked into
#      appservices/, the directory tuwunel loads registrations from
#   3. a self-signed TLS certificate
# and on every run the stunnel config.
#
# tuwunel is the successor of conduwuit, which this image shipped until 0.4.6.
# It reads conduwuit's config and migrates its database in place, so the paths
# below keep the conduwuit name, as upstream recommends.
#
# State lives in the persistent volume at /var/lib/bitlbee:
#   /var/lib/bitlbee/conduwuit/    — homeserver database + config
#   /var/lib/bitlbee/appservices/  — links to the bridges' registrations
#   /var/lib/bitlbee/mautrix-*/    — each bridge's database + config + registration

# with-contenv (shebang) gives this script the container's environment
# (MATRIX_REGISTRATION_TOKEN, TELEGRAM_API_*), which s6-overlay keeps from
# cont-init scripts.
# s6-overlay runs cont-init scripts as root; drop to bitlbee for all file writes.
[ "$(id -u)" = "0" ] && exec s6-setuidgid bitlbee "$0" "$@"

set -euo pipefail

BITLBEE_DATA="/var/lib/bitlbee"
CONDUWUIT_DIR="${BITLBEE_DATA}/conduwuit"
APPSERVICE_DIR="${BITLBEE_DATA}/appservices"

mkdir -p "${CONDUWUIT_DIR}/db" "${APPSERVICE_DIR}"

# random N SET prints N random characters from the tr class SET. pipefail is
# off in its subshell: tr gets SIGPIPE (exit 141) when head exits.
random() { (set +o pipefail; tr -dc "$2" < /dev/urandom | head -c "$1"); }

# ── Step 1: homeserver config ─────────────────────────────────────────────────
# tuwunel is a lightweight Matrix homeserver (conduwuit's successor, written in Rust).
# It runs on loopback only — no external Matrix federation, no TLS needed.
# allow_registration + registration_token means only people with the token can
# create accounts. Print the token clearly so the user can find it in the logs.
if [ ! -f "${CONDUWUIT_DIR}/conduwuit.toml" ]; then
    echo "[init] Generating homeserver config..."

    # Allow overriding the registration token via environment variable.
    REG_TOKEN="${MATRIX_REGISTRATION_TOKEN:-$(random 32 'a-zA-Z0-9')}"

    cat > "${CONDUWUIT_DIR}/conduwuit.toml" <<EOF
[global]
# The Matrix server name embedded in all user IDs: @user:localhost
# Changing this after first run will break existing accounts.
server_name = "localhost"

database_path = "${CONDUWUIT_DIR}/db"

# Loopback only — BitlBee and the bridges connect from inside the container
address = "127.0.0.1"
port = 6167

# No federation: this is a private, single-container homeserver
allow_federation = false

# Registration requires a token so random users on the internet can't sign up
allow_registration = true
registration_token = "${REG_TOKEN}"

# Accounts created with matrix-register are users, not server admins
grant_admin_to_first_user = false

# The bridges' registrations, one YAML file each
appservice_dir = "${APPSERVICE_DIR}"

log = "warn,tuwunel=info"
EOF

    echo ""
    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║         Matrix homeserver first-run setup complete           ║"
    echo "╠══════════════════════════════════════════════════════════════╣"
    echo "║  Matrix registration token: ${REG_TOKEN}"
    echo "║                                                              ║"
    echo "║  Create your Matrix account with:                            ║"
    echo "║    docker exec <container> matrix-register <user> <password> ║"
    echo "║  then connect your IRC client to port 6698 (see README)      ║"
    echo "╚══════════════════════════════════════════════════════════════╝"
    echo ""
fi

# conduwuit -> tuwunel migration. The first tuwunel start converts a conduwuit
# database in place, and older images can't open it afterwards: keep a copy
# first. The marker is written right after the copy, so a start that fails
# mid-migration can't make the next one replace the copy with a half-migrated
# database.
MIGRATION_MARKER="${CONDUWUIT_DIR}/.migrated-to-tuwunel"
if [ ! -f "${MIGRATION_MARKER}" ] && [ -f "${CONDUWUIT_DIR}/db/CURRENT" ]; then
    BACKUP_DIR="${CONDUWUIT_DIR}/db.conduwuit-0.4.6-backup"
    echo "[init] Existing conduwuit database: migrating to tuwunel (one-way)."
    echo "[init] Keeping a copy in ${BACKUP_DIR}; delete it once everything works."
    rm -rf "${BACKUP_DIR}"
    cp -a "${CONDUWUIT_DIR}/db" "${BACKUP_DIR}"
fi
touch "${MIGRATION_MARKER}"

# Older images registered the Facebook bridge from the admin room, which keeps
# the registration in the homeserver's database. The same id in appservice_dir
# would stop tuwunel loading any appservice, so drop the database copy once,
# in maintenance mode (no connections), before turning appservice_dir on.
if ! grep -q '^appservice_dir' "${CONDUWUIT_DIR}/conduwuit.toml"; then
    if [ -f "${CONDUWUIT_DIR}/db/CURRENT" ]; then
        echo "[init] Moving the bridge registration out of the homeserver database..."
        /usr/local/bin/tuwunel --config "${CONDUWUIT_DIR}/conduwuit.toml" --maintenance \
            -O admin_execute_errors_ignore=true \
            --execute 'appservices unregister facebook-bridge' \
            --execute 'server shutdown'
    fi
    printf '\n# The bridges'"'"' registrations, one YAML file each\nappservice_dir = "%s"\n' \
        "${APPSERVICE_DIR}" >> "${CONDUWUIT_DIR}/conduwuit.toml"
fi

# ── Step 2: bridges ───────────────────────────────────────────────────────────
# setup_bridge NETWORK ID PORT BINARY [NETWORK_YAML]
#
# On first run, writes the bridge's config and has the bridge generate its
# registration (random tokens, user namespace) from it. Every run links the
# registration into appservices/ as NETWORK.yaml, which matrix-register reads.
# The bridge bot is @NETWORKbot:localhost and its puppets @NETWORK_*:localhost.
# NETWORK_YAML, indented four spaces, fills the config's network section.
setup_bridge() {
    local network="$1" id="$2" port="$3" binary="$4" network_yaml="${5:-}"
    local dir="${BITLBEE_DATA}/${binary}"

    mkdir -p "${dir}"
    if [ ! -f "${dir}/registration.yaml" ]; then
        echo "[init] Generating the ${binary} config and registration..."
        # bridge.permissions controls who may use the bridge:
        #   '*': relay        → anyone can receive messages but can't log in
        #   'localhost': user → accounts on this server can link their account
        # The bridge fills in every setting left out here on its first start.
        cat > "${dir}/config.yaml" <<EOF
homeserver:
    address: http://127.0.0.1:6167
    domain: localhost

appservice:
    address: http://127.0.0.1:${port}
    hostname: 127.0.0.1
    port: ${port}
    id: ${id}
    bot:
        username: ${network}bot
    username_template: ${network}_{{.}}

bridge:
    permissions:
        '*': relay
        'localhost': user

database:
    type: sqlite3-fk-wal
    uri: file:${dir}/${binary}.db?_txlock=immediate

logging:
    min_level: info
    writers:
        - type: stdout
          format: pretty-colored
EOF
        if [ -n "${network_yaml}" ]; then
            printf '\nnetwork:\n%s\n' "${network_yaml}" >> "${dir}/config.yaml"
        fi
        "/usr/local/bin/${binary}" -c "${dir}/config.yaml" -g -r "${dir}/registration.yaml" > /dev/null
    fi
    ln -sfn "../${binary}/registration.yaml" "${APPSERVICE_DIR}/${network}.yaml"
}

# Facebook Messenger
setup_bridge facebook facebook-bridge 29319 mautrix-meta

# Registrations written before the bot was in the namespace get it added;
# tuwunel reads the file on every start.
if grep -q "regex: '@facebook_.+:localhost'" "${BITLBEE_DATA}/mautrix-meta/registration.yaml"; then
    echo "[init] Adding the bridge bot to the appservice namespace..."
    sed -i "s/regex: '@facebook_.+:localhost'/regex: '@facebook(bot|_.+):localhost'/" \
        "${BITLBEE_DATA}/mautrix-meta/registration.yaml"
fi

# Instagram DMs, Signal and Slack
setup_bridge instagram instagram 29330 mautrix-instagram
setup_bridge signal signal 29328 mautrix-signal
setup_bridge slack slack 29335 mautrix-slack

# Telegram. It needs an app's API keys (https://my.telegram.org/apps) and is
# off without them: no registration link, and its service doesn't start. Keys
# changed later are written into the existing config.
if [ -n "${TELEGRAM_API_ID:-}" ] && [ -n "${TELEGRAM_API_HASH:-}" ]; then
    setup_bridge telegram telegram 29317 mautrix-telegram \
        "$(printf '    api_id: %s\n    api_hash: %s' "${TELEGRAM_API_ID}" "${TELEGRAM_API_HASH}")"
    sed -i -e "s/^    api_id: .*/    api_id: ${TELEGRAM_API_ID}/" \
        -e "s/^    api_hash: .*/    api_hash: ${TELEGRAM_API_HASH}/" \
        "${BITLBEE_DATA}/mautrix-telegram/config.yaml"
else
    rm -f "${APPSERVICE_DIR}/telegram.yaml"
    echo "[init] Telegram bridge off: set TELEGRAM_API_ID and TELEGRAM_API_HASH to turn it on"
fi

# ── Step 3: TLS certificate + stunnel config ─────────────────────────────────
# BitlBee is forced to loopback (127.0.0.1) so it is never reachable on
# plaintext from outside the container. stunnel terminates TLS on 6697 and
# forwards to 127.0.0.1:6667. The self-signed cert lives in the persistent
# volume so it survives container restarts.
SSL_DIR="${BITLBEE_DATA}/ssl"
if [ ! -f "${SSL_DIR}/bitlbee.pem" ]; then
    echo "[init] Generating self-signed TLS certificate..."
    mkdir -p "${SSL_DIR}"
    openssl req -x509 -newkey rsa:4096 \
        -keyout "${SSL_DIR}/key.pem" \
        -out "${SSL_DIR}/cert.pem" \
        -days 3650 -nodes \
        -subj "/CN=bitlbee" 2>/dev/null
    # stunnel expects cert and key concatenated in a single PEM file
    cat "${SSL_DIR}/cert.pem" "${SSL_DIR}/key.pem" > "${SSL_DIR}/bitlbee.pem"
    rm "${SSL_DIR}/cert.pem" "${SSL_DIR}/key.pem"
    chmod 600 "${SSL_DIR}/bitlbee.pem"
    echo "[init] TLS certificate written to ${SSL_DIR}/bitlbee.pem"
fi

# Always (re-)write stunnel.conf so the path is correct even after volume moves.
# 6697 → BitlBee, 6698 → matrix2051 (Matrix as an IRC network); both share the cert.
cat > "${BITLBEE_DATA}/stunnel.conf" <<EOF
foreground = yes
syslog = no

[bitlbee-tls]
accept = 6697
connect = 127.0.0.1:6667
cert = ${SSL_DIR}/bitlbee.pem

[matrix2051-tls]
accept = 6698
connect = 127.0.0.1:2051
cert = ${SSL_DIR}/bitlbee.pem
EOF

# matrix2051's RELEASE_TMP (see s6-rc.d/matrix2051/run)
mkdir -p "${BITLBEE_DATA}/matrix2051"

# ── Step 4: hand off to s6-overlay ───────────────────────────────────────────
# s6-overlay now starts tuwunel → the bridges, bitlbee and matrix2051 →
# stunnel, in dependency order, and restarts any process that crashes.
exit 0
