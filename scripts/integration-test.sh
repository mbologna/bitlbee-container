#!/usr/bin/env bash
set -euo pipefail

IMAGE="${IMAGE_REF:-mbologna/bitlbee:latest}"

# CI passes the image it just built, already loaded: pull only when missing
docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull "$IMAGE"

# Polls a container's Docker healthcheck until "healthy", up to 45*2=90s.
# Exits (with logs) if the container stops or never turns healthy.
wait_healthy() {
  local name="$1" status="gone"
  for i in {1..45}; do
    status=$(docker inspect --format="{{.State.Health.Status}}" "$name" 2>/dev/null || echo "gone")
    local running
    running=$(docker inspect --format="{{.State.Running}}" "$name" 2>/dev/null || echo "false")
    if [ "$running" != "true" ]; then
      echo "Container stopped unexpectedly"
      docker logs "$name"
      docker rm -v "$name" || true
      exit 1
    fi
    if [ "$status" = "healthy" ]; then
      echo "Container is healthy"
      return 0
    fi
    echo "Waiting... ($i/45) [status=$status]"
    sleep 2
  done
  echo "Container failed to become healthy"
  docker logs "$name"
  docker rm -v "$name" || true
  exit 1
}

docker run -d --name bitlbee-test \
  -p 6697:6697 \
  -p 6698:6698 \
  -e MATRIX_REGISTRATION_TOKEN=ci-test-token \
  -e TZ=Europe/Rome \
  -e TELEGRAM_API_ID=12345 -e TELEGRAM_API_HASH=ci-test-hash \
  "$IMAGE"

wait_healthy bitlbee-test

# The healthcheck only probes ports; a failed first-run init (e.g. the
# mautrix-meta appservice never registered with the homeserver) leaves them open.
# (Logs captured first: grep -q closing the pipe early would trip pipefail.)
init_logs=$(docker logs bitlbee-test 2>&1)
if ! grep -q '10-init.sh exited 0' <<<"$init_logs"; then
  echo "FAIL: first-run init did not succeed"
  docker logs bitlbee-test; docker rm -f -v bitlbee-test; exit 1
fi
echo "First-run init OK"

# MATRIX_REGISTRATION_TOKEN must reach the entrypoint (s6-overlay hides the
# container's environment from scripts not run through with-contenv).
if ! docker exec bitlbee-test grep -q 'registration_token = "ci-test-token"' \
    /var/lib/bitlbee/tuwunel/tuwunel.toml; then
  echo "FAIL: MATRIX_REGISTRATION_TOKEN was not applied"
  docker logs bitlbee-test; docker rm -f -v bitlbee-test; exit 1
fi
echo "MATRIX_REGISTRATION_TOKEN applied"

# The services must see the container's environment too (S6_KEEP_ENV)
if ! docker exec -u 1000 bitlbee-test sh -c \
    'tr "\0" "\n" < /proc/$(pgrep -x bitlbee)/environ | grep -qx TZ=Europe/Rome'; then
  echo "FAIL: TZ did not reach the bitlbee service"
  docker logs bitlbee-test; docker rm -f -v bitlbee-test; exit 1
fi
echo "TZ reaches the services"

echo "=== Verifying privilege separation ==="
fail() { echo "FAIL: $1"; docker logs bitlbee-test; docker rm -f -v bitlbee-test; exit 1; }

# No setuid or setgid file in the image
setid=$(docker exec bitlbee-test find / -xdev -type f -perm /6000)
[ -z "$setid" ] || fail "setuid/setgid files: ${setid}"
echo "  ok no setuid/setgid files"

# Each service runs as its own user (ps names are cut to 15 characters)
for pair in bitlbee:bitlbee tuwunel:tuwunel stunnel4:stunnel beam.smp:matrix2051 \
    mautrix-meta:mautrix-meta mautrix-instagr:mautrix-instagram \
    mautrix-signal:mautrix-signal mautrix-slack:mautrix-slack \
    mautrix-telegra:mautrix-telegram; do
  users=$(docker exec bitlbee-test ps -o user:20= -C "${pair%%:*}" | sort -u | tr -d ' ')
  [ "$users" = "${pair#*:}" ] || fail "${pair%%:*} runs as '${users}', not ${pair#*:}"
done
echo "  ok each service runs as its own user"

