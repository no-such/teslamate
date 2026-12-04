#!/bin/bash

set -euo pipefail

SETTINGS="${PWD}/settings.env"
SERVICES="${PWD}/services.yml"
DATABASE="${PWD}/database.tmp"
POSTGRES=18
LOCK="ghcr.io/no-such/lock:latest"
DOMAIN_RE='^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+([a-z]{2,}|xn--[a-z0-9-]*[a-z0-9])$'
TUNNEL_RE='^[A-Za-z0-9][A-Za-z0-9._+/=-]*$'
HASH_RE='^\$(argon2id|2[aby])\$[A-Za-z0-9$=,./+_-]+$'
TOTP_RE='^[A-Z2-7]{26,}$'

ORIG_STTY=""
test ! -t 0 || ORIG_STTY="$(stty -g 2>/dev/null || true)"
function cleanup() {
  test -z "${ORIG_STTY}" || stty "${ORIG_STTY}" 2>/dev/null || true
  rm -f "${SETTINGS}.part" "${SERVICES}.part" "${DATABASE}.part"
}
trap cleanup EXIT
trap 'exit 130' INT

USE_COLOR=0
if test -t 1 && test -z "${NO_COLOR-}" && test -n "${TERM-}" && test "${TERM}" != "dumb" && command -v tput &>/dev/null; then
  tput setaf 1 &>/dev/null && tput sgr0 &>/dev/null && USE_COLOR=1
fi

function style() {
  local c="" r=""
  if test "${USE_COLOR}" -eq 1; then
    c="$(tput setaf "${1}" 2>/dev/null || true)"
    r="$(tput sgr0 2>/dev/null || true)"
  fi
  printf '%s%s%s' "${c}" "${2}" "${r}"
}

function die() {
  style 1 "${1}"$'\n'
  exit 1
}

function trim() {
  local s="${1}"
  s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "${s}"
}

function prompt() {
  local val=""
  while :; do
    style 6 "${1} [and press Enter]: "
    if test "${2-}" = "-s"; then
      IFS= read -r -s val || { printf '\n'; exit 1; }
      printf '\n'
    else
      IFS= read -r val || { printf '\n'; exit 1; }
    fi
    val="$(trim "${val}")"
    if test -n "${val}"; then
      REPLY="${val}"
      return 0
    fi
  done
}

function confirm() {
  while :; do
    style 6 "${1} [Y/N] "
    REPLY=""
    read -r -s -n 1 || { printf '\n'; exit 1; }
    [[ "${REPLY}" =~ ^[yY]$ ]] && printf 'Y\n' && sleep 1 && return 0
    [[ "${REPLY}" =~ ^[nN]$ ]] && printf 'N\n' && sleep 1 && return 1
    style 1 "Please press Y or N"$'\n'
  done
}

function rand() {
  local out="" chunk=""
  while test "${#out}" -lt "${1}"; do
    chunk="$(openssl rand -base64 "$(( ${1} * 3 ))" | tr -dc "${2:-A-Za-z0-9}")" || return 1
    test -n "${chunk}" || return 1
    out+="${chunk}"
  done
  printf '%s' "${out:0:${1}}"
}

function normalize_domain() {
  local d
  d="$(printf '%s' "$(trim "${1}")" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
  d="${d#*://}"; d="${d#//}"; d="${d%%[/?#]*}"; d="${d##*@}"; d="${d%%:*}"; d="${d%.}"
  printf '%s' "${d}"
}

function yaml_env() {
  local d='$' dd='$$' sq="'" v
  v="${2//$d/$dd}"
  printf "'%s=%s'" "${1}" "${v//$sq/$sq$sq}"
}

function env_val() {
  local sq="'" bs='\'
  if [[ "${1}" =~ ^[A-Za-z0-9._/:+=-]*$ ]]; then
    printf '%s' "${1}"
  else
    printf "'%s'" "${1//$sq/$sq$bs$sq$sq}"
  fi
}

function write_settings() {
  cat >"${SETTINGS}.part" <<EOL
# Following settings can be changed:
TIMEZONE=$(env_val "${TIMEZONE}")
DOMAIN=$(env_val "${DOMAIN}")
# A token of a Cloudflare tunnel, when it is empty the ports 80 and 443 are published:
TUNNEL=$(env_val "${TUNNEL}")
# A password hash (Argon2id/bcrypt), when it is empty a new password is generated:
PASSWORD_HASH=$(env_val "${PASSWORD_HASH}")
# A Base32 TOTP secret (>= 128 bits), when it is empty 2FA is disabled:
TOTP=$(env_val "${TOTP}")

# Changing following settings can damage the stack:
TESLA_API_HOST=$(env_val "${TESLA_API_HOST}")
TESLA_WSS_HOST=$(env_val "${TESLA_WSS_HOST}")
ENCRYPTION_SECRET=$(env_val "${ENCRYPTION_SECRET}")
DATABASE_PASSWORD=$(env_val "${DATABASE_PASSWORD}")
EOL
  mv "${SETTINGS}.part" "${SETTINGS}"
}

