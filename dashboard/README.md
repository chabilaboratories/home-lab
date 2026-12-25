# Home lab dashboard

A private page for your phone and PC that shows whether your home lab apps are
working. It can turn an app's VM off and on, or pause its downloads. It is one Windows
program, and each app is one small file.

Each card on Home shows the app's state and current activity. Choose **Open** to
launch the app, or tap the card to check its parts, pause downloads or turn it off.

## Set up

[`setup.ps1`](../README.md#install) does this for you. To do it by hand, you need Windows and
[Rust](https://rustup.rs). Create the folder `%USERPROFILE%\.homelab` and save this in it as
`dashboard.json`:

```json
{}
```

In the `dashboard` folder, build it and start it:

```
> cargo build --release
> target\release\homelab-dashboard.exe
```

Open <http://localhost:8787>. If it does not start, the reason is in
`dashboard-error.txt`, next to `dashboard.json`.

| Setting | |
|---|---|
| `project` | A positive number from a GitHub board's address. Omit it to hide Tasks and skip the GitHub CLI |
| `repo` | A GitHub repository such as `owner/name` for new features, bugs and ideas. Omit it to read the ideas without links |
| `port` | 8787 if you leave it out |
| `owner` | Your Tailscale sign-in name, for opening it on other devices |
| `app_host` | Your PC's Tailscale name, such as `my-pc.example.ts.net`, without a port. Needed on other devices |
| `gh`, `vmrun` | Paths to the programs. For `vmrun.exe` the dashboard checks VMware Workstation in `Program Files` first, then `Program Files (x86)` |

Only `project` needs the GitHub CLI signed in with `read:project` access.
With `project` alone, Tasks shows your board. With both settings, it shows
the repository owner's board and new cards go there. With `repo` alone, use
**Add to your home lab** to open a feature, bug or idea on GitHub.
Restart the program after changing settings. To keep them in another folder, set the
environment variable `HOMELAB_DIR`. `setup.ps1` does not know that folder.

To start it whenever you sign in to Windows, run this, and again after a rebuild. With
`-Remove`, it no longer starts by itself, but keeps running and stays installed:

```
> powershell -ExecutionPolicy Bypass -File start-with-windows.ps1
```

This stops the installed copy and the one built in this folder. It waits
up to 20 seconds for the new copy to answer on the configured port before
it reports `Installed`. If startup fails, it shows the new error, if any.
If an older build answers without a process ID, rebuild it and run the
script again. The copy it started stays running.

## Add an app

Save a file in `%USERPROFILE%\.homelab\apps\`. The app appears within a few seconds,
without a restart. This one, `guide.json`, shows the dashboard's own documentation:

```json
{
  "name": "Lab guide",
  "about": "Home lab documentation",
  "address": "127.0.0.1",
  "parts": [
    {
      "name": "Guide",
      "about": "Open the diagrams",
      "port": 8787,
      "check": "/docs",
      "open": "/docs"
    }
  ]
}
```

Use lower-case letters, digits and hyphens in the file's name. Change the file to
change the app, or delete it to remove the app. A file with a mistake shows a message
on its own card, and the other apps carry on.

| Key | |
|---|---|
| `name`, `about` | What the page shows |
| `address` or `vm` | Where the app runs. Use one of them |
| `parts` | One entry for each thing to check. The first one is what **Open** opens |
| `order` | Lower numbers come first, after any app with a problem |
| `details`, `controls` | Only for apps on a VM, below |

A part has a `name`, `about`, `port` and `check`. It is up if the page at `check`
answers, sends you elsewhere or asks for a login. `open` is the page to open, if it is
not the front page. Give the final address: many apps send you on to an `http://`
address, which Tailscale refuses.

A file can only use what is listed here. It cannot run commands.

### Apps on a VM

[`apps/plex.json`](apps/plex.json) is a full example. Copy it to your `apps` folder.
Under `vm`, replace the example paths and address with the ones from
[VM setup](../plex/README.md#create-it).

- `file`: the VM's `.vmx` file. Write each `\` as `\\`.
- `address`: the VM's address inside this PC, which is the same in any home. Without
  it, VMware is asked for the current address.
- `user`, `key`, `known_hosts`: how to log in with SSH.

`"controls": ["power"]` adds the button that turns the VM off and on. If other apps use
the same VM, it names them before turning off. `"details": "media"` reads the VPN, disk
and downloads with [`media/status.sh`](../media/status.sh), and allows `"pause"` as a
control. Set `"pauses": true` on the part that a pause stops.

## Open it on your phone

The dashboard listens on this PC only. Put your Tailscale sign-in name and the
PC's Tailscale name in `dashboard.json`. For example, replace `{}` with

```json
{
  "owner": "you@example.com",
  "app_host": "my-pc.example.ts.net"
}
```

Restart the dashboard and let Tailscale pass it to your own devices.

```
> tailscale serve --bg 8787
```

Each linked app needs its own login because every device on your Tailscale network
can open it.

The dashboard also passes on the port of each part whose address it knows. That needs
`address` for an app on a VM, and two apps at different addresses cannot use the same
port. A part that cannot be passed on has no link. Share each port once as well:

```
> tailscale serve --bg --https=5055 http://127.0.0.1:5055
```

Never use `tailscale funnel`, which makes things public.

On an iPhone, open the address in Safari and choose Share > Add to Home Screen.

Tailscale adds the visitor's sign-in name to each request, and only `owner` is let in.
Without a name, only a browser on this PC is accepted.

## Test

```
> cargo test
```

The tests start the real program with temporary settings. They do not touch your
own, or any VM.

Two separate checks use stand-ins. The page check needs Node.js and uses
only its built-in modules. The startup check uses Windows PowerShell 5.1.

```
> node tests/page.js
Dashboard page checks passed.
> powershell -NoProfile -ExecutionPolicy Bypass -File tests\start-with-windows.ps1
Dashboard startup checks passed.
```
