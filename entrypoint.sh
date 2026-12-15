#!/command/with-contenv bash
# shellcheck shell=bash
# entrypoint.sh — first-run initialization for tuwunel, the mautrix bridges and bitlbee
#
# Installed as /etc/cont-init.d/10-init.sh; s6-overlay runs it before starting
# any services. On first run it writes, into the persistent volume:
#   1. a config for the local Matrix homeserver (tuwunel)
#   2. each mautrix bridge's config and appservice registration
#   3. a self-signed TLS certificate
# and on every run the stunnel config and the copies of the registrations
# that tuwunel loads (appservices/).
#
# Each service has its own user and owns one directory, mode 0700, so a
# compromised service can't read the others' data:
#   /var/lib/bitlbee/bitlbee/    — bitlbee: account files, libpurple data
#   /var/lib/bitlbee/tuwunel/    — tuwunel: homeserver database + config
#   /var/lib/bitlbee/matrix2051/ — matrix2051: its RELEASE_TMP
#   /var/lib/bitlbee/ssl/        — stunnel: certificate and key
#   /var/lib/bitlbee/mautrix-*/  — each bridge: database + config + registration
# The volume root and appservices/ belong to root. Started as root (the
# default), this script stays root and writes inside each directory as its
# owner (run-as). Started as another user, everything belongs to that user.

# with-contenv (shebang) gives this script the container's environment
# (MATRIX_REGISTRATION_TOKEN, TELEGRAM_API_*), which s6-overlay keeps from
# cont-init scripts.

set -euo pipefail

BITLBEE_DATA="/var/lib/bitlbee"
TUWUNEL_DIR="${BITLBEE_DATA}/tuwunel"
APPSERVICE_DIR="${BITLBEE_DATA}/appservices"
SSL_DIR="${BITLBEE_DATA}/ssl"

ROOT=0
[ "$(id -u)" = 0 ] && ROOT=1

# random N SET prints N random characters from the tr class SET. pipefail is
# off in its subshell: tr gets SIGPIPE (exit 141) when head exits.
random() { (set +o pipefail; tr -dc "$2" < /dev/urandom | head -c "$1"); }

# own USER DIR: DIR exists, belongs to USER and only USER can open it.
own() {
    local user="$1" dir="$2"
    if [ ! -d "${dir}" ]; then
        mkdir -m 700 "${dir}"
        [ "${ROOT}" = 1 ] && chown "${user}:${user}" "${dir}"
    fi
    run-as "${user}" chmod 700 "${dir}"
}

# write_as USER FILE: write stdin to FILE as USER.
# shellcheck disable=SC2016  # $1 is the inner shell's argument
write_as() { run-as "$1" sh -c 'cat > "$1"' sh "$2"; }

# A 5.x volume, moved by migrate_5x below? Told before the first change to
# the data, the volume root's owner just below.
LEGACY_5X=0
if [ -d "${BITLBEE_DATA}/conduwuit" ] || [ -d "${BITLBEE_DATA}/purple" ] ||
    compgen -G "${BITLBEE_DATA}/*.xml" > /dev/null; then
    LEGACY_5X=1
    echo "[migrate] Moving a 5.x volume into the per-service layout..."
fi

# The volume root belongs to root, so no service can rename or replace
# another's directory. The image gives it to uid 1000 for a non-root start.
if [ "${ROOT}" = 1 ]; then
    chown root:root "${BITLBEE_DATA}"
    chmod 755 "${BITLBEE_DATA}"
fi
[ -d "${APPSERVICE_DIR}" ] || mkdir -m 755 "${APPSERVICE_DIR}"

# give USER PATH...: PATH, recursively, belongs to USER. Started as another
# user, everything already belongs to that user.
give() {
    local user="$1"
    shift
    if [ "${ROOT}" = 1 ]; then chown -R "${user}:${user}" "$@"; fi
}

