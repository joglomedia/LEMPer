# shellcheck shell=bash

# Use real IDs for file ownership, with a private group per fixture login.
# The runner's service accounts can share these system groups.
panel_fixture_getent() {
    local group name gid
    case "$1:$#" in
        passwd:1) command getent passwd daemon bin nobody ;;
        group:2)
            group=$(command getent "$@") || return 1
            IFS=: read -r name _ gid _ <<< "$group"
            case "$name" in
                daemon | bin | nogroup) printf '%s:x:%s:\n' "$name" "$gid" ;;
                *) printf '%s\n' "$group" ;;
            esac
            ;;
        *) command getent "$@" ;;
    esac
}
