#!/usr/bin/env bats

setup() {
    [[ "$EUID" == 0 && "$(uname -s)" == Linux && "${BASH_VERSINFO[0]}" -ge 5 ]] ||
        skip 'requires root and Bash 5 in disposable Linux'
    base="$BATS_TEST_DIRNAME/../.."
    . "$base/lib/core/security.sh"
    . "$base/lib/core/validation.sh"
    . "$base/lib/core/execution.sh"
    . "$base/lib/core/registry.sh"
    . "$base/lib/services/panel/publication.sh"
    . "$base/lib/services/panel/app-authority.sh"
    . "$base/lib/services/panel/app-jobs.sh"
    . "$base/lib/services/panel/app-deploy.sh"
    # shellcheck disable=SC2317,SC2329 # Invoked by the sourced authorization adapter.
    lemper_panel_apps_deploy_site() { fixture_authority "$@"; }
    # shellcheck disable=SC2317,SC2329 # Invoked by release preparation.
    lemper_panel_deploy_check_php() { [[ "${compatible_php:-true}" == true ]]; }
    # shellcheck disable=SC2317,SC2329 # Release helpers use the CLI logging function.
    error() { printf '%s\n' "$*" >&2; }
    # shellcheck disable=SC2317,SC2329 # Downloaded fixture bytes pass through the real release parser.
    curl() { fixture_fetch "$@"; }

    # Make the parents traversable to the tenant so the negative access check tests .stage itself.
    tree=$(mktemp -d /var/tmp/lemper-deploy-test.XXXXXXXX)
    chmod 0755 "$tree"
    subject=owner site=webmail
    login=daemon
    app_uid=$(id -u "$login")
    public="$tree/var/www/lemper-panel-projects/$site/public"
    stage="${public%/*}/.stage"
    state="$tree/var/lib/lemper-panel-apps"
    lock="$tree/run/lemper/operation.lock"
    install -d -m 0755 "$public" "${lock%/*}" "$tree/run/lemper-panel-inventory"
    chown "$login" "$public"
    install -d -m 0700 "$state"
    export LEMPER_PANEL_APPS_INSTALLATION=1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef
    printf '%s\n' "$LEMPER_PANEL_APPS_INSTALLATION" > "$tree/var/lib/lemper-panel-installation"
    chmod 0644 "$tree/var/lib/lemper-panel-installation"
    fingerprint=$(printf '%064d' 8)
    version=2.38.2
    id=0123456789abcdef0123456789abcdef
    create_package
}

teardown() {
    [[ -z "${tree:-}" ]] || rm -rf -- "$tree"
    [[ -z "${other_filesystem:-}" ]] || rm -rf -- "$other_filesystem"
}

# Keep the real rename in the tests, with a hook at the same point on each distro.
fixture_dir_move() {
    if declare -F fixture_move_hook >/dev/null; then
        fixture_move_hook "$@"
    else
        command "${@:3}"
    fi
}

rename.ul() { fixture_dir_move "$2" "$3" rename.ul "$@"; }

mv() {
    if [[ "$1" == --no-copy ]]; then
        fixture_dir_move "$4" "$5" mv "$@"
    else
        command mv "$@"
    fi
}

fixture_authority() {
    [[ "$1:$2:$3" == "$tree:owner:webmail" && ! -e "$tree/withdrawn" ]] || return 3
    jq -nc --arg root "$public" --arg fingerprint "$fingerprint" --arg login "$login" --argjson uid "$app_uid" '
        {site:"webmail",subject:"owner",generation:2,domain:"mail.example",runtime:"php@8.3",$login,$uid,$root,$fingerprint}'
}

create_package() {
    local src="$tree/upstream" repo=the-djmaze/snappymail name="snappymail-$version.tar.gz"
    install -d "$src/snappymail/v/$version" "$src/data"
    printf 'fixture index\n' > "$src/index.php"
    printf 'fixture loader\n' > "$src/_include.php"
    printf 'fixture version\n' > "$src/snappymail/v/$version/include.php"
    printf 'fixture config\n' > "$src/data/config"
    tar -czf "$tree/archive" -C "$src" .
    local digest
    digest=$(sha256sum < "$tree/archive")
    jq -nc --arg version "$version" --arg name "$name" --arg digest "sha256:${digest%% *}" \
        --arg url "https://github.com/$repo/releases/download/v$version/$name" '
        {draft:false,prerelease:false,tag_name:("v"+$version),assets:[{$name,$digest,browser_download_url:$url}]} ' > "$tree/metadata"
}