# ...and can't read another's data
for probe in bitlbee:mautrix-meta/config.yaml mautrix-meta:ssl/bitlbee.pem \
    mautrix-slack:tuwunel/tuwunel.toml bitlbee:appservices/facebook.yaml \
    stunnel:bitlbee; do
  if docker exec -u "${probe%%:*}" bitlbee-test cat "/var/lib/bitlbee/${probe#*:}" >/dev/null 2>&1 \
      || docker exec -u "${probe%%:*}" bitlbee-test ls "/var/lib/bitlbee/${probe#*:}/" >/dev/null 2>&1; then
    fail "${probe%%:*} can read /var/lib/bitlbee/${probe#*:}"
  fi
done
echo "  ok no service reads another's data"

timeout 10s docker exec bitlbee-test nc -zv localhost 6697 || exit 1
echo "IRC TLS port 6697 OK"

echo "=== Verifying plugin files ==="
PURPLE_DIR=$(docker exec bitlbee-test find /usr/lib -maxdepth 3 -name "purple-2" -type d | head -1)
BITLBEE_PLUGIN_DIR="/usr/local/lib/bitlbee"

PURPLE_PLUGINS="libdiscord.so libteams.so libgooglechat.so libwhatsmeow.so"
BITLBEE_PLUGINS="mastodon.so"

for plugin in $PURPLE_PLUGINS; do
  docker exec bitlbee-test test -f "${PURPLE_DIR}/${plugin}" \
    || { echo "FAIL: missing purple plugin ${plugin}"; docker logs bitlbee-test; docker rm -f -v bitlbee-test; exit 1; }
  echo "  ok ${plugin}"
done
for plugin in $BITLBEE_PLUGINS; do
  docker exec bitlbee-test test -f "${BITLBEE_PLUGIN_DIR}/${plugin}" \
    || { echo "FAIL: missing bitlbee plugin ${plugin}"; docker logs bitlbee-test; docker rm -f -v bitlbee-test; exit 1; }
  echo "  ok ${plugin}"
done
echo "All plugin files present"

echo "=== Verifying BitlBee plugin list over IRC/TLS ==="
python3 - <<'PYEOF'
import ssl, socket, time, sys

ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE

buf = b""
with socket.create_connection(("localhost", 6697), timeout=15) as sock:
    with ctx.wrap_socket(sock) as s:
        s.sendall(b"NICK ci-plugin-test\r\nUSER ci-plugin-test 0 * :CI\r\n")
        time.sleep(2)
        s.sendall(b"PRIVMSG &bitlbee :plugins\r\n")
        time.sleep(3)
        s.settimeout(2)
        try:
            while True:
                chunk = s.recv(4096)
                if not chunk:
                    break
                buf += chunk
        except socket.timeout:
            pass

output = buf.decode("utf-8", errors="replace")
print(output)
if "purple" not in output.lower():
    print("FAIL: BitlBee did not report purple plugin", file=sys.stderr)
    sys.exit(1)
PYEOF
echo "IRC/TLS plugin check OK"

echo "=== Verifying Matrix over IRC/TLS (matrix2051 on 6698) ==="
timeout 10s docker exec bitlbee-test nc -zv localhost 6698 || exit 1
echo "IRC TLS port 6698 OK"

# matrix2051's plaintext port must only be reachable on loopback
if docker exec bitlbee-test sh -c 'nc -z "$(hostname -i | cut -d" " -f1)" 2051'; then
  echo "FAIL: matrix2051 plaintext port 2051 is reachable outside loopback"
  docker logs bitlbee-test; docker rm -f -v bitlbee-test; exit 1
fi
echo "matrix2051 plaintext port is loopback-only"

docker exec bitlbee-test matrix-register ci ci-pass \
  || { echo "FAIL: matrix-register"; docker logs bitlbee-test; docker rm -f -v bitlbee-test; exit 1; }

# SASL login as @ci:localhost on the built-in homeserver, then wait for each
# bridge chat created by matrix-register to be listed with its bridge bot in
# it: this exercises stunnel -> matrix2051 -> tuwunel -> each bridge.
BRIDGES="facebook instagram signal slack telegram" python3 - <<'PYEOF2'
import base64, os, ssl, socket, time, sys

ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE

def lines_until(s, buf, pred, timeout):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if pred(buf.decode("utf-8", errors="replace")):
            return buf, True
        s.settimeout(max(0.1, deadline - time.time()))
        try:
            chunk = s.recv(4096)
        except socket.timeout:
            break
        if not chunk:
            break
        buf += chunk
    return buf, pred(buf.decode("utf-8", errors="replace"))

