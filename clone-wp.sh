#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# wp-clone — safely clone a WordPress site into a local Docker environment
# for disposable update testing.
#
# PRODUCTION IS STRICTLY READ-ONLY.
# This script never writes a single byte back to the remote filesystem
# or database.
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_DIR="$SCRIPT_DIR/local"
CONFIG_FILE="$SCRIPT_DIR/client.conf"
TPL_FILE="$SCRIPT_DIR/docker-compose.tpl.yml"

# -- Colours ------------------------------------------------------------------
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

info()    { echo -e "${CYAN}[wp-clone]${RESET} $*"; }
success() { echo -e "${GREEN}[wp-clone]${RESET} $*"; }
warn()    { echo -e "${YELLOW}[wp-clone] WARNING:${RESET} $*"; }
die()     { echo -e "${RED}[wp-clone] ERROR:${RESET} $*" >&2; exit 1; }

# -- Usage --------------------------------------------------------------------
usage() {
  echo -e "${BOLD}wp-clone — safely test WordPress updates locally${RESET}"
  echo ""
  echo -e "${BOLD}Usage:${RESET}"
  echo "  $(basename "$0") [--config FILE]"
  echo "  $(basename "$0") --clean [--config FILE]"
  echo "  $(basename "$0") --clean --all [--config FILE]"
  echo ""
  echo -e "${BOLD}Options:${RESET}"
  echo "  --config FILE   Path to config file (default: ./client.conf)"
  echo "  --clean         Stop containers and remove DB volumes (keeps wp-content/)"
  echo "  --clean --all   Full wipe including downloaded wp-content/"
  echo "  --help          Show this help"
  echo ""
  echo -e "${BOLD}Safety:${RESET}"
  echo "  This script is read-only with respect to production."
  echo "  It never writes to the remote filesystem or database."
  exit 0
}

# -- Parse args ---------------------------------------------------------------
CLEAN=false
CLEAN_ALL=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --clean)   CLEAN=true; shift ;;
    --all)     CLEAN_ALL=true; shift ;;
    --config)  CONFIG_FILE="$2"; shift 2 ;;
    --help|-h) usage ;;
    *) die "Unknown argument: $1\nRun $(basename "$0") --help for usage." ;;
  esac
done

# -- Clean (runs before config load — no config needed) -----------------------
if [[ "$CLEAN" == true ]]; then
  docker info &>/dev/null || die "Docker daemon is not running. Please start Docker and try again."
  info "Cleaning up local environment..."
  if [[ -f "$LOCAL_DIR/docker-compose.yml" ]]; then
    docker compose -f "$LOCAL_DIR/docker-compose.yml" down -v --remove-orphans 2>/dev/null || true
    success "Docker stack stopped and volumes removed."
  else
    warn "No docker-compose.yml found in local/ — nothing to stop."
  fi
  if [[ "$CLEAN_ALL" == true ]]; then
    if [[ -d "$LOCAL_DIR" ]]; then
      sudo rm -rf "$LOCAL_DIR"
      success "local/ directory removed (including wp-content/)."
    fi
  else
    # Remove docker-compose.yml and DB dumps but keep wp-content/
    find "$LOCAL_DIR" -mindepth 1 -maxdepth 1 ! -name 'wp-content' -exec rm -rf {} + 2>/dev/null || true
    success "Docker files and DB dumps removed. wp-content/ kept."
  fi
  success "Clean complete. Production was not touched."
  exit 0
fi

# -- Load and validate config -------------------------------------------------
[[ -f "$CONFIG_FILE" ]] || die "Config file not found: $CONFIG_FILE\nCopy client.conf.example to client.conf and fill in your values."

# shellcheck source=/dev/null
source "$CONFIG_FILE"

required_fields=(PROTOCOL FTP_HOST FTP_USER FTP_REMOTE_PATH DB_HOST DB_PORT DB_NAME DB_USER DB_PASS PROD_URL LOCAL_PORT PHP_VERSION)
for field in "${required_fields[@]}"; do
  [[ -n "${!field:-}" ]] || die "Required config field missing or empty: $field\nCheck your config file: $CONFIG_FILE"
