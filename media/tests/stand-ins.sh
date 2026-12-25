#!/bin/bash
# Loaded by Bash in the temporary copy made by test-setup.sh.
chmod() { echo "chmod $*" >> commands; command chmod "$@"; }
mountpoint() { return 0; }
sleep() { :; }
ip() {
    [[ ${stop_at-} != network ]] || return 1
    echo '[{"dev":"test","dst":"192.0.2.0/24","addr_info":[{"local":"192.0.2.2"}]}]'
}
ps() { echo '42 1 S'; }
df() { echo '100G 80G'; }
ss() { :; }

sudo() {
    case $1 in
        docker|python3|test) "$@" ;;
        apt-get|DEBIAN_FRONTEND=*) echo "$*" >> commands ;;
        install|systemctl|/usr/local/sbin/media-firewall) ;;
        cmp) return 1 ;;
        readlink) echo vpn-network ;;
        iptables) echo "$(<rejects) 0 REJECT" ;;
        *) return 1 ;;
    esac
}

start_client() {
    echo running > state
    echo "$(( $(<generation) + 1 ))" > generation
    echo start >> starts
    [[ -f $conf ]] || printf '[WebUI]\nOther=keep:100%%\n' > "$conf"
}

docker() {
    echo "$*" >> commands
    case $* in
        'compose ps '*)
            if [[ ${*: -1} == vpn ]]; then
                [[ ! -f vpn-stopped ]] || return 0
                if [[ -f replaced ]]; then echo "vpn-$(<replaced)"; return; fi
            fi
            if [[ ${*: -1} == qbittorrent ]]; then
                [[ -f state ]] || return 0
                if [[ -f extra && $* != *'--status running'* ]]; then echo replacement; fi
                if [[ $* == *'--status running'* && $(<state) != running ]]; then return 0; fi
                if [[ $* == *'--status exited'* && $(<state) == running ]]; then return 0; fi
            fi
            echo "${*: -1}" ;;
        'inspect '*State.Status*)
            case ${*: -1} in
                qbittorrent) printf '%s' "$(<state)"
                    if [[ $* == *StartedAt* ]]; then printf ' start-%s' "$(<generation)"; fi ;;
                replacement) [[ -f extra ]] || return 1; echo 'created never' ;;
                *) return 1 ;;
            esac ;;
        'inspect '*State.Health*)
            if [[ ${health-} == missing ]]; then return 1; fi
            if [[ -f replaced ]]; then echo healthy; else echo "${health:-unhealthy}"; fi ;;
        'inspect '*State.Pid*) echo 42 ;;
        'compose config --images '*)
            if [[ ${check_removed-} && -f config/.vpn-tested ]]; then touch stale-test; fi
            echo image ;;
        'compose version') [[ ! ${no_docker-} ]] ;;
        'compose pull '*|'compose stop bazarr') ;;
        'compose up -d vpn') rm -f vpn-stopped ;;
        'compose up -d --force-recreate vpn')
            if [[ ${stop_at-} == vpn ]]; then touch vpn-stopped; return 1; fi
            echo "$RANDOM-$RANDOM" > replaced ;;
        'compose start qbittorrent') start_client ;;
        'compose up '*)
            if [[ " $* " == *' qbittorrent '* || $* == 'compose up -d' ]]; then
                if [[ ${stop_at-} == replace ]]; then
                    echo exited > state
                    touch extra
                    return 1
                fi
                if [[ -f extra ]]; then rm extra; fi
                if [[ ${stop_at-} == create || $* == *--no-start* ]]; then
                    echo created > state
                    [[ ${stop_at-} != create ]]
                    return
                fi
                if [[ ${stop_at-} == restart && $* == 'compose up -d qbittorrent' ]]; then return 1; fi
                start_client
                if [[ ${stop_at-} == started ]]; then return 1; fi
            fi ;;
        'compose stop qbittorrent')
            if [[ ${stop_at-} == before_stop ]]; then return 1; fi
            echo exited > state
            if [[ ${stop_at-} == stop ]]; then return 1; fi ;;
        # Docker reads on, even if the command does not.
        'compose exec -T vpn cat /gluetun/servers.json')
            [[ ! -f vpn-stopped && ${stop_at-} != servers ]] || return 1
            if [[ -s no-list-yet && $(<no-list-yet) -gt 0 ]]; then echo $(($(<no-list-yet) - 1)) > no-list-yet; return 1; fi
            cat > /dev/null; cat servers ;;
        'exec -i '*' curl '*)
            [[ $3 == qbittorrent && $(<state) == running ]] || return 1
            shift 3
            "$@" ;;
        'network inspect '*) echo false ;;
        'run --rm --network '*)
            if [[ $* == *51820* ]]; then echo "$(( $(<rejects) + 1 ))" > rejects; else echo tested; fi ;;
        'compose exec -T vpn timeout '*)
            case $* in
                *torrents/info*) echo '[]' ;;
                *wget*) echo 192.0.2.3 ;;
                *'ip link set tun0 down'*)
                    if [[ ${stop_at-} == leak ]]; then echo web; else echo 'broken still broken'; fi ;;
                *nslookup*) echo 'web DNS' ;;
                *true) [[ ${stop_at-} != cleanup ]] ;;
            esac ;;
        *) return 1 ;;
    esac
}