# A 5.x volume keeps everything in the volume root, owned by uid 1000:
# BitlBee's account files and purple/, conduwuit/ (the homeserver's database
# and config), mautrix-meta/, matrix2051/, ssl/ and stunnel.conf. Move it into
# the per-service layout once, keeping BitlBee's accounts, the homeserver's
# users and registration token, and the Meta bridge's logins (its port,
# appservice and namespace are unchanged). Root has no DAC_OVERRIDE, so each
# piece becomes root's before it moves, then its service's.
migrate_5x() {
    local d="${BITLBEE_DATA}" token=""
    [ "${LEGACY_5X}" = 1 ] || return 0

    # BitlBee: its config directory (-d) is now bitlbee/, with purple/ inside.
    local files=()
    shopt -s nullglob
    files=("${d}"/*.xml "${d}"/*.otr_fprints "${d}"/*.otr_keys)
    shopt -u nullglob
    [ -d "${d}/bitlbee" ] || mkdir -m 700 "${d}/bitlbee"
    give root "${d}/bitlbee"
    if [ "${#files[@]}" -gt 0 ]; then
        give root "${files[@]}"
        mv -n -- "${files[@]}" "${d}/bitlbee/"
    fi
    if [ -d "${d}/purple" ] && [ ! -e "${d}/bitlbee/purple" ]; then
        give root "${d}/purple"
        mv "${d}/purple" "${d}/bitlbee/purple"
    fi
    give bitlbee "${d}/bitlbee"
    # GStreamer's registry cache, rebuilt on demand.
    if [ -d "${d}/.cache" ]; then
        give root "${d}/.cache"
        rm -rf "${d}/.cache"
    fi

    # The homeserver: its database moves and its registration token carries
    # over into the tuwunel.toml written below. The rest of conduwuit/ (the
    # old config, the 0.4.6 backup, the admin password 5.x registered the
    # bridge with) is kept as conduwuit-5.x/ for the owner to delete.
    if [ -d "${d}/conduwuit" ]; then
        give root "${d}/conduwuit"
        token=$(sed -n 's/^registration_token = "\(.*\)"$/\1/p' "${d}/conduwuit/conduwuit.toml" 2>/dev/null || true)
        if [ -n "${token}" ] && [ -z "${MATRIX_REGISTRATION_TOKEN:-}" ]; then
            export MATRIX_REGISTRATION_TOKEN="${token}"
        fi
        if [ -d "${d}/conduwuit/db" ] && [ ! -e "${TUWUNEL_DIR}/db" ]; then
            [ -d "${TUWUNEL_DIR}" ] || mkdir -m 700 "${TUWUNEL_DIR}"
            give root "${TUWUNEL_DIR}"
            mv "${d}/conduwuit/db" "${TUWUNEL_DIR}/db"
            give tuwunel "${TUWUNEL_DIR}"
        fi
        mv -T "${d}/conduwuit" "${d}/conduwuit-5.x"
        chmod 700 "${d}/conduwuit-5.x"
    fi

    # The Meta bridge, matrix2051 and stunnel keep their directories. 5.x
    # registered the bridge in the homeserver's database (as facebook-bridge),
    # which tuwunel still loads: the same registration in appservices/ too
    # would be a duplicate id, and tuwunel would stop serving every bridge.
    # registration.in-database tells setup_bridge to leave it out.
    if [ -d "${d}/mautrix-meta" ]; then
        give root "${d}/mautrix-meta"
        if [ -f "${d}/mautrix-meta/registration.yaml" ]; then
            touch "${d}/mautrix-meta/registration.in-database"
        fi
        give mautrix-meta "${d}/mautrix-meta"
    fi
    if [ -d "${d}/matrix2051" ]; then give matrix2051 "${d}/matrix2051"; fi
    if [ -d "${SSL_DIR}" ]; then give stunnel "${SSL_DIR}"; fi
    # Written again below, as root.
    rm -f "${d}/stunnel.conf"
    echo "[migrate] 5.x volume moved"
}
migrate_5x

own bitlbee "${BITLBEE_DATA}/bitlbee"
own tuwunel "${TUWUNEL_DIR}"
own matrix2051 "${BITLBEE_DATA}/matrix2051"
own stunnel "${SSL_DIR}"

# ── Step 1: homeserver config ─────────────────────────────────────────────────
# tuwunel is a lightweight Matrix homeserver written in Rust. It runs on
# loopback only — no external Matrix federation, no TLS needed.
# allow_registration + registration_token means only people with the token can
# create accounts. Print the token clearly so the user can find it in the logs.
if [ ! -f "${TUWUNEL_DIR}/tuwunel.toml" ]; then
    echo "[init] Generating homeserver config..."

    # Allow overriding the registration token via environment variable.
    REG_TOKEN="${MATRIX_REGISTRATION_TOKEN:-$(random 32 'a-zA-Z0-9')}"

    write_as tuwunel "${TUWUNEL_DIR}/tuwunel.toml" <<EOF
[global]
# The Matrix server name embedded in all user IDs: @user:localhost
# Changing this after first run will break existing accounts.
server_name = "localhost"

database_path = "${TUWUNEL_DIR}/db"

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

# ── Step 2: bridges ───────────────────────────────────────────────────────────
# setup_bridge NETWORK PORT BINARY [NETWORK_YAML]
#
# BINARY is also the bridge's user and directory name. On first run, writes
# the bridge's config and has the bridge generate its registration (random
# tokens, user namespace) from it, both as the bridge's user. Every run copies
# the registration to appservices/NETWORK.yaml, which only tuwunel (and
# matrix-register, which runs as tuwunel) can read. The appservice id is
# NETWORK, the bot @NETWORKbot:localhost and its puppets @NETWORK_*:localhost.
# NETWORK_YAML, indented four spaces, fills the config's network section.
setup_bridge() {
    local network="$1" port="$2" binary="$3" network_yaml="${4:-}"
    local dir="${BITLBEE_DATA}/${binary}"

    own "${binary}" "${dir}"
    if [ ! -f "${dir}/registration.yaml" ]; then
        echo "[init] Generating the ${binary} config and registration..."
        # bridge.permissions controls who may use the bridge:
        #   '*': relay        → anyone can receive messages but can't log in
        #   'localhost': user → accounts on this server can link their account
        # The bridge fills in every setting left out here on its first start.
        {
            cat <<EOF
homeserver:
    address: http://127.0.0.1:6167
    domain: localhost

appservice:
    address: http://127.0.0.1:${port}
    hostname: 127.0.0.1
    port: ${port}
    id: ${network}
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
                printf '\nnetwork:\n%s\n' "${network_yaml}"
            fi
        } | write_as "${binary}" "${dir}/config.yaml"
        run-as "${binary}" "/usr/local/bin/${binary}" \
            -c "${dir}/config.yaml" -g -r "${dir}/registration.yaml" > /dev/null
    fi
    # A bridge a 5.x volume brought along is registered in the homeserver's
    # database (migrate_5x).
    if [ -e "${dir}/registration.in-database" ]; then
        rm -f "${APPSERVICE_DIR}/${network}.yaml"
        return 0
    fi
    if [ "${ROOT}" = 1 ]; then
        install -m 0640 -o root -g tuwunel "${dir}/registration.yaml" "${APPSERVICE_DIR}/${network}.yaml"
    else
        install -m 0600 "${dir}/registration.yaml" "${APPSERVICE_DIR}/${network}.yaml"
    fi
}

setup_bridge facebook 29319 mautrix-meta
setup_bridge instagram 29330 mautrix-instagram
setup_bridge signal 29328 mautrix-signal
setup_bridge slack 29335 mautrix-slack

# Telegram. It needs an app's API keys (https://my.telegram.org/apps) and is
# off without them: no registration copy, and its service doesn't start. Keys
# changed later are written into the existing config.
if [ -n "${TELEGRAM_API_ID:-}" ] && [ -n "${TELEGRAM_API_HASH:-}" ]; then
    setup_bridge telegram 29317 mautrix-telegram \
        "$(printf '    api_id: %s\n    api_hash: %s' "${TELEGRAM_API_ID}" "${TELEGRAM_API_HASH}")"
    run-as mautrix-telegram sed -i \
        -e "s/^    api_id: .*/    api_id: ${TELEGRAM_API_ID}/" \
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
if [ ! -f "${SSL_DIR}/bitlbee.pem" ]; then
    echo "[init] Generating self-signed TLS certificate..."
    # stunnel expects cert and key concatenated in a single PEM file
    # shellcheck disable=SC2016  # $1 is the inner shell's argument
    run-as stunnel sh -c '
        cd "$1" &&
        openssl req -x509 -newkey rsa:4096 -keyout key.pem -out cert.pem \
            -days 3650 -nodes -subj "/CN=bitlbee" 2>/dev/null &&
        cat cert.pem key.pem > bitlbee.pem &&
        rm cert.pem key.pem &&
        chmod 600 bitlbee.pem' sh "${SSL_DIR}"
    echo "[init] TLS certificate written to ${SSL_DIR}/bitlbee.pem"
fi

# Always (re-)write stunnel.conf so the path is correct even after volume moves.
# 6697 → BitlBee, 6698 → matrix2051 (Matrix as an IRC network); both share the cert.
# debug = 4 logs warnings and errors only: stunnel's default (notice) logs four
# lines per connection, which a health check every few minutes turns into a
# steady stream in the host's journal.
cat > "${BITLBEE_DATA}/stunnel.conf" <<EOF
foreground = yes
syslog = no
debug = 4

[bitlbee-tls]
accept = 6697
connect = 127.0.0.1:6667
cert = ${SSL_DIR}/bitlbee.pem

[matrix2051-tls]
accept = 6698
connect = 127.0.0.1:2051
cert = ${SSL_DIR}/bitlbee.pem
EOF
chmod 644 "${BITLBEE_DATA}/stunnel.conf"

# ── Step 4: hand off to s6-overlay ───────────────────────────────────────────
# s6-overlay now starts tuwunel → the bridges, bitlbee and matrix2051 →
# stunnel, in dependency order, each as its own user, and restarts any
# process that crashes.
exit 0
