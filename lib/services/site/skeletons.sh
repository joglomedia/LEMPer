#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Shared Security Helpers                                          |
# +-------------------------------------------------------------------------+
# | Copyright (c) 2014-2026 MasEDI.Net (https://masedi.net/lemper)          |
# +-------------------------------------------------------------------------+
# | This source file is subject to the GNU General Public License           |
# | that is bundled with this package in the file LICENSE.md.               |
# |                                                                         |
# | If you did not receive a copy of the license and are unable to          |
# | obtain it through the world-wide-web, please send an email              |
# | to license@lemper.cloud so we can send you a copy immediately.          |
# +-------------------------------------------------------------------------+
# | Authors: Edi Septriyanto <me@masedi.net>                                |
# +-------------------------------------------------------------------------+

##
# Output index.html skeleton for default index page
# To be outputted into new index.html file in document root.
#
function create_index_file() {
    if [[ "${DRYRUN:-false}" == true ]]; then
        info "index file created in dry run mode, no data written."
        return 0
    fi

    local template name line
    # Resolve exported service symlinks back to the checkout/release assets.
    template=$(readlink -f -- "${BASH_SOURCE[0]}") || return 1
    template="${template%/*}/../../../share/nginx/html/index.html"
    [[ -r "$template" ]] || {
        printf '%s\n' "Unable to read the welcome page template." >&2
        return 1
    }

    # The site name is text, never HTML or a shell program.
    name="${SERVERNAME:-your website}"
    name=${name//&/\&amp;}
    name=${name//</\&lt;}
    name=${name//>/\&gt;}
    name=${name//\"/\&quot;}
    name=${name//\'/\&#39;}
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            '    <title>Welcome | LEMPer</title>')
                printf '    <title>Welcome to %s | LEMPer</title>\n' "$name"
                ;;
            '                    <p class="eyebrow">Welcome to <span id="site-name">your website</span></p>')
                printf '                    <p class="eyebrow">Welcome to <span id="site-name">%s</span></p>\n' "$name"
                ;;
            *) printf '%s\n' "$line" ;;
        esac
    done <"$template"
}

function lemper_site_write_index() (
    [[ ! -e "$1" && ! -L "$1" ]] || return 0
    set -o pipefail
    create_index_file | run runuser -u "$USERNAME" -- tee -- "$1" >/dev/null
)

function lemper_site_install_zip() (
    local url="$1" destination="$2" layout="${3:-flat}" archive
    if [[ "${DRYRUN:-false}" == true ]]; then
        info "Would download and extract the $FRAMEWORK distribution."
        return 0
    fi
    archive=$(mktemp "$TMPDIR/.lemper-app-XXXXXXXX") || return 1
    trap 'rm -f -- "$archive"' EXIT
    curl -fsSL --proto '=https' --proto-redir '=https' -o "$archive" "$url" || return 1
    # The runtime account owns every write to the extracted project.
    # shellcheck disable=SC2016 # Fixed program. Destination and layout are arguments.
    runuser -u "$USERNAME" -- bash -c '
        set -o pipefail
        work=$(mktemp -d) || exit 1
        trap "rm -rf -- \"\$work\"" EXIT
        cat >"$work/package.zip" || exit 1
        if [[ "$2" == drupal ]]; then
            unzip -q "$work/package.zip" -d "$work" || exit 1
            shopt -s nullglob
            projects=("$work"/drupal-*/)
            [[ ${#projects[@]} -eq 1 ]] || exit 1
            rsync -rq -- "${projects[0]}" "$1"
        else
            unzip -q "$work/package.zip" -d "$1"
        fi
    ' _ "$destination" "$layout" <"$archive"
)

##
# Create new Database for application.
#
function create_app_db() {
    echo "Creating application database (SQL)..."

    APP_UID="$(openssl rand -base64 32 | tr -dc 'a-z0-9' | fold -w 8 | head -n 1)"
    APP_DB_USER=${1:-"db_${APP_UID}"}
    APP_DB_PASS=${2:-"$(openssl rand -base64 64 | tr -dc 'a-zA-Z0-9' | fold -w 16 | head -n 1)"}
    APP_DB_NAME=${3:-"app_${APP_UID}"}

    if [[ -n "${LEMPER_HOSTING_DATABASE_OWNER:-}" ]]; then
        lemper_hosting_database_provision "$LEMPER_HOSTING_DATABASE_OWNER" "$APP_DB_NAME" "$APP_DB_USER" "$APP_DB_PASS" pair
        return "$?"
    fi
    LEMPER_DB_PASSWORD="${APP_DB_PASS}" run lemper-cli db account create --dbuser="${APP_DB_USER}" \
        && run lemper-cli db create --dbname="${APP_DB_NAME}" --dbuser="${APP_DB_USER}"
}

##
# Install WordPress
# Installing WordPress skeleton.
#
function install_wordpress() {
    # Clone new WordPress skeleton files
    if [[ "${INSTALL_APP}" == true ]]; then
        # Check WordPress install directory.
        if [ ! -f "${WEBROOT}/wp-includes/class-wp.php" ]; then
            if [[ -z $(command -v "wp-cli") ]]; then
                info "WP CLI command not found, trying to install it first."
                run curl -sSL -o /usr/local/bin/wp-cli https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar \
                    && run chmod 0755 /usr/local/bin/wp-cli \
                    && run ln -sf /usr/local/bin/wp-cli /usr/bin/wp-cli
            fi

            # Download WordPress skeleton files.
            run sudo -u "${USERNAME}" -i -- wp-cli core download --path="${WEBROOT}" || return 1

            # create_app_db [app_db_username] [app_db_password] [app_db_name]
            create_app_db "${APP_DB_USER}" "${APP_DB_PASS}" "${APP_DB_NAME}" || return 1

            # wp-cli only accepts the password as an argument, so write a
            # placeholder and substitute it in the generated file to keep the
            # secret out of the process list. --skip-check avoids validating
            # the placeholder against the database.
            run sudo -u "${USERNAME}" -i -- wp-cli config create --dbname="${APP_DB_NAME}" \
                --dbuser="${APP_DB_USER}" --dbpass="__LEMPER_DB_PASS__" --dbprefix=ls_ \
                --skip-check --path="${WEBROOT}" || return 1

            if [[ "${DRYRUN}" != true ]]; then
                [[ -f "${WEBROOT}/wp-config.php" && ! -L "${WEBROOT}/wp-config.php" ]] || return 1
                run sudo -u "${USERNAME}" -- chmod 0600 -- "${WEBROOT}/wp-config.php" || return 1
                # The generated password is alphanumeric. Feed the edit on stdin.
                printf 's|__LEMPER_DB_PASS__|%s|g\n' "${APP_DB_PASS}" \
                    | sudo -u "${USERNAME}" -- sed -i -f - -- "${WEBROOT}/wp-config.php" || return 1
            fi
        else
            info "It seems that WordPress files already exists."
        fi
    else
        # Create default index file.
        echo "Creating default WordPress index file..."

        if [ ! -e "${WEBROOT}/index.html" ]; then
            lemper_site_write_index "${WEBROOT}/index.html" || return 1
        fi
    fi

}

function lemper_site_install_phalcon() (
    local kind="${FRAMEWORK#phalcon-}" staging tool
    [[ "${DRYRUN:-false}" != true ]] || return 0
    [[ "$kind" != phalcon ]] || kind=simple
    tool=$(command -v phalcon) || {
        error "Install Phalcon DevTools to generate a $kind project."
        return 1
    }
    lemper_load_module services/site/releases || return 1
    # DevTools requires a new directory; the provisioner already owns an empty target.
    staging=$(runuser -u "$USERNAME" -- mktemp -d) || return 1
    trap 'runuser -u "$USERNAME" -- rm -rf -- "$staging"' EXIT
    run sudo -H -u "$USERNAME" -- "$tool" project --name=app --type="$kind" --directory="$staging" || return 1
    [[ -f "$staging/app/app/config/config.php" ]] || return 1
    lemper_site_release_publish "$staging/app" "$WEBROOT" "$USERNAME"
)

# Framework setup and rendering share the validated site request context.
function lemper_site_setup_skeleton() {
    case "${FRAMEWORK}" in
        codeigniter)
            echo "Setting up CodeIgniter framework virtual host..."

            # Clone CodeIgniter skeleton files.
            if [[ ${INSTALL_APP} == true ]]; then
                # Checking CodeIgniter installation.
                if [[ ! -f "${WEBROOT}/spark" ]]; then
                    echo "Downloading CodeIgniter v4 skeleton files..."

                    [[ -n "$PHP_COMPOSER_BIN" ]] || {
                        error "Composer is required to install CodeIgniter."
                        return 1
                    }
                    run sudo -u "$USERNAME" -i -- "$PHP_BIN" "$PHP_COMPOSER_BIN" \
                        create-project --prefer-dist --no-dev codeigniter4/appstarter "$WEBROOT" || return 1
                else
                    info "It seems that CodeIgniter v4 skeleton files already exists."
                fi
            else
                # Create default index file.
                if [[ ! -e "${WEBROOT}/public/index.php" ]]; then
                    echo "Creating default index file..."
                    run runuser -u "$USERNAME" -- mkdir -p -- "${WEBROOT}/public" || return 1
                    lemper_site_write_index "${WEBROOT}/public/index.html" || return 1
                fi
            fi

            # Create vhost.
            echo "Creating virtual host file: ${VHOST_FILE}..."
            create_vhost_default >"${VHOST_FILE}"
            ;;

        drupal)
            echo "Setting up Drupal virtual host..."

            # Clone Drupal skeleton files.
            if [[ ${INSTALL_APP} == true ]]; then
                # Checking Drupal installation.
                if [[ ! -d "${WEBROOT}/core/lib/Drupal" ]]; then
                    echo "Downloading Drupal latest skeleton files..."

                    lemper_site_install_zip https://www.drupal.org/download-latest/zip "$WEBROOT" drupal || return 1
                else
                    info "It seems that Drupal files already exists."
                fi
            else
                # Create default index file.
                if [[ ! -e "${WEBROOT}/index.php" ]]; then
                    echo "Creating default index file..."
                    lemper_site_write_index "${WEBROOT}/index.html" || return 1
                fi
            fi

            # Create vhost.
            echo "Creating virtual host file: ${VHOST_FILE}..."
            create_vhost_default >"${VHOST_FILE}"
            ;;

        laravel | lumen)
            echo "Setting up ${FRAMEWORK^} framework virtual host..."

            # Clone Laravel/Lumen skeleton files.
            if [[ ${INSTALL_APP} == true ]]; then
                # Checking Laravel installation.
                if [[ ! -f "${WEBROOT}/artisan" ]]; then
                    echo "Downloading ${FRAMEWORK^} skeleton files..."

                    [[ -n "$PHP_COMPOSER_BIN" ]] || {
                        error "Composer is required to install ${FRAMEWORK^}."
                        return 1
                    }
                    run sudo -u "$USERNAME" -i -- "$PHP_BIN" "$PHP_COMPOSER_BIN" \
                        create-project --prefer-dist "laravel/$FRAMEWORK" "$WEBROOT" || return 1

                    # create_app_db [app_db_username] [app_db_password] [app_db_name]
                    create_app_db "${APP_DB_USER}" "${APP_DB_PASS}" "${APP_DB_NAME}" || return 1
                else
                    info "It seems that ${FRAMEWORK^} skeleton files already exists."
                fi
            else
                # Create default index file.
                if [[ ! -e "${WEBROOT}/public/index.php" ]]; then
                    echo "Creating default index file..."
                    run runuser -u "$USERNAME" -- mkdir -p -- "${WEBROOT}/public" || return 1
                    lemper_site_write_index "${WEBROOT}/public/index.html" || return 1
                fi
            fi

            # Create vhost.
            echo "Creating virtual host file: ${VHOST_FILE}..."
            create_vhost_default >"${VHOST_FILE}"
            ;;

        phalcon | phalcon-cli | phalcon-micro | phalcon-modules)
            echo "Setting up Phalcon framework virtual host..."

            # Clone Phalcon skeleton files.
            if [[ ${INSTALL_APP} == true ]]; then
                # Checking Phalcon installation.
                if [[ ! -f "${WEBROOT}/app/config/config.php" ]]; then
                    lemper_site_install_phalcon || return 1
                else
                    info "It seems that ${FRAMEWORK} skeleton files already exists."
                fi
            else
                # Create default index file.
                if [[ ! -e "${WEBROOT}/public/index.php" ]]; then
                    echo "Creating default index file..."
                    run runuser -u "$USERNAME" -- mkdir -p -- "${WEBROOT}/public" || return 1
                    lemper_site_write_index "${WEBROOT}/public/index.html" || return 1
                fi
            fi

            # Create vhost.
            echo "Creating virtual host file: ${VHOST_FILE}..."
            create_vhost_default >"${VHOST_FILE}"
            ;;

        symfony)
            echo "Setting up Symfony framework virtual host..."

            # Clone Symfony skeleton files.
            if [[ ${INSTALL_APP} == true ]]; then
                # Checking Symfony installation.
                if [ ! -f "${WEBROOT}/src/Kernel.php" ]; then
                    echo "Downloading Symfony skeleton files..."

                    [[ -n "$PHP_COMPOSER_BIN" ]] || {
                        error "Composer is required to install Symfony."
                        return 1
                    }
                    run sudo -u "$USERNAME" -i -- "$PHP_BIN" "$PHP_COMPOSER_BIN" \
                        create-project --prefer-dist symfony/skeleton "$WEBROOT" || return 1
                    run sudo -u "$USERNAME" -i -- "$PHP_BIN" "$PHP_COMPOSER_BIN" \
                        require --prefer-dist --no-interaction --working-dir="$WEBROOT" symfony/webapp-pack || return 1
                else
                    info "It seems that Symfony skeleton files already exists."
                fi
            else
                # Create default index file.
                if [[ ! -e "${WEBROOT}/public/index.php" ]]; then
                    echo "Creating default index file..."
                    run runuser -u "$USERNAME" -- mkdir -p -- "${WEBROOT}/public" || return 1
                    lemper_site_write_index "${WEBROOT}/public/index.html" || return 1
                fi
            fi

            # Create vhost.
            echo "Creating virtual host file: ${VHOST_FILE}..."
            create_vhost_default >"${VHOST_FILE}"
            ;;

        wordpress | woocommerce)
            echo "Setting up WordPress virtual host..."

            # Install WordPress skeleton.
            install_wordpress || return 1

            APP_ADMIN_USER="wpadmin"

            if [[ "$INSTALL_APP" == true ]] && command -v wp-cli &>/dev/null; then
                printf '%s\n' "${APP_ADMIN_PASS}" | run sudo -u "${USERNAME}" -i -- wp-cli core install --url="${SERVERNAME}" \
                    --title="WordPress Managed by LEMPer Stack" \
                    --admin_user="${APP_ADMIN_USER}" --prompt=admin_password \
                    --admin_email="${APP_ADMIN_EMAIL}" --path="${WEBROOT}" \
                    && run sudo -u "${USERNAME}" -i -- wp-cli plugin install \
                        akismet autoptimize nginx-helper redis-cache --activate --path="${WEBROOT}"
            fi

            # Install WooCommerce.
            if [[ "$INSTALL_APP" == true && "${FRAMEWORK}" == "woocommerce" ]]; then
                if [[ -d "${WEBROOT}/wp-content/plugins" &&
                    ! -d "${WEBROOT}/wp-content/plugins/woocommerce" ]]; then
                    echo "Add WooCommerce plugin into WordPress skeleton..."

                    if [[ "$INSTALL_APP" == true ]] && command -v wp-cli &>/dev/null; then
                        run sudo -u "${USERNAME}" -i -- wp-cli plugin install woocommerce --activate --path="${WEBROOT}"
                        run sudo -u "${USERNAME}" -i -- wp-cli theme install storefront --activate --path="${WEBROOT}"
                    else
                        lemper_site_install_zip https://downloads.wordpress.org/plugin/woocommerce.zip "$WEBROOT/wp-content/plugins/" || return 1
                    fi
                fi
            fi

            # Create vhost.
            echo "Create virtual host file: ${VHOST_FILE}"
            create_vhost_default >"${VHOST_FILE}"
            ;;

        wordpress-ms)
            echo "Setting up WordPress Multi-site virtual host..."

            # Install WordPress.
            install_wordpress || return 1

            APP_ADMIN_USER="wpadmin"

            if [[ "$INSTALL_APP" == true ]] && command -v wp-cli &>/dev/null; then
                printf '%s\n' "${APP_ADMIN_PASS}" | run sudo -u "${USERNAME}" -i -- wp-cli core multisite-install "${WPMS_SUBDOMAINS}" --url="${SERVERNAME}" \
                    --title="WordPress Multisite Managed by LEMPer Stack" --admin_user="${APP_ADMIN_USER}" \
                    --prompt=admin_password --admin_email="${APP_ADMIN_EMAIL}" --path="${WEBROOT}" \
                    && run sudo -u "${USERNAME}" -i -- wp-cli plugin install \
                        akismet autoptimize nginx-helper redis-cache --activate-network --path="${WEBROOT}"
            fi

            if [[ "$INSTALL_APP" == true ]]; then
                # Mercator domain mapping.
                run runuser -u "$USERNAME" -- git clone --depth=1 --branch=master https://github.com/humanmade/Mercator.git \
                    "${WEBROOT}/wp-content/mu-plugins/mercator" || return 1
                run runuser -u "$USERNAME" -- tee -- "${WEBROOT}/wp-content/sunrise.php" >/dev/null <<'EOL' || return 1