auth = base64.b64encode(b"\0ci:localhost\0ci-pass")
with socket.create_connection(("localhost", 6698), timeout=15) as sock:
    with ctx.wrap_socket(sock) as s:
        s.sendall(b"CAP LS 302\r\nNICK ci\r\n"
                  b"USER ci 0 * :homeserver-url=http://127.0.0.1:6167\r\n"
                  b"CAP REQ :sasl\r\nAUTHENTICATE PLAIN\r\n")
        buf, ok = lines_until(s, b"", lambda o: "AUTHENTICATE +" in o, 15)
        s.sendall(b"AUTHENTICATE " + auth + b"\r\nCAP END\r\n")
        buf, ok = lines_until(s, buf, lambda o: " 903 " in o or " 904 " in o, 30)
        if not (ok and " 903 " in buf.decode()):
            print(buf.decode("utf-8", errors="replace"))
            print("FAIL: SASL login to matrix2051 failed", file=sys.stderr)
            sys.exit(1)
        bridges = os.environ["BRIDGES"].split()
        buf, ok = lines_until(
            s, buf,
            lambda o: all(f"JOIN :#{n}-ci:localhost" in o and f"{n}bot" in o
                          for n in bridges), 60)
        if not ok:
            print(buf.decode("utf-8", errors="replace"))
            print("FAIL: a bridge chat is not listed, or its bridge bot is not in it", file=sys.stderr)
            sys.exit(1)

        # Another client connecting and leaving must not drop this one: a
        # closed connection's supervisor used to be restarted on its dead
        # socket until matrix2051's connection supervisor gave up and took
        # every client down with it (a health check cut infra's TheLounge
        # every 5 minutes).
        for _ in range(3):
            with socket.create_connection(("localhost", 6698), timeout=15) as other:
                with ctx.wrap_socket(other) as o:
                    o.sendall(b"CAP LS 302\r\n")
                    lines_until(o, b"", lambda t: "CAP * LS" in t, 10)
        time.sleep(8)
        try:
            s.sendall(b"PING :still-here\r\n")
            buf, ok = lines_until(s, buf, lambda o: "still-here" in o, 15)
        except OSError:
            ok = False
        if not ok:
            print("FAIL: another client's disconnect dropped the matrix2051 connection", file=sys.stderr)
            sys.exit(1)

print(buf.decode("utf-8", errors="replace"))
PYEOF2
echo "Matrix over IRC/TLS check OK"

# matrix2051 uses the IRC username as the Matrix device ID: every login above
# and the two below, all as username ci, must leave one device "ci". Without
# it, every login creates a new one, and matrix.org refuses logins once an
# account reaches its device limit.
python3 - <<'PYEOF3'
import base64, ssl, socket, time, sys

ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE
auth = base64.b64encode(b"\0ci:localhost\0ci-pass")
for attempt in range(2):
    with socket.create_connection(("localhost", 6698), timeout=15) as sock:
        with ctx.wrap_socket(sock) as s:
            s.sendall(b"CAP LS 302\r\nNICK ci\r\n"
                      b"USER ci 0 * :homeserver-url=http://127.0.0.1:6167\r\n"
                      b"CAP REQ :sasl\r\nAUTHENTICATE PLAIN\r\n")
            buf = b""
            deadline = time.time() + 30
            sent = False
            while time.time() < deadline and b" 903 " not in buf and b" 904 " not in buf:
                s.settimeout(max(0.1, deadline - time.time()))
                try:
                    chunk = s.recv(4096)
                except socket.timeout:
                    break
                if not chunk:
                    break
                buf += chunk
                if not sent and b"AUTHENTICATE" in buf:
                    s.sendall(b"AUTHENTICATE " + auth + b"\r\nCAP END\r\n")
                    sent = True
            if b" 903 " not in buf:
                print(buf.decode("utf-8", errors="replace"))
                print(f"FAIL: SASL login {attempt + 1} as username ci failed", file=sys.stderr)
                sys.exit(1)
            s.sendall(b"QUIT :bye\r\n")
    time.sleep(2)
