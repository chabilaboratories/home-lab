# Release notes

## 0.1.0

First public release.

### Setup

- Set up everything with one script. Stop it at any time and run it again to carry on. It was stopped at several points on a new VM and finished on the next run each time.
- Run the one of a newer release to update the media apps, Books and the dashboard. Settings, logins and films stay.
- Create the Plex VM in about 14 minutes, with a disk of its own for films and shows.

### Media apps

- Request a film in Seerr. Radarr, Sonarr, Prowlarr and qBittorrent find, download and sort it, and Bazarr looks for subtitles. A finished film showed up in Plex after 12 seconds.
- The media apps reach the internet only through NordVPN. A second lock on the VM blocks them even if the VPN program fails or starts late.
- Choose the NordVPN country, and change it later without a new token.
- Set one login for five media apps, and check with one command that each app asks for it.

### Dashboard

- See the state of every app on your phone or PC. Apps with problems come first.
- Pause downloads, or turn the VM off and on. Turning it off gave back 5.9 GB of memory.
- Open it away from home through Tailscale. Only the owner's account and the PC itself get in.
- Add an app with one small file and no restart. It takes about 2 seconds.
- For the New feature and Report a bug links, add repo to dashboard.json. With project as well, Home shows your task board and the Add to task board links.
- It keeps working when the PC moves to another home network.

### Books

- Search Project Gutenberg's free books and add one to your library with one tap.
- Read them on your phone or send them to an e-reader. Tailscale signs you in, so there is no password.
