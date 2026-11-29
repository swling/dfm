#!/usr/bin/env bash
# DFM 共享常量与函数。由 install.sh 安装，dfm / upgrade.sh / sync-dfm.sh 引用。

MYSQL_KEYRING=/usr/share/keyrings/mysql-apt.gpg
MYSQL_SOURCE=/etc/apt/sources.list.d/mysql.list
MYSQL_REPO_URL=https://repo.mysql.com/apt/debian
FRANKENPHP_REPO_BASE=https://pkg.henderkes.com/api/packages
FRANKENPHP_MARKER='# Managed by DFM'
FRANKENPHP_CONFIG_DIR=/etc/frankenphp
DFM_CADDY_DATA_DIR=/var/lib/frankenphp/caddy
DFM_FRANKENPHP_ADMIN_URL=http://localhost:2019
STATE_DIR=/etc/dfm

# Defaults for the parameters exposed in dfm.conf. Every script sources this
# file before the config file, so values in dfm.conf override these defaults.
PHP_BRANCH_PROBE_TIMEOUT="${PHP_BRANCH_PROBE_TIMEOUT:-20}"
MYSQL_MIN_MAJOR_VERSION="${MYSQL_MIN_MAJOR_VERSION:-8}"
MIN_DEBIAN_MAJOR="${MIN_DEBIAN_MAJOR:-13}"
MYSQL_ARCHITECTURES="${MYSQL_ARCHITECTURES:-amd64}"
FRANKENPHP_ARCHITECTURES="${FRANKENPHP_ARCHITECTURES:-amd64 arm64}"
MYSQL_GPG_KEY_URL="${MYSQL_GPG_KEY_URL:-https://repo.mysql.com/RPM-GPG-KEY-mysql-2025}"
MYSQL_GPG_FINGERPRINT="${MYSQL_GPG_FINGERPRINT:-BCA43417C3B485DD128EC6D4B7B3B788A8D3785C}"
FRANKENPHP_STOP_POLL_ATTEMPTS="${FRANKENPHP_STOP_POLL_ATTEMPTS:-25}"
FRANKENPHP_STOP_POLL_INTERVAL="${FRANKENPHP_STOP_POLL_INTERVAL:-0.2}"

PHP_ZTS_PACKAGES=(
    php-zts-cli
    php-zts-curl
    php-zts-gd
    php-zts-intl
    php-zts-zip
    php-zts-pdo-mysql
    php-zts-mysqli
    php-zts-bcmath
    php-zts-fileinfo
)
declare -a PHP_BRANCHES=()

frankenphp_source_path() {
    printf '/etc/apt/sources.list.d/static-php%s.list' "${1//./}"
}

frankenphp_keyring_path() {
    printf '/etc/apt/keyrings/static-php%s.asc' "${1//./}"
}

