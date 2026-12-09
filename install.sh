#!/usr/bin/env bash

set -o errexit
set -o pipefail
set -o nounset

unset LC_ALL
export LC_COLLATE=C

#############################
###     Configuration     ###
#############################

SETTINGS="${PWD}/settings.env"
SERVICES="${PWD}/services.yml"
DATABASE="${PWD}/database.tmp"
POSTGRES=18
LOCK="ghcr.io/no-such/lock:latest"
DEFAULT_API="https://owner-api.teslamotors.com"
DEFAULT_WSS="wss://streaming.vn.teslamotors.com"
DOMAIN_RE='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+([a-z]{2,63}|xn--[a-z0-9-]{0,58}[a-z0-9])$'
TUNNEL_RE='^[A-Za-z0-9][A-Za-z0-9._+/=-]*$'
HASH_RE='^[$](argon2id|2[aby])[$][A-Za-z0-9$=,./+_-]+$'
TOTP_RE='^[A-Z2-7]{26,}$'

AUTO_YES=0
TMP_DIR=""

C_RED="" C_GREEN="" C_YELLOW="" C_CYAN="" C_RESET=""
if [[ -t 2 && -z "${NO_COLOR-}" && -n "${TERM-}" && "${TERM}" != "dumb" ]] \
  && command -v tput &>/dev/null && tput sgr0 &>/dev/null && tput setaf 1 &>/dev/null; then
  C_RED="$(tput setaf 1)" C_GREEN="$(tput setaf 2)" C_YELLOW="$(tput setaf 3)" C_CYAN="$(tput setaf 6)" C_RESET="$(tput sgr0)"
fi

#######################
###     Helpers     ###
#######################

info() { printf '%s%s%s\n' "${C_GREEN}" "${1}" "${C_RESET}" >&2; }
warn() { printf '%s%s%s\n' "${C_YELLOW}" "${1}" "${C_RESET}" >&2; }
err()  { printf '%s%s%s\n' "${C_RED}" "${1}" "${C_RESET}" >&2; }
ask()  { printf '%s%s%s' "${C_CYAN}" "${1}" "${C_RESET}" >&2; }
die()  { err "${1}"; exit 1; }

trim() {
  local s="${1}"
  s="${s#"${s%%[![:space:]]*}"}"
  printf '%s' "${s%"${s##*[![:space:]]}"}"
}

prompt() {
  local val=""
  while :; do
    ask "${1} [and press Enter]: "
    if [[ "${2-}" == "-s" && -t 0 ]]; then
      IFS= read -r -s val || [[ -n "${val}" ]] || { printf '\n' >&2; die "Interactive input required"; }
      printf '\n' >&2
    else
      IFS= read -r val || [[ -n "${val}" ]] || { printf '\n' >&2; die "Interactive input required"; }
    fi
    val="$(trim "${val}")"
    if [[ -n "${val}" ]]; then
      REPLY="${val}"
      return 0
    fi
  done
}

confirm() {
  local val=""
  while :; do
    ask "${1} [y/n]: "
    IFS= read -r val || [[ -n "${val}" ]] || { printf '\n' >&2; die "Interactive input required"; }
    case "$(trim "${val}")" in
      y|Y) return 0 ;;
      n|N) return 1 ;;
      *) err "Please enter y or n" ;;
    esac
  done
}

