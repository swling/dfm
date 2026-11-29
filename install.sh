#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/dfm-common.sh"
MYSQL_COMPONENT=
SYSTEM_CONFIG=/etc/dfm.conf

# Installations always take configuration from the source tree.
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/dfm.conf"

WEB_ROOT="${WEB_ROOT:-/home/wwwroot}"
DEFAULT_WEB_ROOT="${WEB_ROOT}/default"
FRANKENPHP_LOG_DIR="${FRANKENPHP_LOG_DIR:-/var/log/frankenphp}"
MYSQL_DATA_DIR="${MYSQL_DATA_DIR:-/var/lib/mysql}"

# Install-time choices; intentionally not read from dfm.conf.
PHP_VERSION=
MYSQL_VERSION=
ACME_EMAIL=
ACME_EMAIL_PROMPTED=0
FRANKENPHP_SITE_DIR="${FRANKENPHP_CONFIG_DIR}/Caddyfile.d"
FRANKENPHP_CACHE_CONF="${FRANKENPHP_CONFIG_DIR}/cache-static.caddyfile"
FRANKENPHP_DROPIN=/etc/systemd/system/frankenphp.service.d/10-dfm.conf
CLEAR_MYSQL_DATA=0

usage() {
    cat <<EOF
Usage: install.sh

Install the DFM Debian profile on Debian ${MIN_DEBIAN_MAJOR} or later:
  FrankenPHP: deb packages from the repository linked by the official docs
              (PHP branches discovered from the repository, highest is default)
  MySQL:      Oracle MySQL APT repository (server components discovered dynamically)

The installer asks for the PHP branch, MySQL version and an optional ACME
contact email. There is no nginx, PHP-FPM or acme.sh. Caddy's automatic HTTPS
obtains and renews certificates for domain site blocks, so no separate TLS
client is used.
EOF
}

fail() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

warn() {
    printf 'WARNING: %s\n' "$*" >&2
}

info() {
    printf '  - %s\n' "$*"
}