fixture_fetch() {
    local url="${!#}" source
    case "$url" in
        https://api.github.com/repos/the-djmaze/snappymail/releases/latest) source="$tree/metadata" ;;
        "https://github.com/the-djmaze/snappymail/releases/download/v$version/snappymail-$version.tar.gz") source="$tree/archive" ;;
        *) return 1 ;;
    esac
    while (( $# > 2 )); do
        [[ "$1" != -o ]] || { cp -- "$source" "$2"; return; }
        shift
    done
    return 1
}

prepare_release() { LEMPER_OPERATION_LOCK="$lock" lemper_with_lock lemper_panel_stage_snappymail "$tree" "$subject" "$site"; }
preview() { lemper_panel_deploy_preview "$tree" "$subject" "$site"; }

review() {
    prepare_release >/dev/null
    revision=$(set -o pipefail; preview | jq -er '.revision')
    request=$(jq -nc --arg revision "$revision" --arg request_id "${1:-$id}" \
        '{subject:"owner",site:"webmail",generation:2,application:"snappymail",$revision,$request_id}')
}

deploy() { lemper_panel_app_job "$tree" "$lock" deploy <<< "${1:-$request}"; }

deployed() {
    [[ "$status" == 0 ]]
    jq -e --arg version "$version" '. == {site:"webmail",application:"snappymail",$version,state:"deployed"}' <<< "$output"
}

@test "panel deployment shares the CLI app ceiling and staging leaves capacity untouched" {
    local hosting="$tree/etc/lemper/hosting" nginx="$tree/etc/nginx" sites="$tree/etc/lemper/sites"
    mkdir -p "$hosting/plans" "$hosting/assignments" "$nginx/sites-available" "$sites" "$tree/etc/lemper/vhost.d"
    (
        umask 077
        printf '0 256 0 100 apps=1\n' > "$hosting/plans/starter.conf"
        printf '1 starter %s /home 11111111-1111-1111-1111-111111111111 0 0 0 0 0 0 0 0 0 256 0 100 active\n' \
            "$app_uid" > "$hosting/assignments/$login.conf"
        printf 'OWNER_MARKER=lemper-site-v1\nDOMAIN=existing.example\nOWNER=%s\n' "$login" > "$sites/existing.example.conf"
        printf 'OWNER_MARKER=lemper-site-v1\nDOMAIN=mail.example\nOWNER=%s\n' "$login" > "$sites/mail.example.conf"
        touch "$tree/etc/lemper/vhost.d/existing.example.conf"
    )
    touch "$nginx/sites-available/existing.example.conf" "$nginx/sites-available/mail.example.conf"
    review
    run deploy
    [[ "$status" == 6 && -z "$(ls -A "$public")" && ! -e "$state/$site.deploy.pending" && ! -e "$state/$id" ]]
    rm -- "$nginx/sites-available/existing.example.conf"
    run deploy
    deployed
    run deploy
    deployed
    lemper_load_module services/hosting/plans && lemper_load_module services/hosting/sites &&
        lemper_load_module services/hosting/apps
    export LEMPER_HOSTING_ROOT="$hosting" LEMPER_NGINX_DIR="$nginx" LEMPER_SITE_STATE_DIR="$sites" LEMPER_HOSTING_TREE="$tree"
    [[ "$(lemper_hosting_app_usage "$login" "$app_uid")" == "1 0" ]]
    run lemper_hosting_app_admit "$login" mail.example /demo cli
    [[ "$status" == 6 ]]
    mv -- "$public" "$tree/old-project"
    mkdir -- "$public"
    [[ "$(lemper_hosting_app_usage "$login" "$app_uid")" == "0 0" ]]
}

@test "verified prep leaves public empty, seals tenant-owned files, and deploys the reviewed inode once" {
    local before candidate published
    before=$(stat -c '%d:%i:%z' "$public")
    review
    [[ "$(stat -c '%d:%i:%z' "$public")" == "$before" && -z "$(ls -A "$public")" ]]
    jq -e --arg revision "$revision" --arg version "$version" '. == {application:"snappymail",$version,$revision}' <<< "$(preview)"
    [[ "$(stat -c '%u:%g:%a' "$stage" "$stage/release.json")" == $'0:0:700\n0:0:600' ]]
    [[ "$(stat -c '%u:%a' "$stage/project/data")" == "$app_uid:700" ]]
    run runuser -u daemon -- test -x "${public%/*}"
    [[ "$status" == 0 ]]
    run runuser -u daemon -- test -r "$stage/project/index.php"
    [[ "$status" != 0 ]]
    run runuser -u daemon -- touch "$stage/project/new"
    [[ "$status" != 0 ]]
    candidate=$(stat -c %i "$stage/project")
    run deploy
    deployed
    [[ "$(stat -c %i "$public")" == "$candidate" && ! -e "$stage/project" ]]
    published=$(stat -c '%i:%z' "$state/$id/phase")
    run runuser -u daemon -- touch "$public/user-data"
    [[ "$status" == 0 ]]
    run deploy
    deployed
    [[ -e "$public/user-data" && "$(stat -c '%i:%z' "$state/$id/phase")" == "$published" ]]
    run preview
    [[ "$status" != 0 ]]
    touch "$tree/withdrawn"
    run deploy
    [[ "$status" == 3 ]]
}

@test "checksum failure and a nonempty target preserve the old private stage and all site data" {
    review
    printf 'damaged' >> "$tree/archive"
    run prepare_release
    [[ "$status" != 0 ]]
    [[ "$(preview | jq -er '.revision')" == "$revision" ]]
    touch "$public/.keep"
    run prepare_release
    [[ "$status" != 0 ]]
    run deploy
    [[ "$status" == 4 && -e "$public/.keep" && -d "$stage/project" ]]
}

@test "directory publication refuses a move across filesystems and preserves both directories" {
    other_filesystem=$(mktemp -d /dev/shm/lemper-deploy-test.XXXXXXXX)
    local destination="$other_filesystem/public" source="$tree/project" before
    mkdir -- "$source" "$destination"
    [[ "$(stat -c %d "$source")" != "$(stat -c %d "$destination")" ]] || skip 'requires a separate filesystem'
    printf 'staged project\n' > "$source/index.php"
    before=$(stat -c '%d:%i' "$destination")
    run lemper_panel_deploy_rename_dir "$source" "$destination"
    [[ "$status" != 0 && -f "$source/index.php" && -z "$(ls -A "$destination")" ]]
    [[ "$(stat -c '%d:%i' "$destination")" == "$before" ]]
}

@test "restaging, changing staged bytes, replacing the destination and reassigning the owner expire reviews" {
    review
    prepare_release >/dev/null
    [[ "$(preview | jq -er '.revision')" != "$revision" ]]
    run deploy
    [[ "$status" == 4 ]]
    review
    printf 'changed' >> "$stage/project/index.php"
    run deploy
    [[ "$status" == 4 && ! -e "$public/index.php" ]]
    review 11111111111111111111111111111111
    mv -T -- "$public" "$public.old"
    install -d -o daemon -m 0755 "$public"
    run deploy
    [[ "$status" == 4 ]]
    review
    login=bin app_uid=$(id -u bin)
    chown bin "$public"
    run preview
    [[ "$status" != 0 ]]
    run deploy
    [[ "$status" == 4 && ! -e "$public/index.php" ]]
}

@test "a final authority change or a hidden entry racing the rename is preserved" {
    local next_id=11111111111111111111111111111111
    review
    # shellcheck disable=SC2317,SC2329 # Inject the racing write at the actual syscall boundary.
    fixture_move_hook() {
        [[ "$1" != "$stage/project" ]] || touch "$public/.just-arrived"
        command "${@:3}"
    }
    run deploy
    [[ "$status" == 4 && -e "$public/.just-arrived" && ! -e "$public/index.php" && -f "$stage/project/index.php" ]]
    [[ ! -e "$state/$site.deploy.pending" ]]
    unset -f fixture_move_hook
    rm -- "$public/.just-arrived"
    review "$next_id"
    sync() {
        [[ "${!#}" != "$state/$next_id" || ! -f "$state/$next_id/phase" || "$(< "$state/$next_id/phase")" != applying ]] ||
            touch "$tree/withdrawn"
        command sync "$@"
    }
    run deploy
    [[ "$status" == 4 && -d "$stage/project" && ! -e "$public/index.php" ]]
}

@test "interrupted rename reconciles by directory identity while ambiguous state retains the reservation" {
    review
    # shellcheck disable=SC2317,SC2329 # Simulate interruption between the commit syscall and the ledger write.
    fixture_move_hook() {
        command "${@:3}" || return 1
        kill -KILL "$BASHPID"
    }
    run deploy
    [[ "$status" == 137 && -f "$public/index.php" && "$(< "$state/$id/phase")" == applying ]]
    unset -f fixture_move_hook
    mv -T -- "$public" "$public.held"
    install -d -m 0755 -o daemon "$public"
    local changed
    changed=$(jq -c '.request_id = "11111111111111111111111111111111"' <<< "$request")
    run deploy "$changed"
    [[ "$status" == 5 ]]
    run deploy
    [[ "$status" == 0 ]]
    jq -e --arg version "$version" '. == {site:"webmail",application:"snappymail",$version,state:"recovery_required"}' <<< "$output"
    [[ -e "$state/$site.deploy.pending" && -z "$(ls -A "$public")" ]]
    rmdir -- "$public"
    mv -T -- "$public.held" "$public"
    ln -s "$tree/missing" "$stage/project"
    run deploy
    [[ "$status" == 0 ]]
    jq -e '.state == "recovery_required"' <<< "$output"
    rm -- "$stage/project"
    run deploy
    deployed
    [[ ! -e "$state/$site.deploy.pending" ]]
}

@test "failed runtime preflight and failed stage replacement retain the previous review" {
    review
    compatible_php=false
    run prepare_release
    [[ "$status" != 0 && "$(preview | jq -er '.revision')" == "$revision" ]]
    compatible_php=true
    # shellcheck disable=SC2317,SC2329 # Fail the second rename during replacement.
    fixture_move_hook() {
        [[ "$1" != */next ]] || return 1
        command "${@:3}"
    }
    run prepare_release
    [[ "$status" != 0 && -f "$stage/project/_include.php" && "$(preview | jq -er '.revision')" == "$revision" ]]
}

@test "a retry interrupted before publication must still match the request and live authority" {
    review
    # shellcheck disable=SC2317,SC2329 # Interrupt the adapter immediately before rename(2).
    fixture_move_hook() { kill -KILL "$BASHPID"; }
    run deploy
    [[ "$status" == 137 && ! -e "$public/index.php" && "$(< "$state/$id/phase")" == applying ]]
    unset -f fixture_move_hook
    run deploy "$(jq -c '.revision = ("f" * 64)' <<< "$request")"
    [[ "$status" == 4 ]]
    touch "$tree/withdrawn"
    run deploy
    [[ "$status" == 3 && -d "$stage/project" ]]
    rm -- "$tree/withdrawn"
    run deploy
    deployed
    [[ ! -e "$state/$site.deploy.pending" ]]
}

# shellcheck disable=SC2031 # Bats sets status and output after each CLI subprocess returns.
@test "operator dry-run and invalid stage arguments end before loading authority or writing paths" {
    . "$base/lib/runtime/panel/commands.sh"
    info() { printf '%s\n' "$*"; }
    DRYRUN=true
    run lemper_panel_command stage-snappymail owner webmail
    [[ "$status" == 0 && "$output" == *'Would stage'* ]]
    run lemper_panel_command stage-snappymail owner ../webmail
    [[ "$status" == 2 ]]
    run lemper_panel_command stage-snappymail owner webmail extra
    [[ "$status" == 2 && ! -e "$stage" && ! -e "$lock" ]]
}

@test "deploy adapter rejects malformed payloads, a changed installation and both busy locks" {
    local filter changed fd
    review
    for filter in '.site="../webmail"' '.version="2.38.2"' '.application="other"' '.generation="2"'; do
        changed=$(jq -c "$filter" <<< "$request")
        run deploy "$changed"
        [[ "$status" == 3 ]]
    done
    run deploy "${request%\}},\"site\":\"webmail\"}"
    [[ "$status" == 3 ]]
    for lock_target in "$lock" "$tree/run/lemper-panel-inventory"; do
        exec {fd}<"$lock_target"
        flock -n "$fd"
        run deploy
        [[ "$status" == 5 ]]
        exec {fd}>&-
    done
    printf '%064d\n' 2 > "$tree/var/lib/lemper-panel-installation"
    run deploy
    [[ "$status" == 3 && -d "$stage/project" && -z "$(ls -A "$public")" ]]
}
