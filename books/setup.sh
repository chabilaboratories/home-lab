#!/bin/bash
# Installs the books library on the Plex VM. It is safe to run again.
#
#   bash setup.sh NAME
#
# NAME is your Tailscale sign-in name. The app signs in whoever Tailscale says has it,
# without asking for a password. The first run sets the app up. Later runs only update it,
# and leave what you changed in the app alone.
set -Eeuo pipefail
trap 'echo "setup.sh: failed on line $LINENO" >&2' ERR
cd "$(dirname "$0")"

fail() { echo "setup.sh: $1" >&2; exit 1; }
compose() { sudo docker compose "$@" < /dev/null; }
# Writes a note in one step, so that a stop never leaves half of it.
record() {
    local new
    new=$(mktemp "config/$1.XXXXXX")
    printf '%s\n' "$2" > "$new"
    mv "$new" "config/$1"
}

owner=${1-}
[[ $owner =~ ^[^[:space:]\"\\]+$ ]] || fail 'Give your Tailscale sign-in name: bash setup.sh you@example.com'
mountpoint -q /srv/media || fail '/srv/media is not mounted'
sudo docker compose version > /dev/null 2>&1 || fail 'Set up the media apps first'

# Only the private link to the PC has a static route. With a second one, this could pick the
# home network and open the library to it.
device=$(ip -4 -j route show default proto static | jq -r 'if length == 1 then .[0].dev else empty end')
[[ -n $device ]] || fail 'the VM needs one static default route, to the private network. See plex/README.md'
address=$(ip -4 -j addr show dev "$device" | jq -er 'first(.[].addr_info[]?.local)')
zone=$(sed -n 's/^TZ=//p' ../media/.env 2> /dev/null || true)

mkdir -p config incoming
if [[ -e config/.owner && $(< config/.owner) != "$owner" ]]; then
    fail "this library belongs to $(< config/.owner). Sign in to Tailscale with that name. Or remove ~/books/config on the VM to start again as $owner. The books stay."
fi
rm -f config/.setup-done
sudo install -d -o "$(id -u)" -g "$(id -g)" /srv/media/books

# In place before the app is reachable, and again at every start of the VM. If it fails,
# Docker does not start.
sudo install -m 0755 firewall.sh /usr/local/sbin/books-firewall
sudo install -d /etc/systemd/system/docker.service.d
printf '%s\n' '[Service]' "ExecStartPre=/usr/local/sbin/books-firewall $device $address" |
    sudo tee /etc/systemd/system/docker.service.d/books.conf > /dev/null
sudo systemctl daemon-reload
sudo /usr/local/sbin/books-firewall "$device" "$address"

# Starts the app on an address of the VM.
start() {
    local new
    new=$(mktemp .env.XXXXXX)
    printf '%s\n' "PUID=$(id -u)" "PGID=$(id -g)" "TZ=${zone:-Etc/UTC}" "PRIVATE_ADDRESS=$1" > "$new"
    mv "$new" .env
    compose pull -q --policy missing
    # Compose does not notice that the rules of the gate have changed, so replace it always.
    # Docker may still be busy with a container that an interrupted run left.
    compose up -d --force-recreate gate || { sleep 10; compose up -d --force-recreate gate; }
}

echo 'Downloading and starting the app'
if [[ ! -e config/.owner ]]; then
    # A new installation has an account and a password that everyone knows. Until they are
    # gone, only the VM itself can reach the app.
    start 127.0.0.1
    echo 'Setting it up'
    python3 - http://127.0.0.1:8083 "$owner" << 'PY'
import http.cookiejar
import json
import secrets
import sys
import time
import urllib.error
import urllib.request

base, owner = sys.argv[1:]
HEADER = "Tailscale-User-Login"
GUTENBERG = "https://www.gutenberg.org/ebooks/search.opds/"
ROLES = ("admin", "download", "upload", "edit", "passwd", "edit_shelfs", "delete_books", "viewer", "browse_global")


class Refused(Exception):
    """The app answered, and the answer was no."""


class Session:
    def __init__(self, name=None):
        jar = urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar())
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), jar)
        self.headers = {HEADER: name} if name else {}

    def call(self, method, path, body=None):
        headers = dict(self.headers, Accept="application/json")
        data = None
        if method != "GET":
            headers["X-CSRFToken"] = self.call("GET", "/auth/csrf")["csrf_token"]
            headers["Referer"] = base
            headers["Content-Type"] = "application/json"
            data = json.dumps(body or {}).encode()
        request = urllib.request.Request(f"{base}/api/v1{path}", data, headers, method=method)
        try:
            with self.opener.open(request, timeout=60) as answer:
                return json.loads(answer.read() or "null")
        except urllib.error.HTTPError as error:
            message = f"{method} {path}: {error.code} {error.read(300).decode(errors='replace')}"
            if error.code in (401, 403):
                raise Refused(message) from None
            sys.exit(f"The app had a problem. Run this again. {message}")

    def is_admin(self):
        try:
            return bool(self.call("GET", "/admin/users"))
        except Refused:
            return False