select_mysql_version() {
    local choice index candidate marker kind version source major
    local -a raw_lines versions sources is_lts

    # madison's third column carries the originating component, which is how
    # LTS and innovation releases are told apart and how the source is pinned.
    mapfile -t raw_lines < <(
        apt-cache madison mysql-server |
            awk -F'|' '{
                v = $2; s = $3;
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", v);
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", s);
                if (v != "") print v "\t" s
            }' |
            sort -t $'\t' -k1,1V -u
    )

    versions=()
    sources=()
    is_lts=()
    for candidate in "${raw_lines[@]}"; do
        version="${candidate%%$'\t'*}"
        source="${candidate#*$'\t'}"
        major="${version#*:}"
        major="${major%%.*}"
        [[ "$major" =~ ^[0-9]+$ ]] || continue
        (( major >= MYSQL_MIN_MAJOR_VERSION )) || continue
        versions+=("$version")
        sources+=("$source")
        if [[ "$source" == *-lts* ]]; then
            is_lts+=(1)
        else
            is_lts+=(0)
        fi
    done
    ((${#versions[@]} > 0)) ||
        fail "No MySQL ${MYSQL_MIN_MAJOR_VERSION}+ versions are available from the Oracle APT repository."

    # Versions are sorted ascending, so the last LTS entry is the newest LTS.
    # Fall back to the newest version when no LTS component is available.
    default_index=-1
    for index in "${!versions[@]}"; do
        (( is_lts[index] )) && default_index=$index
    done
    (( default_index >= 0 )) || default_index=$((${#versions[@]} - 1))

    printf '\nAvailable MySQL versions:\n'
    for index in "${!versions[@]}"; do
        marker=
        [[ "$index" -eq "$default_index" ]] && marker=' [default]'
        kind=innovation
        (( is_lts[index] )) && kind=LTS
        printf '  %d) %s (%s)%s\n' "$((index + 1))" "${versions[index]}" "$kind" "$marker"
    done

    if [[ -t 0 ]]; then
        read -r -p "Select version [${versions[default_index]}]: " choice
    else
        choice=
    fi
    if [[ -z "$choice" ]]; then
        index=$default_index
    elif [[ "$choice" =~ ^[0-9]+$ ]] &&
         (( choice >= 1 && choice <= ${#versions[@]} )); then
        index=$((choice - 1))
    elif [[ " ${versions[*]} " == *" ${choice} "* ]]; then
        index=-1
        for candidate in "${!versions[@]}"; do
            if [[ "${versions[candidate]}" == "$choice" ]]; then
                index=$candidate
                break
            fi
        done
    else
        fail "Invalid MySQL version selection: ${choice}"
    fi

    MYSQL_VERSION="${versions[index]}"
    source="${sources[index]}"
    if [[ "$source" =~ (mysql-[a-zA-Z0-9][a-zA-Z0-9.-]*) ]]; then
        MYSQL_COMPONENT="${BASH_REMATCH[1]}"
    else
        fail "Could not determine the APT component for MySQL ${MYSQL_VERSION}."
    fi
}

select_php_version() {
    local choice index default_index marker
    local -a available_branches=()

    detect_php_branches
    available_branches=("${PHP_BRANCHES[@]}")
    default_index=$((${#available_branches[@]} - 1))

    printf '\nAvailable PHP branches (FrankenPHP deb repository):\n'
    for index in "${!available_branches[@]}"; do
        marker=
        [[ "$index" -eq "$default_index" ]] && marker=' [default]'
        printf '  %d) PHP %s%s\n' "$((index + 1))" "${available_branches[index]}" "$marker"
    done
    if [[ -t 0 ]]; then
        read -r -p "Select branch [${available_branches[default_index]}]: " choice
    else
        choice=
    fi
    if [[ -z "$choice" ]]; then
        PHP_VERSION="${available_branches[default_index]}"
    elif [[ "$choice" =~ ^[0-9]+$ ]] &&
         (( choice >= 1 && choice <= ${#available_branches[@]} )); then
        PHP_VERSION="${available_branches[choice - 1]}"
    elif [[ " ${available_branches[*]} " == *" ${choice} "* ]]; then
        PHP_VERSION=$choice
    else
        fail "Invalid PHP branch selection: ${choice}"
    fi
}

caddyfile_will_be_regenerated() {
    local caddyfile="${FRANKENPHP_CONFIG_DIR}/Caddyfile"
    local marker="${STATE_DIR}/caddyfile.installed"
    [[ -e "$marker" && ( -e "$caddyfile" || -L "$caddyfile" ) ]] && return 1
    return 0
}

prompt_acme_email() {
    local email

    ACME_EMAIL=
    ACME_EMAIL_PROMPTED=0
    if ! caddyfile_will_be_regenerated; then
        info "Existing Caddyfile will be kept; ACME email is unchanged."
        return 0
    fi
    if [[ ! -t 0 ]]; then
        info "Non-interactive install; leaving ACME email unset."
        return 0
    fi

    printf '\nAn email address can be used as the ACME account contact.\n'
    while true; do
        read -r -p "ACME account contact email (leave empty for Caddy default): " email
        if [[ -z "$email" ]]; then
            ACME_EMAIL_PROMPTED=1
            return 0
        fi
        if [[ "$email" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; then
            ACME_EMAIL="$email"
            ACME_EMAIL_PROMPTED=1
            return 0
        fi
        warn "Enter a valid email address, or leave it empty."
    done
}

discover_mysql_components() {
    local codename=$1 components
    components="$(
        curl --fail --silent --show-error --location \
            "${MYSQL_REPO_URL}/dists/${codename}/Release" |
            awk -F': *' '$1 == "Components" { print $2; exit }' |
            tr ' ' '\n' |
            awk '
                /^mysql-/ &&
                !/^mysql-apt-config$/ &&
                !/^mysql-cluster-/ &&
                !/^mysql-tools/ &&
                !/-dbg$/ { print }
            ' |
            paste -sd' ' -
    )"
    [[ -n "$components" ]] ||
        fail "Could not discover MySQL server components from ${MYSQL_REPO_URL} for ${codename}."
    printf '%s' "$components"
}

write_mysql_source() {
    local components=$1 codename=$2 architecture=$3 source_tmp orig
    install -d -m 0755 "$(dirname "$MYSQL_SOURCE")"
    orig="${MYSQL_SOURCE}.dfm.orig"
    if [[ -e "$MYSQL_SOURCE" && ! -e "$orig" ]] &&
       ! grep -Fq 'repo.mysql.com/apt/debian' "$MYSQL_SOURCE"; then
        cp -p -- "$MYSQL_SOURCE" "$orig"
        warn "Existing MySQL APT source is unrelated to DFM; backed up and overwritten."
    fi
    source_tmp="$(mktemp "${MYSQL_SOURCE}.XXXXXX")"
    printf 'deb [arch=%s signed-by=%s] %s/ %s %s\n' \
        "$architecture" "$MYSQL_KEYRING" "$MYSQL_REPO_URL" \
        "$codename" "$components" > "$source_tmp"
    chmod 0644 "$source_tmp"
    mv "$source_tmp" "$MYSQL_SOURCE"
}

install_mysql_repository() {
    local codename architecture components
    codename="$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-}")"
    architecture="$(dpkg --print-architecture)"
    [[ " $MYSQL_ARCHITECTURES " == *" $architecture "* ]] ||
        fail "Oracle MySQL's Debian ${codename} APT repository does not support this architecture: ${architecture} (configured: ${MYSQL_ARCHITECTURES// /, })."
    [[ -n "$codename" ]] || fail "Could not determine Debian release codename."

    # Keep every server component enabled during discovery so the version menu
    # can offer all MySQL series the repository currently publishes.
    components="$(discover_mysql_components "$codename")"
    install_mysql_keyring
    write_mysql_source "$components" "$codename" "$architecture"
    printf 'Discovered MySQL components: %s\n' "$components"
}

finalize_mysql_repository() {
    local codename architecture
    [[ -n "$MYSQL_COMPONENT" ]] ||
        fail "No MySQL component was selected; refusing to configure the APT source."
    codename="$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-}")"
    architecture="$(dpkg --print-architecture)"
    # A single component avoids mixing mysql-common / libmysqlclient versions
    # from different series while resolving the pinned mysql-server version.
    write_mysql_source "$MYSQL_COMPONENT" "$codename" "$architecture"
    apt-get update
}

parse_arguments() {
    [[ "${1:-}" != --help && "${1:-}" != -h ]] || {
        usage
        exit 0
    }
    [[ $# -eq 0 ]] || {
        usage >&2
        exit 2
    }
}

validate_platform() {
    [[ "$(id -u)" -eq 0 ]] || fail "Run this installer as root."
    [[ -r /etc/os-release ]] || fail "This script requires Debian ${MIN_DEBIAN_MAJOR} or later."
    # shellcheck disable=SC1091
    . /etc/os-release
    [[ "${ID:-}" == debian ]] || fail "Only Debian ${MIN_DEBIAN_MAJOR} or later is supported."
    DEBIAN_MAJOR="${VERSION_ID%%.*}"
    [[ "$DEBIAN_MAJOR" =~ ^[0-9]+$ ]] &&
        (( DEBIAN_MAJOR >= MIN_DEBIAN_MAJOR )) || fail "Only Debian ${MIN_DEBIAN_MAJOR} or later is supported."
    command -v apt-get >/dev/null || fail "apt-get is required."
}

directory_has_entries() {
    [[ -n "$(find "$1" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]
}

clear_mysql_data() {
    find "$MYSQL_DATA_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + ||
        fail "Could not clear MYSQL_DATA_DIR (${MYSQL_DATA_DIR})."
    info "Cleared MYSQL_DATA_DIR: ${MYSQL_DATA_DIR}"
}

confirm_clear_mysql_data() {
    local answer
    warn "MYSQL_DATA_DIR (${MYSQL_DATA_DIR}) already contains data."
    warn "Continuing will DELETE all existing data in that directory and install a fresh MySQL instance."
    read -r -p "Type 'clear' to delete the data and continue, or press Enter to abort: " answer || true
    [[ "$answer" == clear ]] || fail "Installation aborted; MYSQL_DATA_DIR was left unchanged."
    if [[ "$MYSQL_DATA_DIR" == /var/lib/mysql ]]; then
        # The package initializes the default directory, so it must be empty
        # before packages are installed.
        clear_mysql_data
    else
        # Delay the deletion until packages are installed, so a failed install
        # does not leave the machine with neither data nor a working stack.
        CLEAR_MYSQL_DATA=1
        info "Confirmed: MYSQL_DATA_DIR will be cleared after package installation."
    fi
}

clear_mysql_data_if_confirmed() {
    (( CLEAR_MYSQL_DATA )) || return 0
    clear_mysql_data
}

validate_configuration_and_existing_data() {
    local configured_path
    for configured_path in "$WEB_ROOT" "$DEFAULT_WEB_ROOT" "$FRANKENPHP_LOG_DIR" "$MYSQL_DATA_DIR"; do
        [[ "$configured_path" == /* && "$configured_path" =~ ^/[A-Za-z0-9_./-]+$ ]] ||
            fail "Configured paths must be absolute and contain only letters, digits, dot, underscore, slash, or hyphen: ${configured_path}"
        [[ "$configured_path" != *"/../"* && "$configured_path" != */.. ]] ||
            fail "Configured paths must not contain parent-directory segments: ${configured_path}"
    done
    [[ "$MYSQL_DATA_DIR" != / ]] || fail "MYSQL_DATA_DIR must not be the filesystem root."
    [[ "$MYSQL_DATA_DIR" != /var/lib/mysql/* && /var/lib/mysql != "$MYSQL_DATA_DIR"/* ]] ||
        fail "MYSQL_DATA_DIR must not be nested inside or above /var/lib/mysql."
    local mariadb_status mysql_community_status
    mariadb_status="$(dpkg-query -W -f='${db:Status-Status}' mariadb-server 2>/dev/null || true)"
    mysql_community_status="$(dpkg-query -W -f='${db:Status-Status}' mysql-community-server 2>/dev/null || true)"
    if [[ "$mariadb_status" == installed ]]; then
        fail "MariaDB is already installed. Back it up and remove or migrate it before installing MySQL."
    fi
    if [[ "$mysql_community_status" != installed ]] &&
       [[ -d "$MYSQL_DATA_DIR" ]] && directory_has_entries "$MYSQL_DATA_DIR"; then
        confirm_clear_mysql_data
    fi
}

prepare_package_sources() {
    install -m 0644 "$SCRIPT_DIR/dfm.conf" "$SYSTEM_CONFIG"

    apt-get update || warn "apt-get update failed; continuing to install source dependencies."
    apt-get install -y ca-certificates curl gnupg ||
        fail "Could not install ca-certificates / curl / gnupg; check APT sources and network."
    install_mysql_repository
    apt-get update || warn "apt-get update failed after configuring MySQL sources; version list may be incomplete."
}

collect_install_options() {
    select_php_version
    select_mysql_version
    prompt_acme_email
}

confirm_install_options() {
    local answer

    printf '\nSelected versions:\n'
    printf 'PHP branch:    %s\nMySQL version: %s\n' "$PHP_VERSION" "$MYSQL_VERSION"
    if (( ACME_EMAIL_PROMPTED )); then
        printf 'ACME email:    %s\n' "${ACME_EMAIL:-Caddy default}"
    fi
    # Non-interactive runs cannot confirm; the selectors already fell back to defaults.
    [[ -t 0 ]] || return 0
    if ! read -r -p "Press Enter to start installation, or Ctrl+C to abort: " answer; then
        fail "Installation aborted; no packages were installed."
    fi
    printf '\n'
}

finalize_package_sources() {
    finalize_mysql_repository
    configure_frankenphp_repository "$PHP_VERSION" 1 'FrankenPHP APT source configured'
}

install_packages() {
    apt-get install -y frankenphp "${PHP_ZTS_PACKAGES[@]}" \
        "mysql-server=${MYSQL_VERSION}"

    [[ -x /usr/bin/frankenphp ]] || fail "FrankenPHP was not installed."
    install -d -m 0755 "$STATE_DIR"
    printf '%s\n' "$PHP_VERSION" > "${STATE_DIR}/php-version"
    printf '%s\n' "$(dpkg-query -W -f='${Version}' frankenphp)" \
        > "${STATE_DIR}/frankenphp-version"
}

configure_mysql_data_directory() {
    local apparmor_local apparmor_parent
    local mysql_current_real mysql_target_real
    mysql_current_real="$(readlink -f /var/lib/mysql 2>/dev/null || true)"
    mysql_target_real="$(readlink -f "$MYSQL_DATA_DIR" 2>/dev/null || true)"

    if [[ "$MYSQL_DATA_DIR" != /var/lib/mysql ]] &&
       [[ "$mysql_current_real" != "$mysql_target_real" ]]; then
        # Stop the server before changing what /var/lib/mysql points to.
        systemctl stop mysql || true
        mkdir -p "$MYSQL_DATA_DIR"
        if [[ -d /var/lib/mysql ]] && [[ ! -L /var/lib/mysql ]]; then
            cp -a /var/lib/mysql/. "$MYSQL_DATA_DIR"/
            chown -R mysql:mysql "$MYSQL_DATA_DIR"
            # The directory only holds data initialized by the package install.
            rm -rf -- /var/lib/mysql
        elif [[ -L /var/lib/mysql ]]; then
            fail "/var/lib/mysql already points to another directory; refusing to move database files."
        fi
        ln -s "$MYSQL_DATA_DIR" /var/lib/mysql
        mkdir -p /etc/mysql/mysql.conf.d
        cat > /etc/mysql/mysql.conf.d/zz-dfm.cnf <<EOF
[mysqld]
datadir = ${MYSQL_DATA_DIR}
EOF
        if [[ -f /etc/apparmor.d/usr.sbin.mysqld ]]; then
            apparmor_local=/etc/apparmor.d/local/usr.sbin.mysqld
            apparmor_parent="$(dirname "$MYSQL_DATA_DIR")"
            install -d -m 0755 /etc/apparmor.d/local
            if ! grep -Fq "${MYSQL_DATA_DIR}/** rwk," "$apparmor_local" 2>/dev/null; then
                while [[ "$apparmor_parent" != / ]]; do
                    printf '%s/ r,\n%s/ x,\n' "$apparmor_parent" "$apparmor_parent" \
                        >> "$apparmor_local"
                    apparmor_parent="$(dirname "$apparmor_parent")"
                done
                cat >> "$apparmor_local" <<EOF
${MYSQL_DATA_DIR}/ r,
${MYSQL_DATA_DIR}/** rwk,
EOF
            fi
            if command -v apparmor_parser >/dev/null; then
                apparmor_parser -r /etc/apparmor.d/usr.sbin.mysqld ||
                    warn "Failed to reload AppArmor; run manually: apparmor_parser -r /etc/apparmor.d/usr.sbin.mysqld"
            elif systemctl is-active --quiet apparmor; then
                fail "AppArmor is active but apparmor_parser is unavailable; cannot authorize MYSQL_DATA_DIR."
            fi
        fi
        chown mysql:mysql "$MYSQL_DATA_DIR"
        chmod 0750 "$MYSQL_DATA_DIR"
        systemctl start mysql
    fi
}

ensure_web_user() {
    if ! getent group www >/dev/null; then
        groupadd --system www
    fi
    if ! getent passwd www >/dev/null; then
        useradd --system --gid www --home-dir /home/wwwroot --no-create-home \
            --shell /usr/sbin/nologin www
    fi
    if getent passwd frankenphp >/dev/null &&
       ! id -nG frankenphp | tr ' ' '\n' | grep -Fxq www; then
        usermod -aG www frankenphp
        info "Added frankenphp to the www group."
    fi
}

prepare_web_layout() {
    local webroot
    for webroot in "$WEB_ROOT" "$DEFAULT_WEB_ROOT"; do
        if [[ ! -d "$webroot" ]]; then
            mkdir -p "$webroot"
            chown www:www "$webroot"
            chmod 0775 "$webroot"
        else
            info "Using existing web root: ${webroot}"
        fi
    done
}

configure_frankenphp() {
    local caddyfile caddyfile_tmp logging_tmp default_site default_site_tmp email_line
    local regenerate_caddyfile

    install -d -m 0755 "$FRANKENPHP_CONFIG_DIR" "$FRANKENPHP_SITE_DIR"
    install -d -o frankenphp -g frankenphp -m 0750 "$DFM_CADDY_DATA_DIR"
    if [[ -d "$FRANKENPHP_LOG_DIR" ]]; then
        chown frankenphp:frankenphp "$FRANKENPHP_LOG_DIR"
    else
        install -d -o frankenphp -g frankenphp -m 0755 "$FRANKENPHP_LOG_DIR"
    fi
    prepare_web_layout

    # The deb unit ships ProtectHome=true, which hides the /home web root.
    install -d -m 0755 "$(dirname "$FRANKENPHP_DROPIN")"
    cat > "$FRANKENPHP_DROPIN" <<'EOF'
[Service]
ProtectHome=false
EOF
    chmod 0644 "$FRANKENPHP_DROPIN"

    # Probe once: the else branch below creates the marker, so a second probe
    # would report "keep existing" and wrongly suppress the default site setup.
    if caddyfile_will_be_regenerated; then
        regenerate_caddyfile=1
    else
        regenerate_caddyfile=0
    fi

    caddyfile="${FRANKENPHP_CONFIG_DIR}/Caddyfile"
    caddyfile_installed="${STATE_DIR}/caddyfile.installed"
    if (( ! regenerate_caddyfile )); then
        info "Keeping existing Caddyfile: ${caddyfile}"
    else
        email_line=
        if [[ -n "$ACME_EMAIL" ]]; then
            email_line="    email ${ACME_EMAIL}"
        fi
        caddyfile_tmp="$(mktemp "${caddyfile}.XXXXXX")"
        sed "s#@EMAIL_LINE@#${email_line}#" "$SCRIPT_DIR/conf/Caddyfile" > "$caddyfile_tmp"
        chmod 0644 "$caddyfile_tmp"
        mv "$caddyfile_tmp" "$caddyfile"
        logging_tmp="$(mktemp "${FRANKENPHP_CONFIG_DIR}/logging.caddyfile.XXXXXX")"
        sed "s#@FRANKENPHP_LOG_DIR@#${FRANKENPHP_LOG_DIR}#g" \
            "$SCRIPT_DIR/conf/logging.caddyfile" > "$logging_tmp"
        chmod 0644 "$logging_tmp"
        mv "$logging_tmp" "${FRANKENPHP_CONFIG_DIR}/logging.caddyfile"
        install -d -m 0755 "$STATE_DIR"
        : > "$caddyfile_installed"
    fi

    default_site="${FRANKENPHP_SITE_DIR}/default.caddyfile"
    if [[ -e "$default_site" || -L "$default_site" ]]; then
        info "Keeping existing default site config: ${default_site}"
    elif (( regenerate_caddyfile )); then
        default_site_tmp="$(mktemp "${default_site}.XXXXXX")"
        sed "s#@DEFAULT_WEB_ROOT@#${DEFAULT_WEB_ROOT}#g" \
            "$SCRIPT_DIR/conf/default-site.caddyfile" > "$default_site_tmp"
        chmod 0644 "$default_site_tmp"
        mv "$default_site_tmp" "$default_site"
    else
        warn "Kept existing Caddyfile; skipping default site to avoid a duplicate http:// catch-all."
    fi

    if [[ ! -e "$FRANKENPHP_CACHE_CONF" && ! -L "$FRANKENPHP_CACHE_CONF" ]]; then
        install -m 0644 "$SCRIPT_DIR/conf/cache-static.caddyfile" "$FRANKENPHP_CACHE_CONF"
    fi
}

install_management_commands() {
    install -m 0755 "$SCRIPT_DIR/dfm-common.sh" /usr/local/bin/dfm-common.sh
    install -m 0755 "$SCRIPT_DIR/dfm" /usr/local/bin/dfm
    ln -sfn /usr/local/bin/dfm /usr/bin/dfm
}

start_and_verify_services() {
    /usr/bin/frankenphp validate --config "${FRANKENPHP_CONFIG_DIR}/Caddyfile" ||
        fail "FrankenPHP rejected the generated Caddyfile."
    systemctl daemon-reload
    stop_other_frankenphp
    systemctl enable frankenphp mysql
    systemctl start frankenphp mysql ||
        fail "Could not start FrankenPHP and MySQL with the DFM configuration."
    systemctl is-active --quiet frankenphp || fail "FrankenPHP did not start."
    systemctl is-active --quiet mysql || fail "MySQL did not start."
}

print_summary() {
    local frankenphp_version
    frankenphp_version="$(dpkg-query -W -f='${Version}' frankenphp 2>/dev/null || printf 'unknown')"
    printf '\nDFM Debian installation completed.\n'
    printf 'FrankenPHP config: /etc/frankenphp/Caddyfile\n'
    printf 'Site configs:      %s/*.caddyfile\n' "$FRANKENPHP_SITE_DIR"
    printf 'PHP ini:           /etc/php-zts/php.ini\n'
    printf 'FrankenPHP:        %s (PHP %s)\n' "$frankenphp_version" "$PHP_VERSION"
    printf 'MySQL version:     %s\n' "$MYSQL_VERSION"
    printf 'Default web:       %s\nMySQL data:        %s\n' "$DEFAULT_WEB_ROOT" "$MYSQL_DATA_DIR"
    printf 'Caddy certificate data: %s\n' "$DFM_CADDY_DATA_DIR"
    printf 'HTTPS: automatic for domain site blocks; no acme.sh is installed.\n'
    printf 'Management:        dfm {start|stop|reload|restart|status|vhost|addons}\n'
}

main() {
    parse_arguments "$@"
    validate_platform
    validate_configuration_and_existing_data
    prepare_package_sources
    collect_install_options
    confirm_install_options
    finalize_package_sources
    install_packages
    clear_mysql_data_if_confirmed
    configure_mysql_data_directory
    ensure_web_user
    configure_frankenphp
    install_management_commands
    start_and_verify_services
    print_summary
}

main "$@"
