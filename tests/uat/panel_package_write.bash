#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2154 # The package entry point, file and account helpers supply these fixtures.

panel_write_id=writable-site
panel_write_host=writable.panel-uat.test
panel_write_generation=11
panel_write_workspace=/var/www/panel-uat-workspace
panel_write_public="$panel_write_workspace/public"
panel_write_private="$panel_write_workspace/private"
panel_write_exports=/srv/lemper-panel-write
panel_write_quota_device=/dev/lemper-panel-uat-quota

panel_write_grant() {
    local expected="$1" uid ino private_ino
    uid=$(id -u "$fixture_user")
    ino=$(stat -c '%i' -- "$panel_write_workspace")
    private_ino=$(stat -c '%i' -- "$panel_write_private")
    jq -e --arg id "$panel_write_id" --argjson write "$expected" '
        [.grants[] | select(.id == $id) | .actions] ==
            [["site.read", "files.list", "files.download"] + (if $write then ["files.write"] else [] end)]
    ' "$panel_publication/tenant/$tenant_subject.json" >/dev/null
    jq -e --arg id "$panel_write_id" --arg ino "$ino" --arg private_ino "$private_ino" --argjson write "$expected" '
        [.sites[] | select(.id == $id) |
            if $write then .workspace == {ino:$ino, private_ino:$private_ino} else has("workspace") | not end] == [true]
    ' "$panel_publication/workers/$uid.json" >/dev/null
}

panel_write_enrollment() {
    local state="$1" enrollment="$panel_inputs/enrollments.json"
    jq --arg id "$panel_write_id" --argjson generation "$panel_write_generation" --arg state "$state" '
        (.resources[] | select(.id == $id)) |= (.generation = $generation |
            .actions = ["site.read", "files.list", "files.download"] + (if $state == "write" then ["files.write"] else [] end))
    ' "$enrollment" >"$enrollment.next"
    mv -T -- "$enrollment.next" "$enrollment"
    "$panel_publisher"
}

panel_write_fixtures() {
    local enrollment="$panel_inputs/enrollments.json" bindings="$panel_inputs/current-bindings.json"
    local target="$panel_write_exports/$fixture_user/$panel_write_id"
    local assignment="/etc/lemper/hosting/assignments/$fixture_user.conf"
    install -d -o root -g root -m 0755 "$panel_write_workspace"
    if [[ -b "$panel_write_quota_device" ]]; then
        apt-get install -y -qq --no-install-recommends e2fsprogs quota
        mkfs.ext4 -q -O quota -- "$panel_write_quota_device"
        mount -t ext4 -o usrquota -- "$panel_write_quota_device" "$panel_write_workspace"
        [[ $(findmnt -n -o FSTYPE --mountpoint "$panel_write_workspace") == ext4 ]]
        rmdir -- "$panel_write_workspace/lost+found"
    fi
    install -d -o "$fixture_user" -m 0755 "$panel_write_public"
    install -d -o "$fixture_user" -m 0700 "$panel_write_private"
    cp -- /opt/lemper/current/share/nginx/html/index.html "$work/default-welcome"
    install -o "$fixture_user" -g "$(id -gn "$fixture_user")" -m 0644 "$work/default-welcome" "$panel_write_public/index.html"
    [[ $(stat -c '%u:%a' -- "$panel_write_workspace") == 0:755 ]]
    [[ $(stat -c '%u:%a' -- "$panel_write_private") == "$(id -u "$fixture_user"):700" ]]
    printf 'private fixture\n' >"$work/private-seed"
    install -o "$fixture_user" -m 0600 "$work/private-seed" "$panel_write_private/marker.txt"
    panel_file_site_record "$panel_write_host" "$fixture_user" "$panel_write_public" php@8.4
    panel_file_vhost "$panel_write_host" "$fixture_user" "$panel_write_public" 8.4
    ln -s "/etc/nginx/sites-available/$panel_write_host.conf" "/etc/nginx/sites-enabled/$panel_write_host.conf"
    nginx -t
    systemctl reload nginx
    panel_file_export "$fixture_user" "$panel_write_id" "$panel_write_public"

    jq -n --arg id "$panel_write_id" --arg host "$panel_write_host" --arg root "$panel_write_public" \
        --arg owner "$tenant_subject" --argjson generation "$panel_write_generation" '
        {id:$id, kind:"site", key:$host, root:$root, owner:$owner, generation:$generation,
         actions:["site.read", "files.list", "files.download", "files.write"]}
    ' >"$work/write-resource.json"
    jq --slurpfile site "$work/write-resource.json" '.resources += $site' "$enrollment" >"$enrollment.next"
    jq --slurpfile site "$work/write-resource.json" '.resources += [$site[0] | del(.generation, .actions)]' \
        "$bindings" >"$bindings.next"
    mv -T -- "$enrollment.next" "$enrollment"
    mv -T -- "$bindings.next" "$bindings"
    "$panel_publisher"
    panel_write_grant false

    install -d -o root -g root -m 0700 "$panel_write_exports"
    install -d -o root -g root -m 0711 "$panel_write_exports/$fixture_user"
    install -d -o root -g root -m 0755 "$target"
    mount --bind "$panel_write_workspace" "$target"
    chmod 0775 "$panel_write_workspace"
    "$panel_publisher"
    panel_write_grant false
    chmod 0755 "$panel_write_workspace"
    install -d -o root -g root -m 0700 "${assignment%/*}"
    printf 'invalid test assignment\n' >"$assignment"
    "$panel_publisher"
    panel_write_grant false
    rm -- "$assignment"
    "$panel_publisher"
    panel_write_grant true
    systemctl restart "$worker_unit.service"
}

