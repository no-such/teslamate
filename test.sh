#!/usr/bin/env bash

set -o errexit
set -o pipefail
set -o nounset

unset COMPOSE_PROJECT_NAME COMPOSE_FILE COMPOSE_PROFILES

SELF="${BASH_SOURCE[0]}"
ROOT="$(cd -- "$(dirname -- "${SELF}")" && pwd)"
SCRIPT="${ROOT}/install.sh"
TEST_BASH="/bin/bash"
[[ -x "${TEST_BASH}" ]] || TEST_BASH="${BASH}"
MODE="${1:-all}"

case "${MODE}" in
  unit|integration|all) ;;
  *) printf 'Usage: %s [unit|integration|all]\n' "${0}" >&2; exit 2 ;;
esac

PASS_COUNT=0
LAST_LOG=""
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/teslamate-test.XXXXXX")"
MOCKBIN="${TMP_ROOT}/mockbin"
STACK_DIRS=()

dci() { docker compose --project-directory "${1}" --file "${1}/services.yml" "${@:2}"; }

cleanup() {
  local rc="${?}" d p id
  trap '' INT TERM
  if (( rc != 0 )) && [[ -n "${LAST_LOG}" && -f "${LAST_LOG}" ]]; then
    printf -- '--- Last log (%s) ---\n' "${LAST_LOG}" >&2
    cat -- "${LAST_LOG}" >&2 || :
  fi
  for d in ${STACK_DIRS[@]+"${STACK_DIRS[@]}"}; do
    if [[ -f "${d}/services.yml" ]]; then
      dci "${d}" down --volumes --remove-orphans </dev/null &>/dev/null || :
    fi
    p="$(basename -- "${d}")"
    while IFS= read -r id; do [[ -z "${id}" ]] || docker rm --force --volumes "${id}" </dev/null &>/dev/null || :; done \
      < <(docker ps --all --quiet --filter "label=com.docker.compose.project=${p}" </dev/null 2>/dev/null || :)
    while IFS= read -r id; do [[ -z "${id}" ]] || docker network rm "${id}" </dev/null &>/dev/null || :; done \
      < <(docker network ls --quiet --filter "label=com.docker.compose.project=${p}" </dev/null 2>/dev/null || :)
    while IFS= read -r id; do [[ -z "${id}" ]] || docker volume rm --force "${id}" </dev/null &>/dev/null || :; done \
      < <(docker volume ls --quiet --filter "label=com.docker.compose.project=${p}" </dev/null 2>/dev/null || :)
  done
  rm -rf -- "${TMP_ROOT:?}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

pass() { PASS_COUNT=$(( PASS_COUNT + 1 )); printf 'PASS: %s\n' "${1}"; }
fail() { printf 'FAIL: %s\n' "${1}" >&2; exit 1; }
assert_eq()           { [[ "${1}" == "${2}" ]] || fail "${3:-assertion failed}: expected [${2}], got [${1}]"; }
assert_contains()     { grep -Fq -- "${2}" "${1}" || fail "${3:-missing pattern} [${2}] in ${1}"; }
assert_not_contains() { ! grep -Fq -- "${2}" "${1}" || fail "${3:-unexpected pattern} [${2}] in ${1}"; }
assert_line()         { grep -Fxq -- "${2}" "${1}" || fail "${3:-missing exact line} [${2}] in ${1}"; }

file_mode() {
  if [[ "$(uname -s)" == "Darwin" ]]; then stat -f '%Lp' -- "${1}"; else stat -c '%a' -- "${1}"; fi
}

setup_mock_docker() {
  [[ ! -x "${MOCKBIN}/docker" ]] || return 0
  mkdir -p -- "${MOCKBIN}"
  cat > "${MOCKBIN}/docker" <<'EOF'
#!/usr/bin/env bash
set -o errexit -o pipefail -o nounset
[[ -z "${MOCK_DOCKER_DOWN-}" ]] || exit 1
case "${1-}" in
  info|image|pull) exit 0 ;;
  run)
    [[ " $* " == *" hash-password "* ]] || exit 1
    sig="$(openssl dgst -sha256 -binary | openssl base64 -A | tr -d '=')"
    printf '$argon2id$v=19$m=47104,t=1,p=1$mockSaltMockSalt$%s\n' "${sig}"
    ;;
  compose)
    [[ " $* " != *" pg_config "* ]] || printf 'PostgreSQL 18.1\n'
    ;;
  *) exit 1 ;;
esac
EOF
  chmod -- +x "${MOCKBIN}/docker"
}

run_mock() {
  local dir="${1}" input="${2}"
  shift 2
  setup_mock_docker
  mkdir -p -- "${dir}"
  LAST_LOG="${dir}/stderr.log"
  ( cd -- "${dir}" && PATH="${MOCKBIN}:${PATH}" TERM=dumb "${TEST_BASH}" -- "${SCRIPT}" "$@" <<< "${input}" > "${dir}/stdout.log" 2> "${dir}/stderr.log" )
}

