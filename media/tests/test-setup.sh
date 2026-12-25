#!/bin/bash
# Run with Bash, Python 3, PyYAML and jq. No Docker or network is used.
set -Eeuo pipefail
trap 'echo "test-setup.sh: failed on line $LINENO" >&2' ERR
cd "$(dirname "$0")"
grep -Fq 'scp -r -i "$env:USERPROFILE\.ssh\homelab_plex" .\media plexadmin@' ../README.md
grep -Fq 'ssh -i "$env:USERPROFILE\.ssh\homelab_plex" plexadmin@' ../README.md
grep -Fq './set-vpn.sh "United Kingdom"' ../README.md
grep -Fq './connect-seerr.sh Ultra-HD' ../README.md
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp ../*.sh ../compose.yaml stand-ins.sh "$work/"
cd "$work"
chmod -x ./*.sh
sed -i -e 's|/usr/share/zoneinfo|zones|g' \
    -e 's|/var/lib/plexmediaserver/Library/Application Support/Plex Media Server|plex|g' setup.sh add-libraries.sh
mkdir -p zones/Europe plex config/{seerr,bazarr/config,qbittorrent/qBittorrent}
printf TZif > zones/Europe/Berlin
printf TZif > zones/Europe/Paris
echo '<Preferences FSEventLibraryUpdatesEnabled="1" PlexOnlineToken="FakePlexToken"/>' > plex/Preferences.xml
echo '{"main":{"apiKey":"FakeSeerrKey"}}' > config/seerr/settings.json
echo '{"auth":{"apikey":"FakeBazarrKey"},"general":{},"radarr":{},"sonarr":{}}' > config/bazarr/config/config.yaml
echo false > initialized
echo false > enabled1
echo false > enabled2
echo 1 > rejects
echo 0 > generation
touch libraries
python3 -c 'import json
print(json.dumps({"nordvpn":{"servers":[
    dict(country=c, vpn=v, categories=[cat], ips=["192.0.2."+str(n) for n in range(1,105)])
    for c,v,cat in [("United States","wireguard","P2P"),("Germany","wireguard","P2P"),
                    ("United Kingdom","wireguard","P2P"),("Côte d\x27Ivoire","wireguard","P2P"),
                    ("Test \"Islands\"","wireguard","P2P"),
                    ("Wrong","openvpn","P2P"),("Other","wireguard","Other")]]}}))' > servers

export conf=config/qbittorrent/qBittorrent/qBittorrent.conf
export BASH_ENV=$PWD/stand-ins.sh
reject() {
    if "$@" > failure 2>&1; then
        echo "Unexpected success: $1" >&2
        exit 1
    else
        result=$?
    fi
    if grep -Eq 'Fake(Password|Hash|PlexToken|NordToken|BazarrKey|SeerrKey)' failure; then
        echo 'A secret was printed.' >&2; exit 1
    fi
}

touch config/.setup-done
reject bash setup.sh ../zones/Europe/Paris
[[ ! -e .env && ! -e config/.setup-done ]]
reject bash setup.sh Europe/Nowhere
[[ ! -e .env ]]
no_docker=1 stop_at=create reject bash setup.sh Europe/Berlin
grep -q 'install .*jq python3-yaml curl ipset docker.io docker-compose-v2' commands
[[ $(<state) == created && -f config/qbittorrent/.setup-resume ]]
stop_at=stop reject bash setup.sh Europe/Berlin
if [[ ! -f state ]]; then cat failure >&2; exit 1; fi
[[ $(<state) == exited && -f config/qbittorrent/.setup-resume ]]
grep _KEY .env > keys
cp secrets/wireguard_private_key placeholder
stop_at=restart reject bash setup.sh Europe/Berlin
[[ $(<state) == exited && -f config/qbittorrent/.setup-resume ]]
grep -Fq 'Session\Interface=tun0' "$conf"
bash setup.sh Europe/Berlin > output
cat output
[[ $(tail -1 output) == Done. ]]
if grep -q 'Next,' output; then exit 1; fi
cmp config/.setup-done <(sha256sum *.sh compose.yaml)
[[ $(<state) == running && ! -e config/qbittorrent/.setup-resume ]]
for script in ./*.sh; do [[ -x $script ]]; done
grep -q '^chmod +x .*check-vpn.sh.*status.sh' commands
grep -Fq 'Session\Interface=tun0' "$conf"
grep -Fxq 'Other=keep:100%' "$conf"
[[ $(wc -c < placeholder) == 44 && $(base64 -d < placeholder | wc -c) == 32 ]]
reject ./check-logins.sh
[[ $result == 1 && $(grep -c 'has no login' failure) == 4 ]]
grep -q '^pass  qBittorrent' failure
for expected in starting unhealthy; do
    health=$expected ./status.sh | grep -q "\"vpn\":\"$expected\""
done
health=missing ./status.sh | grep -q '"vpn":"unknown"'
echo 'pass  setup alone leaves the logins and VPN unfinished'

bash setup.sh
cmp config/.setup-done <(sha256sum *.sh compose.yaml)
grep -q '^PUT 7878 /api/v3/downloadclient/1$' calls
echo exited > state
: > starts
sed -i 's/Interface=tun0/Interface=wrong/' "$conf"
bash setup.sh Europe/Paris
bash setup.sh
grep -Fxq 'Session\Interface=tun0' "$conf"
[[ $(grep -cx 'compose stop bazarr' commands) == 1 ]]
grep -qx TZ=Europe/Paris .env
cmp keys <(grep _KEY .env)
cmp placeholder secrets/wireguard_private_key
[[ ! -s starts && $(<state) == created ]]
./status.sh | grep -q '"paused":true'
cp client7878 good
sed -i 's/8080/8081/' client7878
reject bash setup.sh
[[ ! -e config/.setup-done ]]
grep -q 'resume downloads' failure
grep -q 8081 client7878
mv good client7878
[[ ! -s starts ]]
# Simulate failure in the last step of replacing .env.
cp .env before
sed 's/^    os.replace(new, path)/    sys.exit(1)/' stack.sh > interrupted.sh
reject bash -c 'source interrupted.sh; update_env TZ=Etc/UTC'
cmp before .env
# A producer which writes part of a result and fails must never publish it.
for marker in .setup-done .vpn-tested; do
    reject bash -c 'source stack.sh; partial() { echo partial; return 1; }; write_stamp "$1" partial' _ "config/$marker"
    [[ ! -e config/$marker ]]
done
echo 'pass  setup, interrupted stop, time zones, keys and pause'

cp .env before
for country in Wrong Other 'Bad"country' Unknown '' '"Germany"'; do reject ./set-vpn.sh "$country"; done
cmp .env before
cmp placeholder secrets/wireguard_private_key
reject ./set-vpn.sh United Kingdom
grep -Fq '"United Kingdom"' failure
stop_at=servers reject ./set-vpn.sh Germany
grep -q 'Could not read the NordVPN server list' failure
reject ./set-vpn.sh < /dev/null
reject ./set-vpn.sh <<< $'\nBadToken'
grep -q 'did not accept the token' failure
cmp placeholder secrets/wireguard_private_key
[[ -e config/.vpn-placeholder ]]
# A placeholder is no key to keep, not even when only the country was given.
reject ./set-vpn.sh Germany < /dev/null
health=starting ./set-vpn.sh <<< $'\nFakeNordToken'
[[ ! -e config/.vpn-placeholder ]]
./status.sh | grep -q '"vpn":"healthy"'
grep -qx 'compose up --no-start --force-recreate qbittorrent' commands
grep -qx 'VPN_COUNTRY="United States"' .env
cp secrets/wireguard_private_key saved
if cmp -s placeholder saved; then exit 1; fi
sha256sum *.sh compose.yaml > config/.setup-done
cp config/.setup-done record
stop_at=vpn reject ./set-vpn.sh Germany < /dev/null
[[ ! -e config/.setup-done ]]
grep -qx 'VPN_COUNTRY="Germany"' .env
[[ -f vpn-stopped ]]
# The new container needs a moment for its list, and its health check is not done.
echo 2 > no-list-yet
health=starting ./set-vpn.sh Germany < /dev/null
[[ ! -f vpn-stopped ]]
cmp record config/.setup-done
cmp saved secrets/wireguard_private_key
grep -qx 'VPN_COUNTRY="Germany"' .env
cmp keys <(grep _KEY .env)
[[ ! -s starts ]]
./set-vpn.sh "United Kingdom" < /dev/null
grep -Fxq 'VPN_COUNTRY="United Kingdom"' .env
touch vpn-stopped
./set-vpn.sh <<< $'Wrong\nOther\ngermany\r\nFakeNordToken\r' > output 2>&1
[[ $(<output) == *'Enter for United Kingdom'*'Country not found'*'VPN country'*'NordVPN access token'* ]]
grep -Fxq 'VPN_COUNTRY="Germany"' .env
./set-vpn.sh <<< $'\nFakeNordToken' >> output 2>&1
grep -q 'Enter for Germany' output
grep -Fxq 'VPN_COUNTRY="Germany"' .env
./set-vpn.sh <<< $'CÔTE D\x27IVOIRE\nFakeNordToken' >> output 2>&1
source .env
[[ $VPN_COUNTRY == "Côte d'Ivoire" ]]
./set-vpn.sh 'test "islands"' < /dev/null >> output
source .env
[[ $VPN_COUNTRY == 'Test "Islands"' ]]
if grep -q FakeNordToken output commands .env; then exit 1; fi
[[ ! -s starts && ! -e config/.vpn-tested ]]
touch config/.vpn-tested
check_removed=1 ./check-vpn.sh --drop
[[ ! -e stale-test ]]
cmp config/.vpn-tested <(sha256sum compose.yaml firewall.sh check-vpn.sh)
for stop_at in leak cleanup; do
    touch config/.vpn-tested
    export stop_at
    reject ./check-vpn.sh --drop
    [[ ! -e config/.vpn-tested ]]
    grep -q '^FAIL ' failure
done
unset stop_at
echo 'pass  VPN country, token, existing key and pause'

: > calls
for stopped in exited created; do
    echo "$stopped" > state
    reject ./set-logins.sh < /dev/null
    [[ $(<failure) == 'set-logins.sh: Press Resume in the dashboard first.' ]]
    [[ $(<state) == "$stopped" && ! -s calls && ! -s starts ]]
done
if grep -q '^run --rm -d ' commands; then exit 1; fi
echo running > state
for name in Abc 123 ab a:b true false null undefined; do reject ./set-logins.sh <<< "$name"; done
reject ./set-logins.sh <<< $'test-user\nshort\nshort'
reject ./set-logins.sh <<< $'test-user\nFakePassword1\nFakePassword2'
[[ ! -s calls ]]
answers=$'test-user\nFakePassword+ %&"\\\nFakePassword+ %&"\\'
for port in 7878 8989 9696 6767 8080; do
    rm -f login*
    : > calls
    stop_at=$port reject ./set-logins.sh <<< "$answers"
    grep -Eq "^(PUT|POST) $port " calls
    [[ $(head -1 calls) == 'POST 8080 /api/v2/app/setPreferences' ]]
    reject ./check-logins.sh
    [[ $result == 1 ]]
done
stop_at=stale reject ./set-logins.sh <<< "$answers"
grep -q 'did not save' failure
for port in 7878 8989 9696 6767 8080; do
    : > calls
    wrong=$port reject ./set-logins.sh <<< "$answers"
    [[ $(grep -Ec "^POST $port /.*(login|action=login)" calls) == 1 ]]
done
retry=$'ab\nAbc\na:b\ntrue\ntest-user\nshort\n            \nFakePassword1\nFakePassword2'
./set-logins.sh <<< "$retry"$'\nFakePassword2\nFakePassword2' > output 2>&1
cat output
[[ $(<output) == *'replaces'*'three characters'*'12 characters'*'New user name:'*'three characters'*'Bazarr treats'* ]]
[[ $(<output) == *'Start the name'*'Only a-z'* ]]
[[ $(<output) == *'New password:'*'12 characters'*'all spaces'*'do not match'* ]]
[[ $(grep -c '^pass ' output) == 5 && ! -s starts && $(<state) == running ]]
./set-logins.sh <<< "$answers" > signed-in
[[ $(grep -c '^pass ' signed-in) == 5 && ! -s starts && $(<state) == running ]]
cat signed-in >> output
echo exited > state
./check-logins.sh | grep -q '^skip  qBittorrent is paused'
echo running > state
for port in 7878 8989 9696 6767 8080; do
    offline=$port reject ./check-logins.sh
    [[ $result == 2 ]]
done
stop_at=network reject ./check-logins.sh
[[ $result == 2 ]]
mv .env saved-env
reject ./check-logins.sh
[[ $result == 2 ]]
mv saved-env .env
qb_status=200 reject ./check-logins.sh
[[ $result == 1 && $(grep -c '^FAIL ' failure) == 1 ]]
grep -q 'qBittorrent has no login' failure
rm login6767
for port in 7878 8080; do
    offline=$port reject ./check-logins.sh
    [[ $result == 1 ]]
done
reject ./check-logins.sh
[[ $result == 1 && $(grep -c '^FAIL ' failure) == 1 ]]
grep -q 'Bazarr has no login' failure
login_code=200 ./set-logins.sh <<< $'test-user\r\nFakePassword2\r\nFakePassword2\r' >> output
./check-logins.sh
if grep -Eq 'Fake(Password|Hash|PlexToken|NordToken|BazarrKey|SeerrKey)' output commands; then exit 1; fi
echo 'pass  logins, refusals, retries, one attempt and no secrets in output or arguments'

resume=config/qbittorrent/.setup-resume
touch extra
./status.sh | grep -q '"paused":false'
offline=8080 reject ./check-logins.sh
[[ $result == 2 ]]
rm extra
stop_at=replace reject ./set-vpn.sh Germany < /dev/null
[[ -f extra && -f $resume && $(<state) == exited ]]
./status.sh | grep -q '"paused":true'
./set-vpn.sh Germany < /dev/null
[[ ! -f extra && ! -f $resume && $(<state) == running ]]
stop_at=create reject ./set-vpn.sh Germany < /dev/null
[[ -f $resume && $(<state) == created ]]
./set-vpn.sh Germany < /dev/null
[[ ! -f $resume && $(<state) == running ]]
stop_at=replace reject bash setup.sh Europe/Berlin
[[ -f extra && -f $resume && $(<state) == exited ]]
bash setup.sh
[[ ! -f extra && ! -f $resume && $(<state) == running ]]
# Resume and Pause use the same container ID. Only StartedAt changes.
sed -i 's/Interface=tun0/Interface=wrong/' "$conf"
stop_at=before_stop reject bash setup.sh
[[ ! -f $resume && $(<state) == running ]]
stop_at=stop reject bash setup.sh
[[ -f $resume && $(<state) == exited ]]
bash -c 'docker compose start qbittorrent; docker compose stop qbittorrent'
: > starts
bash setup.sh
[[ ! -f $resume && ! -s starts && $(<state) == created ]]
echo 'pass  both scripts recover duplicate containers and honour a later dashboard pause'

check_libraries() {
    local code=0
    : > calls
    cp libraries before
    ./add-libraries.sh --check > output 2>&1 || code=$?
    [[ $code == "$1" && $(wc -l < output) == 1 && -s output ]]
    if grep -qv '^GET ' calls || grep -q FakePlexToken output; then exit 1; fi
    cmp before libraries
}
claimed=0 check_libraries 1
claimed=0 reject ./add-libraries.sh
grep -q 'not been claimed' failure
check_libraries 1
reject ./add-libraries.sh --typo
[[ ! -s libraries ]]
stop_at=ignore reject ./add-libraries.sh
grep -q 'did not add' failure
stop_at=movies reject ./add-libraries.sh
[[ $(wc -l < libraries) == 1 ]]
check_libraries 1
./add-libraries.sh
check_libraries 0
./add-libraries.sh
[[ $(wc -l < libraries) == 2 ]]
sed -i 's|/movies/|/movies-old/|' libraries
check_libraries 1
echo '<Directory><Location path="/srv/media/movies&#10;other"/></Directory>' >> libraries
check_libraries 1
echo '<Directory title="Both"><Location path="/srv/media/tv"/><Location path="/srv/media/movies"/></Directory>' > libraries
check_libraries 0
echo '<broken>' >> libraries
check_libraries 1
grep -q 'Cannot read' output
echo 'pass  claim, interruption, renamed libraries and multiple folders'

check_seerr() { local code=0; ./connect-seerr.sh --check > output 2>&1 || code=$?; [[ $code == "$1" ]]; }
check_seerr 1
stop_at=library reject ./connect-seerr.sh
check_seerr 1
[[ $(<enabled1) == true && $(<enabled2) == false ]]
./connect-seerr.sh
check_seerr 0
mv profile-sonarr away
check_seerr 1
grep -q sonarr output
mv away profile-sonarr
stop_at=seerr check_seerr 2
grep -q HD-1080p profile-radarr
grep -q HD-1080p profile-sonarr
[[ $(<enabled2) == true && $(<initialized) == true ]]
echo false > enabled1
echo false > enabled2
./connect-seerr.sh
[[ $(<enabled1) == false && $(<enabled2) == false ]]
./connect-seerr.sh Ultra-HD
grep -q Ultra-HD profile-radarr
grep -q Ultra-HD profile-sonarr
check_seerr 0
# Without a name, the profile and the folder that Seerr has stay.
sed -i 's|/data/movies|/data/films|' profile-radarr
./connect-seerr.sh
grep -q Ultra-HD profile-radarr
grep -q /data/films profile-radarr
echo 'pass  Seerr recovery and later choices'
