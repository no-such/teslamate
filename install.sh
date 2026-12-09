#!/bin/bash

set -o errexit
set -o pipefail
set -o nounset

SETTINGS="${PWD}/settings.env"
SERVICES="${PWD}/services.yml"
DATABASE="${PWD}/database.tmp"
POSTGRES=18
LOCK="ghcr.io/no-such/lock:latest"
DEFAULT_API="https://owner-api.teslamotors.com"
DEFAULT_WSS="wss://streaming.vn.teslamotors.com"
TUNNEL_RE='^[A-Za-z0-9][A-Za-z0-9._+/=-]*$'
HASH_RE='^[$](argon2id|2[aby])[$][A-Za-z0-9$=,./+_-]+$'
AUTO_YES=0

while (( $# > 0 )); do
  case "${1}" in
    -y|--yes) AUTO_YES=1; shift ;;
    -h|--help) printf 'Usage: install.sh [-y|--yes] [-h|--help]\n' >&2; exit 0 ;;
    *) printf 'Unknown option: %s\n' "${1}" >&2; exit 2 ;;
  esac
done

function style() {
  local msg && msg="$(tput setaf "${1}")${2}"
  test -z "${3-}" || msg+=" $(tput bold)${3}"
  echo -e -n "${msg}$(tput sgr0)"
}

function prompt() {
  while :; do
    style 6 "${1} [and press Enter]: "
    if [[ "${2-}" == "-s" && -t 0 ]]; then
      IFS= read -r -s REPLY
      printf '\n'
    else
      IFS= read -r REPLY
    fi
    test -z "${REPLY}" || return 0
  done
}

function confirm() {
  while :; do
    style 6 "${1} [Y/N] "
    read -r -s -n 1
    [[ "${REPLY}" =~ ^y|Y$ ]] && echo "Y" && return 0
    [[ "${REPLY}" =~ ^n|N$ ]] && echo "N" && return 1
    style 1 "\nPlease press Y or N\n"
  done
}