panel_write_url() {
    printf '/%s?site=%s&generation=%s&path=%s' "$1" "$panel_write_id" "$panel_write_generation" "${2:-}"
}

panel_write_request() {
    local expected="$1" browser="$2" path="$3" status location
    shift 3
    status=$(panel_browser_request "$tenant_host" "$browser" "$path" "$work/write" "$@")
    if [[ "$expected:$status" == unavailable:403 || "$expected:$status" == unavailable:404 ]]; then return 0; fi
    if [[ "$status" != "$expected" ]]; then
        printf 'Unexpected HTTP %s for %s, expected %s.\n' "$status" "$path" "$expected" >&2
        return 1
    fi
    if [[ "$status" == 303 ]]; then
        location=$(awk 'tolower($1) == "location:" { sub(/\r$/, ""); print $2 }' "$work/write.headers")
        [[ "$location" =~ ^/(files|trash)\? && "$location" == *"site=$panel_write_id"* ]]
    fi
}

panel_write_html() {
    xmllint --nonet --html --xpath "$1" "$work/write.html" 2>/dev/null
}

panel_write_form() {
    local route="$1" selector="//form[starts-with(@action,'/$1?')]"
    panel_write_form_action=$(panel_write_html "string(($selector)[1]/@action)")
    [[ "$panel_write_form_action" == "/$route?"* ]]
    panel_write_html "string(($selector)[1]//input[@name='csrf']/@value)" | tr -d '\n' >"$work/write.csrf"
    [[ -s "$work/write.csrf" ]]
}

panel_write_post() {
    local expected="$1" path="$2"
    shift 2
    panel_write_request "$expected" tenant-session "$path" --header "Origin: https://$tenant_host" \
        --data-urlencode "csrf@$work/write.csrf" "$@"
}

panel_write_upload() {
    local expected="$1" path="$2" file="$3" filename="$4"
    panel_write_request "$expected" tenant-session "$path" --header "Origin: https://$tenant_host" \
        --form "csrf=<$work/write.csrf" --form "file=@$file;filename=$filename"
}

panel_write_restore_item() {
    local item
    panel_write_request 200 tenant-session "$(panel_write_url trash)"
    panel_write_form restore
    item=$(panel_write_html 'string((//form[starts-with(@action,"/restore?")]//input[@name="item"])[1]/@value)')
    [[ "$item" =~ ^[0-9a-f]{32}$ ]]
    printf '%s\n' "$item" >"$work/write.item"
}

