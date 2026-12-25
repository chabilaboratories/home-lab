#!/bin/bash
# Sourced by the setup scripts from the directory containing compose.yaml.
compose() { sudo docker compose "$@"; }

# Publish only complete results, on the same filesystem and as the caller.
write_stamp() (
    local path=$1 new
    shift
    new=$(mktemp "$path.XXXXXX") || exit 1
    trap 'rm -f "$new"' EXIT
    "$@" > "$new" && mv -fT "$new" "$path"
)

# Both Compose and the shell read .env. Fill in missing settings without
# replacing keys that the apps already use.
update_env() {
    python3 - "$@" << 'PY'
import os
from pathlib import Path
import secrets
import sys
import tempfile

path = Path(".env")
lines = path.read_text().splitlines() if path.exists() else []
changes = dict(arg.split("=", 1) for arg in sys.argv[1:])
if "PRIVATE_NETWORK" in changes:
    present = {line.partition("=")[0] for line in lines}
    defaults = dict(PUID=os.getuid(), PGID=os.getgid(), TZ="Etc/UTC", VPN_COUNTRY='"United States"',
                    RADARR_KEY=None, SONARR_KEY=None, PROWLARR_KEY=None)
    for name, value in defaults.items():
        if name not in present:
            changes.setdefault(name, secrets.token_hex(16) if value is None else value)

out = [line for line in lines if line.partition("=")[0] not in changes]
out.extend(f"{name}={value}" for name, value in changes.items())
with tempfile.TemporaryDirectory(dir=".") as directory:
    new = Path(directory) / ".env"
    new.write_text("\n".join(out) + "\n")
    new.chmod(0o600)
    os.replace(new, path)
PY
}

# A mounted secret keeps the key out of Docker's environment listing.
# A failed write must leave the previous key usable.
wireguard_key=secrets/wireguard_private_key
save_key() (
    install -d -m 0700 secrets
    new=$(mktemp secrets/new.XXXXXX)
    trap 'rm -f "$new"' EXIT
    printf '%s' "$1" > "$new"
    mv "$new" "$wireguard_key"
)

resume=config/qbittorrent/.setup-resume

# Compose creates the replacement before stopping and removing the old one.
read_downloads() {
    local ids id state running=false created=false
    ids=$(compose ps -aq qbittorrent) || return 1
    instances=()
    while IFS= read -r id; do
        [[ -n $id ]] || continue
        state=$(sudo docker inspect -f '{{.State.Status}} {{.State.StartedAt}}' "$id") || return 1
        case ${state%% *} in
            running|restarting) running=true ;;
            exited) ;;
            created) created=true; continue ;;
            *) echo 'Cannot tell whether downloads are paused.' >&2; return 1 ;;
        esac
        instances+=("$id ${state#* }")
    done <<< "$ids"
    if $running; then downloads=running
    elif $created; then downloads=created
    elif (( ${#instances[@]} )); then downloads=exited
    else downloads=missing
    fi
}

# A stop is ours only until the next start, even if the dashboard starts
# and stops the very same container between runs of the script.
prepare_downloads() {
    local started
    read_downloads
    paused=true
    if [[ $downloads == running || $downloads == missing ]]; then
        paused=false
        write_stamp "$resume" printf '%s\n' "$1" "${instances[@]}"
    elif [[ -f $resume ]]; then
        # A lone exited client was stopped by setup only for a config
        # change. An interrupted replacement also has a created client.
        if [[ $downloads == created ]] || grep -Fxq stop "$resume"; then
            paused=false
            for started in "${instances[@]}"; do
                grep -Fxq "$started" "$resume" || paused=true
            done
        fi
        if $paused; then rm -f "$resume"; fi
    fi
}

start_apps() {
    local apps=(seerr radarr sonarr prowlarr bazarr) recreate=() vpn
    vpn=$(compose ps -q vpn)
    [[ -n $vpn ]] || { echo 'The VPN container is not running.' >&2; return 1; }
    # All six share the VPN's network namespace, including a stopped client.
    if [[ $vpn != "$old_vpn" ]]; then recreate=(--force-recreate); fi
    prepare_downloads replace
    if $paused; then
        # Reattach to the current VPN without starting a single download.
        compose up --no-start "${recreate[@]}" qbittorrent
    else
        apps+=(qbittorrent)
    fi
    compose up -d "${recreate[@]}" "${apps[@]}"
    if ! $paused; then rm -f "$resume"; fi
}