<?php
// Default mu-plugins directory if you haven't set it
defined( 'WPMU_PLUGIN_DIR' ) or define( 'WPMU_PLUGIN_DIR', WP_CONTENT_DIR . '/mu-plugins' );

require WPMU_PLUGIN_DIR . '/mercator/mercator.php';
EOL

                # Enable sunrise. (insert new line before match)
                run runuser -u "$USERNAME" -- sed -i "/\/*\ That/i define( 'SUNRISE', true );" -- "${WEBROOT}/wp-config.php" || return 1

            fi

            echo "Creating virtual host file: ${VHOST_FILE}..."

            # Prepare vhost specific rule for WordPress Multisite.
            prepare_vhost_wpms >"${VHOST_FILE}" || return 1

            # Create vhost.
            create_vhost_default >>"${VHOST_FILE}" || return 1

            # Enable wildcard host.
            if grep -qwE "server_name\ ${SERVERNAME};$" "${VHOST_FILE}"; then
                sed_inplace "s/server_name\ ${SERVERNAME};/server_name\ ${SERVERNAME}\ \*.${SERVERNAME};/g" \
                    "${VHOST_FILE}"
            fi
            ;;

        mautic | roundcube | snappymail | nextcloud | owncloud | mybb | phplist | ojs | slim | xenforo)
            if [[ "$INSTALL_APP" == true ]]; then
                lemper_load_module services/site/releases || return 1
                lemper_site_release_install "$FRAMEWORK" "$WEBROOT" "$USERNAME" "$PHP_VERSION" "$SERVERNAME" || return 1
                lemper_load_module services/nginx/release-site || return 1
                lemper_site_release_render "$FRAMEWORK" "$SERVERNAME" "$WEBROOT" "$USERNAME" "$PHP_VERSION" >"$VHOST_FILE" || return 1
                # This is a complete-file deployment; upstream setup chooses
                # database/admin/mail settings. Do not record fictional DB ownership.
                APP_DB_USER="" APP_DB_PASS="" APP_DB_NAME=""
                APP_ADMIN_USER="" APP_ADMIN_PASS=""
            else
                local public
                public=$(lemper_nginx_document_root "$FRAMEWORK" "$WEBROOT") || return 1
                run runuser -u "$USERNAME" -- mkdir -p -- "$public" || return 1
                if [[ ! -e "$public/index.php" && ! -e "$public/index.html" ]]; then
                    lemper_site_write_index "$public/index.html" || return 1
                fi
                if [[ "$FRAMEWORK" == mautic || "$FRAMEWORK" == roundcube || "$FRAMEWORK" == owncloud ]]; then
                    create_vhost_default >"$VHOST_FILE"
                else
                    lemper_load_module services/site/releases || return 1
                    lemper_load_module services/nginx/release-site || return 1
                    lemper_site_release_render "$FRAMEWORK" "$SERVERNAME" "$WEBROOT" "$USERNAME" "$PHP_VERSION" >"$VHOST_FILE" || return 1
                fi
            fi
            ;;

        default | sendy)
            # Generic PHP vhost; application deployment is managed separately.

            # Create default index file.
            if [[ ! -e "${WEBROOT}/index.html" ]]; then
                lemper_site_write_index "${WEBROOT}/index.html" || return 1
            fi

            # Create default vhost.
            echo "Creating virtual host file: ${VHOST_FILE}..."
            create_vhost_default >"${VHOST_FILE}"
            ;;

        *)
            # Not supported framework/cms, abort.
            fail "Sorry, your framework/cms '${FRAMEWORK^}' is not supported yet. Please submit an issue at Github..."
            return 1
            ;;
    esac
}
