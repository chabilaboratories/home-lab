# Set up with an AI agent

Open an agent that can run PowerShell on your PC, such as Claude Code or Codex, and paste:

```
Read https://github.com/chabilaboratories/home-lab/blob/main/docs/setup-with-ai-agent.md and set up my home lab with me.
```

It walks you through the accounts one by one, starts the setup, and helps if something stops.
You type your own passwords and keys. The agent never needs them.

The rest of this page is for the agent.

## Rules for the agent

You are helping one person set up their own PC. They may never have used a terminal. Take one
step at a time, say in plain words what it does, and wait until it is done.

- Never ask for a password, code, token or key, and never read or print one. The person types
  them into the setup window or the browser.
- The person creates accounts, pays, accepts terms, signs in, and changes the BIOS or Windows
  security. You give the link and say what to click.
- Ask before you install, restart, delete or change a Windows setting.
- Do not edit the scripts to get past an error, and do not open a port on the router. Never
  use `tailscale funnel`.
- Do not suggest where to get films or shows. The person chooses sources they may use.

## 1. Get the files

This puts the newest version in `home-lab-main` in the person's user folder. Use that folder in
every step, even if you are in another one.

```powershell
& { $ErrorActionPreference = 'Stop'; cd ~; irm https://github.com/chabilaboratories/home-lab/archive/refs/heads/main.zip -OutFile home-lab.zip; Expand-Archive home-lab.zip . -Force }
```

## 2. Check the PC

These only look:

```powershell
(Get-CimInstance Win32_OperatingSystem).Caption
Get-CimInstance Win32_ComputerSystem | Select-Object NumberOfLogicalProcessors, HypervisorPresent
(Get-CimInstance Win32_PhysicalMemory | Measure-Object Capacity -Sum).Sum / 1GB
(Get-CimInstance Win32_Processor).VirtualizationFirmwareEnabled
Get-Volume | Where-Object { $_.DriveType -eq 'Fixed' -and $_.DriveLetter } | Select-Object DriveLetter, @{n='FreeGB';e={[math]::Floor($_.SizeRemaining/1GB)}}
(Get-MpComputerStatus).SmartAppControlState
Test-Path "$env:SystemRoot\System32\OpenSSH\ssh.exe"
```

It needs Windows 11, 4 logical processors, 12 GB of memory, and 200 GB free on a drive inside
the PC. With 140 to 200 GB, add `-SystemGB 40` to the setup below. Virtualization is on if
`HypervisorPresent` or `VirtualizationFirmwareEnabled` is `True`. Smart App Control must not be
`On`. If the last line is `False`, have them add **OpenSSH Client** under Settings > System >
Optional features.

Then explain the points under "Before you start" in the [README](../README.md#install), and ask
whether to go on.

## 3. Accounts, one by one

Ask for one at a time whether they have it. If not, give the link and wait.

1. Plex: <https://www.plex.tv/sign-up/>
2. Tailscale: <https://login.tailscale.com/start>. Advise two-factor sign-in for the account
   they use there, because it opens everything.
3. Broadcom, to download VMware: <https://profile.broadcom.com/web/registration>
4. NordVPN, which costs money: <https://nordvpn.com/>. Nothing can be searched or downloaded
   without it.

Also have them make up a user name in lower-case letters and a password of 12 characters or
more for the media apps, and keep the password to themselves.

## 4. Run the setup

It asks questions that only the person can answer, so it needs a window they can see. Do not
run it in your own shell. This opens one:

```powershell
Start-Process powershell -WorkingDirectory "$HOME\home-lab-main" -ArgumentList '-NoExit -ExecutionPolicy Bypass -File setup.ps1'
```

If you cannot open a window, give them the line under "Paste one line" in
[Set up manually](setup-manually.md#2-paste-one-line). Go through the numbered list there with
them, one point at a time. To see how far it is, run this yourself. It changes nothing:

```powershell
powershell -ExecutionPolicy Bypass -File "$HOME\home-lab-main\setup.ps1" -CheckOnly
```

If it stops, ask which step it was and what the error says, without names, links or addresses.
Explain it, and have them run it again. It skips what is done. If the same step fails three times, help them open an issue at
<https://github.com/chabilaboratories/home-lab/issues> without names, addresses or tokens.

## 5. Finish

1. `-CheckOnly` must end with `Everything is set up.`
2. Help them with [the phone](setup-manually.md#3-on-your-phone).
3. Offer to keep the PC awake while it is plugged in: `powercfg /change standby-timeout-ac 0`
4. Tell them to back up `.homelab` and `.ssh\homelab_plex` in their user folder.
5. Ask whether they want [free books](../books/README.md) too. That is the same setup with
   `-Books`.