function rand() {
  local len="${1}" charset="${2:-A-Za-z0-9}" out="" chunk=""
  while (( ${#out} < len )); do
    chunk="$(openssl rand -base64 "$(( len * 3 ))" | LC_ALL=C tr -dc "${charset}")"
    out+="${chunk}"
  done
  printf '%s' "${out:0:${len}}"
}

function env_val() {
  local sq="'" bs="\\"
  if [[ "${1}" =~ ^[A-Za-z0-9._/:+=-]*$ ]]; then
    printf '%s' "${1}"
  else
    printf "'%s'" "${1//${sq}/${sq}${bs}${sq}${sq}}"
  fi
}

function yaml_val() {
  local d='$' dd='$$' sq="'" v="${1}"
  v="${v//${d}/${dd}}"
  printf "'%s'" "${v//${sq}/${sq}${sq}}"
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
  mv -f -- "${SETTINGS}.part" "${SETTINGS}"
}

function ask_domain() {
  if ! confirm "Do you want to host TeslaMate on a public server?"; then
    DOMAIN="localhost"
    TUNNEL=""
    return 0
  fi
  prompt "Specify a domain name pointing to this server"
  DOMAIN="${REPLY}"
}

function ask_tunnel() {
  if ! confirm "Do you want to use a Cloudflare tunnel instead of opening ports 80 and 443?"; then
    TUNNEL=""
    return 0
  fi
  style 3 "Create a tunnel in the Cloudflare dashboard (Zero Trust – Networks – Connectors) and copy its token. Do not add a public hostname yet: you will add it after the stack starts and the connector appears online.\n"
  while :; do
    prompt "Specify a token of the tunnel" -s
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

function ask_totp() {
  if confirm "${1:-Do you want to enable 2FA (TOTP)?}"; then
    TOTP="$(rand 32 'A-Z2-7')"
    TOTP_CHANGED=1
  else
    TOTP=""
  fi
}

function render_caddyfile() {
  local global_block="" hsts_line=""
  [[ -z "${TUNNEL}" ]] || global_block=$'{\n  servers {\n    trusted_proxies static private_ranges\n    client_ip_headers Cf-Connecting-Ip X-Forwarded-For\n  }\n}\n'
  [[ "${DOMAIN}" == "localhost" ]] || hsts_line=$'\n    Strict-Transport-Security "max-age=31536000; includeSubDomains"'
  cat <<EOL
${global_block}${TUNNEL:+http://}${DOMAIN} {
  lock {
    password ${PASSWORD_HASH}${TOTP:+
    totp ${TOTP}}
    title TeslaMate
  }
  header {
    X-Content-Type-Options nosniff
    X-Frame-Options SAMEORIGIN
    Referrer-Policy strict-origin-when-cross-origin${hsts_line}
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
}

# Install Docker if missing
command -v docker &>/dev/null || curl -fsSL https://get.docker.com | sh

umask 077

TIMEZONE="Europe/Minsk" DOMAIN="" TUNNEL="" PASSWORD="" PASSWORD_HASH="" TOTP=""
TESLA_API_HOST="${DEFAULT_API}" TESLA_WSS_HOST="${DEFAULT_WSS}" ENCRYPTION_SECRET="" DATABASE_PASSWORD=""
TOTP_CHANGED=0 FRESH_INSTALL=0 SAVE_SETTINGS=0

if test ! -e "${SETTINGS}"; then
  (( AUTO_YES == 0 )) || { style 1 "--yes requires an existing ${SETTINGS}\n"; exit 1; }
  FRESH_INSTALL=1 SAVE_SETTINGS=1
  if confirm "Is your Tesla for the Chinese market?"; then
    TESLA_API_HOST="https://owner-api.vn.cloud.tesla.cn"
    TESLA_WSS_HOST="wss://streaming.vn.cloud.tesla.cn"
  fi
  ask_domain
  [[ "${DOMAIN}" == "localhost" ]] || ask_tunnel
  ask_totp
  ENCRYPTION_SECRET="$(rand 50)"
  DATABASE_PASSWORD="$(rand 50)"
else
  source "${SETTINGS}"
  TUNNEL="${TUNNEL-}"
  PASSWORD_HASH="${PASSWORD_HASH-}"
  TOTP="${TOTP-}"
  TESLA_API_HOST="${TESLA_API_HOST:-${DEFAULT_API}}"
  TESLA_WSS_HOST="${TESLA_WSS_HOST:-${DEFAULT_WSS}}"
  if (( AUTO_YES == 0 )); then
    access_desc="ports 80 and 443" pass_desc="will be generated" totp_desc="disabled"
    [[ -z "${TUNNEL}" ]] || access_desc="Cloudflare tunnel"
    [[ -z "${PASSWORD_HASH}" ]] || pass_desc="saved"
    [[ -z "${TOTP}" ]] || totp_desc="enabled"
    style 3 "Current settings:
– domain: ${DOMAIN}
– access: ${access_desc}
– password: ${pass_desc}
– 2FA (TOTP): ${totp_desc}\n"
    if ! confirm "Keep these settings?"; then
      confirm "Keep domain \"${DOMAIN}\"?" || ask_domain
      if [[ "${DOMAIN}" != "localhost" ]]; then
        { [[ -n "${TUNNEL}" ]] && confirm "Keep current Cloudflare tunnel?"; } || ask_tunnel
      fi
      [[ -z "${PASSWORD_HASH}" ]] || confirm "Keep current password (answer n to regenerate)?" || PASSWORD_HASH=""
      if [[ -n "${TOTP}" ]]; then
        confirm "Keep current 2FA (TOTP)?" || ask_totp "Do you want to generate a new 2FA (TOTP) secret?"
      else
        ask_totp
      fi
      SAVE_SETTINGS=1
    fi
  fi
fi

# Backup database to upgrade postgres
if test -e "${SERVICES}" && test ! -s "${DATABASE}"; then
  docker compose --file "${SERVICES}" up --detach database && until \
  docker compose --file "${SERVICES}" exec -T database pg_isready -U teslamate &>/dev/null; do sleep 1; done && \
  docker compose --file "${SERVICES}" exec -T database pg_config --version | grep -oE '[0-9]+' | head -n1 | grep -vq "${POSTGRES}" && { \
    confirm "Upgrading postgres is needed. Would you like to create a backup with old data, upgrade postgres and restore the backup?" || exit 0
    docker compose --file "${SERVICES}" exec -T database pg_dump -U teslamate teslamate > "${DATABASE}" || { rm -f "${DATABASE}"; exit 1; }
  }
fi

if [[ -z "${PASSWORD_HASH}" ]]; then
  PASSWORD="$(rand 30)"
  docker pull --quiet "${LOCK}" </dev/null >/dev/null
  PASSWORD_HASH="$(printf '%s\n' "${PASSWORD}" | docker run --rm --interactive --network none --read-only --cap-drop ALL --security-opt no-new-privileges "${LOCK}" caddy hash-password --algorithm argon2id)"
  [[ "${PASSWORD_HASH}" =~ ${HASH_RE} ]] || { style 1 "Failed to hash password\n"; exit 1; }
  SAVE_SETTINGS=1
fi

BIND=""
[[ "${DOMAIN}" != "localhost" ]] || BIND="127.0.0.1:"
CADDY_INDENTED="$(render_caddyfile | sed 's/\$/$$/g; s/^/        /')"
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

# Generate a hardened stack file with inline Caddyfile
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
    image: ${LOCK}
    cap_drop: [ALL]
    cap_add: [NET_BIND_SERVICE]
    networks: [backend, frontend]
    ${TUNNEL:+#}ports: ["${BIND}80:80", "${BIND}443:443"]
    volumes: [caddy-data:/data]
    entrypoint: ["sh", "-c"]
    command:
      - 'umask 077 && rm -f /tmp/Caddyfile && printf "%s\n" "\$\$CADDYFILE" > /tmp/Caddyfile && unset CADDYFILE && exec caddy run --config /tmp/Caddyfile --adapter caddyfile'
    environment:
      CADDYFILE: |
${CADDY_INDENTED}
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
  caddy-data:
  grafana:
  database:
EOL
mv -f -- "${SERVICES}.part" "${SERVICES}"
docker compose --file "${SERVICES}" pull

# Restore the backup if exists
if test -s "${DATABASE}"; then
  docker compose --file "${SERVICES}" down --volumes grafana database && \
  docker compose --file "${SERVICES}" up --detach database && until \
  docker compose --file "${SERVICES}" exec -T database pg_isready -U teslamate &>/dev/null; do sleep 1; done && \
  docker compose --file "${SERVICES}" exec -T database psql -U teslamate -d teslamate < "${DATABASE}" && rm -f "${DATABASE}"
fi

docker compose --file "${SERVICES}" up --detach --remove-orphans
if (( SAVE_SETTINGS == 1 )); then
  write_settings
else
  chmod -- 600 "${SETTINGS}"
fi

CREDS="" TUNNEL_NOTE="" FRESH_STEPS=""
[[ -z "${PASSWORD}" ]] || CREDS+=$'\n'"– a password \"${PASSWORD}\" (was generated automatically)"
if (( TOTP_CHANGED == 1 )) && [[ -n "${TOTP}" ]]; then
  [[ -z "${CREDS}" ]] || CREDS+=","
  CREDS+=$'\n'"– a 2FA (TOTP) secret \"${TOTP}\""
fi
if [[ -n "${CREDS}" ]]; then
  CREDS="Save the following credentials, they will be used to log in to TeslaMate:${CREDS}."
elif [[ -n "${TOTP}" ]]; then
  CREDS="Your existing password and 2FA (TOTP) were kept unchanged."
else
  CREDS="Your existing password was kept unchanged."
fi
[[ -z "${TUNNEL}" ]] || TUNNEL_NOTE=$'\n\n'"In the Cloudflare dashboard, wait for the connector to appear online, then add (or check) a public hostname for \"${DOMAIN}\" pointing to HTTP service \"caddy:80\"."
if (( FRESH_INSTALL == 1 )); then
  FRESH_STEPS="

Next steps for a fresh installation:
1. Go to https://${DOMAIN}/ with your browser, log in with the password mentioned above${TOTP:+ and a 6-digit TOTP code}, specify an access token and a refresh token generated with \"Auth app for Tesla\" or \"Tesla Auth\" (https://docs.teslamate.org/docs/faq/#how-to-generate-your-own-tokens), and click \"Sign in\".
2. Go to https://${DOMAIN}/settings with your browser and specify URLs:
– \"https://${DOMAIN}\" as URL for the web app,
– \"https://${DOMAIN}/grafana\" as URL for the dashboards."
fi

style 2 "
${CREDS}${TUNNEL_NOTE}${FRESH_STEPS}

Enjoy using TeslaMate!\n"

docker image prune --force &>/dev/null || :