panel_write_welcome() {
    local revision prefix_bytes url="http://$panel_write_host/index.html"
    local http=(curl "${curl_args[@]}" --fail --resolve "$panel_write_host:80:127.0.0.1")
    "${http[@]}" "$url" | cmp -- "$work/default-welcome" -
    panel_write_request 200 tenant-session "$(panel_write_url edit index.html)"
    panel_write_form save
    revision=$(panel_write_html 'string(//input[@name="revision"]/@value)')
    # A browser encodes each textarea newline as %0D%0A. Exercise the full editor budget through Nginx.
    printf '<h1>Welcome to my site</h1>\n' >"$work/published-welcome"
    prefix_bytes=$(wc -c <"$work/published-welcome")
    head -c "$((256 * 1024 - prefix_bytes))" /dev/zero | tr '\0' '\n' >>"$work/published-welcome"
    sed 's/$/\r/' "$work/published-welcome" >"$work/welcome-form"
    panel_write_post 303 "$panel_write_form_action" --data-urlencode "revision=$revision" --data-urlencode "text@$work/welcome-form"
    "${http[@]}" "$url" | cmp -- "$work/published-welcome" -
    [[ $(stat -c '%u:%g:%a' -- "$panel_write_public/index.html") == "$(id -u "$fixture_user"):$(id -g "$fixture_user"):644" ]]
}