done

# Validate PROTOCOL value
[[ "$PROTOCOL" == "ftp" || "$PROTOCOL" == "sftp" ]] \
  || die "PROTOCOL must be 'ftp' or 'sftp', got: '${PROTOCOL}'"

# Strip trailing slashes
PROD_URL="${PROD_URL%/}"
FTP_REMOTE_PATH="${FTP_REMOTE_PATH%/}"

# -- Dependency check ---------------------------------------------------------
check_deps() {
  local missing=()
  for cmd in docker lftp mysqldump; do
    command -v "$cmd" &>/dev/null || missing+=("$cmd")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    die "Missing required tools: ${missing[*]}\n\nInstall with:\n  apt install lftp default-mysql-client   # Debian/Ubuntu\n  brew install lftp mysql-client            # macOS"
  fi
  docker info &>/dev/null || die "Docker daemon is not running. Please start Docker and try again."
}

check_deps

# -- Filesystem pull ----------------------------------------------------------
# Downloads wp-content/ from production via FTP or SFTP (read-only pull).
# The lftp 'mirror' command without --reverse only downloads; it never uploads.
# uploads/ is excluded — images are proxied to production via .htaccess instead.
pull_filesystem() {
  info "Pulling wp-content/ from ${FTP_HOST} via ${PROTOCOL} (excluding uploads/)..."
  info "This may take a few minutes depending on theme/plugin size."
  mkdir -p "$LOCAL_DIR/wp-content"

  # Build protocol-specific lftp settings
  local proto_settings
  if [[ "$PROTOCOL" == "sftp" ]]; then
    proto_settings='set sftp:connect-program "ssh -o StrictHostKeyChecking=no -o BatchMode=no"'
  else
    # ftp: use passive mode, try TLS/SSL first (FTPS), fall back to plain FTP
    proto_settings='set ftp:passive-mode true
set ftp:ssl-allow true
set ftp:ssl-force false'
  fi

  # If FTP_PASS is empty, lftp will prompt interactively
  lftp -u "${FTP_USER},${FTP_PASS:-}" "${PROTOCOL}://${FTP_HOST}" <<LFTP_SCRIPT
${proto_settings}
set net:timeout 30
set net:max-retries 3
mirror --verbose --no-perms --exclude uploads/ "${FTP_REMOTE_PATH}/wp-content/" "${LOCAL_DIR}/wp-content/"
bye
LFTP_SCRIPT

  # Make wp-content/ writable by the container's www-data (uid 33).
  # WordPress needs to write to wp-content/upgrade/ during updates.
  # lftp may create files owned by root, so sudo is needed.
  # This is a local throwaway environment — broad permissions are fine here.
  sudo chmod -R 777 "$LOCAL_DIR/wp-content"

  success "wp-content/ pulled (uploads/ excluded)."
}

# -- Remote DB dump (read-only) -----------------------------------------------
# mysqldump issues SELECT queries only — it never writes to the production DB.
# --single-transaction uses a consistent InnoDB snapshot with no table locks,
# so production stays fully live during the dump.
# --lock-tables=false is belt-and-suspenders: ensures no locking on any engine.
dump_database() {
  info "Dumping remote database '${DB_NAME}' from ${DB_HOST}:${DB_PORT}..."
  info "mysqldump is read-only — no writes to production database."

  MYSQL_PWD="${DB_PASS}" mysqldump \
    --host="${DB_HOST}" \
    --port="${DB_PORT}" \
    --user="${DB_USER}" \
    --single-transaction \
    --quick \
    --lock-tables=false \
    "${DB_NAME}" > "${LOCAL_DIR}/dump.sql"

  [[ -s "${LOCAL_DIR}/dump.sql" ]] \
    || die "DB dump is empty. Check DB credentials and that ${DB_HOST}:${DB_PORT} is reachable."

  success "Database dumped to local/dump.sql ($(du -sh "${LOCAL_DIR}/dump.sql" | cut -f1))."
}

