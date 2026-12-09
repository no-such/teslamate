#!/bin/bash

set -o errexit
set -o pipefail
set -o nounset

SETTINGS="${PWD}/settings.env"
SERVICES="${PWD}/services.yml"
DATABASE="${PWD}/database.tmp"
POSTGRES=18
TUNNEL_RE='^[A-Za-z0-9][A-Za-z0-9._+/=-]*$'

function style() {
  local msg && msg="$(tput setaf "${1}")${2}"
  test -z "${3-}" || msg+=" $(tput bold)${3}"
  echo -e -n "${msg}$(tput sgr0)"
}

function prompt() {
  while :; do
    style 6 "${1} [and press Enter]: "
    read -r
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
  openssl rand -base64 "${1}" | tr -dc 'A-Za-z0-9' | head -c "${1}"
}

function yaml_val() {
  local d='$' dd='$$' sq="'" v="${1}"
  v="${v//${d}/${dd}}"
  printf "'%s'" "${v//${sq}/${sq}${sq}}"
}

function ask_tunnel() {
  if ! confirm "Do you want to use a Cloudflare tunnel instead of opening ports 80 and 443?"; then
    TUNNEL=""
    return 0
  fi
  style 3 "Create a tunnel in the Cloudflare dashboard (Zero Trust – Networks – Connectors) and copy its token. Do not add a public hostname yet: you will add it after the stack starts and the connector appears online.\n"
  while :; do
    prompt "Specify a token of the tunnel"
    TUNNEL="${REPLY##* }"
    TUNNEL="${TUNNEL#--token=}"
    TUNNEL="${TUNNEL#[\"\']}"
    TUNNEL="${TUNNEL%[\"\']}"
    if [[ "${TUNNEL}" =~ ${TUNNEL_RE} ]]; then
      return 0
    fi
    style 1 "Invalid tunnel token (paste only the token string)\n"
  done
}

# Install Docker if missing
command -v docker &>/dev/null || curl -fsSL https://get.docker.com | sh

umask 077

# Generate a config if missing
TUNNEL=""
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
    ask_tunnel
  else
    DOMAIN="localhost"
  fi
  prompt "Specify a username for accessing TeslaMate" && USERNAME="${REPLY}"
  cat >"${SETTINGS}.part" <<EOL
# Following settings can be changed:
TIMEZONE=Europe/Minsk
DOMAIN=${DOMAIN}
# A token of a Cloudflare tunnel, when it is empty the ports 80 and 443 are published:
TUNNEL=${TUNNEL}
USERNAME=${USERNAME}

# Changing following settings can damage the stack:
TESLA_API_HOST=${API_HOST}
TESLA_WSS_HOST=${WSS_HOST}
ENCRYPTION_SECRET=$(rand 50)
DATABASE_PASSWORD=$(rand 50)
EOL
  mv -f -- "${SETTINGS}.part" "${SETTINGS}"

# Read the config
fi; source "${SETTINGS}"
TUNNEL="${TUNNEL-}"
TESLA_API_HOST="${TESLA_API_HOST:-https://owner-api.teslamotors.com}"
TESLA_WSS_HOST="${TESLA_WSS_HOST:-wss://streaming.vn.teslamotors.com}"

# Backup database to upgrade postgres
if test -e "${SERVICES}"; then
  docker compose --file "${SERVICES}" up --detach database && until \
  docker compose --file "${SERVICES}" exec -T database pg_isready -U teslamate &>/dev/null; do sleep 1; done && \
  docker compose --file "${SERVICES}" exec -T database pg_config --version | grep -oE '[0-9]+' | head -n1 | grep -vq "${POSTGRES}" && { \
    confirm "Upgrading postgres is needed. Would you like to create a backup with old data, upgrade postgres and restore the backup?" || exit 0
    docker compose --file "${SERVICES}" exec -T database pg_dump -U teslamate teslamate > "${DATABASE}" || { rm -f "${DATABASE}"; exit 1; }
  }
fi

BIND=""
test "${DOMAIN}" != "localhost" || BIND="127.0.0.1:"
CF_BLOCK=""
if [[ -n "${TUNNEL}" ]]; then
  CF_BLOCK="
  cloudflared:
    <<: *service
    image: cloudflare/cloudflared:latest
    cap_drop: [ALL]
    networks: [frontend]
    command: tunnel --no-autoupdate run
    environment:
      TUNNEL_TOKEN: $(yaml_val "${TUNNEL}")
      TUNNEL_POST_QUANTUM: \"true\""
fi

# Generate a hardened stack file atomically
cat >"${SERVICES}.part" <<EOL
x-service: &service
  restart: always
  security_opt: ["no-new-privileges:true"]
  logging:
    driver: json-file
    options: { max-size: "10m", max-file: "3" }
x-db-env: &db-env
  DATABASE_HOST: database
  DATABASE_NAME: teslamate
  DATABASE_USER: teslamate
  DATABASE_PASS: $(yaml_val "${DATABASE_PASSWORD}")
networks:
  backend: { internal: true }
  frontend:
