#!/usr/bin/env bats

setup() {
    [[ "$EUID" == 0 && "$(uname -s)" == Linux ]] || skip 'needs root in disposable Linux'
    base="${BATS_TEST_DIRNAME}/../.."
    . "$base/lib/core/security.sh"
    . "$base/lib/core/execution.sh"
    for module in services/panel/mail-jobs services/panel/publication services/mail/store runtime/mail/commands; do
        lemper_load_module "$module"
    done
    lemper_panel_publication_installed() { return 0; }
    tree=$(mktemp -d /tmp/lemper-mail-test.XXXXXXXX)
    lock="$tree/run/lemper/operation.lock"
    root="$tree/etc/lemper-mail"
    initial="$root/generations/.mail-v1.abc"
    installation=$(printf '1%.0s' {1..64})
    export LEMPER_PANEL_MAIL_INSTALLATION="$installation"
    mkdir -p "$initial" "$tree/run/lemper" "$tree/run/lemper-panel-inventory" "$tree/var/lib/lemper-panel-mail"
    chmod 0700 "$tree/run/lemper" "$tree/var/lib/lemper-panel-mail"
    printf '%s\n' "$installation" >"$tree/var/lib/lemper-panel-installation"
    chmod 0644 "$tree/var/lib/lemper-panel-installation"
    printf 'a@example.test\told\tenabled\nb@example.test\tother\tenabled\n' >"$initial/accounts"
    printf 'a@example.test:old\nb@example.test:other\n' >"$initial/passwd"
    chmod 0600 "$initial/accounts"
    chmod 0640 "$initial/passwd"
    printf 'a@example.test\tdaemon\t%s\n' "$(id -u daemon)" > "$initial/mailbox-owners"
    chmod 0600 "$initial/mailbox-owners"
    ln -s "$initial" "$root/current"
    # Synthetic password includes shell metacharacters, Unicode and trailing space.
    printf '%s' '  synthetic-"&$\é-pass  ' >"$tree/input"
    revision=$(printf '%s' "$initial" | sha256sum)
    jq -nc --arg revision "${revision%% *}" --rawfile password "$tree/input" \
        '{subject:"tenant",mailbox:"box",generation:1,$revision,request_id:"0123456789abcdef0123456789abcdef",$password}' >"$tree/request"
}

teardown() { if [[ -n "${tree:-}" ]]; then rm -rf -- "$tree"; fi; }

# The installed suite exercises real authorization, systemd and Dovecot.
lemper_panel_mail_catalog() {
    [[ ${withdrawn:-no} == no && "$2" == tenant ]] || return 3
    local selected revision
    selected=$(readlink "$root/current")
    cmp -- "$initial/mailbox-owners" "$selected/mailbox-owners"
    revision=$(printf '%s' "$selected" | sha256sum)
    jq -nc --arg revision "${revision%% *}" \
        '{mailboxes:[{id:"box",address:"a@example.test",generation:1,aliases:[],can_rotate:true,$revision}]}'
}
systemctl() {
    [[ "$*" == 'reload dovecot' && ! -f "$tree/pause" ]]
}
doveadm() {
    case "$1" in
        pw)
            [[ "$*" == 'pw -s SHA512-CRYPT' ]] || return 1
            cat >"$tree/encoder-input"
            printf '%s\n' '{SHA512-CRYPT}$6$fixture'
            ;;
        auth) [[ "$*" == 'auth cache flush a@example.test' ]] ;;
        kick) [[ "$*" == 'kick a@example.test' ]] || return 1; return 68 ;;
        *) return 1 ;;
    esac
}
rotate() { lemper_panel_mail_job "$tree" "$lock" rotate <"$tree/request"; }