##########################
###     Unit tests     ###
##########################

run_unit_tests() {
  printf '=== Unit tests ===\n'

  "${TEST_BASH}" -n -- "${SCRIPT}" || fail "bash -n install.sh"
  "${TEST_BASH}" -n -- "${SELF}" || fail "bash -n test.sh"
  pass "Bash syntax check"

  if command -v shellcheck &>/dev/null; then
    shellcheck --shell=bash --severity=style -- "${SCRIPT}" "${SELF}" || fail "shellcheck"
    pass "shellcheck (local)"
  elif command -v docker &>/dev/null && docker image inspect koalaman/shellcheck:stable &>/dev/null; then
    docker run --rm --interactive --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
      koalaman/shellcheck:stable --shell=bash --severity=style - < "${SCRIPT}" || fail "shellcheck install.sh"
    docker run --rm --interactive --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
      koalaman/shellcheck:stable --shell=bash --severity=style - < "${SELF}" || fail "shellcheck test.sh"
    pass "shellcheck (docker)"
  elif [[ -n "${CI-}" && "$(uname -s)" == "Linux" ]]; then
    fail "shellcheck is required in Linux CI"
  else
    printf 'WARN: shellcheck not installed; skipped\n' >&2
  fi

  # U1: Fresh install (CN Tesla + normalized domain + CF tunnel --token= + 2FA)
  local d1="${TMP_ROOT}/u1"
  run_mock "${d1}" $'y\ny\nHTTPS://Tesla.Example.COM:8443/path/\ny\ncloudflared service install --token="eyJ_tok.123-abc=="\ny\n'
  assert_eq "$(file_mode "${d1}/settings.env")" "600" "settings.env mode"
  assert_eq "$(file_mode "${d1}/services.yml")" "600" "services.yml mode"
  assert_eq "$(wc -c < "${d1}/stdout.log" | tr -d ' ')" "0" "UI must not write to stdout"
  assert_line "${d1}/settings.env" "DOMAIN=tesla.example.com"
  assert_line "${d1}/settings.env" "TUNNEL=eyJ_tok.123-abc=="
  assert_line "${d1}/settings.env" "TESLA_API_HOST=https://owner-api.vn.cloud.tesla.cn"
  assert_contains "${d1}/settings.env" "PASSWORD_HASH='\$argon2id\$"
  assert_contains "${d1}/services.yml" "cloudflared:"
  assert_contains "${d1}/services.yml" "no-new-privileges:true"
  assert_contains "${d1}/services.yml" "cap_drop: [ALL]"
  assert_contains "${d1}/services.yml" "internal: true"
  assert_line "${d1}/services.yml" "        http://tesla.example.com {"
  assert_contains "${d1}/services.yml" "            totp "
  assert_contains "${d1}/stderr.log" "Next steps for a fresh installation:"
  pass "U1: Fresh install (CN + public + CF tunnel + 2FA + 0600 + clean stdout)"

  # U2: Re-run keeping settings (y and --yes); verify UI does not leak secrets & no fresh checklist
  local before_env totp_u1
  before_env="$(cat -- "${d1}/settings.env")"
  totp_u1="$(awk -F= '/^TOTP=/{print $2}' "${d1}/settings.env")"
  run_mock "${d1}" $'y\n'
  assert_eq "$(cat -- "${d1}/settings.env")" "${before_env}" "settings unchanged on y"
  assert_line "${d1}/stderr.log" "– access: Cloudflare tunnel"
  assert_line "${d1}/stderr.log" "– password: saved"
  assert_line "${d1}/stderr.log" "– 2FA (TOTP): enabled"
  assert_not_contains "${d1}/stderr.log" "eyJ_tok.123-abc==" "TUNNEL token must not leak to UI"
  assert_not_contains "${d1}/stderr.log" "\$argon2id\$" "PASSWORD_HASH must not leak to UI"
  assert_not_contains "${d1}/stderr.log" "${totp_u1}" "TOTP secret must not leak to UI"
  assert_not_contains "${d1}/stderr.log" "Next steps for a fresh installation:"
  run_mock "${d1}" "" --yes
  assert_eq "$(cat -- "${d1}/settings.env")" "${before_env}" "settings unchanged on --yes"
  pass "U2: Re-run keeping settings (y and --yes, no leaked secrets, no fresh checklist)"

  # U3: Rotate password, rotate 2FA, switch tunnel -> ports -> localhost
  local old_hash old_totp new_hash
  old_hash="$(grep -- '^PASSWORD_HASH=' "${d1}/settings.env")"
  old_totp="$(grep -- '^TOTP=' "${d1}/settings.env")"
  run_mock "${d1}" $'n\ny\ny\nn\ny\n'
  new_hash="$(grep -- '^PASSWORD_HASH=' "${d1}/settings.env")"
  [[ "${new_hash}" != "${old_hash}" ]] || fail "password hash did not rotate"
  assert_eq "$(grep -- '^TOTP=' "${d1}/settings.env")" "${old_totp}" "TOTP should stay unchanged"
  run_mock "${d1}" $'n\ny\ny\ny\nn\ny\n'
  assert_eq "$(grep -- '^PASSWORD_HASH=' "${d1}/settings.env")" "${new_hash}" "password should stay unchanged"
  [[ "$(grep -- '^TOTP=' "${d1}/settings.env")" != "${old_totp}" ]] || fail "TOTP did not rotate"

  run_mock "${d1}" $'n\ny\nn\ny\ncloudflared service install tok_bare_123\ny\ny\n'
  assert_line "${d1}/settings.env" "TUNNEL=tok_bare_123"
  run_mock "${d1}" $'n\ny\nn\nn\ny\nn\nn\n'
  assert_line "${d1}/settings.env" "TUNNEL="
  assert_line "${d1}/settings.env" "TOTP="
  assert_not_contains "${d1}/services.yml" "cloudflared:"
  assert_line "${d1}/services.yml" '    ports: ["80:80", "443:443"]'
  assert_line "${d1}/services.yml" "        tesla.example.com {"
  assert_not_contains "${d1}/services.yml" "trusted_proxies"
  assert_not_contains "${d1}/services.yml" "            totp "

  run_mock "${d1}" $'n\nn\nn\ny\nn\n'
  assert_line "${d1}/settings.env" "DOMAIN=localhost"
  assert_line "${d1}/services.yml" '    ports: ["127.0.0.1:80:80", "127.0.0.1:443:443"]'
  assert_not_contains "${d1}/services.yml" "Strict-Transport-Security"
  pass "U3: Reconfigure (rotate password/2FA, tunnel -> direct ports -> localhost)"

  # U4: Upgrade from 0.5 settings.env (quotes, comments, tabs, YAML $$ escaping, PASSWORD_HASH= reset)
  local d5="${TMP_ROOT}/u5"
  mkdir -p -- "${d5}"
  cat > "${d5}/settings.env" <<'EOF'
export TIMEZONE="Europe/Minsk" # local tz
DOMAIN='car.example.com' # prod
TUNNEL= # none
PASSWORD_HASH="\$argon2id\$v=19\$m=47104,t=1,p=1\$salt\$hashValue123"
TOTP=jbsw-y3dp	ehpk-3pxp-jbsw-y3dp-eh======
TESLA_API_HOST=https://owner-api.teslamotors.com
TESLA_WSS_HOST=wss://streaming.vn.teslamotors.com
USERNAME="old" # legacy ignored
ENCRYPTION_SECRET='a'\''b$c"d'
DATABASE_PASSWORD=a#b # note
EOF
  run_mock "${d5}" "" --yes
  assert_contains "${d5}/services.yml" "ENCRYPTION_KEY: 'a''b\$\$c\"d'"
  assert_contains "${d5}/services.yml" "DATABASE_PASS: 'a#b'"
  assert_contains "${d5}/services.yml" "password \$\$argon2id\$\$v=19\$\$m=47104,t=1,p=1\$\$salt\$\$hashValue123"
  assert_contains "${d5}/services.yml" "totp JBSWY3DPEHPK3PXPJBSWY3DPEH"

  sed 's/^PASSWORD_HASH=.*/PASSWORD_HASH=/' "${d5}/settings.env" > "${d5}/settings.env.tmp"
  mv -f -- "${d5}/settings.env.tmp" "${d5}/settings.env"
  run_mock "${d5}" "" --yes
  assert_contains "${d5}/stderr.log" 'a password "'
  assert_contains "${d5}/settings.env" "PASSWORD_HASH='\$argon2id\$"
  assert_not_contains "${d5}/settings.env" "hashValue123"
  assert_not_contains "${d5}/settings.env" "USERNAME="
  pass "U4: Upgrade from 0.5 settings.env (quotes, YAML escaping, PASSWORD_HASH= reset)"

  # U5: Security & fail-fast guards
  local d6="${TMP_ROOT}/u6" pwn="${TMP_ROOT}/pwned" rc=0
  mkdir -p -- "${d6}"
  run_mock "${d6}" "" --help
  assert_eq "$(wc -c < "${d6}/stdout.log" | tr -d ' ')" "0" "--help must write to stderr"
  run_mock "${d6}" "" --bogus || rc="${?}"
  assert_eq "${rc}" "2" "Unknown option should exit 2"

  ! MOCK_DOCKER_DOWN=1 run_mock "${d6}" "" || fail "Should fail when Docker is down"
  assert_contains "${d6}/stderr.log" "Docker daemon is not running"

  printf "DOMAIN='\$(touch %s)'\nENCRYPTION_SECRET=a\nDATABASE_PASSWORD=b\n" "${pwn}" > "${d6}/settings.env"
  ! run_mock "${d6}" "" --yes || fail "Should reject shell injection in DOMAIN"
  assert_contains "${d6}/stderr.log" "Invalid DOMAIN"
  [[ ! -e "${pwn}" ]] || fail "Shell injection in settings.env was executed!"

  ! run_mock "${TMP_ROOT}/u6_fresh_yes" "" --yes || fail "--yes on fresh dir must fail fast"
  assert_contains "${TMP_ROOT}/u6_fresh_yes/stderr.log" "--yes requires an existing"

  printf 'DOMAIN=localhost\nTUNNEL=tok123\nENCRYPTION_SECRET=a\nDATABASE_PASSWORD=b\n' > "${d6}/settings.env"
  ! run_mock "${d6}" "" --yes || fail "Should reject localhost + TUNNEL"
  assert_contains "${d6}/stderr.log" "Cloudflare tunnel cannot be used with localhost"

  printf 'DOMAIN=ok.example.com\nTOTP=SHORT\nENCRYPTION_SECRET=a\nDATABASE_PASSWORD=b\n' > "${d6}/settings.env"
  ! run_mock "${d6}" "" --yes || fail "Should reject short TOTP"
  assert_contains "${d6}/stderr.log" "Invalid TOTP"

  printf "DOMAIN=ok.example.com\nENCRYPTION_SECRET='foo'#bar\nDATABASE_PASSWORD=b\n" > "${d6}/settings.env"
  ! run_mock "${d6}" "" --yes || fail "Should reject unspaced # after quote"
  assert_contains "${d6}/stderr.log" "Invalid value"

  printf 'DOMAIN=ok.example.com\nENCRYPTION_SECRET=a\x01b\nDATABASE_PASSWORD=b\n' > "${d6}/settings.env"
  ! run_mock "${d6}" "" --yes || fail "Should reject control chars"
  assert_contains "${d6}/stderr.log" "Invalid control character"

  printf 'DOMAIN=ok.example.com\nENCRYPTION_SECRET=a\nDATABASE_PASSWORD=b\n' > "${d6}/settings.env"
  : > "${d6}/database.tmp"
  ! run_mock "${d6}" "" --yes || fail "Should reject empty database.tmp"
  assert_contains "${d6}/stderr.log" "empty or not a regular file"
  printf '  \\connect postgres\nSELECT 1;\n' > "${d6}/database.tmp"
  ! run_mock "${d6}" "" --yes || fail "Should reject \\connect in database.tmp"
  assert_contains "${d6}/stderr.log" "single-database pg_dump"
  LAST_LOG=""
  pass "U5: Security & fail-fast guards (injection, quotes, TOTP, cntrl, backup guards, CLI)"
}

