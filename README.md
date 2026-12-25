# Home lab

One script that turns a Windows 11 PC into a private media server, for films and shows that
you are allowed to download: Plex, the apps that find and fetch them, a VPN lock around
those apps, and a dashboard for your phone.

<img src="docs/home.png" alt="Two phone screens: Home with a card for Plex and one for Books, and the Plex page with its seven apps" width="560">

## TL;DR

- Request a film on your phone. It is downloaded, named and added to Plex.
- Films and shows are searched for and downloaded through NordVPN only. If the VPN stops, so
  do the downloads.
- Turn the VM off from the dashboard when you want the PC for a game, and back on after.
- Use it away from home through Tailscale. No port is opened on your router.
- Paste one line to set it up, by hand or with an AI agent. See [Install](#install).

> Shared for learning, and not for piracy: it comes with no films, shows or places to get
> them. You use it at your own risk and are responsible for following the law where you live.
> The authors give no warranty and accept no liability, as the [MIT license](LICENSE) says.

## How it is built

[![Diagram of the home lab: TVs and phones at home, the Windows PC with the Ubuntu virtual machine, and the internet](docs/architecture.png)](docs/architecture.md)

[What each part does](docs/architecture.md). The guides for [Plex](plex/README.md), the
[media apps](media/README.md), the [dashboard](dashboard/README.md) and
[Books](books/README.md) say how to change them.

## Install

You need:

- a Windows 11 PC that stays on, with a processor of four threads or more, 12 GB of memory,
  200 GB free on one drive, and virtualization turned on in the BIOS
- a [NordVPN](https://nordvpn.com/) subscription
- free accounts with [Plex](https://www.plex.tv/sign-up/),
  [Tailscale](https://tailscale.com/) and
  [Broadcom](https://profile.broadcom.com/web/registration), which makes VMware Workstation

Before you start:

- Set it up on a home network you trust, and do not leave it half done for long. Until you
  have signed in to each app, anyone on that network could do it first.
- Smart App Control has to be off, because it can block a program built on your own PC.
  Older versions of Windows 11 cannot turn it on again without a reset.
- Your PC's Tailscale name ends up in a public list of certificates. Rename the PC in
  Tailscale first if the name says something about you.
- With 200 GB free, films and shows get 50 GB. Every GB above that is theirs too, up to 550.
  The disk cannot be enlarged later. With less space, write
  `-SystemGB 40` right after `setup.ps1` in the line you paste. That needs 140 GB.

Then choose how:

- **[Set up manually](docs/setup-manually.md):** paste one line and answer its questions.
- **[Set up with an AI agent](docs/setup-with-ai-agent.md):** point Claude Code, Codex or another
  agent at that page. It walks you through the accounts and sets up everything with you.

## Update

Paste the [setup line](docs/setup-manually.md#2-paste-one-line) again. It installs the
dashboard and media apps that come with the newest version, and Books if you have it, and
keeps your settings and files. Ubuntu installs its own security fixes.

Plex and VMware are up to you. For Plex, [log in to the VM](plex/README.md#log-in-to-the-vm)
and run:

```
$ sudo apt-get update && sudo apt-get install --only-upgrade plexmediaserver
```

## Remove

1. Copy everything you want to keep from the VM: films, shows, music and books.
2. In Terminal, run `cd ~\home-lab-main`, then
   `powershell -ExecutionPolicy Bypass -File dashboard\start-with-windows.ps1 -Remove`.
   End `homelab-dashboard` in Task Manager.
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

Bugs and questions go in the [issues](../../issues), security problems in a
[private report](SECURITY.md).

## License

[MIT](LICENSE). Not made or endorsed by Plex, NordVPN, Tailscale, Broadcom or the makers of
the apps it installs.
