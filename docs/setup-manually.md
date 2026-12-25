# Set up manually

One line does the work. It asks for what it needs, one thing at a time. If you would rather
have help, see [Set up with an AI agent](setup-with-ai-agent.md).

## 1. Have these ready

- A free [Plex](https://www.plex.tv/sign-up/) account
- A free [Tailscale](https://login.tailscale.com/start) account, with two-factor sign-in turned
  on for the account you use there
- A free [Broadcom](https://profile.broadcom.com/web/registration) account, to download VMware
- A [NordVPN](https://nordvpn.com/) subscription, and the email of that account, which gets a code
- A user name in lower-case letters and a password of 12 characters or more, which you make up
  for the media apps

## 2. Paste one line

Right-click the Start button and choose **Terminal**. The line there begins with `PS`. Paste
this and press Enter:

```powershell
& { $ErrorActionPreference = 'Stop'; cd ~; irm https://github.com/chabilaboratories/home-lab/archive/refs/heads/main.zip -OutFile home-lab.zip; Expand-Archive home-lab.zip . -Force; cd home-lab-main; powershell -ExecutionPolicy Bypass -File setup.ps1 }
```

It asks for these, in this order:

1. **VMware:** download and install it from the page that opens.
2. **Tailscale:** press Enter to accept its license and install it. Then sign in on the page
   that opens.
3. **Drive:** press Enter for the one it suggests, or type another letter. Wait about 14 minutes.
4. **Media apps:** type the user name you made up, and the password twice.
5. **Plex:** sign in on the page that opens and name the server. Skip adding libraries.
6. **NordVPN:** on the page that opens, choose **NordVPN > Advanced settings > Get access
   token**, and copy a 30-day token. In the window, choose a country, then paste the token.
   It stays hidden as you paste.
7. **Seerr:** sign in with Plex on the page that opens. Stop when it asks for a server.
8. **Rust:** press Enter to accept its license and install it. It builds the dashboard.
9. **Phone:** if a link appears, open it and allow HTTPS.

If it stops, or the PC restarts, paste the same line again. It skips what is done.

## 3. On your phone

1. Install Tailscale and sign in with the same account.
2. Open the `https://` address that the script printed. On an iPhone, choose
   **Share > Add to Home Screen**.
3. Tap the Plex card, open Prowlarr, and add sources that you may download from.
4. Open Seerr and request a film.

Set the PC to never sleep in **Settings > System > Power**.

## One line for each step

The same without the script. **Paste one line at a time**, and wait until it is done. Some ask
questions, and would take the next line for your answer.

Install VMware from Broadcom first. Then open Terminal:

```powershell
winget install --id Tailscale.Tailscale --exact
winget install --id Rustlang.Rustup --exact
```

Close Terminal and open it again, so that it finds both. The second line downloads the
project, and the last one creates the VM and remembers how to reach it:

```powershell
tailscale up
& { $ErrorActionPreference = 'Stop'; cd ~; irm https://github.com/chabilaboratories/home-lab/archive/refs/heads/main.zip -OutFile home-lab.zip; Expand-Archive home-lab.zip . -Force; cd home-lab-main }
Set-ExecutionPolicy -Scope Process Bypass -Force
$lab = .\plex\create-vm.ps1 -PassThru
```

In the same window, set up the media apps. For your own time zone, add it after `setup.sh`, as
in `setup.sh Europe/Berlin`:

```powershell
$vm = "$($lab.User)@$($lab.Address)"; $with = '-i', $lab.Key, '-o', "UserKnownHostsFile=$($lab.KnownHosts)", '-o', 'StrictHostKeyChecking=yes'
scp -r @with .\media "${vm}:"
ssh -t @with $vm 'cd media && bash setup.sh'
ssh -t @with $vm media/set-logins.sh
```

This opens Plex. Sign in and name the server:

```powershell
start $lab.PlexUrl
```

Then add the libraries and the VPN:

```powershell
ssh -t @with $vm media/add-libraries.sh
ssh -t @with $vm media/set-vpn.sh
ssh -t @with $vm media/check-vpn.sh --drop
```

Every line of the last one must say `pass`. This opens Seerr. Sign in with Plex, and stop when
it asks for a server:

```powershell
start "http://$($lab.Address):5055"
```

Then connect it:

```powershell
ssh -t @with $vm media/connect-seerr.sh
```

The last part is the [dashboard](../dashboard/README.md), which needs two small settings files.