#################################
###     Integration tests     ###
#################################

http_probe() {
  local net="${1}"
  shift
  docker run --rm --interactive --network "${net}" --read-only --cap-drop ALL --security-opt no-new-privileges \
    python:3.14-slim-trixie python - "$@" <<'PY'
import base64
import hashlib
import hmac
import struct
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

HOST, BASE, cmd = 'test.example.com', 'http://caddy:80', sys.argv[1]


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


opener = urllib.request.build_opener(NoRedirect())
last_status = None


def req(path, method='GET', proto='https', headers=None, data=None):
    global last_status
    h = {'Host': HOST, 'X-Forwarded-Proto': proto, **(headers or {})}
    try:
        with opener.open(urllib.request.Request(BASE + path, data=data, headers=h, method=method), timeout=15) as r:
            last_status = r.status
            return r.status, r.headers, r.read().decode('utf-8', 'replace')
    except urllib.error.HTTPError as e:
        last_status = e.code
        return e.code, e.headers, e.read().decode('utf-8', 'replace')


def retry(fn, attempts=60):
    last_err = None
    for _ in range(attempts):
        try:
            if res := fn():
                return res
        except (urllib.error.URLError, OSError) as e:
            last_err = e
        time.sleep(1)
    raise AssertionError(f'Retry exhausted (last_status={last_status}, last_err={last_err})')


def totp_code(secret):
    if time.time() % 30 > 26:
        time.sleep(5)
    key = base64.b32decode(secret.upper() + '=' * ((8 - len(secret) % 8) % 8))
    digest = hmac.new(key, struct.pack('>Q', int(time.time()) // 30), hashlib.sha1).digest()
    off = digest[-1] & 0x0F
    return f'{(struct.unpack(">I", digest[off:off + 4])[0] & 0x7FFFFFFF) % 1_000_000:06d}'


if cmd == 'wait':
    retry(lambda: req('/', headers={'Accept': '*/*'})[0] == 401)
elif cmd == 'login':
    pw, secret = sys.argv[2], sys.argv[3]
    st, hdr, _ = req('/', proto='http')
    assert st == 308 and hdr.get('Location') == f'https://{HOST}/', f'HTTP redirect: {st}'
    st, _, body = req('/', headers={'Accept': '*/*'})
    assert st == 401 and 'Access Token' not in body, f'Non-browser gate: {st}'
    st, _, body = req('/', headers={'Accept': 'text/html'})
    assert st == 200 and 'name="_lock"' in body and 'name="totp"' in body, f'Browser gate: {st}'

    form = urllib.parse.urlencode({'_lock': '1', 'password': pw, 'totp': totp_code(secret)}).encode()
    st, hdr, body = req('/', method='POST', headers={
        'Content-Type': 'application/x-www-form-urlencoded',
        'Sec-Fetch-Site': 'same-origin',
        'Origin': f'https://{HOST}',
    }, data=form)
    assert st == 303, f'Login failed: {st} {body[:200]}'
    sid = next((c.split(';', 1)[0] for c in (hdr.get_all('Set-Cookie') or []) if c.startswith('__Host-sid=')), '')
    assert sid, 'Missing __Host-sid cookie'

    _, hdr, _ = retry(lambda: r if (r := req('/', headers={'Cookie': sid}))[0] in (200, 302) else None)
    assert hdr.get('X-Content-Type-Options') == 'nosniff'
    assert len(hdr.get_all('X-Frame-Options') or []) == 1
    assert 'max-age=31536000' in (hdr.get('Strict-Transport-Security') or '')
    retry(lambda: (r := req('/sign_in', headers={'Cookie': sid}))[0] == 200 and 'Access Token' in r[2])
    st, hdr, _ = req('/grafana?orgId=1', headers={'Cookie': sid})
    assert st == 308 and hdr.get('Location') == '/grafana/?orgId=1', f'/grafana redirect: {st}'
    retry(lambda: (r := req('/grafana/', headers={'Cookie': sid}))[0] == 200 and 'Grafana' in r[2])
    print(sid)
elif cmd == 'check_valid':
    retry(lambda: (r := req('/settings', headers={'Cookie': sys.argv[2], 'Accept': 'text/html'}))[0] == 200
          and 'TeslaMate' in r[2] and 'name="_lock"' not in r[2])
elif cmd == 'check_rejected':
    st, _, _ = req('/settings', headers={'Cookie': sys.argv[2], 'Accept': '*/*'})
    assert st == 401, f'Expected 401 for rotated session, got {st}'
PY
}

wait_db() {
  local dir="${1}" i
  for (( i = 0; i < 60; i++ )); do
    if dci "${dir}" exec -T database pg_isready -h localhost -U teslamate </dev/null &>/dev/null; then return 0; fi
    sleep 1
  done
  fail "Database did not become ready in ${dir}"
}

run_install() {
  local dir="${1}" input="${2}" log="${3}" rc=0
  shift 3
  LAST_LOG="${log}"
  ( cd -- "${dir}" && TERM=dumb "${TEST_BASH}" -- "${SCRIPT}" "$@" <<< "${input}" > /dev/null 2> "${log}" ) || rc="${?}"
  if [[ -f "${dir}/services.yml" ]]; then dci "${dir}" stop cloudflared </dev/null &>/dev/null || :; fi
  return "${rc}"
}

run_integration_tests() {
  printf '=== Integration tests ===\n'
  docker info </dev/null &>/dev/null || fail "Docker daemon is not running"
  docker pull --quiet python:3.14-slim-trixie </dev/null >/dev/null

  # I1: Live hardened stack (inline Caddyfile, deferred >headers, internal db+grafana, Lock+2FA, session preservation & rotation)
  local proj="int_live_$$" di="${TMP_ROOT}/int_live_$$" svc cid nets pw pw2 totp_sec sid caddy_id caddy_started cur_hash dloc="${TMP_ROOT}/int_loc_tpl"
  mkdir -p -- "${di}"
  STACK_DIRS+=("${di}")

  run_install "${di}" $'n\ny\ntest.example.com\ny\nfake-tunnel-token-for-test\ny\n' "${di}/install.log"
  dci "${di}" config --quiet || fail "docker compose config failed"

  # Validate actual install.sh-rendered localhost Caddyfile against real lock image
  cur_hash="$(awk -F"'" '/^PASSWORD_HASH=/{print $2}' "${di}/settings.env")"
  [[ -n "${cur_hash}" ]] || fail "Could not read PASSWORD_HASH from ${di}/settings.env"
  mkdir -p -- "${dloc}"
  printf "DOMAIN=localhost\nPASSWORD_HASH='%s'\nENCRYPTION_SECRET=a\nDATABASE_PASSWORD=b\n" "${cur_hash}" > "${dloc}/settings.env"
  run_mock "${dloc}" "" --yes
  LAST_LOG="${di}/install.log"
  docker compose --file "${dloc}/services.yml" config --format json \
    | docker run --rm --interactive --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
      python:3.14-slim-trixie python -c 'import json, sys; print(json.load(sys.stdin)["services"]["caddy"]["environment"]["CADDYFILE"])' \
    | docker run --rm --interactive --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
      --tmpfs /tmp:size=4m,noexec,nosuid ghcr.io/no-such/lock:latest \
      sh -c 'cat > /tmp/Caddyfile && out="$(XDG_DATA_HOME=/tmp XDG_CONFIG_HOME=/tmp caddy validate --config /tmp/Caddyfile --adapter caddyfile 2>&1)" || { printf "%s\n" "${out}" >&2; exit 1; }' \
    || fail "Rendered localhost Caddyfile failed caddy validate"

  pw="$(awk -F'"' '/a password "/{print $2; exit}' "${di}/install.log")"
  totp_sec="$(awk -F'"' '/a 2FA \(TOTP\) secret "/{print $2; exit}' "${di}/install.log")"
  [[ -n "${pw}" && -n "${totp_sec}" ]] || fail "Could not parse generated password or TOTP"

  http_probe "${proj}_frontend" wait || fail "Caddy did not become ready"
  sid="$(http_probe "${proj}_frontend" login "${pw}" "${totp_sec}")" || fail "Lock login & endpoint checks failed"

  for svc in caddy teslamate grafana database; do
    assert_eq "$(dci "${di}" ps --format '{{.State}}' "${svc}")" "running" "Service ${svc} must be running"
  done
  for svc in database grafana; do
    cid="$(dci "${di}" ps --quiet "${svc}")"
    nets="$(docker inspect --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' "${cid}")"
    assert_eq "${nets}" "${proj}_backend " "${svc} must attach only to internal backend network"
  done
  assert_eq "$(docker network inspect --format '{{.Internal}}' "${proj}_backend")" "true" "backend network must be internal"

  caddy_id="$(dci "${di}" ps --quiet caddy)"
  caddy_started="$(docker inspect --format '{{.State.StartedAt}}' "${caddy_id}")"
  run_install "${di}" "" "${di}/reinstall.log" --yes
  assert_eq "$(dci "${di}" ps --quiet caddy)" "${caddy_id}" "caddy must not be recreated on --yes"
  assert_eq "$(docker inspect --format '{{.State.StartedAt}}' "${caddy_id}")" "${caddy_started}" "caddy must not restart on --yes"
  http_probe "${proj}_frontend" check_valid "${sid}" || fail "Session must survive --yes re-run"

  run_install "${di}" $'n\ny\ny\nn\ny\n' "${di}/rotate.log"
  http_probe "${proj}_frontend" wait || fail "Caddy did not recover after rotation"
  http_probe "${proj}_frontend" check_rejected "${sid}" || fail "Old session must be rejected after rotation"
  pw2="$(awk -F'"' '/a password "/{print $2; exit}' "${di}/rotate.log")"
  http_probe "${proj}_frontend" login "${pw2}" "${totp_sec}" >/dev/null || fail "Login with rotated password failed"
  pass "I1: Live hardened stack (inline Caddyfile, headers, internal db+grafana, Lock+2FA, --yes & rotation)"

  # I2: Zero-downtime SQL staging restore (corrupt database.tmp leaves live DB untouched; valid backup swaps cleanly; fresh fail retries cleanly)
  dci "${di}" exec -T database psql --set ON_ERROR_STOP=1 -U teslamate -d teslamate \
    -c "CREATE TABLE live_check (id INT); INSERT INTO live_check VALUES (42);" </dev/null >/dev/null
  printf 'THIS IS INVALID SQL;\n' > "${di}/database.tmp"
  ! run_install "${di}" "" "${di}/rollback.log" --yes || fail "Corrupted database.tmp should have failed"
  assert_contains "${di}/rollback.log" "existing database was not modified"
  [[ -s "${di}/database.tmp" ]] || fail "database.tmp should be kept after failed restore"
  assert_eq "$(dci "${di}" exec -T database psql -tAc "SELECT id FROM live_check;" -U teslamate -d teslamate </dev/null)" "42" "Existing DB data must survive failed restore"

  printf 'CREATE TABLE live_check (id INT); INSERT INTO live_check VALUES (99);\n' > "${di}/database.tmp"
  run_install "${di}" "" "${di}/restore_ok.log" --yes
  assert_eq "$(dci "${di}" exec -T database psql -tAc "SELECT id FROM live_check;" -U teslamate -d teslamate </dev/null)" "99" "Valid SQL staging restore must swap into teslamate"
  [[ ! -e "${di}/database.tmp" ]] || fail "database.tmp must be deleted after restore"

  local df="${TMP_ROOT}/int_fresh_rb_$$"
  mkdir -p -- "${df}"
  STACK_DIRS+=("${df}")
  printf 'THIS IS INVALID SQL;\n' > "${df}/database.tmp"
  ! run_install "${df}" $'n\ny\nfresh.example.com\ny\nfake-tunnel-fresh\ny\n' "${df}/fresh_fail.log" || fail "Fresh install with bad backup should fail"
  [[ ! -e "${df}/services.yml" && -f "${df}/settings.env" ]] || fail "Failed fresh restore must persist settings.env without services.yml"
  assert_line "${df}/settings.env" "PASSWORD_HASH="
  assert_line "${df}/settings.env" "TOTP="
  rm -f -- "${df}/database.tmp"
  run_install "${df}" "" "${df}/fresh_retry.log" --yes
  wait_db "${df}"
  local retry_pw
  retry_pw="$(awk -F= '/^DATABASE_PASSWORD=/{print $2}' "${df}/settings.env")"
  assert_eq "$(dci "${df}" exec -T --env "PGPASSWORD=${retry_pw}" database psql -h database -tAc "SELECT 1;" -U teslamate -d teslamate </dev/null)" "1" "Retry must authenticate via TCP"
  pass "I2: SQL staging restore (zero-downtime fail + valid swap + fresh retry TCP auth)"

  # I3: Self-contained live upgrade from 0.5 preserves DB, credentials, Grafana & Caddy volumes
  local du="${TMP_ROOT}/int_upgrade_$$" env_hash_05 env_totp_05
  mkdir -p -- "${du}"
  STACK_DIRS+=("${du}")
  cat > "${du}/settings.env" <<EOF
TIMEZONE=Europe/Minsk
DOMAIN=upg.example.com
TUNNEL=fake-tunnel-token-upg
PASSWORD_HASH='${cur_hash}'
TOTP=JBSWY3DPEHPK3PXPJBSWY3DPEHPK3PXP
TESLA_API_HOST=https://owner-api.teslamotors.com
TESLA_WSS_HOST=wss://streaming.vn.teslamotors.com
ENCRYPTION_SECRET=v05EncSecret12345678901234567890123456789012345678
DATABASE_PASSWORD=v05DbPass12345678901234567890123456789012345678901
EOF
  cat > "${du}/services.yml" <<'EOF'
services:
  caddy:   { image: ghcr.io/no-such/lock:latest, volumes: [caddy-conf:/etc/caddy, caddy-data:/data] }
  grafana: { image: teslamate/grafana:latest,    volumes: [grafana:/var/lib/grafana] }
  database:
    image: postgres:18
    environment: { POSTGRES_DB: teslamate, POSTGRES_USER: teslamate, POSTGRES_PASSWORD: v05DbPass12345678901234567890123456789012345678901 }
    volumes: [database:/var/lib/postgresql]
volumes: { caddy-conf: {}, caddy-data: {}, grafana: {}, database: {} }
EOF
  LAST_LOG="${du}/setup.log"
  dci "${du}" run --rm -T --no-deps --entrypoint sh caddy -c "umask 077 && cat > /etc/caddy/Caddyfile" > "${du}/setup.log" 2>&1 <<EOF
http://upg.example.com {
  lock {
    password ${cur_hash}
    totp JBSWY3DPEHPK3PXPJBSWY3DPEHPK3PXP
    title TeslaMate
  }
  reverse_proxy teslamate:4000
}
EOF
  dci "${du}" up --detach </dev/null >> "${du}/setup.log" 2>&1
  wait_db "${du}"
  dci "${du}" exec -T database psql --set ON_ERROR_STOP=1 -U teslamate -d teslamate \
    -c "CREATE TABLE v05_marker (note TEXT); INSERT INTO v05_marker VALUES ('alive-from-0.5');" </dev/null >/dev/null
  dci "${du}" exec -T grafana sh -c 'echo graf_ok > /var/lib/grafana/.marker' </dev/null
  dci "${du}" exec -T caddy sh -c 'echo caddy_ok > /data/.marker' </dev/null
  env_hash_05="$(grep -- '^PASSWORD_HASH=' "${du}/settings.env")"
  env_totp_05="$(grep -- '^TOTP=' "${du}/settings.env")"

  run_install "${du}" "" "${du}/upg_new.log" --yes
  wait_db "${du}"
  assert_eq "$(grep -- '^PASSWORD_HASH=' "${du}/settings.env")" "${env_hash_05}" "0.5 password hash preserved"
  assert_eq "$(grep -- '^TOTP=' "${du}/settings.env")" "${env_totp_05}" "0.5 TOTP preserved"
  assert_eq "$(dci "${du}" exec -T database psql -tAc "SELECT note FROM v05_marker;" -U teslamate -d teslamate </dev/null)" "alive-from-0.5" "0.5 DB data preserved"
  assert_eq "$(dci "${du}" exec -T grafana cat /var/lib/grafana/.marker </dev/null)" "graf_ok" "0.5 Grafana volume preserved"
  assert_eq "$(dci "${du}" exec -T caddy cat /data/.marker </dev/null)" "caddy_ok" "0.5 Caddy volume preserved"
  assert_eq "$(docker network inspect --format '{{.Internal}}' "int_upgrade_$$_backend")" "true" "Upgraded 0.5 stack must isolate backend network"
  pass "I3: Live upgrade from 0.5 preserves DB, credentials, Grafana & Caddy volumes"

  # I4: Postgres 17 -> 18 major upgrade (failed restore rolls back to PG17, then clean upgrade succeeds)
  local dp="${TMP_ROOT}/int_pg17_$$" pg_ver
  mkdir -p -- "${dp}"
  STACK_DIRS+=("${dp}")
  cat > "${dp}/settings.env" <<'EOF'
TIMEZONE=UTC
DOMAIN=pg17.example.com
TUNNEL=fake-tunnel-pg17
PASSWORD_HASH=
TOTP=
TESLA_API_HOST=https://owner-api.teslamotors.com
TESLA_WSS_HOST=wss://streaming.vn.teslamotors.com
ENCRYPTION_SECRET=encSecret123456789012345678901234567890123456789012
DATABASE_PASSWORD=dbPass12345678901234567890123456789012345678901234
EOF
  cat > "${dp}/services.yml" <<'EOF'
services:
  database:
    image: postgres:17
    environment: { POSTGRES_DB: teslamate, POSTGRES_USER: teslamate, POSTGRES_PASSWORD: dbPass12345678901234567890123456789012345678901234 }
    volumes: [database:/var/lib/postgresql/data]
  grafana: { image: teslamate/grafana:latest, volumes: [grafana:/var/lib/grafana] }
volumes: { caddy-data: {}, grafana: {}, database: {} }
EOF
  LAST_LOG="${dp}/setup.log"
  dci "${dp}" up --detach database </dev/null > "${dp}/setup.log" 2>&1
  wait_db "${dp}"
  dci "${dp}" exec -T database psql --set ON_ERROR_STOP=1 -U teslamate -d teslamate \
    -c "CREATE TABLE pg17_data (v TEXT); INSERT INTO pg17_data VALUES ('upgraded-ok');" </dev/null >/dev/null

  printf 'BROKEN SQL FOR PG17 ROLLBACK;\n' > "${dp}/database.tmp"
  ! run_install "${dp}" "" "${dp}/pg_fail.log" --yes || fail "PG17 upgrade with broken backup should fail"
  assert_contains "${dp}/pg_fail.log" "Previous Postgres 17 database was restored."
  assert_contains "${dp}/services.yml" "image: postgres:17"
  [[ -s "${dp}/database.tmp" ]] || fail "Broken database.tmp should be kept after PG17 rollback"
  wait_db "${dp}"
  assert_eq "$(dci "${dp}" exec -T database psql -tAc "SELECT v FROM pg17_data;" -U teslamate -d teslamate </dev/null)" "upgraded-ok" "PG17 cluster intact after rollback"
  ! dci "${dp}" exec -T database test -e /var/lib/postgresql/data/.old </dev/null 2>/dev/null || fail ".old must not remain after PG17 rollback"
  rm -f -- "${dp}/database.tmp"

  run_install "${dp}" "" "${dp}/pg_upg.log" --yes
  wait_db "${dp}"
  pg_ver="$(dci "${dp}" exec -T database pg_config --version </dev/null)"
  [[ "${pg_ver}" == *"PostgreSQL 18"* ]] || fail "Expected Postgres 18, got ${pg_ver}"
  assert_eq "$(dci "${dp}" exec -T database psql -tAc "SELECT v FROM pg17_data;" -U teslamate -d teslamate </dev/null)" "upgraded-ok" "PG17 data restored into PG18"
  ! dci "${dp}" exec -T database test -e /var/lib/postgresql/.old </dev/null 2>/dev/null || fail ".old must be removed after PG18 upgrade"
  LAST_LOG=""
  pass "I4: Postgres 17 -> 18 major upgrade (failed rollback to PG17 + clean upgrade to PG18)"
}

case "${MODE}" in
  unit)        run_unit_tests ;;
  integration) run_integration_tests ;;
  all)         run_unit_tests; run_integration_tests ;;
esac

printf 'ALL PASSED (%d checks)\n' "${PASS_COUNT}"