PYEOF3
# shellcheck disable=SC2016  # expanded in the container
devices=$(docker exec bitlbee-test sh -c '
  t=$(curl -sf -XPOST http://127.0.0.1:6167/_matrix/client/v3/login \
    -H "Content-Type: application/json" \
    -d "{\"type\":\"m.login.password\",\"identifier\":{\"type\":\"m.id.user\",\"user\":\"ci\"},\"password\":\"ci-pass\",\"device_id\":\"CICHECK\"}" |
    sed -n "s/.*\"access_token\":\"\([^\"]*\)\".*/\1/p")
  curl -sf -H "Authorization: Bearer $t" http://127.0.0.1:6167/_matrix/client/v3/devices') ||
  { echo "FAIL: couldn't list the ci user's Matrix devices"; exit 1; }
cidevice=$({ grep -o '"device_id":"ci"' <<<"$devices" || true; } | wc -l)
if [ "$cidevice" -ne 1 ]; then
  echo "$devices"
  echo "FAIL: matrix2051's logins as username ci left $cidevice \"ci\" devices, want 1"
  exit 1
fi
echo "matrix2051 device reuse check OK"

docker stop bitlbee-test && docker rm -v bitlbee-test

echo "=== Locked-down run (mirrors docker-compose.yml and k8s/deployment.yaml) ==="
# Root, with only the capabilities s6-overlay and the entrypoint need to run
# each service as its own user, no privilege gain, and a read-only root
# filesystem. A service or setup step needing one more capability, or
# writing outside the volume, /run and /tmp, fails here instead of at deploy
# time.
docker run -d --name bitlbee-test-locked \
  --cap-drop=ALL --cap-add=SETUID --cap-add=SETGID --cap-add=KILL \
  --cap-add=CHOWN --cap-add=DAC_READ_SEARCH \
  --security-opt no-new-privileges:true \
  --read-only --tmpfs /run:exec --tmpfs /tmp \
  -e MATRIX_REGISTRATION_TOKEN=ci-test-token-locked \
  "$IMAGE"

wait_healthy bitlbee-test-locked

timeout 10s docker exec bitlbee-test-locked nc -zv localhost 6697 || exit 1
echo "IRC TLS port 6697 OK locked down"
timeout 10s docker exec bitlbee-test-locked nc -zv localhost 6698 || exit 1
echo "IRC TLS port 6698 OK locked down"
if docker exec bitlbee-test-locked touch /usr/local/bin/bitlbee-test 2>/dev/null; then
  echo "FAIL: the root filesystem is writable"; docker rm -f -v bitlbee-test-locked; exit 1
fi
echo "Root filesystem read-only"
if docker logs bitlbee-test-locked 2>&1 | grep -qi 'read-only file system'; then
  echo "FAIL: a service writes outside the volume, /run and /tmp"
  docker logs bitlbee-test-locked; docker rm -f -v bitlbee-test-locked; exit 1
fi
docker exec bitlbee-test-locked matrix-register ci ci-pass >/dev/null \
  || { echo "FAIL: matrix-register locked down"; docker logs bitlbee-test-locked; docker rm -f -v bitlbee-test-locked; exit 1; }
echo "matrix-register OK locked down"

docker stop bitlbee-test-locked && docker rm -v bitlbee-test-locked

echo "=== Non-root run (docker run --user 1000:1000) ==="
# Every service runs as uid 1000, in the /run and /var/lib/bitlbee the image
# gives it: no isolation, for platforms that refuse root.
docker run -d --name bitlbee-test-user \
  --user 1000:1000 --cap-drop=ALL --security-opt no-new-privileges:true \
  -e MATRIX_REGISTRATION_TOKEN=ci-test-token-user \
  "$IMAGE"

wait_healthy bitlbee-test-user

timeout 10s docker exec bitlbee-test-user nc -zv localhost 6697 || exit 1
echo "IRC TLS port 6697 OK as uid 1000"
timeout 10s docker exec bitlbee-test-user nc -zv localhost 6698 || exit 1
echo "IRC TLS port 6698 OK as uid 1000"

docker stop bitlbee-test-user && docker rm -v bitlbee-test-user

echo "=== Upgrade from 5.x ==="
# A release must start on the previous release's volume (AGENTS.md,
# Compatibility): infra's oscar runs this image and upgrades unattended. 5.x
# kept everything in the volume root as uid 1000 and registered the Meta bridge
# in the homeserver's database; entrypoint.sh's migrate_5x moves it. Its state
# here: a BitlBee account with an account in it, a Matrix user, the bridge.
PREVIOUS_IMAGE="${PREVIOUS_IMAGE:-mbologna/bitlbee:5.1.7}"
docker image inspect "$PREVIOUS_IMAGE" >/dev/null 2>&1 || docker pull "$PREVIOUS_IMAGE"

# irc_bitlbee LINE...: send each LINE to &bitlbee on 6697, print the replies.
irc_bitlbee() {
  python3 - "$@" <<'PYEOF3'
import socket, ssl, sys, time
ctx = ssl.create_default_context()
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE
buf = b""
with socket.create_connection(("localhost", 6697), timeout=15) as sock:
    with ctx.wrap_socket(sock) as s:
        s.sendall(b"NICK ci-upgrade\r\nUSER ci-upgrade 0 * :CI\r\n")
        time.sleep(3)
        for line in sys.argv[1:]:
            s.sendall(f"PRIVMSG &bitlbee :{line}\r\n".encode())
            time.sleep(3)
        s.settimeout(2)
        try:
            while True:
                chunk = s.recv(4096)
                if not chunk:
                    break
                buf += chunk
        except socket.timeout:
            pass
print(buf.decode("utf-8", errors="replace"))
PYEOF3
}

fail_upgrade() {
  echo "FAIL: $1"
  docker logs bitlbee-test-upgrade 2>&1 | tail -50
  docker rm -f -v bitlbee-test-upgrade >/dev/null 2>&1 || true
  docker volume rm -f bitlbee-upgrade >/dev/null 2>&1 || true
  exit 1
}

docker volume create bitlbee-upgrade >/dev/null
# 5.x's capabilities, as infra ran it.
docker run -d --name bitlbee-test-5x \
  --cap-drop=ALL --cap-add=SETUID --cap-add=SETGID --cap-add=KILL \
  -p 6697:6697 -e MATRIX_REGISTRATION_TOKEN=ci-upgrade-token \
  -v bitlbee-upgrade:/var/lib/bitlbee \
  "$PREVIOUS_IMAGE"
wait_healthy bitlbee-test-5x
irc_bitlbee "register ci-upgrade-pass" "account add jabber ci@example.org pw" "save" |
  grep -q "Configuration saved" || { docker logs bitlbee-test-5x; exit 1; }
docker exec bitlbee-test-5x matrix-register ci ci-pass >/dev/null
docker stop bitlbee-test-5x && docker rm bitlbee-test-5x
echo "5.x volume ready"

docker run -d --name bitlbee-test-upgrade \
  --cap-drop=ALL --cap-add=SETUID --cap-add=SETGID --cap-add=KILL \
  --cap-add=CHOWN --cap-add=DAC_READ_SEARCH \
  --security-opt no-new-privileges:true \
  --read-only --tmpfs /run:exec --tmpfs /tmp \
  -p 6697:6697 -v bitlbee-upgrade:/var/lib/bitlbee \
  "$IMAGE"
wait_healthy bitlbee-test-upgrade
upgrade_logs=$(docker logs bitlbee-test-upgrade 2>&1)
grep -q '10-init.sh exited 0' <<<"$upgrade_logs" || fail_upgrade "init on the 5.x volume"
grep -q 'Duplicate id' <<<"$upgrade_logs" && fail_upgrade "the Meta bridge is registered twice"
irc_reply=$(irc_bitlbee "identify ci-upgrade-pass" "account list")
grep -q "Password accepted" <<<"$irc_reply" || fail_upgrade "the 5.x BitlBee account doesn't identify"
grep -q "jabber" <<<"$irc_reply" || fail_upgrade "the 5.x BitlBee account lost its accounts"
docker exec bitlbee-test-upgrade grep -q 'registration_token = "ci-upgrade-token"' \
  /var/lib/bitlbee/tuwunel/tuwunel.toml || fail_upgrade "the registration token didn't carry over"
# shellcheck disable=SC2016  # expanded in the container
docker exec bitlbee-test-upgrade sh -c '
  curl -sf -XPOST http://127.0.0.1:6167/_matrix/client/v3/login \
    -H "Content-Type: application/json" \
    -d "{\"type\":\"m.login.password\",\"identifier\":{\"type\":\"m.id.user\",\"user\":\"ci\"},\"password\":\"ci-pass\"}"' |
  grep -q '"user_id":"@ci:localhost"' || fail_upgrade "the 5.x Matrix user can't log in"
for i in {1..30}; do
  # shellcheck disable=SC2016  # expanded in the container
  docker exec bitlbee-test-upgrade sh -c '
    t=$(sed -n "s/^as_token: //p" /var/lib/bitlbee/mautrix-meta/registration.yaml)
    curl -sf -H "Authorization: Bearer $t" http://127.0.0.1:6167/_matrix/client/v3/account/whoami' |
    grep -q '"user_id":"@facebookbot:localhost"' && break
  [ "$i" = 30 ] && fail_upgrade "the homeserver doesn't know the 5.x Meta bridge"
  sleep 2
done
docker exec bitlbee-test-upgrade ps -eo args | grep -q "^/usr/local/bin/mautrix-meta " ||
  fail_upgrade "the Meta bridge isn't running"
echo "Upgrade from 5.x OK: BitlBee account, Matrix user, token and Meta bridge kept"

docker stop bitlbee-test-upgrade && docker rm -v bitlbee-test-upgrade
docker volume rm bitlbee-upgrade >/dev/null
