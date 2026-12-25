# Home lab

One script that turns a Windows 11 PC into a private media server: Plex, the apps that
find and download films and shows, a VPN lock around them, and a dashboard for your phone.

<img src="docs/home.png" alt="Two phone screens: Home with a card for Plex and one for Books, and the Plex page with its seven apps" width="560">

- Request a film on your phone. It is downloaded, named and added to Plex.
- Films and shows are searched for and downloaded through NordVPN only. If the VPN stops, so
  do the downloads.
- Turn it all off with one button when you want the PC for a game, and back on after.
- Use it away from home through Tailscale. No port is opened on your router.

[Plex](plex/README.md) and the [media apps](media/README.md) (Seerr, Radarr, Sonarr,
Prowlarr, qBittorrent and Bazarr) run in an Ubuntu virtual machine. The
[dashboard](dashboard/README.md) is one small Windows program written in Rust.
[Books](books/README.md) is an optional library of free books.

It comes with no films, shows or places to get them. You add your own sources. Download only
what you have the right to.

## Install

You need:

- a Windows 11 PC that stays on, with a processor of four threads or more, 12 GB of memory,
  200 GB free on one drive, and virtualization turned on in the BIOS
- a [NordVPN](https://nordvpn.com/) subscription
- free accounts with [Plex](https://www.plex.tv/sign-up/),
  [Tailscale](https://tailscale.com/) and
  [Broadcom](https://profile.broadcom.com/web/registration), which makes VMware Workstation

Download the [newest release](../../releases/latest) and extract it. In its folder,
right-click an empty spot, choose **Open in Terminal** and run:

```powershell
powershell -ExecutionPolicy Bypass -File setup.ps1
```

Setup asks before it installs a program, and waits when you have to sign in somewhere. Stop
it whenever you like, and run the same command to carry on.

At the end it prints an `https://` address for your phone. Install Tailscale there with the
same account and open it. The Plex card leads to all the apps:
[add your sources](media/README.md#choose-your-sources) in Prowlarr, then request a film in
Seerr.

Before you start:

- Set it up on a home network you trust, and do not leave it half done for long. Until you
  have signed in to each app, anyone on that network could do it first.
- Smart App Control has to be off, because it can block a program built on your own PC.
  Older versions of Windows 11 cannot turn it on again without a reset.
- Your PC's Tailscale name ends up in a public list of certificates. Rename the PC in
  Tailscale first if the name says something about you.
- With 200 GB free, films and shows get 50 GB. Every GB above that is theirs too, up to 550.
  The disk cannot be enlarged later. With less space, add `-SystemGB 40`, which needs 140 GB.

## Update

Download the newest release and run `setup.ps1` again. That installs the dashboard, media apps
and Books that come with it, and keeps your settings and files. Ubuntu installs its own
security fixes.

Plex and VMware are up to you. For Plex, [log in to the VM](plex/README.md#log-in-to-the-vm)
and run:

```
$ sudo apt-get update && sudo apt-get install --only-upgrade plexmediaserver
```

## Remove

1. Copy everything you want to keep from the VM: films, shows, music and books.
2. Run `powershell -ExecutionPolicy Bypass -File dashboard\start-with-windows.ps1 -Remove`
   and end `homelab-dashboard` in Task Manager.
3. Run `tailscale serve reset`. This also stops anything else the PC shares with Tailscale.
4. Turn off the VM in VMware Workstation. Move any files of your own out of its folder,
   usually `VirtualMachines\plex`, and delete it. If you chose another folder for films,
   delete `media.vmdk` there.
5. Delete `.homelab` and the two `.ssh\homelab_plex` files in your user folder, unless you
   put something of your own there.

## Limits

- The PC has to be on, awake and signed in to Windows.
- There is one copy of everything. Back up what you cannot replace, and also `.homelab` and
  `.ssh\homelab_plex` in your user folder. Without that key, nobody can log in to the VM.
- It works with NordVPN and VMware Workstation only.
- Tested on one PC, with Windows 11 26H2 and Workstation 17.6. Not tested yet: TV shows,
  subtitles, and the media apps on a phone away from home.

`docs/index.html` shows every connection and port, and what is not protected. Bugs and
questions go in the [issues](../../issues), security problems in a
[private report](SECURITY.md).

## License

[MIT](LICENSE). Not made or endorsed by Plex, NordVPN, Tailscale, Broadcom or the makers of
the apps it installs.