panel_write_routes() {
    local root edit save revision newer_revision item uid second_old upload_file='draft & notes.txt'
    local relative='docs%2Fdraft+%26+notes.txt' moved='docs%2Fpublished.txt'
    root=$(panel_write_url files)
    edit=$(panel_write_url edit "$relative")
    uid=$(id -u "$fixture_user")
    panel_file_grant "$tenant_subject" "$fixture_user" first-site 3 "$first_site_root"
    panel_file_grant "$second_subject" "$second_fixture_user" second-site 7 "$second_site_root"
    panel_write_welcome

    panel_write_request 200 tenant-session "$root"
    panel_write_form mkdir
    panel_write_post 303 "$panel_write_form_action" --data-urlencode name=docs
    [[ $(stat -c '%u' -- "$panel_write_public/docs") == "$uid" ]]
    panel_write_post 409 "$(panel_write_url mkdir)" --data-urlencode name=docs

    printf 'File from browser\n' >"$work/write-original"
    printf 'Published <b>&</b>\nAnother line\n' >"$work/write-published"
    printf 'Other tab draft <draft>&\n' >"$work/write-draft"
    panel_write_request 200 tenant-session "$(panel_write_url files docs)"
    panel_write_form upload
    panel_write_upload 303 "$panel_write_form_action" "$work/write-original" "$upload_file"
    panel_write_upload 409 "$(panel_write_url upload docs)" "$work/write-draft" "$upload_file"
    cmp -- "$work/write-original" "$panel_write_public/docs/$upload_file"
    [[ $(stat -c '%u:%a' -- "$panel_write_public/docs/$upload_file") == "$uid:644" ]]
    panel_write_request 200 tenant-session "$(panel_write_url download "$relative")"
    cmp -- "$work/write-original" "$work/write.html"

    panel_write_request 200 tenant-session "$edit"
    panel_write_form save
    save="$panel_write_form_action"
    revision=$(panel_write_html 'string(//input[@name="revision"]/@value)')
    [[ "$revision" =~ ^[0-9a-f]{64}$ ]]
    panel_write_request 200 tenant-session "$edit"
    [[ $(panel_write_html 'string(//input[@name="revision"]/@value)') == "$revision" ]]
    panel_write_post 303 "$save" --data-urlencode "revision=$revision" --data-urlencode "text@$work/write-published"
    panel_write_post 409 "$save" --data-urlencode "revision=$revision" --data-urlencode "text@$work/write-draft"
    [[ $(panel_write_html 'normalize-space(//textarea[@name="text"])') == "$(cat "$work/write-draft")" ]]
    [[ $(panel_write_html 'boolean(//a[starts-with(@href,"/edit?")][@target="_blank"])') == true ]]
    cmp -- "$work/write-published" "$panel_write_public/docs/$upload_file"
    [[ $(stat -c '%u:%a' -- "$panel_write_public/docs/$upload_file") == "$uid:644" ]]
    panel_write_request 200 tenant-session "$edit"
    newer_revision=$(panel_write_html 'string(//input[@name="revision"]/@value)')
    [[ "$newer_revision" =~ ^[0-9a-f]{64}$ && "$newer_revision" != "$revision" ]]

    panel_write_post 303 "$(panel_write_url move "$relative")" --data-urlencode destination=docs/published.txt
    [[ ! -e "$panel_write_public/docs/$upload_file" ]]
    cmp -- "$work/write-published" "$panel_write_public/docs/published.txt"
    panel_write_post 303 "$(panel_write_url trash "$moved")"
    [[ ! -e "$panel_write_public/docs/published.txt" ]]
    panel_write_restore_item
    read -r item <"$work/write.item"
    panel_write_upload 303 "$(panel_write_url upload docs)" "$work/write-original" published.txt
    panel_write_post 409 "$(panel_write_url restore)" --data-urlencode "item=$item"
    cmp -- "$work/write-original" "$panel_write_public/docs/published.txt"
    panel_write_restore_item
    [[ $(cat "$work/write.item") == "$item" ]]
    panel_write_post 303 "$(panel_write_url move "$moved")" --data-urlencode destination=docs/new.txt
    panel_write_post 303 "$(panel_write_url restore)" --data-urlencode "item=$item"
    cmp -- "$work/write-published" "$panel_write_public/docs/published.txt"
    cmp -- "$work/write-original" "$panel_write_public/docs/new.txt"
    panel_write_request 200 tenant-session "$(panel_write_url trash)"
    [[ $(panel_write_html 'boolean(//form[starts-with(@action,"/restore?")])') == false ]]
    cmp -- "$work/private-seed" "$panel_write_private/marker.txt"

    second_old='/files?site=second-site&generation=7&path='
    panel_write_request 200 second-session "$second_old"
    panel_write_request unavailable second-session "$root"
    panel_write_request unavailable tenant-session "$(panel_write_url download marker.txt)"
    panel_write_request 200 tenant-session '/files?site=first-site&generation=3&path='
    [[ $(panel_write_html 'boolean(//form[starts-with(@action,"/upload?") or starts-with(@action,"/mkdir?")])') == false ]]
    panel_write_post unavailable '/mkdir?site=first-site&generation=3&path=' --data-urlencode name=never-created
    [[ ! -e "$first_site_root/never-created" ]]
    case "$(curl "${curl_args[@]}" --unix-socket "$worker_socket" --request POST --output /dev/null \
        --write-out '%{http_code}' "http://localhost$(panel_write_url mkdir untrusted-peer)&subject=$tenant_subject")" in
        401|403|404) ;;
        *) return 1 ;;
    esac
    [[ ! -e "$panel_write_public/untrusted-peer" ]]

    # shellcheck disable=SC2016 # Expand the fixture ID inside the worker namespace.
    panel_file_namespace "$fixture_user" "$worker_unit" '
        cd -- "$WORKER_ROOT"
        [[ -r "./run/lemper-panel-write/$1/private/marker.txt" && -w "./run/lemper-panel-write/$1/public" ]]
        [[ ! -w "./run/lemper-panel-write/$1" && ! -w "./run/lemper-panel-files/$1" ]]
        [[ ! -e "./run/lemper-panel-files/$1/private/marker.txt" && ! -e ./run/lemper-panel-write/first-site ]]
    ' probe "$panel_write_id"
    # shellcheck disable=SC2016 # Expand the fixture ID inside the worker namespace.
    panel_file_namespace "$second_fixture_user" "$second_worker_unit" '
        [[ ! -e "$WORKER_ROOT/run/lemper-panel-write/$1" ]]
    ' probe "$panel_write_id"
}

panel_write_private_files() {
    find "$panel_write_private" -xdev -type f -printf '%P\n' | LC_ALL=C sort
}

panel_write_open_stage() {
    # A streaming upload uses an unlinked 0600 file on the workspace device.
    # Inspect only the worker's descriptor metadata as its hosting UID.
    # shellcheck disable=SC2016 # Expand the arguments inside the worker UID shell.
    runuser -u "$fixture_user" -- /bin/bash -c '
        for descriptor in "/proc/$1/fd/"*; do
            [[ -f "$descriptor" ]] || continue
            record=$(stat -Lc "%d:%u:%h:%a:%s" -- "$descriptor" 2>/dev/null) || continue
            [[ "$record" == "$2:$EUID:0:600:"* ]] || continue
            if [[ "$3" == clean || "${record##*:}" != 0 ]]; then exit 0; fi
        done
        exit 1
    ' probe "$@"
}

