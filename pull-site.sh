#!/usr/bin/env bash
#
# Pulls a site's database and plugins from a remote server into the local site.
# Run it from the site's directory:
#
#   cd ~/dev/my-blog
#   ../pull-site.sh --host example.com --user deploy --port 22 --path /data/wordpress
#
# The server is reached over SSH and needs WP-CLI. --host, --user, --port and --path
# are recorded in remote.conf in the site directory, so later runs need none of them.
#
#   1. Streams the remote database from wp db export over SSH into backups/.
#   2. Dumps the local database into backups/, then replaces it with the remote one.
#   3. Replaces the remote host name with the local domain, and sets the admin
#      user's password to "password".
#   4. Mirrors the remote plugins directory into src/wp-content/plugins with rsync.

set -euo pipefail

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/site.sh
. "$BASE_DIR/lib/site.sh"

REMOTE_MANIFEST="remote.conf"
WWW_DATA_GID=33
# Plugins the local stack installs by itself, kept when the remote has none of them.
KEEP_PLUGINS=(wp-migrate-db-pro)

usage() {
    cat <<EOF
Usage: $0 [options]

Run from a site directory under ~/dev.

  --host <destination>   SSH destination, host or a ~/.ssh/config alias
  --user <name>          SSH user, when it is not the local user or set in ~/.ssh/config
  --port <port>          SSH port, when it is not 22 or set in ~/.ssh/config
  --path <directory>     remote directory where WP-CLI finds the site
  --no-db                skip the database
  --no-plugins           skip the plugins
  --no-replace           import the database without replacing the host name
  --yes                  do not ask before replacing the local database and plugins
  -h, --help             show this help

--host, --user, --port and --path are saved to $REMOTE_MANIFEST and read from it on later runs.
EOF
}

# --- Arguments ---------------------------------------------------------------

ARG_HOST=""
ARG_USER=""
ARG_PORT=""
ARG_PATH=""
DO_DB=1
DO_PLUGINS=1
DO_REPLACE=1
ASSUME_YES=0

while [ $# -gt 0 ]; do
    case "$1" in
        --host | --user | --port | --path)
            [ $# -ge 2 ] || die "$1 needs a value."
            case "$1" in
                --host) ARG_HOST="$2" ;;
                --user) ARG_USER="$2" ;;
                --port) ARG_PORT="$2" ;;
                --path) ARG_PATH="$2" ;;
            esac
            shift 2
            ;;
        --no-db) DO_DB=0; shift ;;
        --no-plugins) DO_PLUGINS=0; shift ;;
        --no-replace) DO_REPLACE=0; shift ;;
        --yes) ASSUME_YES=1; shift ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; die "Unknown option '$1'." ;;
    esac
done

[ "$DO_DB" -eq 1 ] || [ "$DO_PLUGINS" -eq 1 ] || die "--no-db and --no-plugins leave nothing to do."

# --- Site --------------------------------------------------------------------

PROJECT_DIR="$PWD"
[ -f "$PROJECT_DIR/$SITE_MANIFEST" ] && [ -f "$PROJECT_DIR/docker-compose.yaml" ] \
    || die "Run this from a site directory, one that holds $SITE_MANIFEST and docker-compose.yaml."
site_facts_load "$PROJECT_DIR"
site_facts_validate

# --- Remote ------------------------------------------------------------------

SSH_HOST=""
SSH_USER=""
SSH_PORT=""
REMOTE_PATH=""

# Parsed rather than sourced, like site.conf.
remote_read() {
    local file="$PROJECT_DIR/$REMOTE_MANIFEST"
    [ -f "$file" ] || return 0

    local line key value
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            '#'* | '') continue ;;
        esac
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"
        value="${line#*=}"
        value="${value%\"}"; value="${value#\"}"
        value="${value%\'}"; value="${value#\'}"
        case "$key" in
            SSH_HOST) SSH_HOST="$value" ;;
            SSH_USER) SSH_USER="$value" ;;
            SSH_PORT) SSH_PORT="$value" ;;
            REMOTE_PATH) REMOTE_PATH="$value" ;;
            *) warn "Ignoring unknown key '$key' in $file." ;;
        esac
    done < "$file"
}

