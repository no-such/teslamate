#!/bin/bash

set -euo pipefail

SETTINGS="${PWD}/settings.env"
SERVICES="${PWD}/services.yml"
DATABASE="${PWD}/database.tmp"
POSTGRES=18
DOMAIN_RE='^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+([a-z]{2,}|xn--[a-z0-9-]*[a-z0-9])$'
TUNNEL_RE='^[A-Za-z0-9][A-Za-z0-9._+/=-]*$'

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

# Generate a config if missing
if test ! -e "${SETTINGS}"; then
  if confirm "Is your Tesla for the Chinese market?"; then
    API_HOST="https://owner-api.vn.cloud.tesla.cn"
    WSS_HOST="wss://streaming.vn.cloud.tesla.cn"
  else
    API_HOST="https://owner-api.teslamotors.com"
    WSS_HOST="wss://streaming.vn.teslamotors.com"
  fi
  if confirm "Do you want to host TeslaMate on a public server?"; then
    while :; do
      prompt "Specify a domain name pointing to this server"
      DOMAIN="$(normalize_domain "${REPLY}")"
      [[ "${DOMAIN}" =~ $DOMAIN_RE ]] && break
      style 1 "Invalid domain name"$'\n'
    done
    if confirm "Do you want to use a Cloudflare tunnel instead of opening ports 80 and 443?"; then
      style 3 "Create a tunnel in the Cloudflare dashboard (Zero Trust – Networks – Connectors), \
add a public hostname with your domain pointing to the service \"http://caddy:80\", \
and copy the token of the tunnel"$'\n'
      while :; do
        prompt "Specify a token of the tunnel" -s
        TUNNEL="${REPLY}"
        [[ "${TUNNEL}" =~ (^|[[:space:]])(--token|install)[[:space:]]+([^[:space:]]+)$ ]] && TUNNEL="${BASH_REMATCH[3]}"
        [[ "${TUNNEL}" =~ $TUNNEL_RE ]] && break
        style 1 "Invalid tunnel token (paste only the token string)"$'\n'
      done
    fi
  else
    DOMAIN="localhost"
  fi
  prompt "Specify a username for accessing TeslaMate"
  USERNAME="${REPLY}"
  ENCRYPTION_SECRET="$(rand 50)" || die "Failed to generate secrets"
  DATABASE_PASSWORD="$(rand 50)" || die "Failed to generate secrets"
  test "${#ENCRYPTION_SECRET}" -eq 50 && test "${#DATABASE_PASSWORD}" -eq 50 || die "Failed to generate secrets"
  cat >"${SETTINGS}.part" <<EOL
# Following settings can be changed:
TIMEZONE=Europe/Minsk
DOMAIN=${DOMAIN}
USERNAME=${USERNAME}
# A token of a Cloudflare tunnel, when it is empty the ports 80 and 443 are published:
TUNNEL=${TUNNEL-}

# Changing following settings can damage the stack:
TESLA_API_HOST=${API_HOST}
TESLA_WSS_HOST=${WSS_HOST}
ENCRYPTION_SECRET=${ENCRYPTION_SECRET}
DATABASE_PASSWORD=${DATABASE_PASSWORD}
EOL
  mv "${SETTINGS}.part" "${SETTINGS}"

# Read the config, configs generated earlier have no tunnel
fi; source "${SETTINGS}"
TIMEZONE="${TIMEZONE:-Europe/Minsk}"
DOMAIN="$(normalize_domain "${DOMAIN-}")"
TUNNEL="$(trim "${TUNNEL-}")"
TESLA_API_HOST="$(trim "${TESLA_API_HOST-}")"
TESLA_API_HOST="${TESLA_API_HOST:-https://owner-api.teslamotors.com}"
TESLA_WSS_HOST="$(trim "${TESLA_WSS_HOST-}")"
TESLA_WSS_HOST="${TESLA_WSS_HOST:-wss://streaming.vn.teslamotors.com}"