# -- URL rewriting ------------------------------------------------------------
# Rewrites production URLs to localhost in a COPY of the dump.
# dump.sql is never modified — it is the raw, unaltered production export.
# WP-CLI search-replace (below) handles any serialized data this sed pass misses.
rewrite_urls() {
  local local_url="http://localhost:${LOCAL_PORT}"
  info "Rewriting URLs: ${PROD_URL} -> ${local_url}"
  info "Original dump.sql is preserved unchanged."

  # Escape . and & which are special in sed regex/replacement.
  # We use | as the sed delimiter so / in https:// needs no escaping.
  escaped_prod=$(printf '%s' "$PROD_URL"  | sed 's/[&.]/\\&/g')
  escaped_local=$(printf '%s' "$local_url" | sed 's/[&.]/\\&/g')

  # Write to a new file — dump.sql is NEVER modified.
  # Also replace MariaDB-specific collation with MySQL-compatible equivalent
  # so the dump imports cleanly into the MySQL 8.0 Docker container.
  sed \
    -e "s|${escaped_prod}|${escaped_local}|g" \
    -e "s|utf8mb4_uca1400_ai_ci|utf8mb4_unicode_ci|g" \
    -e "s|utf8mb3_uca1400_ai_ci|utf8_unicode_ci|g" \
    "${LOCAL_DIR}/dump.sql" > "${LOCAL_DIR}/dump-local.sql"

  [[ -s "${LOCAL_DIR}/dump-local.sql" ]] || die "URL-rewritten dump is empty."
  success "URL-rewritten dump saved to local/dump-local.sql."
}

# -- Generate docker-compose.yml from template --------------------------------
generate_compose() {
  info "Generating docker-compose.yml (PHP ${PHP_VERSION}, port ${LOCAL_PORT})..."
  [[ -f "$TPL_FILE" ]] || die "Template not found: $TPL_FILE"

  local wp_content_abs
  wp_content_abs="$(realpath "${LOCAL_DIR}/wp-content")"

  sed \
    -e "s/__DB_NAME__/${DB_NAME}/g" \
    -e "s/__DB_USER__/${DB_USER}/g" \
    -e "s/__DB_PASS__/${DB_PASS}/g" \
    -e "s/__PHP_VERSION__/${PHP_VERSION}/g" \
    -e "s/__LOCAL_PORT__/${LOCAL_PORT}/g" \
    -e "s|__WP_CONTENT_PATH__|${wp_content_abs}|g" \
    "$TPL_FILE" > "${LOCAL_DIR}/docker-compose.yml"

  # Safety check: abort if any placeholder survived substitution
  if grep -q '__[A-Z_]*__' "${LOCAL_DIR}/docker-compose.yml" 2>/dev/null; then
    die "docker-compose.yml still contains unresolved placeholders. Check client.conf."
  fi

  success "docker-compose.yml generated."
}

# -- Uploads .htaccess proxy --------------------------------------------------
# Creates a .htaccess that 302-redirects any missing file request to production.
# Images load correctly without downloading the uploads folder (can be gigabytes).
create_uploads_htaccess() {
  info "Creating uploads/.htaccess — missing images will proxy from ${PROD_URL}..."
  mkdir -p "${LOCAL_DIR}/wp-content/uploads"

  # Note: dollar signs in the RewriteRule are escaped to avoid shell expansion
  cat > "${LOCAL_DIR}/wp-content/uploads/.htaccess" <<HTEOF
# wp-clone: proxy missing uploads to production URL
# AUTO-GENERATED — do not commit or upload to production.
Options -Indexes
<IfModule mod_rewrite.c>
  RewriteEngine On
  RewriteCond %{REQUEST_FILENAME} !-f
  RewriteCond %{REQUEST_FILENAME} !-d
  RewriteRule ^(.*)\$ ${PROD_URL}/wp-content/uploads/\$1 [R=302,L]
</IfModule>
HTEOF

  success "uploads/.htaccess created — images proxy to ${PROD_URL}."
}

# -- Start Docker stack -------------------------------------------------------
start_stack() {
  info "Starting Docker stack (WordPress PHP ${PHP_VERSION} on port ${LOCAL_PORT})..."
  docker compose -f "${LOCAL_DIR}/docker-compose.yml" up -d
  success "Containers started."
}

