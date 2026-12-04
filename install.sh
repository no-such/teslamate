#!/bin/bash

set -o errexit
set -o pipefail
set -o nounset

SETTINGS="${PWD}/settings.env"
SERVICES="${PWD}/services.yml"
DATABASE="${PWD}/database.tmp"
POSTGRES=18

function style() {
  local msg && msg="$(tput setaf "${1}")${2}"
  test -z "${3-}" || msg+=" $(tput bold)${3}"
  echo -e -n "${msg}$(tput sgr0)"
}

function prompt() {
  while :; do
    style 6 "${1} [and press Enter]: "
    read -r ${2-}
    test -z "${2-}" || echo
    test -z "${REPLY}" || return 0
  done
}

function confirm() {
  while :; do
    style 6 "${1} [Y/N] "
    read -r -s -n 1
    [[ "${REPLY}" =~ ^y|Y$ ]] && echo "Y" && sleep 1 && return 0
    [[ "${REPLY}" =~ ^n|N$ ]] && echo "N" && sleep 1 && return 1
    style 1 "${REPLY} is a wrong answer\n"
  done
}

function rand() {
  openssl rand -base64 ${1} | tr -dc 'A-Za-z0-9' | head -c ${1}
}

function ready() {
  for _ in {1..120}; do
    docker compose --file "${SERVICES}" exec -T database pg_isready -h localhost -U teslamate &>/dev/null && return 0
    sleep 1
  done
  style 1 "The database is not ready, check its logs: docker compose --file services.yml logs database\n"
  return 1
}

# Install Docker if missing
command -v docker &>/dev/null || curl -fsSL https://get.docker.com | sh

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
    prompt "Specify a domain name pointing to this server" && DOMAIN="${REPLY}"
    DOMAIN="$(echo "${DOMAIN}" | tr '[:upper:]' '[:lower:]')"; DOMAIN="${DOMAIN#*://}"; DOMAIN="${DOMAIN%%[:/]*}"
    if confirm "Do you want to use a Cloudflare tunnel instead of opening ports 80 and 443?"; then
      style 3 "Create a tunnel in the Cloudflare dashboard (Zero Trust – Networks – Tunnels), \
add a public hostname with your domain pointing to the service \"http://caddy:80\", \
and copy the token of the tunnel\n"
      prompt "Specify a token of the tunnel" -s && TUNNEL="${REPLY}"
    fi
  else
    DOMAIN="localhost"
  fi
  prompt "Specify a username for accessing TeslaMate" && USERNAME="${REPLY}"
  cat >"${SETTINGS}" <<EOL
# Following settings can be changed:
TIMEZONE=Europe/Minsk
DOMAIN=${DOMAIN}
USERNAME=${USERNAME}
# A token of a Cloudflare tunnel, when it is empty the ports 80 and 443 are published:
TUNNEL=${TUNNEL-}

# Changing following settings can damage the stack:
TESLA_API_HOST=${API_HOST}
TESLA_WSS_HOST=${WSS_HOST}
ENCRYPTION_SECRET=$(rand 50)
DATABASE_PASSWORD=$(rand 50)
EOL

# Read the config, configs generated earlier have no tunnel
fi; source "${SETTINGS}"; TUNNEL="${TUNNEL-}"

# Fail fast if an invalid or empty backup path was placed manually
if { test -e "${DATABASE}" || test -L "${DATABASE}"; } && { test ! -f "${DATABASE}" || test ! -s "${DATABASE}"; }; then
  style 1 "The backup file ${DATABASE} is empty or not a regular file\n"
  exit 1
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

# Generate a stack file
cat >"${SERVICES}" <<EOL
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
      - TUNNEL_TOKEN=${TUNNEL}}
  caddy:
    image: caddy:2-alpine
    restart: always
    <<: *logging
    ${TUNNEL:+#}ports: ["80:80", "443:443"]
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
      - DATABASE_PASS=${DATABASE_PASSWORD}
      - ENCRYPTION_KEY=${ENCRYPTION_SECRET}
      - VIRTUAL_HOST=${DOMAIN}
      - TZ=${TIMEZONE}
      - TESLA_API_HOST=${TESLA_API_HOST}
      - TESLA_WSS_HOST=${TESLA_WSS_HOST}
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
      - DATABASE_PASS=${DATABASE_PASSWORD}
      - GF_AUTH_DISABLE_LOGIN_FORM=true
      - GF_AUTH_ANONYMOUS_ENABLED=true
      - GF_SERVER_DOMAIN=${DOMAIN}
      - GF_SERVER_ROOT_URL=%(protocol)s://%(domain)s/grafana
    volumes:
      - grafana:/var/lib/grafana
  database:
    image: postgres:${POSTGRES}
    restart: always
    <<: *logging
    environment:
      - POSTGRES_DB=teslamate
      - POSTGRES_USER=teslamate
      - POSTGRES_PASSWORD=${DATABASE_PASSWORD}
    volumes:
      - database:/var/lib/postgresql
volumes:
  caddy-conf:
  caddy-data:
  grafana:
  database:
EOL

# Keep the generated files with the secrets readable by their owner only
chmod 600 "${SETTINGS}" "${SERVICES}"
test ! -e "${DATABASE}" || chmod 600 "${DATABASE}"

# Update the stack
docker compose --file "${SERVICES}" pull

# Generate a password, a session token and a password hash
PASSWORD="$(rand 30)"
SESSION="$(rand 50)"
HASH="$(printf '%s\n' "${PASSWORD}" | docker run --rm --interactive caddy:2-alpine caddy hash-password)"

# Generate a Caddyfile, secrets are passed through stdin to keep them out of the process list,
# a one-off container is used because it does not publish the ports of the service
docker compose --file "${SERVICES}" run --rm -T caddy sh -c "cat > /etc/caddy/Caddyfile" <<EOL
${TUNNEL:+http://}${DOMAIN} {
  route {${TUNNEL:+
    # Cloudflare terminates TLS in front of the tunnel but does not force HTTPS
    # by default, so redirect the plain HTTP visitors before they are asked for
    # the password. Only cloudflared reaches this port, its header is trusted
    @insecure header X-Forwarded-Proto http
    redir @insecure https://{host"}"{uri"}" 308}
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
    handle_path /grafana* {
      reverse_proxy grafana:3000
    }
    reverse_proxy teslamate:4000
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
– \"https://${DOMAIN}/grafana\" as URL for the dashboards.${TUNNEL:+\n3. Check in the Cloudflare \
dashboard that the tunnel is healthy and its public hostname \"${DOMAIN}\" points to the service \
\"http://caddy:80\".}

Enjoy using TeslaMate!\n"