@test "mail rotation resumes an interrupted cutover and cannot overwrite a later change" {
    local receipt="$tree/var/lib/lemper-panel-mail/$installation/box.json" selected
    touch "$tree/pause"
    run rotate
    [[ "$status" == 1 && -z "$output" ]]
    selected=$(readlink "$root/current")
    [[ "$selected" != "$initial" && "$(stat -c %a "$receipt")" == 600 ]]
    jq -e '.state == "prepared" and (.review | has("password") | not)' "$receipt"
    [[ "$(cat "$tree/encoder-input")" == "$(cat "$tree/input")"$'\n'"$(cat "$tree/input")" ]]
    ! grep -Fqf "$tree/input" "$receipt"
    ! grep -Fq 'SHA512-CRYPT' "$receipt"
    cmp -s "$initial/accounts" <(printf 'a@example.test\told\tenabled\nb@example.test\tother\tenabled\n')
    grep -Fxq 'a@example.test:{SHA512-CRYPT}$6$fixture' "$selected/passwd"
    grep -Fxq 'b@example.test:other' "$selected/passwd"
    rm "$tree/pause" "$tree/encoder-input"
    run rotate
    [[ "$status" == 0 && ! -e "$tree/encoder-input" ]]
    jq -e '.state == "applied" and .mailbox == "box" and (has("password") | not)' <<<"$output"
    jq -e '.state == "applied"' "$receipt"
    run rotate
    [[ "$status" == 0 && "$(readlink "$root/current")" == "$selected" ]]
    withdrawn=yes run rotate
    [[ "$status" == 3 ]]
    # A subsequent core publish selected another generation.
    mkdir "$root/generations/.mail-v1.new"
    lemper_mail_select "$root" "$root/generations/.mail-v1.new"
    run rotate
    [[ "$status" == 4 && ! -e "$tree/encoder-input" ]]
}

@test "live mailbox grants must match the recorded hosting owner" {
    lemper_load_module services/panel/mail-authority
    touch "$root/managed"
    printf 'a@example.test\t11111111111111111111111111111111\nb@example.test\t22222222222222222222222222222222\n' \
        >"$initial/mailbox-ids"
    chmod 0600 "$initial/mailbox-ids"
    printf 'alias@other.test\ta@example.test\n' >"$initial/aliases"
    jq -nc --argjson uid "$(id -u daemon)" '
        {identities:[{subject:"tenant",login:"daemon",$uid}],
         resources:[{kind:"mailbox",key:"a@example.test",owner:"tenant",incarnation:"11111111111111111111111111111111"}]}
    ' >"$tree/bound"
    run lemper_panel_mail_observation "$tree" "$tree/bound"
    [[ "$status" == 0 ]]
    jq -e '.resources[0].key == "a@example.test" and .aliases[0].address == "alias@other.test"' <<<"$output"
    jq '.identities[0].uid += 1' "$tree/bound" >"$tree/stale"
    run lemper_panel_mail_observation "$tree" "$tree/stale"
    [[ "$status" == 0 ]]
    jq -e '.resources == [] and .aliases == []' <<<"$output"
}

@test "mail adapter rejects malformed requests, unsafe generations and contended or stale operations" {
    run lemper_panel_mail_request catalog <<< '{"subject":"first","subject":"tenant"}'
    [[ "$status" == 3 ]]
    run lemper_panel_mail_request rotate < <(jq '.password += "\r\n"' "$tree/request")
    [[ "$status" == 3 ]]
    run lemper_panel_mail_request rotate < <(jq '.password += "\u0000"' "$tree/request")
    [[ "$status" == 3 ]]
    run lemper_panel_mail_request rotate < <(jq '.password = "short"' "$tree/request")
    [[ "$status" == 3 ]]
    run lemper_panel_mail_request rotate < <(jq '.password = ("é" * 256)' "$tree/request")
    [[ "$status" == 3 ]]
    DRYRUN=true run rotate
    [[ "$status" == 3 ]]
    LEMPER_PANEL_MAIL_INSTALLATION=unknown run rotate
    [[ "$status" == 3 ]]
    exec {held}>>"$lock"
    flock "$held"
    run rotate
    [[ "$status" == 5 ]]
    exec {held}>&-
    ln -s "$tree/input" "$initial/extra"
    run rotate
    [[ "$status" == 1 && "$(readlink "$root/current")" == "$initial" ]]
}