def wait():
    for _ in range(90):
        try:
            with urllib.request.urlopen(f"{base}/api/v1/auth/config", timeout=5) as answer:
                return json.load(answer)
        except (OSError, ValueError):
            time.sleep(2)
    sys.exit("The app did not start. See: sudo docker compose logs books")


def first_login():
    """Signs in with the password that every new installation has, or returns nothing."""
    session = Session()
    try:
        session.call("POST", "/auth/login", {"username": "admin", "password": "admin123"})
    except Refused:
        return None
    return session


wait()
me = Session(owner)
default = first_login()
if not me.is_admin():
    if not default:
        sys.exit("The app does not accept its first password or your name. Its settings were changed by hand.")
    users = default.call("GET", "/admin/users")["items"]
    if not any(user["name"].lower() == owner.lower() for user in users):
        # Nobody needs this password. A person can choose another one in the app.
        default.call("POST", "/admin/users", {"name": owner, "password": secrets.token_urlsafe(24) + "aA1!",
                                              "roles": dict.fromkeys(ROLES, True)})
    default.call("POST", "/admin/security", {"reverse_proxy": {"enabled": True, "header_name": HEADER,
                                                               "auto_create_users": False}})
    if not me.is_admin():
        sys.exit("The app does not accept the sign-in from Tailscale.")
users = me.call("GET", "/admin/users")["items"]
# The account that every new installation has goes away, and its well-known password with it.
for user in users:
    if user["name"] == "admin" and owner.lower() != "admin":
        me.call("POST", f"/admin/users/{user['id']}/delete")
if first_login() or Session("admin").is_admin():
    sys.exit("The app still has its first account.")

me.call("PATCH", "/admin/acquisition", {"enabled": True})
source = None
for row in me.call("GET", "/admin/acquisition/connections")["connections"]:
    if row["label"] == "Project Gutenberg":
        source = row
if not source:
    source = me.call("POST", "/admin/acquisition/connections",
                     {"label": "Project Gutenberg", "adapter": "opds", "config": {"endpoint": GUTENBERG}})
if not source["enabled"]:
    me.call("PATCH", f"/admin/acquisition/connections/{source['id']}", {"enabled": True})
mine = next(user["id"] for user in users if user["name"].lower() == owner.lower())
me.call("PATCH", f"/admin/acquisition/users/{mine}", {"access": True, "auto_approve": True})
PY
    record .owner "$owner"
fi
start "$address"
for (( try = 0; ; try++ )); do
    if status=$(curl --noproxy '*' -s -m 5 -o /dev/null -w '%{http_code}' "http://$address:8083/api/v1/auth/config") &&
        [[ $status == 200 ]]; then break; fi
    (( try < 90 )) || fail 'the app did not start. See: cd ~/books && sudo docker compose logs'
    sleep 2
done
record .setup-done "$(sha256sum *.sh compose.yaml)"
echo 'Done.'
