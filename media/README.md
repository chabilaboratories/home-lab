# Media apps

Request a film or show in Seerr. The apps find it, download it, add subtitles
and put it in Plex. All six apps share NordVPN. If the VPN stops, they lose
internet access.

On Windows, [`setup.ps1`](../README.md#install) runs these steps for you, except
choosing your sources.

## Install

For a manual install, open PowerShell in the project's top folder. Copy
`media` to the [Plex VM](../plex) and sign in. `VM-ADDRESS` is the private address
printed when you created the VM. SSH asks about a new host, unless you add the `known_hosts`
option shown [in the Plex guide](../plex/README.md#log-in-to-the-vm).

```powershell
scp -r -i "$env:USERPROFILE\.ssh\homelab_plex" .\media plexadmin@VM-ADDRESS:
ssh -i "$env:USERPROFILE\.ssh\homelab_plex" plexadmin@VM-ADDRESS
```

Run the remaining commands on the VM as `plexadmin`. Set the logins right
after setup, and sign in to Plex and Seerr. Until then, someone else on your home
network could do it first.

```
$ cd media
$ bash setup.sh
Installing Docker
Downloading and starting the apps
Connecting the apps
Done.
```

Setup keeps the saved time zone and uses UTC on a new VM. To set a time
zone, add its name, for example `bash setup.sh Europe/Berlin`.

## Apps

| App | Port | What it does |
|---|---|---|
| Seerr | 5055 | Takes requests for films and shows |
| Radarr | 7878 | Finds and organises films |
| Sonarr | 8989 | Finds and organises TV shows |
| Prowlarr | 9696 | Searches the sources you choose |
| qBittorrent | 8080 | Downloads files |
| Bazarr | 6767 | Finds subtitles |

### Set the logins

Run `./set-logins.sh` to replace the logins for all five apps other than
Seerr. If downloads are paused, press **Resume** in the dashboard first.
Follow the prompts for a name and password. The script signs in to each app.
Run it again to change the password or finish after an interruption.

`./check-logins.sh` skips qBittorrent while downloads are paused. It exits
with 0 if every app it checks requires a login, 1 if any login is
missing, or 2 if a check failed and no login is known to be missing.

## Connect NordVPN

In [Nord Account](https://my.nordaccount.com/dashboard/nordvpn/), open
**NordVPN > Advanced settings > Get access token**. Enter the code NordVPN
emails you. Choose **Generate new token**, select 30 days and copy the token.
Run the first command below. **Enter the country first.** Press Enter to
keep the displayed country (United States on a new VM). Paste the token
only at the hidden **NordVPN access token** prompt. The VM keeps the
WireGuard key and discards the token.

```
$ ./set-vpn.sh
$ ./check-vpn.sh --drop
```

The second command briefly breaks the tunnel. Stop if any check fails. Without `--drop`
it leaves the tunnel alone. It asks api.ipify.org for your home address and your VPN
address, to compare them.

To change just the country, run `./set-vpn.sh Germany`. Put quotes around a
name with spaces, as in `./set-vpn.sh "United Kingdom"`. This keeps the saved
key. If interrupted, run the command again. It starts a stopped VPN.

On a new VM, setup leaves the VPN disconnected. `./status.sh` reports
`"vpn":"healthy"` once the VPN passes its health check.

## Add the Plex libraries

Open `http://VM-ADDRESS:32400/web`, sign in and claim the server. Run
`./add-libraries.sh` to add Movies (`/srv/media/movies`) and TV Shows
(`/srv/media/tv`). A folder already in any library stays there.

`./add-libraries.sh --check` prints one line and changes nothing. It exits
with 0 if both folders are in Plex and 1 otherwise.

## Connect Seerr

Open `http://VM-ADDRESS:5055`, sign in with Plex and stop when Seerr asks
for a server. Run `./connect-seerr.sh`. New requests get the quality profile
`HD-1080p`. To use another one from Radarr and Sonarr, add its name:
`./connect-seerr.sh Ultra-HD`. Later runs keep it. `--check` tells whether Seerr is
connected, and changes nothing.

## Choose your sources

Open Prowlarr from the Plex card on the dashboard, or at `http://VM-ADDRESS:9696` on
this PC. Add sources that you may download from. For subtitles, choose providers and
languages in Bazarr. Then try requesting a film or show in Seerr.

## Files on the VM

| Path | What it holds |
|---|---|
| `/srv/media/downloads` | Downloads, with unfinished files in `incomplete/` |
| `/srv/media/movies`, `/srv/media/tv` | Links to finished downloads so each file is stored once |
| `~/media/config/` | Each app's settings |
| `~/media/.env` | App keys, private network, time zone and VPN country |
| `~/media/secrets/wireguard_private_key` | WireGuard key for NordVPN |

Keep the settings and keys private. Setup keeps your keys and leaves paused
downloads paused. To repair a download connection, resume downloads and run
setup again.
