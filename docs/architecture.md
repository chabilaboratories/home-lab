# How it is built

![Diagram of the home lab: TVs and phones at home, the Windows PC with the Ubuntu virtual machine, and the internet](architecture.png)

Everything runs on one Windows PC. An Ubuntu virtual machine (VM) holds Plex, the media apps
and Books. Tailscale and the dashboard run on Windows itself.

## At home

- **TVs** play from Plex over your home network. The video does not go through the internet or
  the VPN.
- **Phone or laptop:** ask for a film in Seerr, or open the dashboard.

## Windows PC

**Tailscale and the dashboard** are the way in for your phone. Tailscale encrypts the
connection and says who you are.

The [dashboard](../dashboard/README.md) is one program written in Rust. It lets in only the
owner's Tailscale account and people at the PC itself. It shows what is running, pauses
downloads, turns the VM off and on, and forwards the apps' pages to the VM. Plex and the media
apps have logins of their own. Books signs in the owner by their Tailscale account.

## Plex VM (Ubuntu)

A script [creates it](../plex/README.md) in VMware Workstation. It has two network connections:
one to your home network, for TVs and the internet, and a private one that only this PC can
use. The private one keeps its address when you change routers.

- **[Plex](../plex/README.md)** plays your library. It uses `plex.tv` to sign in and to get
  artwork.
- **Media disk:** a disk of its own, at `/srv/media`, for films, shows, music, books and
  downloads.
- **[Books](../books/README.md)** is optional. It finds free books at Project Gutenberg. It does
  not use the VPN, and an nginx server in front of it refuses changes that
  name another website as their origin.

## Download zone

Six [media apps](../media/README.md) in Docker containers. They share one network, whose only way
out to the internet is the VPN gate.

| App | What it does |
|---|---|
| Seerr | Takes your request |
| Radarr | Looks after films: finds a release, names the file and adds it to the library |
| Sonarr | Does the same for shows |
| Prowlarr | Searches the sources you added |
| qBittorrent | Downloads |
| Bazarr | Looks for subtitles |

**VPN gate:** a container called gluetun connects to NordVPN with WireGuard. There are two
locks. gluetun blocks everything outside the tunnel, and a firewall on the VM lets the zone
open new internet connections only to NordVPN's servers, even if gluetun fails. At home, the
zone can still talk to Plex and answer your browser. If the VPN stops, so do searches and
downloads. Plex keeps working.

## Internet

- **NordVPN server:** the zone's only way out to the internet.
- **Download sources:** the ones you added in Prowlarr, and the subtitle sites in Bazarr.
- **plex.tv** and **Project Gutenberg** are reached directly, without the VPN.
- **Your phone, away from home,** comes in through Tailscale. No port is open on your router.

## What happens when you request a film

1. You ask in **Seerr**, which hands it to **Radarr**, or to **Sonarr** for a show.
2. **Prowlarr** searches your sources through the VPN.
3. **qBittorrent** downloads it through the VPN.
4. **Radarr** links the file into the library, so it takes up space once.
5. **Plex** shows the film. **Bazarr** looks for subtitles, once you have chosen providers and
   languages in it.

## More detail

Download the project and open `docs/index.html` in a browser, or tap **About >
Diagram, security and developer docs** in the dashboard. There you can light up paths in the
diagram, and see the ports, what protects each connection, and the known limits.
