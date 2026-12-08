#!/usr/bin/env bash
# Exercises TLS_PIN (trust on first use) in the shared library against a local HTTPS server
# with a self-signed certificate. Needs openssl, python3 with "cryptography", and curl.
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d); port=$((20000 + RANDOM % 20000)); srv=""
trap '[ -z "$srv" ] || kill "$srv" 2>/dev/null; rm -r "$work"' EXIT
export FAKEFISH_STATE_DIR="$work/state" FAKEFISH_LOCK_DIR="$work/locks"
mkdir -p "$work/locks" "$work/www"; echo hello > "$work/www/x"
fails=0
check() { # description, expected exit code, command...
  local what=$1 want=$2; shift 2
  "$@" >"$work/out" 2>"$work/err"; local rc=$?
  if [ "$rc" = "$want" ]; then echo "ok    $what"; else echo "FAIL  $what (exit $rc, wanted $want)"; sed 's/^/        /' "$work/err"; fails=$((fails + 1)); fi
}
expect() { eval "$1" || { echo "FAIL  expected: $1"; fails=$((fails + 1)); }; }
cert() { openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=localhost" -keyout "$work/$1.key" -out "$work/$1.pem" >/dev/null 2>&1; }
serve() { # certificate name
  [ -z "$srv" ] || { kill "$srv" 2>/dev/null; wait "$srv" 2>/dev/null; }
  python3 - "$port" "$work/$1.pem" "$work/$1.key" "$work/www" <<'PY' 2>/dev/null &
import http.server, ssl, sys, functools
h = functools.partial(http.server.SimpleHTTPRequestHandler, directory=sys.argv[4])
s = http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), h)
c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain(sys.argv[2], sys.argv[3])
s.socket = c.wrap_socket(s.socket, server_side=True); s.serve_forever()
PY
  srv=$!
  for _ in $(seq 50); do curl -sk -o /dev/null "https://127.0.0.1:$port/x" && return; sleep 0.1; done
}
url="https://127.0.0.1:$port/x"
get() { bash -c ". '$here/lib/fakefish-lib.sh'; ff_tls '$url' || exit 1; ff_curl -sS -o /dev/null '$url'"; }
pin="$work/locks/tls-pin-127.0.0.1_$port"

cert a; cert b; serve a
check "TLS_PIN off: any certificate is accepted, nothing recorded" 0 get
expect '[ ! -e "$pin" ]'
check "TLS_PIN=auto: first contact records the key"   0 env TLS_PIN=auto bash -c "$(declare -f get); url='$url' here='$here' get"
expect '[ -s "$pin" ] && grep -q "^sha256//" "$pin" && [ "$(stat -c %a "$pin")" = 600 ]'
first=$(cat "$pin" 2>/dev/null)
check "TLS_PIN=auto: the same key is accepted again"  0 env TLS_PIN=auto bash -c "$(declare -f get); url='$url' here='$here' get"
check "plain http is left alone"                      0 env TLS_PIN=auto bash -c ". '$here/lib/fakefish-lib.sh'; ff_tls http://192.0.2.1/x && [ \"\${FF_TLS[*]}\" = -k ]"
serve b
check "TLS_PIN=auto: another key is refused"          90 env TLS_PIN=auto bash -c "$(declare -f get); url='$url' here='$here' get"
expect 'grep -q "another key than at first contact" "$work/err" && [ "$(cat "$pin")" = "$first" ]'
check "TLS_PIN off still reaches it"                  0 get
check "media_head goes through the pin too"           0 env TLS_PIN=auto bash -c ". '$here/lib/fakefish-lib.sh'; media_head '$url'; [ -z \"\$MEDIA_WANT_SIZE\" ]"
unlink "$pin"
check "after deleting the pin file the new key is recorded" 0 env TLS_PIN=auto bash -c "$(declare -f get); url='$url' here='$here' get"
expect '[ -s "$pin" ] && [ "$(cat "$pin")" != "$first" ]'
kill "$srv" 2>/dev/null; wait "$srv" 2>/dev/null; srv=""
check "TLS_PIN=auto: an unreachable host with no pin fails cleanly" 1 env TLS_PIN=auto bash -c ". '$here/lib/fakefish-lib.sh'; ff_tls https://127.0.0.1:1/x"
echo; [ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