panel_write_wait_for_staging() {
    local state="$1" pid device _attempt
    pid=$(systemctl show -p MainPID --value "$worker_unit.service")
    device=$(stat -c '%d' -- "$panel_write_private")
    for _attempt in {1..50}; do
        panel_write_private_files >"$work/write-private.current"
        if cmp -s -- "$work/write-private.before" "$work/write-private.current"; then
            if panel_write_open_stage "$pid" "$device" "$state"; then
                [[ "$state" == staging ]] && return 0
            else
                [[ "$state" == clean ]] && return 0
            fi
        fi
        sleep 0.1
    done
    printf 'Workspace private files did not reach the expected %s state.\n' "$state" >&2
    return 1
}

# The pipe pauses the HTTPS multipart request after the file has started. The
# final boundary is sent only when the test releases it after publishing.
panel_write_stream_start() {
    local name="$1" timeout="$2" path="$3" pipe="$work/$1.pipe" release="$work/$1.release"
    local boundary=panel-uat-https-upload _attempt
    mkfifo -m 0600 -- "$pipe"
    (
        # The disconnect case expects curl's timeout. The parent checks its exact exit status.
        trap - ERR
        panel_browser_request "$tenant_host" tenant-session "$path" "$work/$name" \
            --http1.1 --max-time "$timeout" --request POST --upload-file . --header 'Expect:' \
            --header "Origin: https://$tenant_host" --header "Content-Type: multipart/form-data; boundary=$boundary"
    ) <"$pipe" >"$work/$name.status" 2>"$work/$name.curl" &
    panel_write_request_pid=$!
    (
        printf -- '--%s\r\nContent-Disposition: form-data; name="csrf"\r\n\r\n' "$boundary"
        cat "$work/write.csrf"
        printf '\r\n--%s\r\nContent-Disposition: form-data; name="file"; filename="%s.txt"\r\n' "$boundary" "$name"
        printf 'Content-Type: application/octet-stream\r\n\r\n'
        dd if=/dev/zero bs=128K count=1 status=none
        for _attempt in {1..200}; do
            if [[ -f "$release" ]]; then
                if [[ $(cat "$release") == complete ]]; then printf '\r\n--%s--\r\n' "$boundary"; fi
                exit 0
            fi
            sleep 0.1
        done
        exit 1
    ) >"$pipe" &
    panel_write_writer_pid=$!
    panel_write_wait_for_staging staging
}

panel_write_stream_finish() {
    local name="$1" action="$2" rc
    if [[ "$action" == abort ]]; then
        # curl's timeout closes the connection while the client has sent only
        # part of the request, with no closing multipart boundary.
        rc=0
        wait "$panel_write_request_pid" || rc=$?
        [[ "$rc" == 28 ]]
        printf 'abort\n' >"$work/$name.release"
    else
        printf 'complete\n' >"$work/$name.release"
        wait "$panel_write_request_pid"
        case "$(cat "$work/$name.status")" in
            403|404|409) ;;
            *) printf 'A %s upload was not rejected.\n' "$name" >&2; return 1 ;;
        esac
    fi
    wait "$panel_write_writer_pid"
    panel_write_wait_for_staging clean
    [[ ! -e "$panel_write_public/docs/$name.txt" ]]
}

panel_write_interrupted() {
    local old_upload
    panel_write_request 200 tenant-session "$(panel_write_url files docs)"
    panel_write_form upload
    old_upload="$panel_write_form_action"
    panel_write_private_files >"$work/write-private.before"
    truncate -s "$((32 * 1024 * 1024 + 1))" "$work/write-too-large"
    panel_write_upload 413 "$old_upload" "$work/write-too-large" size-limit.txt
    panel_write_wait_for_staging clean
    [[ ! -e "$panel_write_public/docs/size-limit.txt" ]]

    panel_write_stream_start disconnected 8 "$old_upload"
    panel_write_stream_finish disconnected abort

    panel_write_stream_start stale 25 "$old_upload"
    ((panel_write_generation += 1))
    panel_write_enrollment write
    panel_write_stream_finish stale complete
    panel_write_upload unavailable "$old_upload" "$work/write-original" old-generation.txt
    [[ ! -e "$panel_write_public/docs/old-generation.txt" ]]

    panel_write_request 200 tenant-session "$(panel_write_url files docs)"
    panel_write_form upload
    panel_write_stream_start revoked 25 "$panel_write_form_action"
    panel_write_enrollment read
    panel_write_grant false
    panel_write_stream_finish revoked complete
    panel_write_upload unavailable "$(panel_write_url upload docs)" "$work/write-original" no-grant.txt
    [[ ! -e "$panel_write_public/docs/no-grant.txt" ]]
    panel_write_request 200 tenant-session "$(panel_write_url download docs%2Fpublished.txt)"
    cmp -- "$work/write-published" "$work/write.html"
    panel_write_enrollment write
    panel_write_grant true
}