remote_write() {
    cat > "$PROJECT_DIR/$REMOTE_MANIFEST" <<EOF
# Where pull-site.sh fetches this site's database and plugins from.
SSH_HOST=$SSH_HOST
SSH_USER=$SSH_USER
SSH_PORT=$SSH_PORT
REMOTE_PATH=$REMOTE_PATH
EOF
}

remote_read
if [ -n "$ARG_HOST$ARG_USER$ARG_PORT$ARG_PATH" ]; then
    [ -z "$ARG_HOST" ] || SSH_HOST="$ARG_HOST"
    [ -z "$ARG_USER" ] || SSH_USER="$ARG_USER"
    [ -z "$ARG_PORT" ] || SSH_PORT="$ARG_PORT"
    [ -z "$ARG_PATH" ] || REMOTE_PATH="$ARG_PATH"
    SAVE_REMOTE=1
else
    SAVE_REMOTE=0
fi

[ -n "$SSH_HOST" ] && [ -n "$REMOTE_PATH" ] \
    || { usage >&2; die "No remote recorded for $SITE_NAME. Pass --host and --path once."; }
# A leading dash would be read by ssh as an option.
[[ "$SSH_HOST" =~ ^[A-Za-z0-9_.@-]+$ && "$SSH_HOST" != -* ]] || die "'$SSH_HOST' is not a usable SSH destination."
[ -z "$SSH_USER" ] || [[ "$SSH_USER" =~ ^[A-Za-z0-9_.][A-Za-z0-9_.-]*$ ]] || die "'$SSH_USER' is not a usable SSH user."
[ -z "$SSH_PORT" ] || [[ "$SSH_PORT" =~ ^[0-9]+$ ]] || die "'$SSH_PORT' is not a port number."

[ "$SAVE_REMOTE" -eq 0 ] || remote_write

require_command ssh ""
[ "$DO_PLUGINS" -eq 0 ] || require_command rsync "Install it with: sudo apt install rsync"

# One connection serves every ssh and rsync call, so a passphrase or a
# second factor is asked for once.
WORK_DIR="$(mktemp -d)"
SSH_OPTS=(-o ControlMaster=auto -o "ControlPath=$WORK_DIR/ssh" -o ControlPersist=300)
[ -z "$SSH_USER" ] || SSH_OPTS+=(-o "User=$SSH_USER")
[ -z "$SSH_PORT" ] || SSH_OPTS+=(-p "$SSH_PORT")