rand() {
  local len="${1}" charset="${2:-A-Za-z0-9}" out="" chunk=""
  while (( ${#out} < len )); do
    chunk="$(openssl rand -base64 "$(( len * 3 ))" | LC_ALL=C tr -dc "${charset}")" || die "Failed to generate secrets"
    [[ -n "${chunk}" ]] || die "Failed to generate secrets"
    out+="${chunk}"
  done
  printf '%s' "${out:0:${len}}"
}

detect_timezone() {
  local tz="" link=""
  if [[ -L /etc/localtime ]]; then
    link="$(readlink /etc/localtime 2>/dev/null || :)"
    [[ "${link}" != *"/zoneinfo/"* ]] || tz="${link##*/zoneinfo/}"
  fi
  if [[ -z "${tz}" && -f /etc/timezone && -r /etc/timezone ]]; then
    tz="$(trim "$(head -n 1 /etc/timezone)")"
  fi
  if [[ "${tz}" =~ ^[A-Za-z0-9._+][A-Za-z0-9._+/-]*$ ]]; then
    printf '%s' "${tz}"
  else
    printf 'UTC'
  fi
}

normalize_domain() {
  local d
  d="$(printf '%s' "$(trim "${1}")" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
  if [[ "${d}" =~ ^[a-z][a-z0-9+.-]*://(.*)$ ]]; then
    d="${BASH_REMATCH[1]}"
  elif [[ "${d}" == //* ]]; then
    d="${d#//}"
  fi
  d="${d%%[/?#]*}"
  d="${d##*@}"
  d="${d%%:*}"
  printf '%s' "${d%.}"
}

env_val() {
  local sq="'" bs="\\"
  if [[ "${1}" =~ ^[A-Za-z0-9._/:+=-]*$ ]]; then
    printf '%s' "${1}"
  else
    printf "'%s'" "${1//${sq}/${sq}${bs}${sq}${sq}}"
  fi
}

yaml_val() {
  local d='$' dd='$$' sq="'" v="${1}"
  v="${v//${d}/${dd}}"
  printf "'%s'" "${v//${sq}/${sq}${sq}}"
}

load_settings() {
  local line key val raw
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="$(trim "${line%$'\r'}")"
    [[ -n "${line}" && "${line}" != \#* ]] || continue
    [[ "${line}" == *=* ]] || die "Invalid line in ${SETTINGS}"
    key="$(trim "${line%%=*}")"
    key="$(trim "${key#export }")"
    raw="${line#*=}"
    val="$(trim "${raw}")"
    if [[ "${val}" == \'* ]]; then
      [[ "${val}" =~ ^\'(([^\']|\'\\\'\')*)\'([[:space:]]+#.*)?$ ]] || die "Invalid value in ${SETTINGS}"
      val="$(printf '%s\n' "${BASH_REMATCH[1]}" | sed -e "s/'\\\\''/'/g")"
    elif [[ "${val}" == \"* ]]; then
      [[ "${val}" =~ ^\"(([^\"\\]|\\.)*)\"([[:space:]]+#.*)?$ ]] || die "Invalid value in ${SETTINGS}"
      val="$(printf '%s\n' "${BASH_REMATCH[1]}" | sed -e 's/\\\(["$`\\]\)/\1/g')"
    elif [[ "${val}" == \#* && "${raw}" != \#* ]]; then
      val=""
    else
      val="$(trim "${val%%[[:space:]]#*}")"
    fi
    [[ ! "${val//$'\t'/}" =~ [[:cntrl:]] ]] || die "Invalid control character in ${SETTINGS}"
    case "${key}" in
      TIMEZONE|DOMAIN|TUNNEL|PASSWORD_HASH|TOTP|TESLA_API_HOST|TESLA_WSS_HOST|ENCRYPTION_SECRET|DATABASE_PASSWORD)
        printf -v "${key}" '%s' "${val}" ;;
    esac
  done < "${SETTINGS}"
}

write_settings() {
  local tmp="${TMP_DIR}/settings.env"
  cat > "${tmp}" <<EOL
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
  mv -f -- "${tmp}" "${SETTINGS}"
}

ask_domain() {
  if ! confirm "Do you want to host TeslaMate on a public server?"; then
    DOMAIN="localhost"
    TUNNEL=""
    return 0
  fi
  while :; do
    prompt "Specify a domain name pointing to this server"
    DOMAIN="$(normalize_domain "${REPLY}")"
    if (( ${#DOMAIN} <= 253 )) && [[ "${DOMAIN}" =~ ${DOMAIN_RE} ]]; then
      return 0
    fi
    err "Invalid domain name"
  done
}

ask_tunnel() {
  if ! confirm "Do you want to use a Cloudflare tunnel instead of opening ports 80 and 443?"; then
    TUNNEL=""
    return 0
  fi
  warn "Create a tunnel in the Cloudflare dashboard (Zero Trust – Networks – Connectors) and copy its token. Do not add a public hostname yet: you will add it after the stack starts and the connector appears online."
  while :; do
    prompt "Specify a token of the tunnel" -s
    TUNNEL="${REPLY##* }"
    TUNNEL="${TUNNEL#--token=}"
    TUNNEL="${TUNNEL#[\"\']}"
    TUNNEL="${TUNNEL%[\"\']}"
    if [[ "${TUNNEL}" =~ ${TUNNEL_RE} ]]; then
      return 0
    fi
    err "Invalid tunnel token (paste only the token string)"
  done
}

ask_totp() {
  if confirm "${1:-Do you want to enable 2FA (TOTP)?}"; then
    TOTP="$(rand 32 'A-Z2-7')"
    TOTP_CHANGED=1
  else
    TOTP=""
  fi
}

dc()   { docker compose --project-directory "${PWD}" --file "${SERVICES}" "$@"; }
dc_f() { local f="${1}"; shift; docker compose --project-directory "${PWD}" --file "${f}" "$@"; }

db_ready() {
  local file="${1:-${SERVICES}}" i
  for (( i = 0; i < 120; i++ )); do
    (( ${interrupted:-0} == 0 )) || return 1
    if dc_f "${file}" exec -T database pg_isready -h localhost -U teslamate </dev/null &>/dev/null; then
      return 0
    fi
    sleep 1
  done
  err "The database is not ready, check its logs: docker compose --file services.yml logs database"
  return 1
}

restore_sql() {
  local dump="${1}" file="${2}" s
  dc_f "${file}" up --detach database </dev/null
  db_ready "${file}" || exit 1
  dc_f "${file}" exec -T database psql --set ON_ERROR_STOP=1 -U teslamate -d postgres >/dev/null <<'SQL'
DROP DATABASE IF EXISTS teslamate_restore;
CREATE DATABASE teslamate_restore OWNER teslamate;
SQL
  if ! {
    dc_f "${file}" exec -T database psql --set ON_ERROR_STOP=1 -U teslamate -d teslamate_restore -c \
      "CREATE EXTENSION IF NOT EXISTS cube WITH SCHEMA public; CREATE EXTENSION IF NOT EXISTS earthdistance WITH SCHEMA public;" </dev/null >/dev/null \
    && dc_f "${file}" exec -T database psql --set ON_ERROR_STOP=1 -U teslamate -d teslamate_restore < "${dump}" >/dev/null
  }; then
    dc_f "${file}" exec -T database psql -U teslamate -d postgres -c "DROP DATABASE IF EXISTS teslamate_restore;" </dev/null &>/dev/null || :
    [[ -e "${SERVICES}" ]] || dc_f "${file}" down --remove-orphans </dev/null &>/dev/null || :
    die "Database restore failed; existing database was not modified. Fix or remove ${dump} before re-running."
  fi
  if [[ -e "${SERVICES}" ]]; then
    for s in teslamate grafana; do dc stop "${s}" </dev/null 2>/dev/null || :; done
  fi
  if ! dc_f "${file}" exec -T database psql --set ON_ERROR_STOP=1 -U teslamate -d postgres >/dev/null <<'SQL'; then
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'teslamate') THEN
    RAISE EXCEPTION 'database teslamate does not exist';
  END IF;
END $$;
DROP DATABASE IF EXISTS teslamate_old;
SELECT pg_terminate_backend(pid, 5000) FROM pg_stat_activity WHERE datname IN ('teslamate', 'teslamate_restore') AND pid <> pg_backend_pid();
ALTER DATABASE teslamate RENAME TO teslamate_old;
SQL
    dc_f "${file}" exec -T database psql -U teslamate -d postgres -c "DROP DATABASE IF EXISTS teslamate_restore;" </dev/null &>/dev/null || :
    [[ ! -e "${SERVICES}" ]] || dc up --detach </dev/null || :
    die "Database swap failed; existing database was not modified."
  fi
  if ! dc_f "${file}" exec -T database psql --set ON_ERROR_STOP=1 -U teslamate -d postgres -c \
    "ALTER DATABASE teslamate_restore RENAME TO teslamate;" </dev/null >/dev/null; then
    dc_f "${file}" exec -T database psql -U teslamate -d postgres -c \
      "ALTER DATABASE teslamate_old RENAME TO teslamate;" </dev/null &>/dev/null || :
    dc_f "${file}" exec -T database psql -U teslamate -d postgres -c "DROP DATABASE IF EXISTS teslamate_restore;" </dev/null &>/dev/null || :
    [[ ! -e "${SERVICES}" ]] || dc up --detach </dev/null || :
    die "Database swap failed; existing database was restored."
  fi
  dc_f "${file}" exec -T database psql -U teslamate -d postgres -c "DROP DATABASE IF EXISTS teslamate_old;" </dev/null &>/dev/null || :
}

upgrade_database() {
  local old_ver="${1}" dump="${2}" new_svc="${3}" s interrupted=0
  for s in teslamate grafana database; do dc stop "${s}" </dev/null 2>/dev/null || :; done
  dc_f "${new_svc}" run --rm -T --no-deps --entrypoint bash database -s <<'SH'
set -euo pipefail
shopt -s dotglob nullglob
[ ! -e /var/lib/postgresql/.old ] || { echo "Found leftover /var/lib/postgresql/.old; resolve manually." >&2; exit 1; }
mkdir /var/lib/postgresql/.old
for p in /var/lib/postgresql/*; do
  [ "${p}" = "/var/lib/postgresql/.old" ] || mv -- "${p}" /var/lib/postgresql/.old/
done
SH
  trap 'interrupted=1' INT TERM

  if dc_f "${new_svc}" up --detach database </dev/null \
    && (( interrupted == 0 )) \
    && db_ready "${new_svc}" \
    && (( interrupted == 0 )) \
    && dc_f "${new_svc}" exec -T database psql --set ON_ERROR_STOP=1 -U teslamate -d teslamate -c \
      "CREATE EXTENSION IF NOT EXISTS cube WITH SCHEMA public; CREATE EXTENSION IF NOT EXISTS earthdistance WITH SCHEMA public;" </dev/null >/dev/null \
    && (( interrupted == 0 )) \
    && dc_f "${new_svc}" exec -T database psql --set ON_ERROR_STOP=1 -U teslamate -d teslamate < "${dump}" >/dev/null \
    && (( interrupted == 0 )); then
    trap '' INT TERM
    mv -f -- "${new_svc}" "${SERVICES}"
    rm -f -- "${dump}"
    dc exec -T database rm -rf -- /var/lib/postgresql/.old </dev/null || warn "Could not remove /var/lib/postgresql/.old"
    trap 'if [[ -t 2 ]]; then printf "\n" >&2; fi; exit 130' INT
    trap 'exit 143' TERM
    return 0
  fi

  trap '' INT TERM
  warn "Postgres upgrade restore failed; rolling back to Postgres ${old_ver}..."
  dc_f "${new_svc}" rm --force --stop database </dev/null 2>/dev/null || :
  dc_f "${new_svc}" run --rm -T --no-deps --entrypoint bash database -s <<'SH' \
    || die "CRITICAL: Rollback failed; inspect /var/lib/postgresql/.old manually."
set -euo pipefail
shopt -s dotglob nullglob
for p in /var/lib/postgresql/*; do [ "${p}" = "/var/lib/postgresql/.old" ] || rm -rf -- "${p}"; done
for p in /var/lib/postgresql/.old/*; do mv -- "${p}" /var/lib/postgresql/; done
rmdir /var/lib/postgresql/.old
SH
  dc up --detach </dev/null || warn "Previous database was rolled back, but restarting the stack failed."
  die "Previous Postgres ${old_ver} database was restored."
}

cleanup() {
  [[ -z "${TMP_DIR}" ]] || rm -rf -- "${TMP_DIR:?}"
}

render_caddyfile() {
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

render_services() {
  local bind="" cf_block="" caddy_indented
  [[ "${DOMAIN}" != "localhost" ]] || bind="127.0.0.1:"
  caddy_indented="$(render_caddyfile | sed 's/\$/$$/g; s/^/        /')"
  if [[ -n "${TUNNEL}" ]]; then
    cf_block="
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
  cat > "${1}" <<EOL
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
services:${cf_block}
  caddy:
    <<: *service
    image: ${LOCK}
    cap_drop: [ALL]
    cap_add: [NET_BIND_SERVICE]
    networks: [backend, frontend]
    ${TUNNEL:+#}ports: ["${bind}80:80", "${bind}443:443"]
    volumes: [caddy-data:/data]
    entrypoint: ["sh", "-c"]
    command:
      - 'umask 077 && rm -f /tmp/Caddyfile && printf "%s\n" "\$\$CADDYFILE" > /tmp/Caddyfile && unset CADDYFILE && exec caddy run --config /tmp/Caddyfile --adapter caddyfile'
    environment:
      CADDYFILE: |
${caddy_indented}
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
}

#######################
###      Main       ###
#######################

main() {
  while (( $# > 0 )); do
    case "${1}" in
      -y|--yes) AUTO_YES=1; shift ;;
      -h|--help) printf 'Usage: install.sh [-y|--yes] [-h|--help]\n' >&2; exit 0 ;;
      *) err "Unknown option: ${1}"; exit 2 ;;
    esac
  done

  trap cleanup EXIT
  trap 'if [[ -t 2 ]]; then printf "\n" >&2; fi; exit 130' INT
  trap 'exit 143' TERM

  command -v openssl &>/dev/null || die "openssl is required"
  if ! command -v docker &>/dev/null; then
    [[ "$(uname -s)" != "Darwin" ]] || die "Install and start Docker Desktop (or Colima) on macOS first"
    command -v curl &>/dev/null || die "curl is required to install Docker"
    curl -fsSL https://get.docker.com | sh
  fi
  docker info </dev/null &>/dev/null || die "Docker daemon is not running or not accessible (try sudo or the docker group)"
  docker compose version </dev/null &>/dev/null || die "Docker Compose v2 is required"

  umask 077
  TMP_DIR="$(mktemp -d "${PWD}/.teslamate.XXXXXX")"
  local new_svc="${TMP_DIR}/services.yml"

  # 1. Load or collect settings
  TIMEZONE="" DOMAIN="" TUNNEL="" PASSWORD="" PASSWORD_HASH="" TOTP=""
  TESLA_API_HOST="${DEFAULT_API}" TESLA_WSS_HOST="${DEFAULT_WSS}" ENCRYPTION_SECRET="" DATABASE_PASSWORD=""
  TOTP_CHANGED=0 FRESH_INSTALL=0 SAVE_SETTINGS=0

  if [[ ! -e "${SETTINGS}" ]]; then
    (( AUTO_YES == 0 )) || die "--yes requires an existing ${SETTINGS}"
    FRESH_INSTALL=1 SAVE_SETTINGS=1
    TIMEZONE="$(detect_timezone)"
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
    [[ -f "${SETTINGS}" ]] || die "${SETTINGS} must be a regular file"
    load_settings
    TIMEZONE="${TIMEZONE:-$(detect_timezone)}"
    DOMAIN="$(normalize_domain "${DOMAIN}")"
    TESLA_API_HOST="${TESLA_API_HOST:-${DEFAULT_API}}"
    TESLA_WSS_HOST="${TESLA_WSS_HOST:-${DEFAULT_WSS}}"
    local raw_totp="${TOTP}"
    TOTP="$(printf '%s' "${TOTP}" | LC_ALL=C tr '[:lower:]' '[:upper:]' | LC_ALL=C tr -d $' \t=-')"

    [[ "${DOMAIN}" == "localhost" ]] || { (( ${#DOMAIN} <= 253 )) && [[ "${DOMAIN}" =~ ${DOMAIN_RE} ]]; } || die "Invalid DOMAIN in ${SETTINGS}"
    [[ -z "${TUNNEL}" || "${DOMAIN}" != "localhost" ]] || die "Cloudflare tunnel cannot be used with localhost"
    [[ -z "${TUNNEL}" || "${TUNNEL}" =~ ${TUNNEL_RE} ]] || die "Invalid TUNNEL in ${SETTINGS}"
    [[ -z "${PASSWORD_HASH}" || "${PASSWORD_HASH}" =~ ${HASH_RE} ]] || die "Invalid PASSWORD_HASH in ${SETTINGS}"
    [[ -z "${raw_totp}" || "${TOTP}" =~ ${TOTP_RE} ]] || die "Invalid TOTP in ${SETTINGS} (must be Base32, at least 128 bits)"
    [[ -n "${ENCRYPTION_SECRET}" && -n "${DATABASE_PASSWORD}" ]] || die "Missing ENCRYPTION_SECRET or DATABASE_PASSWORD in ${SETTINGS}"

    if (( AUTO_YES == 0 )); then
      local access_desc="ports 80 and 443" pass_desc="will be generated" totp_desc="disabled"
      [[ -z "${TUNNEL}" ]] || access_desc="Cloudflare tunnel"
      [[ -z "${PASSWORD_HASH}" ]] || pass_desc="saved"
      [[ -z "${TOTP}" ]] || totp_desc="enabled"
      warn "Current settings:
– domain: ${DOMAIN}
– access: ${access_desc}
– password: ${pass_desc}
– 2FA (TOTP): ${totp_desc}"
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

  # 2. Check database backup / Postgres major version
  if [[ -e "${DATABASE}" ]]; then
    if [[ ! -f "${DATABASE}" || ! -s "${DATABASE}" ]]; then
      die "The backup file ${DATABASE} is empty or not a regular file"
    fi
    ! grep -Eq -- '^[[:space:]]*\\c(onnect)?[[:space:]]' "${DATABASE}" \
      || die "Backup must be a single-database pg_dump (no \\connect)"
  fi

  local old_ver=""
  if [[ -e "${SERVICES}" ]]; then
    old_ver="$(dc exec -T database sh -c 'if [ -e /var/lib/postgresql/.old ] || [ -e /var/lib/postgresql/data/.old ]; then echo OLD_LEFTOVER; exit 0; fi; pg_config --version' </dev/null 2>/dev/null || :)"
    [[ "${old_ver}" != "OLD_LEFTOVER" ]] || die "Found leftover .old in database volume; resolve manually."
    if [[ -z "${old_ver}" ]]; then
      dc run --rm -T --no-deps --entrypoint sh database -c \
        '[ ! -e /var/lib/postgresql/.old ] && [ ! -e /var/lib/postgresql/data/.old ] || { echo "Found leftover .old in database volume; resolve manually." >&2; exit 1; }' </dev/null
      dc up --detach database </dev/null
      db_ready || exit 1
      old_ver="$(dc exec -T database pg_config --version </dev/null)"
    fi
    if [[ "${old_ver}" =~ [0-9]+ ]]; then
      old_ver="${BASH_REMATCH[0]}"
    else
      die "Unable to detect Postgres version: ${old_ver}"
    fi
    (( 10#${old_ver} <= POSTGRES )) || die "Existing database is Postgres ${old_ver}, newer than supported Postgres ${POSTGRES}"
    if (( 10#${old_ver} < POSTGRES && AUTO_YES == 0 )) && [[ ! -s "${DATABASE}" ]]; then
      confirm "Upgrading postgres is needed. Would you like to create a backup with old data, upgrade postgres and restore the backup?" || exit 0
    fi
  fi

  # 3. Generate password hash if needed, render stack, and pull images
  if [[ -z "${PASSWORD_HASH}" ]]; then
    PASSWORD="$(rand 30)"
    docker pull --quiet "${LOCK}" </dev/null >/dev/null
    PASSWORD_HASH="$(printf '%s\n' "${PASSWORD}" | docker run --rm --interactive --network none --read-only --cap-drop ALL --security-opt no-new-privileges "${LOCK}" caddy hash-password --algorithm argon2id)"
    [[ "${PASSWORD_HASH}" =~ ${HASH_RE} ]] || die "Failed to hash password"
    SAVE_SETTINGS=1
  fi
  render_services "${new_svc}"
  dc_f "${new_svc}" pull </dev/null

  # 4. Upgrade or restore database if needed
  if (( FRESH_INSTALL == 1 )); then
    local saved_hash="${PASSWORD_HASH}" saved_totp="${TOTP}"
    PASSWORD_HASH="" TOTP=""
    write_settings
    PASSWORD_HASH="${saved_hash}" TOTP="${saved_totp}"
  fi

  if [[ -e "${SERVICES}" ]] && (( 10#${old_ver} < POSTGRES )); then
    local dump="${DATABASE}" s
    if [[ ! -s "${DATABASE}" ]]; then
      dump="${TMP_DIR}/pg_upgrade.sql"
      for s in teslamate grafana; do dc stop "${s}" </dev/null 2>/dev/null || :; done
      if ! dc exec -T database pg_dump -U teslamate teslamate </dev/null > "${dump}" || [[ ! -s "${dump}" ]]; then
        dc up --detach </dev/null || :
        die "Database dump failed or produced an empty file"
      fi
    else
      chmod -- 600 "${DATABASE}"
    fi
    upgrade_database "${old_ver}" "${dump}" "${new_svc}"
  elif [[ -s "${DATABASE}" ]]; then
    local target_svc="${new_svc}"
    [[ ! -e "${SERVICES}" ]] || target_svc="${SERVICES}"
    chmod -- 600 "${DATABASE}"
    restore_sql "${DATABASE}" "${target_svc}"
    mv -f -- "${new_svc}" "${SERVICES}"
    rm -f -- "${DATABASE}"
  else
    mv -f -- "${new_svc}" "${SERVICES}"
  fi

  # 5. Start stack and commit settings
  dc up --detach --remove-orphans </dev/null
  if (( SAVE_SETTINGS == 1 )); then
    write_settings
  else
    chmod -- 600 "${SETTINGS}"
  fi

  # 6. Summary
  local creds="" tunnel_note="" fresh_steps=""
  [[ -z "${PASSWORD}" ]] || creds+=$'\n'"– a password \"${PASSWORD}\" (was generated automatically)"
  if (( TOTP_CHANGED == 1 )) && [[ -n "${TOTP}" ]]; then
    [[ -z "${creds}" ]] || creds+=","
    creds+=$'\n'"– a 2FA (TOTP) secret \"${TOTP}\""
  fi
  if [[ -n "${creds}" ]]; then
    creds="Save the following credentials, they will be used to log in to TeslaMate:${creds}."
  elif [[ -n "${TOTP}" ]]; then
    creds="Your existing password and 2FA (TOTP) were kept unchanged."
  else
    creds="Your existing password was kept unchanged."
  fi
  [[ -z "${TUNNEL}" ]] || tunnel_note=$'\n\n'"In the Cloudflare dashboard, wait for the connector to appear online, then add (or check) a public hostname for \"${DOMAIN}\" pointing to HTTP service \"caddy:80\"."
  if (( FRESH_INSTALL == 1 )); then
    fresh_steps="

Next steps for a fresh installation:
1. Go to https://${DOMAIN}/ with your browser, log in with the password mentioned above${TOTP:+ and a 6-digit TOTP code}, specify an access token and a refresh token generated with \"Auth app for Tesla\" or \"Tesla Auth\" (https://docs.teslamate.org/docs/faq/#how-to-generate-your-own-tokens), and click \"Sign in\".
2. Go to https://${DOMAIN}/settings with your browser and specify URLs:
– \"https://${DOMAIN}\" as URL for the web app,
– \"https://${DOMAIN}/grafana\" as URL for the dashboards."
  fi

  info "
${creds}${tunnel_note}${fresh_steps}

Enjoy using TeslaMate!"
  docker image prune --force </dev/null &>/dev/null || :
}

main "$@"