# Configure the single FrankenPHP APT repository for a PHP branch.
# Usage: configure_frankenphp_repository <branch> [backup_unrelated] [label]
# backup_unrelated=1 backs up an existing source file not managed by DFM.
configure_frankenphp_repository() {
    local branch=$1 backup_unrelated=${2:-0} label=${3:-FrankenPHP repository}
    local code="${branch//./}" architecture key_tmp source_tmp fingerprint
    local source_target keyring_target repo_url stale_source stale_key
    local previous_branch= previous_code= state_path="${STATE_DIR}/php-version"

    [[ "$code" =~ ^[0-9]+$ ]] || fail "No PHP repository code was selected."
    architecture="$(dpkg --print-architecture)"
    [[ " $FRANKENPHP_ARCHITECTURES " == *" $architecture "* ]] ||
        fail "The FrankenPHP deb repository does not support this architecture: ${architecture} (configured: ${FRANKENPHP_ARCHITECTURES// /, })."

    source_target="$(frankenphp_source_path "$code")"
    keyring_target="$(frankenphp_keyring_path "$code")"
    repo_url="${FRANKENPHP_REPO_BASE}/${code}/debian"

    if [[ "$backup_unrelated" -eq 1 && -e "$source_target" ]] &&
       ! grep -Fq "$FRANKENPHP_MARKER" "$source_target"; then
        cp -p -- "$source_target" "${source_target}.dfm.orig" 2>/dev/null || true
        warn "Existing APT source ${source_target} is unrelated to DFM; backed up and overwritten."
    fi

    install -d -m 0755 /etc/apt/keyrings "$(dirname "$source_target")"
    key_tmp="$(mktemp)"
    source_tmp="$(mktemp "${source_target}.XXXXXX")"
    trap 'rm -f "$key_tmp" "$source_tmp"' RETURN

    curl --fail --silent --show-error --location \
        "${repo_url}/repository.key" -o "$key_tmp"
    fingerprint="$(gpg --show-keys --with-colons "$key_tmp" |
        awk -F: '$1 == "fpr" { gsub(/ /, "", $10); print $10; exit }')"
    [[ -n "$fingerprint" ]] ||
        fail "Could not read the FrankenPHP repository signing key fingerprint."
    install -m 0644 "$key_tmp" "$keyring_target"

    # Only one PHP branch can be active: older DFM-managed repositories would
    # otherwise offer conflicting FrankenPHP and php-zts-* candidates.
    if [[ -r "$state_path" ]]; then
        IFS= read -r previous_branch < "$state_path" || true
    fi
    previous_code="${previous_branch//./}"
    if [[ -n "$previous_code" && "$previous_code" != "$code" ]]; then
        stale_source="$(frankenphp_source_path "$previous_code")"
        stale_key="$(frankenphp_keyring_path "$previous_code")"
        if [[ -f "$stale_source" ]] && grep -Fq "$FRANKENPHP_MARKER" "$stale_source"; then
            rm -f "$stale_source" "$stale_key"
            info "Removed the previous FrankenPHP repository for PHP ${previous_branch}."
        fi
    fi
    for stale_source in /etc/apt/sources.list.d/static-php*.list; do
        [[ -f "$stale_source" ]] || continue
        [[ "$stale_source" == "$source_target" ]] && continue
        grep -Fq "$FRANKENPHP_MARKER" "$stale_source" || continue
        stale_key="/etc/apt/keyrings/$(basename "${stale_source%.list}").asc"
        rm -f "$stale_source" "$stale_key"
        info "Removed stale DFM repository: ${stale_source}"
    done

    printf '%s\n' "$FRANKENPHP_MARKER" \
        "deb [signed-by=${keyring_target}] ${repo_url} php-zts main" > "$source_tmp"
    chmod 0644 "$source_tmp"
    mv "$source_tmp" "$source_target"

    install -d -m 0755 "$STATE_DIR"
    printf '%s\n' "$branch" > "$state_path"

    rm -f "$key_tmp" "$source_tmp"
    trap - RETURN
    printf '%s: %s php-zts main (PHP %s, key %s)\n' \
        "$label" "$repo_url" "$branch" "$fingerprint"
    apt-get update || warn "apt-get update failed after configuring sources; version list may be incomplete."
}

# Download the Oracle MySQL signing key, verify its fingerprint and install it
# as a dearmored keyring. Used by install.sh and by the MySQL upgrade path so
# an expiring key can be refreshed without changing the trusted fingerprint.
install_mysql_keyring() {
    local key_tmp keyring_tmp key_fingerprint

    command -v curl >/dev/null || fail "curl is required to fetch the MySQL signing key."
    command -v gpg >/dev/null || fail "gpg is required to install the MySQL signing key."

    install -d -m 0755 "$(dirname "$MYSQL_KEYRING")"
    key_tmp="$(mktemp)"
    keyring_tmp="$(mktemp "${MYSQL_KEYRING}.XXXXXX")"
    trap 'rm -f "$key_tmp" "$keyring_tmp"' RETURN

    curl --fail --silent --show-error --location \
        "$MYSQL_GPG_KEY_URL" -o "$key_tmp" || {
        rm -f "$key_tmp" "$keyring_tmp"
        fail "Could not download the MySQL signing key from ${MYSQL_GPG_KEY_URL}."
    }

    key_fingerprint="$(gpg --show-keys --with-colons "$key_tmp" |
        awk -F: '$1 == "fpr" { print $10; exit }')"
    [[ "$key_fingerprint" == "$MYSQL_GPG_FINGERPRINT" ]] || {
        rm -f "$key_tmp" "$keyring_tmp"
        fail "Unexpected Oracle MySQL repository signing key fingerprint: ${key_fingerprint:-unreadable} (expected ${MYSQL_GPG_FINGERPRINT})."
    }

    gpg --dearmor --yes --output "$keyring_tmp" "$key_tmp" || {
        rm -f "$key_tmp" "$keyring_tmp"
        fail "Could not convert the MySQL signing key to keyring format."
    }
    chmod 0644 "$keyring_tmp"
    mv -f "$keyring_tmp" "$MYSQL_KEYRING"

    rm -f "$key_tmp" "$keyring_tmp"
    trap - RETURN
}

