#!/usr/bin/env bash

# +-------------------------------------------------------------------------+
# | LEMPer CLI - Panel Account Management                                   |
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

# Version control.
CMD_PARENT="${PROG_NAME}"
CMD_NAME="panel"
export CMD_PARENT CMD_NAME

# Make sure only root can access and not direct access.
if [[ "$(type -t requires_root)" != "function" ]]; then
    echo "Direct access to this script is not permitted."
    exit 1
fi

if ! declare -F lemper_load_module >/dev/null; then
    # The dispatcher supplies core functions when the plugin is installed.
    # shellcheck source=/dev/null
    . "$(dirname "${BASH_SOURCE[0]}")/core/loader.sh" || return 1
fi

lemper_load_module runtime/panel/commands || return 1
function init_lemper_panel() { lemper_panel_command "$@"; }
init_lemper_panel "$@"