function ask_domain() {
  if confirm "Do you want to host TeslaMate on a public server?"; then
    while :; do
      prompt "Specify a domain name pointing to this server"
      DOMAIN="$(normalize_domain "${REPLY}")"
      [[ "${DOMAIN}" =~ $DOMAIN_RE ]] && break
      style 1 "Invalid domain name"$'\n'
    done
  else
    DOMAIN="localhost"
    TUNNEL=""
  fi
}

function ask_tunnel() {
  if confirm "Do you want to use a Cloudflare tunnel instead of opening ports 80 and 443?"; then
    style 3 "Create a tunnel in the Cloudflare dashboard (Zero Trust – Networks – Connectors) \
and copy the token of the tunnel. Do not add a public hostname yet: you will add it \
after the stack starts and the connector appears online."$'\n'
    while :; do
      prompt "Specify a token of the tunnel" -s
      TUNNEL="${REPLY}"
      [[ "${TUNNEL}" =~ (^|[[:space:]])(--token|install)[[:space:]]+([^[:space:]]+)$ ]] && TUNNEL="${BASH_REMATCH[3]}"
      [[ "${TUNNEL}" =~ $TUNNEL_RE ]] && break
      style 1 "Invalid tunnel token (paste only the token string)"$'\n'
    done
  else
    TUNNEL=""
  fi
}

function ask_totp() {
  if confirm "${1:-Do you want to enable 2FA (TOTP)?}"; then
    TOTP="$(rand 32 'A-Z2-7')" || die "Failed to generate secrets"
    test "${#TOTP}" -eq 32 || die "Failed to generate secrets"
    TOTP_CHANGED=1
  else
    TOTP=""
  fi
}

function ready() {
  for _ in {1..120}; do
    docker compose --file "${SERVICES}" exec -T database pg_isready -h localhost -U teslamate &>/dev/null && return 0
    sleep 1
  done
  style 1 "The database is not ready, check its logs: docker compose --file services.yml logs database"$'\n'
  return 1
}

# Install Docker on Linux if missing; on macOS require Docker Desktop/Colima
if ! command -v docker &>/dev/null; then
  test "$(uname -s)" != "Darwin" || die "Install and start Docker Desktop (or Colima) on macOS first"
  curl -fsSL https://get.docker.com | sh
fi
docker info &>/dev/null || die "Docker daemon is not running or not accessible (try sudo or the docker group)"
docker compose version &>/dev/null || die "Docker Compose v2 is required"

# Create the files with the secrets and the backups readable by their owner only
umask 077

# Generate a config if missing, or review and optionally update an existing one
PASSWORD=""
PASSWORD_HASH=""
TOTP_CHANGED=0
if test ! -e "${SETTINGS}"; then
  if confirm "Is your Tesla for the Chinese market?"; then
    TESLA_API_HOST="https://owner-api.vn.cloud.tesla.cn"
    TESLA_WSS_HOST="wss://streaming.vn.cloud.tesla.cn"
  else
    TESLA_API_HOST="https://owner-api.teslamotors.com"
    TESLA_WSS_HOST="wss://streaming.vn.teslamotors.com"
  fi
  TIMEZONE="Europe/Minsk"
  TUNNEL=""
  TOTP=""
  ask_domain
  test "${DOMAIN}" = "localhost" || ask_tunnel
  ask_totp
  ENCRYPTION_SECRET="$(rand 50)" || die "Failed to generate secrets"
  DATABASE_PASSWORD="$(rand 50)" || die "Failed to generate secrets"
  test "${#ENCRYPTION_SECRET}" -eq 50 && test "${#DATABASE_PASSWORD}" -eq 50 || die "Failed to generate secrets"
  write_settings
