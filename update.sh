#!/usr/bin/env bash
# Updates this folder from GitHub, then the image versions of the configs from their templates. Run it by hand.
#
#   bash update.sh --help        # this help
#   bash update.sh               # git pull, then update the image versions of every config
#   bash update.sh --apply       # same, then apply them: 'proxy.sh up' if proxy.conf changed, a sync of each changed node
#   bash update.sh --no-pull     # only update the configs from the current templates
#
# Image versions = the *_IMAGE and *_TAG variables of the templates: node.conf.example for each <instance>.conf,
# proxy.conf.example for proxy.conf. A config gets the version of its template only if it is newer: never a
# downgrade, never another image, never over a digest (@sha256) pin. A changed config is first saved as <config>.bak.
# The templates and the scripts change together: the versions of the templates are the ones the scripts work with.
# Without --apply, the next daily sync applies the node changes (the versions are part of its inputs hash), but a
# changed proxy.conf waits for 'bash proxy.sh up'.
set -euo pipefail
umask 022
export PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

HERE="$(cd "$(dirname "$0")" && pwd)"
SELF="$HERE/$(basename "$0")"

log() { echo "$(date '+%F %T') [nb:update] $*"; }
die() { log "ERROR: $*" >&2; exit 1; }
usage() {  # the header comment above as help: exit 0 for --help (stdout), 1 for a wrong call (stderr)
    local code="${1:-1}"
    if [ "$code" = 0 ]; then help_text; else help_text >&2; fi
    exit "$code"
}
help_text() { awk 'NR > 1 && !/^#/ { exit } NR > 1' "$SELF" | sed -E 's/^# ?//'; }

PULL=1 APPLY=0
for opt in "$@"; do
    case "$opt" in
        -h|--help|help) usage 0 ;;
        --apply)        APPLY=1 ;;
        --no-pull)      PULL=0 ;;
        *) echo "unknown option '$opt' (see: bash $0 --help)" >&2; exit 1 ;;
    esac
done

value_of() {  # value_of VAR FILE: the value of VAR in a config (the last assignment wins, as when sourced)
    sed -nE "s/^[[:space:]]*${1}=[\"']?([^\"'[:space:]#]*).*/\1/p" "$2" | tail -n 1
}

newer() {  # newer A B: is version B newer than version A
    [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" = "$2" ]
}

CHANGED=0
update_conf() {  # update_conf CONFIG TEMPLATE: sets CHANGED=1 if the config changed
    local conf=$1 template=$2 name var new cur cur_image new_image saved=0
    name=$(basename "$conf")
    CHANGED=0
    while read -r var; do
        new=$(value_of "$var" "$template")
        cur=$(value_of "$var" "$conf")
        [ -n "$new" ] && [ "$cur" != "$new" ] || continue
        if [ -z "$cur" ]; then
            log "$name: $var is not set (the template has $new): set it by hand"; continue
        fi
        if ! [[ $cur =~ ^[A-Za-z0-9._/:-]+$ && $new =~ ^[A-Za-z0-9._/:-]+$ ]]; then
            log "$name: $var is $cur, the template has $new: a digest or unusual value, kept"; continue
        fi
        cur_image='' new_image=''
        [[ $cur == *:* ]] && cur_image=${cur%:*}
        [[ $new == *:* ]] && new_image=${new%:*}
        if [ "$cur_image" != "$new_image" ]; then
            log "$name: $var is $cur, the template has $new: another image, kept"; continue
        fi
        if ! newer "${cur##*:}" "${new##*:}"; then
            log "$name: $var $cur is newer than the template ($new), kept"; continue
        fi
        [ "$saved" = 1 ] || { cp -p "$conf" "$conf.bak"; saved=1; }
        sed -i -E "s|^([[:space:]]*${var}=[\"']?)${cur//./\\.}|\1${new}|" "$conf"
        [ "$(value_of "$var" "$conf")" = "$new" ] || die "$name: could not set $var to $new (saved as $name.bak)"
        log "$name: $var $cur -> $new"
        CHANGED=1
    done < <(sed -nE 's/^[[:space:]]*([A-Z0-9_]+_(IMAGE|TAG))=.*/\1/p' "$template" | sort -u)
}

main() {
    local lock before name conf rc
    for lock in "$HERE"/nodes/*/state/.lock; do  # no update under a running sync
        [ -e "$lock" ] || continue
        flock -n "$lock" true || die "a sync is running (${lock#"$HERE"/}): try again later"
    done

    if [ "$PULL" = 1 ]; then
        before=$(git -C "$HERE" rev-parse HEAD)
        git -C "$HERE" pull --ff-only \
            || die "git pull failed: if the branches diverged, check 'git log --oneline origin/main..main' (README, Update the scripts)"
        if [ "$(git -C "$HERE" rev-parse HEAD)" = "$before" ]; then
            log "scripts already up to date"
        else
            git -C "$HERE" log --oneline "$before..HEAD"
        fi
        # go on with the pulled version of this script
        if [ "$APPLY" = 1 ]; then exec bash "$SELF" --no-pull --apply; else exec bash "$SELF" --no-pull; fi
    fi

    local nodes=() proxy=0
    for conf in "$HERE"/*.conf; do
        [ -f "$conf" ] || continue
        name=$(basename "$conf" .conf)
        if [ "$name" = proxy ]; then
            update_conf "$conf" "$HERE/proxy.conf.example"
            [ "$CHANGED" = 0 ] || proxy=1
        elif [[ $name =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
            update_conf "$conf" "$HERE/node.conf.example"
            [ "$CHANGED" = 0 ] || nodes+=("$name")
        fi
    done

    if [ "$proxy" = 0 ] && [ ${#nodes[@]} -eq 0 ]; then
        log "image versions of the configs already up to date"
        return
    fi
    if [ "$APPLY" = 0 ]; then
        log "to apply the new versions now (otherwise the nodes get them at their next daily sync):"
        [ "$proxy" = 0 ] || echo "  bash $HERE/proxy.sh up"
        for name in "${nodes[@]}"; do echo "  bash $HERE/node.sh sync $name"; done
        return
    fi

    local failed=()
    if [ "$proxy" = 1 ]; then  # first: a public node needs the proxy
        bash "$HERE/proxy.sh" up || failed+=(proxy)
    fi
    for name in "${nodes[@]}"; do
        rc=0
        bash "$HERE/node.sh" sync "$name" || rc=$?
        [ "$rc" = 0 ] || failed+=("$name(exit $rc)")
    done
    [ ${#failed[@]} -eq 0 ] || die "applied, with failures: ${failed[*]} (see their logs)"
    log "new versions applied"
}

main; exit  # on one line: bash has read it before git pull can change this file