# Validate settings before modifying stack files
test "${DOMAIN}" = "localhost" || [[ "${DOMAIN}" =~ $DOMAIN_RE ]] || die "Invalid DOMAIN in ${SETTINGS}"
test -z "${TUNNEL}" || test "${DOMAIN}" != "localhost" || die "Cloudflare tunnel cannot be used with localhost"
test -z "${TUNNEL}" || [[ "${TUNNEL}" =~ $TUNNEL_RE ]] || die "Invalid TUNNEL in ${SETTINGS}"
test -n "${ENCRYPTION_SECRET-}" && test -n "${DATABASE_PASSWORD-}" || die "Missing ENCRYPTION_SECRET or DATABASE_PASSWORD in ${SETTINGS}"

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
    image: caddy:2-alpine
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

# Generate a password, a session token and a password hash
PASSWORD="$(rand 30)"
SESSION="$(rand 50)"
HASH="$(printf '%s\n' "${PASSWORD}" | docker run --rm --interactive caddy:2-alpine caddy hash-password)"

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
test "${DOMAIN}" = "localhost" || HSTS=$'\n      Strict-Transport-Security "max-age=31536000; includeSubDomains"'

# Generate a Caddyfile, secrets are passed through stdin to keep them out of the process list,
# a one-off container is used because it does not publish the ports of the service
docker compose --file "${SERVICES}" run --rm -T --no-deps caddy sh -c "umask 077 && cat > /etc/caddy/Caddyfile && chmod 600 /etc/caddy/Caddyfile" <<EOL
${CADDY_GLOBAL}${TUNNEL:+http://}${DOMAIN} {
  route {${TUNNEL:+
    # Cloudflare terminates TLS in front of the tunnel but does not force HTTPS
    # by default, so redirect the plain HTTP visitors before they are asked for
    # the password. Only cloudflared reaches this port, its header is trusted
    @insecure header X-Forwarded-Proto http
    redir @insecure https://{host"}"{uri"}" 308}
    header {
      X-Content-Type-Options nosniff
      X-Frame-Options SAMEORIGIN
      Referrer-Policy strict-origin-when-cross-origin${HSTS}
    }
    # WebKit does not send Basic Auth credentials on WebSocket handshakes
    # (https://bugs.webkit.org/show_bug.cgi?id=80362), so only handshakes of
    # the known endpoints are authenticated by the cookie issued below, any
    # other request is always authenticated by the password. The route block
    # keeps basic_auth ahead of the header directive, otherwise the default
    # order applies and the cookie leaks in unauthorized responses
    @unauthenticated {
      not {
        path /live/websocket /grafana/api/live/ws
        header Upgrade websocket
        header_regexp Cookie "(^|;\s*)caddy_session=${SESSION}(\s*;|\$)"
      }
    }
    basic_auth @unauthenticated {
      ${USERNAME} ${HASH}
    }
    @unauthorized not header_regexp Cookie "(^|;\s*)caddy_session=${SESSION}(\s*;|\$)"
    header @unauthorized +Set-Cookie "caddy_session=${SESSION}; Secure; HttpOnly; SameSite=Lax; Path=/"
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
style 2 "
Save the following credentials, they will be used to log in to TeslaMate:
– a username \"${USERNAME}\" (was specified by you),
– a password \"${PASSWORD}\" (was generated automatically).

If it is a fresh installation, do the following additional steps:
1. Go to https://${DOMAIN}/ with your browser, log in with the username \
and the password mentioned above if needed, specify an access token and \
a refresh token which can be generated with an application named Auth my \
Tesla, and click \"Sign in\".
2. Go to https://${DOMAIN}/settings with your browser, log in with the \
username and the password mentioned above if needed, and specify URLs:
– \"https://${DOMAIN}\" as URL for the web app,
– \"https://${DOMAIN}/grafana\" as URL for the dashboards.${TUNNEL:+

Check in the Cloudflare dashboard that the tunnel is healthy and its public hostname \
\"${DOMAIN}\" points to the service \"http://caddy:80\".}

Enjoy using TeslaMate!
"