# Capture arguments separately from stdin. A refused request can echo a
# credential in the body, so honor curl's discard and write-out options.
curl() {
    [[ $1 == -q ]] || return 1
    echo "$*" >> commands
    local url=${*: -1} method=GET body= header= format= skip=false status=200 redirect= reply=
    local port=${url#*://} path
    port=${port#*:}
    port=${port%%/*}
    path=/${url#*://*/}
    if [[ $url == https://api.ipify.org ]]; then path=/; fi
    while (( $# )); do
        case $1 in
            -K) shift; if [[ $1 == - ]]; then header=$(cat); else header=$(cat "$1"); fi ;;
            -X) shift; method=$1 ;;
            --data*) shift; if [[ $1 == *@- ]]; then body=$(cat); else body=$1; fi
                if [[ $method == GET ]]; then method=POST; fi ;;
            -o) shift; skip=true ;;
            -w) shift; format=$1 ;;
        esac
        shift
    done
    echo "$method $port $path" >> calls
    if [[ ${offline-} == "$port" ]]; then return 1; fi
    case "$method $path" in
        'GET /v1/users/services/credentials')
            [[ $header == *'token:FakeNordToken'* ]] || return 1
            reply='{"nordlynx_private_key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}' ;;
        'GET /identity') reply="<MediaContainer claimed=\"${claimed-1}\"/>" ;;
        'GET /myplex/account'|'GET /library/sections/all'|'POST /library/sections?'*)
            [[ $header == *'X-Plex-Token: FakePlexToken'* ]] || return 1
            if [[ $path == /myplex/account ]]; then :
            elif [[ $method == GET ]]; then
                reply="<MediaContainer size=\"$(wc -l < libraries)\">$(cat libraries)</MediaContainer>"
            elif [[ ${stop_at-} != ignore ]]; then
                echo "<Directory title=\"Renamed\"><Location path=\"/other\"/><Location path=\"${path##*location=}/\"/></Directory>" >> libraries
                if [[ ${stop_at-} == "${path##*/}" ]]; then return 1; fi
            fi ;;
        'GET '*/config/host)
            [[ $header == *X-Api-Key* ]] || return 1
            reply='{"id":1,"keep":42,"password":"FakeHash"}' ;;
        'PUT '*/config/host/1|'POST /api/system/settings'|'POST /api/v2/app/setPreferences')
            [[ $body == *FakePassword* ]] || return 1
            case $port in
                6767) [[ $header == *FakeBazarrKey* && $body == *settings-auth-type=form* ]] || return 1
                      status=204 ;;
                8080) [[ $body == *web_ui_username* && $body == *web_ui_password* ]] || return 1
                      if [[ ${stop_at-} != stale ]]; then
                          sed -i '/^Password_PBKDF2=/d' "$conf"
                          echo "Password_PBKDF2=FakeHash$RANDOM" >> "$conf"
                      fi ;;
                *) [[ $header == *X-Api-Key* && $body == *passwordConfirmation* && $body == *forms* && $body == *enabled* && $body == *keep* ]] || return 1
                   status=202 ;;
            esac
            if [[ ${stop_at-} == "$port" ]]; then status=406; else touch "login$port"; fi
            reply="FakeHash $body" ;;
        'POST /login'|'POST /api/system/account?action=login'|'POST /api/v2/auth/login')
            [[ -z $header && $url == http://192.0.2.2:* ]] || return 1
            [[ $body == 'username=test-user&password=FakePassword%2B+%25%26%22%5C' ||
               $body == 'username=test-user&password=FakePassword2' ]] || return 1
            case $port in
                6767) status=204 ;;
                8080) status=${login_code:-204} ;;
                *) status=302; redirect="http://192.0.2.2:$port/" ;;
            esac
            if [[ ${wrong-} == "$port" ]]; then
                if [[ $status == 302 ]]; then redirect+='login?loginFailed=true'; else status=401; fi
            fi
            reply="FakeHash $body" ;;
        'GET /api/v2/app/version')
            [[ $(<state) == running ]] || return 1
            status=${qb_status:-403} ;;
        'GET /')
            case $port in
                6767) if [[ -f login6767 ]]; then reply='{"authType":"form"}'; else reply='{"authType":null}'; fi ;;
                7878|8989|9696)
                    if [[ -f login$port ]]; then status=302; redirect="https://192.0.2.2:$port/login"; fi ;;
                8080) [[ $(<state) == running ]] || return 1 ;;
                *) reply=192.0.2.1 ;;
            esac ;;
        'GET /api/v1/settings/public')
            [[ ${stop_at-} != seerr ]] || return 1
            reply="{\"initialized\":$(<initialized),\"mediaServerType\":1}" ;;
        'GET /api/v1/settings/radarr'|'GET /api/v1/settings/sonarr')
            reply='[]'
            if [[ -f profile-${path##*/} ]]; then reply="[$(<"profile-${path##*/}")]"; fi ;;
        'POST /api/v1/settings/plex/library/sync'|'GET /api/v1/settings/plex/library')
            reply="[{\"name\":\"Movies\",\"id\":\"1\",\"enabled\":$(<enabled1)},{\"name\":\"TV Shows\",\"id\":\"2\",\"enabled\":$(<enabled2)}]" ;;
        'PUT /api/v1/settings/plex/library/'*)
            echo true > "enabled${path##*/}"
            if [[ ${stop_at-} == library ]]; then return 1; fi ;;
        'POST /api/v1/settings/initialize') echo true > initialized ;;
        'GET /api/v3/qualityprofile') reply='[{"name":"HD-1080p","id":1},{"name":"Ultra-HD","id":2}]' ;;
        'POST /api/v1/settings/radarr'|'POST /api/v1/settings/sonarr')
            printf '%s\n' "$body" > "profile-${path##*/}" ;;
        'GET '*/schema)
            reply='[{"implementation":"QBittorrent","fields":[{"name":"host"},{"name":"port"},{"name":"movieCategory"},{"name":"tvCategory"}]},{"implementation":"Radarr","fields":[]},{"implementation":"Sonarr","fields":[]}]' ;;
        'GET '*/downloadclient)
            if [[ -f client$port ]]; then reply="[$(<"client$port")]"; else reply='[]'; fi ;;
        'POST '*/downloadclient) printf '{"id":1,%s\n' "${body#\{}" > "client$port" ;;
        'PUT '*/downloadclient/1) echo "$body" > "client$port" ;;
        'GET '*) reply='[]' ;;
        'POST '*|'PUT '*) ;;
        *) return 1 ;;
    esac
    if ! $skip; then printf '%s' "$reply"; fi
    format=${format//%\{http_code\}/$status}
    printf '%b' "${format//%\{redirect_url\}/$redirect}"
}
