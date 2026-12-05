#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer Panel Inventory Contract                                         |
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

# Project one actor's inventory from independently collected, trusted inputs.
# Both operations are read-only. Collection and atomic publication are separate.
function lemper_panel_inventory() {
    [[ $# == 3 ]] || return 1
    lemper_panel_project inventory "$1" "$2" "$3"
}

# Report exact verified root matches in a sanitized legacy directory map.
function lemper_panel_review_legacy() {
    [[ $# == 3 ]] || return 1
    lemper_panel_project legacy "$1" "$2" "$3"
}

function lemper_panel_project() {
    local mode="$1" enrollment="$2" observed="$3" selection="$4" directory
    directory=$(dirname -- "${BASH_SOURCE[0]}") || return 1
    local options=(--arg mode "$mode" --slurpfile enrollments "$enrollment" --slurpfile observations "$observed")
    case "$mode" in
        inventory) options+=(--arg subject "$selection" --argjson mappings '[]') ;;
        legacy) options+=(--arg subject '' --slurpfile mappings "$selection") ;;
        *) return 1 ;;
    esac
    jq -ne "${options[@]}" -f "$directory/inventory-v1.jq"
}
