#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")"

usage() {
    echo 'Usage: ./install.sh [--enable NAME [--pause-after SECONDS] [--stop-after SECONDS]]'
}

vm=''
if (($#)); then
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --enable)
            [[ ${2-} =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,47}$ ]] || { usage >&2; exit 2; }
            vm=$2; shift 2 ;;
        *) usage >&2; exit 2 ;;
    esac
fi

prefix=${PREFIX:-"$HOME/.local"}
skill=${TMM_SKILLS_DIR:-"$HOME/.agents/skills"}/terminal-mac-manager
manager="$prefix/share/terminal-mac-manager/manager"
binary="$prefix/bin/tmm"
if [[ -e $binary && ! -f $manager/AGENTS.md ]]; then
    echo "Refusing to replace an unrelated executable: $binary" >&2
    exit 1
fi

swift build -c release --product tmm
mkdir -p "$prefix/bin" "$manager" "$skill"
install -Sm 755 .build/release/tmm "$binary"
install -Sm 644 manager/AGENTS.md "$manager/AGENTS.md"
install -Sm 644 skills/terminal-mac-manager/SKILL.md "$skill/SKILL.md"
printf 'Installed %s\nSkill: %s\nManager workspace: %s\n' "$binary" "$skill" "$manager"

if [[ -n $vm ]]; then
    domain="gui/$(id -u)"
    label="dev.deltaiota.terminal-mac-manager.$vm"
    agents="$HOME/Library/LaunchAgents"
    plist="$agents/$label.plist"
    mkdir -p "$agents"
    tmp=$(mktemp "$agents/.tmm.XXXXXX")
    trap 'rm -f "$tmp"' EXIT
    "$binary" --vm "$vm" launch-agent "$@" > "$tmp"
    plutil -lint "$tmp" >/dev/null
    if [[ -e $plist ]] && ! cmp -s "$tmp" "$plist"; then
        echo "A different configuration exists at $plist. Unload it and move it aside before replacing it." >&2
        exit 1
    fi
    if [[ ! -e $plist ]]; then mv "$tmp" "$plist"; fi
    if ! launchctl print "$domain/$label" >/dev/null 2>&1; then
        launchctl bootstrap "$domain" "$plist"
    fi
    printf 'Enabled on-demand power management for %s.\n' "$vm"
fi
printf 'To configure your MCP client, run: %q --vm %q mcp --config\n' "$binary" "${vm:-default}"