# -- Wait for MySQL -----------------------------------------------------------
wait_for_mysql() {
  info "Waiting for MySQL container to be ready..."
  local retries=30
  local compose_file="${LOCAL_DIR}/docker-compose.yml"
  local container
  container=$(docker compose -f "$compose_file" ps -q db)

  until docker exec "$container" mysqladmin ping -h 127.0.0.1 -u root -prootpassword --silent 2>/dev/null; do
    retries=$((retries - 1))
    [[ $retries -le 0 ]] && die "MySQL did not become ready in time.\nCheck logs: docker compose -f local/docker-compose.yml logs db"
    sleep 2
  done
  success "MySQL is ready."
}

# -- Import database ----------------------------------------------------------
import_database() {
  info "Importing database into local container..."
  local compose_file="${LOCAL_DIR}/docker-compose.yml"
  local container
  container=$(docker compose -f "$compose_file" ps -q db)

  docker exec -i "$container" \
    mysql -h 127.0.0.1 -u root -prootpassword "${DB_NAME}" \
    < "${LOCAL_DIR}/dump-local.sql"

  success "Database imported."
}

# -- WP-CLI serialized search-replace ----------------------------------------
# sed handles plain-text URL occurrences. WP-CLI handles serialized PHP data
# (page builders, widgets, theme options) where a plain string replacement
# would corrupt the serialized byte-count metadata.
wpcli_search_replace() {
  info "Running WP-CLI search-replace for serialized data..."
  local compose_file="${LOCAL_DIR}/docker-compose.yml"
  local wp_container
  wp_container=$(docker compose -f "$compose_file" ps -q wordpress)

  # Install WP-CLI inside the wordpress container if not already present
  if ! docker exec "$wp_container" bash -c 'command -v wp &>/dev/null' 2>/dev/null; then
    info "Installing WP-CLI in container..."
    docker exec "$wp_container" bash -c \
      'curl -sO https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar \
       && chmod +x wp-cli.phar && mv wp-cli.phar /usr/local/bin/wp' 2>/dev/null \
      || {
        warn "Could not install WP-CLI. Serialized URLs in post content may still point to production."
        warn "This is safe — only display is affected, not site functionality."
        return 0
      }
  fi

  docker exec "$wp_container" bash -c \
    "wp search-replace '${PROD_URL}' 'http://localhost:${LOCAL_PORT}' --all-tables --allow-root --skip-themes" \
    || {
      warn "WP-CLI search-replace failed or was skipped."
      warn "Basic URL rewrite (wp_options siteurl/home) was already applied by sed."
      return 0
    }

  success "Serialized URL rewrite complete."
}

# -- Final output -------------------------------------------------------------
print_done() {
  echo ""
  echo -e "${GREEN}${BOLD}=================================================${RESET}"
  echo -e "${GREEN}${BOLD}  wp-clone ready!${RESET}"
  echo -e "${GREEN}${BOLD}=================================================${RESET}"
  echo ""
  echo -e "  Site:        ${CYAN}http://localhost:${LOCAL_PORT}${RESET}"
  echo -e "  Admin:       ${CYAN}http://localhost:${LOCAL_PORT}/wp-admin${RESET}"
  echo -e "  PHP version: ${PHP_VERSION}"
  echo ""
  echo -e "  ${YELLOW}Production was not modified.${RESET}"
  echo -e "  Credentials are the same as production."
  echo -e "  DB dumps are in local/ (gitignored, never committed)."
  echo ""
  echo -e "  When done testing:  ${BOLD}./clone-wp.sh --clean${RESET}"
  echo ""
}

# -- Main ---------------------------------------------------------------------
if [[ "${SKIP_FILES:-false}" == "true" ]]; then
  info "Skipping file download (SKIP_FILES=true)."
else
  pull_filesystem
fi
if [[ "${SKIP_DB:-false}" == "true" ]]; then
  info "Skipping DB dump and URL rewrite (SKIP_DB=true)."
else
  dump_database
  rewrite_urls
fi
generate_compose
create_uploads_htaccess
start_stack
wait_for_mysql
import_database
wpcli_search_replace
print_done