php_branch_available() {
    local branch=$1 code="${1//./}"
    curl --fail --silent --show-error --location --head \
        --max-time "$PHP_BRANCH_PROBE_TIMEOUT" \
        "${FRANKENPHP_REPO_BASE}/${code}/debian/dists/php-zts/Release" \
        -o /dev/null 2>/dev/null
}

# Walk branches upward from 8.0 and keep every repository that answers, so
# newly published PHP versions appear without a config edit. Stop after five
# consecutive misses (enough to bridge versions not yet published); the probe
# count is capped so a broken network cannot loop forever.
detect_php_branches() {
    local major minor branch misses=0 probes=0

    PHP_BRANCHES=()
    for ((major = 8; major <= 99; major++)); do
        for ((minor = 0; minor <= 9; minor++)); do
            branch="${major}.${minor}"
            ((probes < 24)) || break 2
            probes=$((probes + 1))
            if php_branch_available "$branch"; then
                PHP_BRANCHES+=("$branch")
                misses=0
            else
                misses=$((misses + 1))
                ((misses < 5)) || break 2
            fi
        done
    done

    ((${#PHP_BRANCHES[@]} > 0)) ||
        fail "No PHP branches are available from the FrankenPHP deb repository. Check network connectivity and PHP_BRANCH_PROBE_TIMEOUT in dfm.conf."
}

stop_other_frankenphp() {
    local admin_url="$DFM_FRANKENPHP_ADMIN_URL"
    local i

    systemctl stop frankenphp >/dev/null 2>&1 || true

    # Caddy's admin endpoint is bound by one process at a time. A successful
    # probe means a leftover instance is still listening there (and usually on
    # :80/:443); no response means there is nothing to clean up.
    curl --fail --silent --max-time 2 "${admin_url}/config/" >/dev/null 2>&1 || return 0

    printf 'Stopping the leftover FrankenPHP instance via the admin API...\n'
    curl --silent --max-time 5 -X POST "${admin_url}/stop" >/dev/null 2>&1 || true

    for ((i = 1; i <= FRANKENPHP_STOP_POLL_ATTEMPTS; i++)); do
        curl --fail --silent --max-time 1 "${admin_url}/config/" >/dev/null 2>&1 || {
            printf 'Leftover FrankenPHP instance stopped.\n'
            return 0
        }
        sleep "$FRANKENPHP_STOP_POLL_INTERVAL"
    done

    fail "The FrankenPHP admin endpoint (${admin_url}) is still responding after POST /stop. Check which process holds the endpoint or ports 80/443 (for example with ss -ltnp) and stop it before continuing."
}

# Validate the Caddyfile and restore log ownership afterwards.
# validate runs as root and opens every configured log writer; if a log file
# does not exist yet, Caddy creates it root-owned 0600, which the unprivileged
# frankenphp service then cannot write. Fixing this after validation (also on
# failure, since writers may already have been created) keeps both the root-run
# validator and the service user able to use the same log files.
validate_caddyfile() {
    local config=${1:-${FRANKENPHP_CONFIG_DIR}/Caddyfile}
    local log_dir=${FRANKENPHP_LOG_DIR:-/var/log/frankenphp}
    local status=0

    /usr/bin/frankenphp validate --config "$config" || status=$?

    if [[ -d "$log_dir" ]]; then
        chown frankenphp:frankenphp "$log_dir" 2>/dev/null || true
        find "$log_dir" -maxdepth 1 -type f -exec chown frankenphp:frankenphp {} + 2>/dev/null || true
    fi

    return "$status"
}
