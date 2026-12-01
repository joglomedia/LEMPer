#!/usr/bin/env bats

setup() {
    local root="$BATS_TEST_DIRNAME/../.."
    # shellcheck source=lib/core/validation.sh
    source "$root/lib/core/validation.sh"
    # shellcheck source=lib/services/panel/lifecycle.sh
    source "$root/lib/services/panel/lifecycle.sh"
    stage="$BATS_TEST_TMPDIR/stage"
    bundle="$BATS_TEST_TMPDIR/bundle"
    public_key="$BATS_TEST_TMPDIR/public.pem"
    private_key="$BATS_TEST_TMPDIR/private.pem"
    mkdir -m 0700 "$stage" "$bundle"
    native="$bundle/lemper-panel-v0.14.0-linux-amd64"
    other="$bundle/lemper-panel-v0.14.0-linux-arm64"
    candidate="$stage/lemper-panel"
    # shellcheck disable=SC2317,SC2329 # The sourced release verifier invokes this stub.
    function lemper_panel_root_file() { [[ -f "$1" && ! -L "$1" ]]; }
    # shellcheck disable=SC2317,SC2329 # The sourced release verifier invokes this stub.
    function lemper_panel_version() {
        printf 'executed\n' >> "$BATS_TEST_TMPDIR/version-executed"
        printf '%s\n' "${reported_version:-lemper-panel 0.14.0 inventory-v1}"
    }
}

function info() { printf '%s\n' "$*"; }
function error() { printf '%s\n' "$*" >&2; }

function release_fixture() {
    # Build only the ELF header. The version check is stubbed to prove execution order.
    printf '\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00' > "$native"
    printf '\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\xb7\x00' > "$other"
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$private_key" 2>/dev/null
    openssl rsa -in "$private_key" -pubout -out "$public_key" 2>/dev/null
    sign_fixture
}

function sign_fixture() {
    (
        cd "$bundle" || return 1
        sha256sum -- lemper-panel-v0.14.0-linux-amd64 lemper-panel-v0.14.0-linux-arm64 > SHA256SUMS
        openssl dgst -sha256 -sign "$private_key" -out SHA256SUMS.sig SHA256SUMS
    )
}

# shellcheck disable=SC2317,SC2329 # Lifecycle functions route fixture operations through this stub.
function lemper_exec() { "$@"; }
function uname() { printf 'x86_64\n'; }

@test "panel dry-run neither executes a command nor requires a release bundle" {
    function lemper_exec() { touch "$BATS_TEST_TMPDIR/mutation"; return 1; }
    export DRYRUN=true PANEL_TENANT_HOST=tenant.panel.example PANEL_ADMIN_HOST=admin.panel.example
    run lemper_panel_install_entry
    [ "$status" -eq 0 ]
    run lemper_panel_remove_entry
    [ "$status" -eq 0 ]
    [ ! -e "$BATS_TEST_TMPDIR/mutation" ]

    export PANEL_ADMIN_HOST=TENANT.panel.example
    run lemper_panel_install_entry
    [ "$status" -ne 0 ]
    [ ! -e "$BATS_TEST_TMPDIR/mutation" ]
}

@test "panel checks the signature and payload digest before running the candidate" {
    release_fixture
    printf 'tampered' >> "$native"

    run lemper_panel_verify_release "$candidate" "$bundle" "$public_key"
    [ "$status" -ne 0 ]
    [ ! -e "$BATS_TEST_TMPDIR/version-executed" ]

    sign_fixture
    printf 'tampered' >> "$bundle/SHA256SUMS.sig"
    run lemper_panel_verify_release "$candidate" "$bundle" "$public_key"
    [ "$status" -ne 0 ]
    [ ! -e "$BATS_TEST_TMPDIR/version-executed" ]

    sign_fixture
    run lemper_panel_verify_release "$candidate" "$bundle" "$public_key"
    [ "$status" -eq 0 ]
    [ -e "$BATS_TEST_TMPDIR/version-executed" ]
}

@test "panel rejects the wrong signed architecture and inventory contract" {
    release_fixture
    cp -- "$other" "$native"
    sign_fixture
    run lemper_panel_verify_release "$candidate" "$bundle" "$public_key"
    [ "$status" -ne 0 ]
    [ ! -e "$BATS_TEST_TMPDIR/version-executed" ]

    release_fixture
    reported_version='lemper-panel 0.14.0 inventory-v2'
    run lemper_panel_verify_release "$candidate" "$bundle" "$public_key"
    [ "$status" -ne 0 ]
    [ -e "$BATS_TEST_TMPDIR/version-executed" ]
}