services:${CF_BLOCK}
  caddy:
    <<: *service
    image: caddy:2-alpine
    cap_drop: [ALL]
    cap_add: [NET_BIND_SERVICE]
    networks: [backend, frontend]
    ${TUNNEL:+#}ports: ["${BIND}80:80", "${BIND}443:443"]
    volumes:
      - caddy-conf:/etc/caddy
      - caddy-data:/data
  teslamate:
    <<: *service
    image: teslamate/teslamate:latest
    cap_drop: [ALL]
    networks: [backend, frontend]
    depends_on: [database]
    environment:
      <<: *db-env
      ENCRYPTION_KEY: $(yaml_val "${ENCRYPTION_SECRET}")
      VIRTUAL_HOST: ${DOMAIN}
      TZ: $(yaml_val "${TIMEZONE}")
      TESLA_API_HOST: $(yaml_val "${TESLA_API_HOST}")
      TESLA_WSS_HOST: $(yaml_val "${TESLA_WSS_HOST}")
      CHECK_ORIGIN: "true"
      DISABLE_MQTT: "true"
  grafana:
    <<: *service
    image: teslamate/grafana:latest
    cap_drop: [ALL]
    networks: [backend]
    environment:
      <<: *db-env
      GF_AUTH_DISABLE_LOGIN_FORM: "true"
      GF_AUTH_ANONYMOUS_ENABLED: "true"
      GF_SERVER_DOMAIN: ${DOMAIN}
      GF_SERVER_ROOT_URL: https://%(domain)s/grafana/
    volumes: [grafana:/var/lib/grafana]
  database:
    <<: *service
    image: postgres:${POSTGRES}
    networks: [backend]
    environment:
      POSTGRES_DB: teslamate
      POSTGRES_USER: teslamate
      POSTGRES_PASSWORD: $(yaml_val "${DATABASE_PASSWORD}")
    volumes: [database:/var/lib/postgresql]
volumes:
  caddy-conf:
  caddy-data:
  grafana:
  database:
EOL
mv -f -- "${SERVICES}.part" "${SERVICES}"
chmod -- 600 "${SETTINGS}" "${SERVICES}"

# Update the stack
docker compose --file "${SERVICES}" pull

# Generate a password
PASSWORD="$(rand 30)"

GLOBAL_BLOCK=""
[[ -z "${TUNNEL}" ]] || GLOBAL_BLOCK=$'{\n  servers {\n    trusted_proxies static private_ranges\n    client_ip_headers Cf-Connecting-Ip X-Forwarded-For\n  }\n}\n'
HSTS=""
test "${DOMAIN}" = "localhost" || HSTS=$'\n    Strict-Transport-Security "max-age=31536000; includeSubDomains"'

# Generate a Caddyfile
docker compose --file "${SERVICES}" up --detach caddy
docker compose --file "${SERVICES}" exec -T caddy sh -c "umask 077 && cat > /etc/caddy/Caddyfile <<'EOF'
${GLOBAL_BLOCK}${TUNNEL:+http://}${DOMAIN} {
  basic_auth {
    ${USERNAME} $(docker run --rm caddy:2-alpine caddy hash-password -p "${PASSWORD}")
  }
  header {
    X-Content-Type-Options nosniff
    X-Frame-Options SAMEORIGIN
    Referrer-Policy strict-origin-when-cross-origin${HSTS}
  }
  encode zstd gzip
  @grafana_query {
    path /grafana
    expression \"{query} != ''\"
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
EOF"

# Stop the stack
docker compose --file "${SERVICES}" down --remove-orphans

# Restore the backup if exists
if test -s "${DATABASE}"; then
  docker compose --file "${SERVICES}" down --volumes grafana database && \
  docker compose --file "${SERVICES}" up --detach database && until \
  docker compose --file "${SERVICES}" exec -T database pg_isready -U teslamate &>/dev/null; do sleep 1; done && \
  docker compose --file "${SERVICES}" exec -T database psql -U teslamate -d teslamate < "${DATABASE}" && rm -f "${DATABASE}"
fi

# Start the stack
docker compose --file "${SERVICES}" up --detach

# Show next instructions
TUNNEL_NOTE=""
[[ -z "${TUNNEL}" ]] || TUNNEL_NOTE=$'\n\n'"In the Cloudflare dashboard, wait for the connector to appear online, then add (or check) a public hostname for \"${DOMAIN}\" pointing to HTTP service \"caddy:80\"."

style 2 "
Save the following credentials, they will be used to log in to TeslaMate:
– a username \"${USERNAME}\" (was specified by you),
– a password \"${PASSWORD}\" (was generated automatically).${TUNNEL_NOTE}

If it is a fresh installation, do the following additional steps:
1. Go to https://${DOMAIN}/ with your browser, log in with the username \
and the password mentioned above if needed, specify an access token and \
a refresh token which can be generated with an application named Auth my \
Tesla, and click \"Sign in\".
2. Go to https://${DOMAIN}/settings with your browser, log in with the \
username and the password mentioned above if needed, and specify URLs:
– \"https://${DOMAIN}\" as URL for the web app,
– \"https://${DOMAIN}/grafana\" as URL for the dashboards.

Enjoy using TeslaMate!\n"

docker image prune --force &>/dev/null || :