else
  # Read the config, configs generated earlier have no tunnel, password hash or totp
  source "${SETTINGS}"
  TIMEZONE="$(trim "${TIMEZONE-}")"
  TIMEZONE="${TIMEZONE:-Europe/Minsk}"
  DOMAIN="$(normalize_domain "${DOMAIN-}")"
  TUNNEL="$(trim "${TUNNEL-}")"
  PASSWORD_HASH="$(trim "${PASSWORD_HASH-}")"
  TOTP="$(printf '%s' "$(trim "${TOTP-}")" | LC_ALL=C tr '[:lower:]' '[:upper:]' | tr -d ' \t-')"
  while [[ "${TOTP}" == *= ]]; do TOTP="${TOTP%=}"; done
  TESLA_API_HOST="$(trim "${TESLA_API_HOST-}")"
  TESLA_API_HOST="${TESLA_API_HOST:-https://owner-api.teslamotors.com}"
  TESLA_WSS_HOST="$(trim "${TESLA_WSS_HOST-}")"
  TESLA_WSS_HOST="${TESLA_WSS_HOST:-wss://streaming.vn.teslamotors.com}"

  # Validate settings before prompting or modifying stack files
  test "${DOMAIN}" = "localhost" || [[ "${DOMAIN}" =~ $DOMAIN_RE ]] || die "Invalid DOMAIN in ${SETTINGS}"
  test -z "${TUNNEL}" || test "${DOMAIN}" != "localhost" || die "Cloudflare tunnel cannot be used with localhost"
  test -z "${TUNNEL}" || [[ "${TUNNEL}" =~ $TUNNEL_RE ]] || die "Invalid TUNNEL in ${SETTINGS}"
  test -z "${PASSWORD_HASH}" || [[ "${PASSWORD_HASH}" =~ $HASH_RE ]] || die "Invalid PASSWORD_HASH in ${SETTINGS}"
  if test -n "${TOTP}"; then
    [[ "${TOTP}" =~ $TOTP_RE ]] && test $(( ${#TOTP} % 8 )) -ne 1 && test $(( ${#TOTP} % 8 )) -ne 3 && test $(( ${#TOTP} % 8 )) -ne 6 \
      || die "Invalid TOTP in ${SETTINGS} (must be Base32, at least 128 bits)"
  fi
  test -n "${ENCRYPTION_SECRET-}" && test -n "${DATABASE_PASSWORD-}" || die "Missing ENCRYPTION_SECRET or DATABASE_PASSWORD in ${SETTINGS}"

  # Preserve an existing lock password hash from Caddyfile when upgrading from a config without PASSWORD_HASH
  SAVE_SETTINGS=0
  if test -z "${PASSWORD_HASH}" && test -e "${SERVICES}"; then
    EXISTING_HASH="$(docker compose --file "${SERVICES}" run --rm -T --no-deps --entrypoint cat caddy /etc/caddy/Caddyfile 2>/dev/null \
      | awk '/^[[:space:]]*lock[[:space:]]*[{]/{f=1; next} f && /^[[:space:]]*password[[:space:]]+/{print $2; exit} f && /[}]/{f=0}' || true)"
    if [[ "${EXISTING_HASH}" =~ $HASH_RE ]]; then
      PASSWORD_HASH="${EXISTING_HASH}"
      SAVE_SETTINGS=1
    fi
  fi

  ACCESS_DESC="ports 80 and 443"
  test -z "${TUNNEL}" || ACCESS_DESC="Cloudflare tunnel"
  PASS_DESC="will be generated"
  test -z "${PASSWORD_HASH}" || PASS_DESC="saved"
  TOTP_DESC="disabled"
  test -z "${TOTP}" || TOTP_DESC="enabled"
  style 3 "Current settings:
– domain: ${DOMAIN}
– access: ${ACCESS_DESC}
– password: ${PASS_DESC}
– 2FA (TOTP): ${TOTP_DESC}"$'\n'
  if ! confirm "Keep these settings?"; then
    confirm "Keep domain \"${DOMAIN}\"?" || ask_domain
    if test "${DOMAIN}" != "localhost"; then
      if test -n "${TUNNEL}"; then
        confirm "Keep current Cloudflare tunnel?" || ask_tunnel
      else
        ask_tunnel
      fi
    fi
    if test -n "${PASSWORD_HASH}"; then
      confirm "Keep current password (answer N to regenerate)?" || PASSWORD_HASH=""
    fi
    if test -n "${TOTP}"; then
      confirm "Keep current 2FA (TOTP)?" || ask_totp "Do you want to generate a new 2FA (TOTP) secret?"
    else
      ask_totp
    fi
    SAVE_SETTINGS=1
  fi
  test "${SAVE_SETTINGS}" -eq 0 || write_settings
fi

# Fail fast if an invalid or empty backup path was placed manually
if { test -e "${DATABASE}" || test -L "${DATABASE}"; } && { test ! -f "${DATABASE}" || test ! -s "${DATABASE}"; }; then
  die "The backup file ${DATABASE} is empty or not a regular file"
fi

# Backup the database to upgrade postgres, an existing backup is going to be restored anyway
if test -e "${SERVICES}" && test ! -s "${DATABASE}"; then
  docker compose --file "${SERVICES}" up --detach database
  ready
  VERSION="$(docker compose --file "${SERVICES}" exec -T database pg_config --version)"
  [[ "${VERSION}" =~ [0-9]+ ]] && VERSION="${BASH_REMATCH[0]}" || VERSION=""
  if test -n "${VERSION}" && test "${VERSION}" -lt "${POSTGRES}"; then
    confirm "Upgrading postgres is needed. Would you like to create a backup with old data, upgrade postgres and restore the backup?" || exit 0
    docker compose --file "${SERVICES}" stop teslamate grafana
    docker compose --file "${SERVICES}" exec -T database pg_dump -U teslamate teslamate > "${DATABASE}.part"
    mv "${DATABASE}.part" "${DATABASE}"
  fi
fi

# Bind localhost deployments to loopback only
BIND=""
test "${DOMAIN}" != "localhost" || BIND="127.0.0.1:"

# Generate a stack file atomically so an error cannot truncate an existing one
cat >"${SERVICES}.part" <<EOL
x-logging: &logging
  logging:
    driver: json-file
    options:
      max-size: "10m"
      max-file: "3"
services:${TUNNEL:+
  cloudflared:
    image: cloudflare/cloudflared:latest
    restart: always
    <<: *logging
    command: tunnel --no-autoupdate run
    environment:
      - $(yaml_env TUNNEL_TOKEN "${TUNNEL}")
      - TUNNEL_POST_QUANTUM=true}
  caddy:
    image: ${LOCK}
    restart: always
    <<: *logging
    ${TUNNEL:+#}ports: ["${BIND}80:80", "${BIND}443:443"]
    volumes:
      - caddy-conf:/etc/caddy
      - caddy-data:/data
  teslamate:
    image: teslamate/teslamate:latest
    restart: always
    <<: *logging
    depends_on:
      - database
    environment:
      - DATABASE_HOST=database
      - DATABASE_NAME=teslamate
      - DATABASE_USER=teslamate
      - $(yaml_env DATABASE_PASS "${DATABASE_PASSWORD}")
      - $(yaml_env ENCRYPTION_KEY "${ENCRYPTION_SECRET}")
      - VIRTUAL_HOST=${DOMAIN}
      - $(yaml_env TZ "${TIMEZONE}")
      - $(yaml_env TESLA_API_HOST "${TESLA_API_HOST}")
      - $(yaml_env TESLA_WSS_HOST "${TESLA_WSS_HOST}")
      - CHECK_ORIGIN=true
      - DISABLE_MQTT=true
    cap_drop:
      - all
  grafana:
    image: teslamate/grafana:latest
    restart: always
    <<: *logging
    environment:
      - DATABASE_HOST=database
      - DATABASE_NAME=teslamate
      - DATABASE_USER=teslamate
      - $(yaml_env DATABASE_PASS "${DATABASE_PASSWORD}")
      - GF_AUTH_DISABLE_LOGIN_FORM=true
      - GF_AUTH_ANONYMOUS_ENABLED=true
      - GF_SERVER_DOMAIN=${DOMAIN}
      - GF_SERVER_ROOT_URL=https://%(domain)s/grafana/
    volumes:
      - grafana:/var/lib/grafana
  database:
    image: postgres:${POSTGRES}
    restart: always
    <<: *logging
    environment:
      - POSTGRES_DB=teslamate
      - POSTGRES_USER=teslamate
      - $(yaml_env POSTGRES_PASSWORD "${DATABASE_PASSWORD}")
    volumes:
      - database:/var/lib/postgresql
volumes:
  caddy-conf:
  caddy-data:
  grafana:
  database:
EOL
mv "${SERVICES}.part" "${SERVICES}"

# Keep the generated files with the secrets readable by their owner only
chmod 600 "${SETTINGS}" "${SERVICES}"
test ! -e "${DATABASE}" || chmod 600 "${DATABASE}"

# Update the stack
docker compose --file "${SERVICES}" pull

# Generate a password and an Argon2id password hash if needed
if test -z "${PASSWORD_HASH}"; then
  PASSWORD="$(rand 30)" || die "Failed to generate secrets"
  PASSWORD_HASH="$(printf '%s\n' "${PASSWORD}" | docker run --rm --interactive "${LOCK}" caddy hash-password --algorithm argon2id)"
  [[ "${PASSWORD_HASH}" =~ $HASH_RE ]] || die "Failed to hash password"
  write_settings
  chmod 600 "${SETTINGS}"
fi

# Prepare optional Caddy blocks for Cloudflare tunnel and HSTS
CADDY_GLOBAL=""
if test -n "${TUNNEL}"; then
  CADDY_GLOBAL="{
  servers {
    trusted_proxies static private_ranges
    client_ip_headers Cf-Connecting-Ip X-Forwarded-For
  }
}
"
fi
HSTS=""
test "${DOMAIN}" = "localhost" || HSTS=$'\n    Strict-Transport-Security "max-age=31536000; includeSubDomains"'

# Generate a Caddyfile, secrets are passed through stdin to keep them out of the process list,
# a one-off container is used because it does not publish the ports of the service
docker compose --file "${SERVICES}" run --rm -T --no-deps caddy sh -c "umask 077 && cat > /etc/caddy/Caddyfile && chmod 600 /etc/caddy/Caddyfile" <<EOL
${CADDY_GLOBAL}${TUNNEL:+http://}${DOMAIN} {
  lock {
    password ${PASSWORD_HASH}${TOTP:+
    totp ${TOTP}}
    title TeslaMate
  }
  header {
    X-Content-Type-Options nosniff
    X-Frame-Options SAMEORIGIN
    Referrer-Policy strict-origin-when-cross-origin${HSTS}
  }
  encode zstd gzip
  @grafana_query {
    path /grafana
    expression "{query} != ''"
  }
  redir @grafana_query /grafana/?{query} 308
  redir /grafana /grafana/ 308
  handle_path /grafana/* {
    reverse_proxy grafana:3000 {
      header_down -X-Content-Type-Options
      header_down -X-Frame-Options
      header_down -Referrer-Policy
    }
  }
  reverse_proxy teslamate:4000 {
    header_down -X-Content-Type-Options
    header_down -X-Frame-Options
    header_down -Referrer-Policy
  }
}
EOL

# Stop the stack
docker compose --file "${SERVICES}" down --remove-orphans

# Restore the backup if exists, clearing only the database volume so Caddy and Grafana data stay intact
if test -s "${DATABASE}"; then
  docker compose --file "${SERVICES}" run --rm -T --no-deps --entrypoint sh database -c \
    'rm -rf /var/lib/postgresql/* /var/lib/postgresql/.[!.]* /var/lib/postgresql/..?*'
  docker compose --file "${SERVICES}" up --detach database
  ready
  docker compose --file "${SERVICES}" exec -T database psql -v ON_ERROR_STOP=1 -U teslamate -d teslamate -c \
    "CREATE EXTENSION IF NOT EXISTS cube WITH SCHEMA public; CREATE EXTENSION IF NOT EXISTS earthdistance WITH SCHEMA public;"
  docker compose --file "${SERVICES}" exec -T database psql -v ON_ERROR_STOP=1 -U teslamate -d teslamate < "${DATABASE}"
  rm -f "${DATABASE}"
fi

# Start the stack
docker compose --file "${SERVICES}" up --detach

# Remove old images, the credentials below are shown even if it fails
docker image prune --force || true

# Show next instructions
CREDS=""
test -z "${PASSWORD}" || CREDS+=$'\n'"– a password \"${PASSWORD}\" (was generated automatically)"
if test "${TOTP_CHANGED}" -eq 1 && test -n "${TOTP}"; then
  test -z "${CREDS}" || CREDS+=","
  CREDS+=$'\n'"– a 2FA (TOTP) secret \"${TOTP}\""
fi
if test -n "${CREDS}"; then
  CREDS="Save the following credentials, they will be used to log in to TeslaMate:${CREDS}."
elif test -n "${TOTP}"; then
  CREDS="Your existing password and 2FA (TOTP) were kept unchanged."
else
  CREDS="Your existing password was kept unchanged."
fi

style 2 "
${CREDS}${TUNNEL:+

In the Cloudflare dashboard, wait for the connector to appear online, then add (or check) \
a public hostname for \"${DOMAIN}\" pointing to the service \"http://caddy:80\" (HTTP).}

If it is a fresh installation, do the following additional steps:
1. Go to https://${DOMAIN}/ with your browser, log in with the password \
mentioned above${TOTP:+ and a 6-digit TOTP code}, specify an access token and \
a refresh token generated with \"Auth app for Tesla\" or \"Tesla Auth\" \
(https://docs.teslamate.org/docs/faq/#how-to-generate-your-own-tokens), and click \"Sign in\".
2. Go to https://${DOMAIN}/settings with your browser and specify URLs:
– \"https://${DOMAIN}\" as URL for the web app,
– \"https://${DOMAIN}/grafana\" as URL for the dashboards.

Enjoy using TeslaMate!
"