panel_write_expect_edquot() {
    if runuser -u "$fixture_user" -- env LC_ALL=C "$@" 2>"$work/quota-probe.stderr"; then
        printf 'The kernel quota probe unexpectedly succeeded.\n' >&2
        return 1
    fi
    grep -Fq 'Disk quota exceeded' "$work/quota-probe.stderr"
}

panel_write_quotas() {
    local inodes uid revision upload
    uid=$(id -u "$fixture_user")
    panel_write_request 200 tenant-session "$(panel_write_url files docs)"
    panel_write_form upload
    upload="$panel_write_form_action"
    panel_write_private_files >"$work/write-private.before"
    dd if=/dev/zero of="$work/quota-upload" bs=1M count=1 status=none

    setquota -u "$fixture_user" 0 128 0 0 "$panel_write_workspace"
    panel_write_expect_edquot dd if=/dev/zero of="$panel_write_public/quota-probe" bs=1M count=1 status=none
    rm -- "$panel_write_public/quota-probe"
    panel_write_upload 507 "$panel_write_form_action" "$work/quota-upload" byte-quota.txt
    [[ ! -e "$panel_write_public/docs/byte-quota.txt" ]]
    panel_write_wait_for_staging clean

    inodes=$(find "$panel_write_workspace" -xdev -uid "$uid" -printf . | wc -c)
    ((inodes > 0))
    setquota -u "$fixture_user" 0 0 0 "$inodes" "$panel_write_workspace"
    panel_write_expect_edquot touch "$panel_write_public/quota-probe"
    panel_write_upload 507 "$panel_write_form_action" "$work/write-original" inode-quota.txt
    [[ ! -e "$panel_write_public/docs/inode-quota.txt" ]]
    panel_write_request 200 tenant-session "$(panel_write_url edit docs%2Fpublished.txt)"
    panel_write_form save
    revision=$(panel_write_html 'string(//input[@name="revision"]/@value)')
    panel_write_post 507 "$panel_write_form_action" --data-urlencode "revision=$revision" --data-urlencode "text@$work/write-draft"
    cmp -- "$work/write-published" "$panel_write_public/docs/published.txt"
    panel_write_wait_for_staging clean

    setquota -u "$fixture_user" 0 0 0 0 "$panel_write_workspace"
    panel_write_upload 303 "$upload" "$work/write-original" quota-released.txt
    cmp -- "$work/write-original" "$panel_write_public/docs/quota-released.txt"
}

panel_write_cleanup() {
    local file
    for file in "$panel_inputs/enrollments.json" "$panel_inputs/current-bindings.json"; do
        jq --arg id "$panel_write_id" '.resources |= map(select(.id != $id))' "$file" >"$file.next"
        mv -T -- "$file.next" "$file"
    done
    "$panel_publisher"
    umount -- "$panel_write_exports/$fixture_user/$panel_write_id" "$exports/$fixture_user/$panel_write_id"
    rmdir -- "$panel_write_exports/$fixture_user/$panel_write_id" "$panel_write_exports/$fixture_user" \
        "$panel_write_exports" "$exports/$fixture_user/$panel_write_id"
    systemctl restart "$worker_unit.service"
    rm -- "/etc/nginx/sites-enabled/$panel_write_host.conf" "/etc/nginx/sites-available/$panel_write_host.conf" \
        "/etc/lemper/sites/$panel_write_host.conf"
    nginx -t
    systemctl reload nginx
    if [[ -b "$panel_write_quota_device" ]]; then
        umount -- "$panel_write_workspace"
        rmdir -- "$panel_write_workspace"
    fi
}