cleanup() {
    ssh "${SSH_OPTS[@]}" -O exit "$SSH_HOST" 2>/dev/null || true
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

remote() {
    ssh "${SSH_OPTS[@]}" "$SSH_HOST" "$1"
}

# The image's entrypoint runs `wp help <first arg>` with every plugin loaded and
# prefixes another `wp` whenever that check exits 0, even for `wp` itself.
# Calling wp as the entrypoint skips the check.
local_wp() {
    docker compose run --rm -T --entrypoint wp wp-cli --skip-plugins --skip-themes "$@"
}

# The last line of a WP-CLI value, so that a PHP notice printed before it is dropped.
REMOTE_CD="cd $(printf '%q' "$REMOTE_PATH") || exit 1"
remote_wp_value() {
    remote "$REMOTE_CD; v=\$(wp --skip-plugins --skip-themes $1) || exit 1; printf '%s\n' \"\$v\" | tail -n 1"
}

# --- Confirm -----------------------------------------------------------------

info "Pulling ${SSH_USER:+$SSH_USER@}$SSH_HOST:$REMOTE_PATH into $SITE_NAME ($DOMAIN)"
[ "$DO_DB" -eq 0 ] || echo "The local database is dumped to backups/ and then replaced."
[ "$DO_PLUGINS" -eq 0 ] || echo "src/wp-content/plugins is made identical to the remote, keeping ${KEEP_PLUGINS[*]}."
if [ "$ASSUME_YES" -eq 0 ]; then
    read -r -p "Continue? [y/N] " answer
    [[ "$answer" =~ ^[Yy]$ ]] || die "Cancelled."
fi

info "Reading the remote site"
REMOTE_HOME="$(remote_wp_value 'option get home')"
REMOTE_PLUGIN_DIR="$(remote_wp_value 'plugin path')"
REMOTE_PREFIX="$(remote_wp_value 'db prefix')"

REMOTE_HOST="${REMOTE_HOME#*://}"
REMOTE_HOST="${REMOTE_HOST%%/*}"
REMOTE_HOST="${REMOTE_HOST%%:*}"
[[ "$REMOTE_HOST" =~ $SITE_HOSTNAME_RE ]] || die "Could not read a host name from the remote home URL '$REMOTE_HOME'."
[[ "$REMOTE_PREFIX" =~ ^[A-Za-z0-9_]+$ ]] || die "'$REMOTE_PREFIX' is not a table prefix."
[[ "$REMOTE_PLUGIN_DIR" == /* ]] || die "'$REMOTE_PLUGIN_DIR' is not a plugins directory."
echo "Home:    $REMOTE_HOME"
echo "Prefix:  $REMOTE_PREFIX"
echo "Plugins: $REMOTE_PLUGIN_DIR"

# --- Database ----------------------------------------------------------------

if [ "$DO_DB" -eq 1 ]; then
    require_command docker "See https://docs.docker.com/engine/install/"
    docker compose ps --status running --services | grep -qx mysql \
        || die "The database container is not running. Start the site with: docker compose up -d"

    BACKUP_DIR="$PROJECT_DIR/backups"
    STAMP="$(date +%Y%m%d-%H%M%S)"
    REMOTE_DUMP="$BACKUP_DIR/$STAMP-remote.sql.gz"
    LOCAL_DUMP="$BACKUP_DIR/$STAMP-local.sql.gz"
    mkdir -p "$BACKUP_DIR"

    info "Exporting the remote database to backups/$(basename "$REMOTE_DUMP")"
    # The dump never touches the remote disk. It lands in WORK_DIR first, so a
    # failed or truncated export leaves nothing in backups/.
    PARTIAL_DUMP="$WORK_DIR/remote.sql.gz"
    remote "$REMOTE_CD; set -o pipefail
        wp --skip-plugins --skip-themes db export - --single-transaction --quick | gzip" \
        > "$PARTIAL_DUMP" \
        || die "The remote database export failed."
    # Anything the remote shell prints to stdout before the export breaks the gzip stream.
    gzip -t "$PARTIAL_DUMP" 2>/dev/null \
        || die "The remote export is not a clean gzip stream. Check that the remote shell prints nothing on login."
    mv "$PARTIAL_DUMP" "$REMOTE_DUMP"

    info "Backing up the local database to backups/$(basename "$LOCAL_DUMP")"
    docker compose exec -T mysql sh -c \
        'mariadb-dump -uroot -p"$MARIADB_ROOT_PASSWORD" --single-transaction wordpress' \
        | gzip > "$LOCAL_DUMP"

    info "Importing the remote database"
    # Dropped first, so no table of the local install outlives the import.
    docker compose exec -T mysql sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "
        DROP DATABASE IF EXISTS wordpress;
        CREATE DATABASE wordpress CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"'
    gunzip -c "$REMOTE_DUMP" \
        | docker compose exec -T mysql sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" wordpress'

    # wp-config.php takes the prefix from WORDPRESS_TABLE_PREFIX, which the
    # containers read from .env. Read without booting WordPress, which a network
    # cannot do until its wp_site and wp_blogs rows hold the local domain.
    LOCAL_PREFIX="$(local_wp config get table_prefix | tail -n 1)"
    if [ "$LOCAL_PREFIX" != "$REMOTE_PREFIX" ]; then
        info "Setting WORDPRESS_TABLE_PREFIX=$REMOTE_PREFIX in .env"
        ENV_FILE="$PROJECT_DIR/.env"
        touch "$ENV_FILE"
        if grep -q '^WORDPRESS_TABLE_PREFIX=' "$ENV_FILE"; then
            sed -i "s/^WORDPRESS_TABLE_PREFIX=.*/WORDPRESS_TABLE_PREFIX=$REMOTE_PREFIX/" "$ENV_FILE"
        else
            printf '\n# Table prefix of the database pulled by pull-site.sh.\nWORDPRESS_TABLE_PREFIX=%s\n' \
                "$REMOTE_PREFIX" >> "$ENV_FILE"
        fi
        docker compose up -d --force-recreate wordpress
    fi

    if [ "$DO_REPLACE" -eq 1 ] && [ "$REMOTE_HOST" != "$DOMAIN" ]; then
        info "Replacing $REMOTE_HOST with $DOMAIN"
        # A network finds its sites by these columns, so WordPress cannot load
        # until they hold the local domain.
        if [ -n "$NETWORK_TYPE" ]; then
            docker compose exec -T mysql sh -c "mariadb -uroot -p\"\$MARIADB_ROOT_PASSWORD\" wordpress -e \"
                UPDATE ${REMOTE_PREFIX}site SET domain = REPLACE(domain, '$REMOTE_HOST', '$DOMAIN');
                UPDATE ${REMOTE_PREFIX}blogs SET domain = REPLACE(domain, '$REMOTE_HOST', '$DOMAIN');\""
        fi
        local_wp search-replace "$REMOTE_HOST" "$DOMAIN" \
            --all-tables-with-prefix --skip-columns=guid --report-changed-only
        local_wp search-replace "http://$DOMAIN" "https://$DOMAIN" \
            --all-tables-with-prefix --skip-columns=guid --report-changed-only
    fi

    info "Setting the local admin login to admin / password"
    if local_wp user get admin --field=ID >/dev/null 2>&1; then
        local_wp user update admin --user_pass=password --skip-email
    else
        local_wp user create admin "admin@$DOMAIN" --role=administrator --user_pass=password
    fi
    [ -z "$NETWORK_TYPE" ] || local_wp super-admin add admin
fi

# --- Plugins -----------------------------------------------------------------

if [ "$DO_PLUGINS" -eq 1 ]; then
    info "Syncing plugins from $REMOTE_PLUGIN_DIR"
    PLUGIN_DIR="$PROJECT_DIR/src/wp-content/plugins"
    mkdir -p "$PLUGIN_DIR"

    protect=()
    for plugin in "${KEEP_PLUGINS[@]}"; do
        protect+=(--filter "P /$plugin/")
    done

    # Files land group www-data and group-writable, so WordPress in the
    # container can update and delete them. Directory times are left alone
    # because some directories belong to www-data.
    rsync -rlt --omit-dir-times --delete \
        --chown=":$WWW_DATA_GID" --chmod=Dug=rwx,Do=rx,Fug=rw,Fo=r \
        --info=del,stats1 \
        "${protect[@]}" \
        -e "ssh $(printf '%q ' "${SSH_OPTS[@]}")" \
        "$SSH_HOST:$REMOTE_PLUGIN_DIR/" "$PLUGIN_DIR/"
fi

if [ "$DO_DB" -eq 1 ] && local_wp plugin is-installed wp-migrate-db-pro 2>/dev/null; then
    if [ -n "$NETWORK_TYPE" ]; then
        local_wp plugin activate wp-migrate-db-pro --network
    else
        local_wp plugin activate wp-migrate-db-pro
    fi
fi

info "Done. https://$DOMAIN, log in as admin / password."
