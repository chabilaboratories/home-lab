# Plex VM

Creates an Ubuntu 24.04 virtual machine that runs Plex, with a separate disk for
media.

You need Windows with virtualization on, its OpenSSH client, and VMware Workstation
17.5 or later. Use the newest version, because older ones have known security holes.
The VM uses 4 processors and 8192 MB of memory by default. Windows needs
another 4 GB. The disks start small and grow.

## Create it

In the `plex` folder, check the PC first. This changes nothing.

```
> powershell -ExecutionPolicy Bypass -File create-vm.ps1 -CheckOnly
```

Check the paths and sizes it prints. With no folders given, the script looks
for `VirtualMachines\plex` on fixed drives. It uses the first one with
`plex.vmx`, then one with an unfinished build or completed disks. Otherwise
it picks the fixed drive with the most free space, skipping USB drives.

For a new VM, give either `-SystemDirectory` or `-MediaDirectory` to put both
disks there. Give both to use separate folders. Start with empty folders.

The system disk defaults to 100 GB. The media disk gets up to 550 GB, with
50 GB left free on each drive. If less than 50 GB fits for media, the check
says how much more space you need. An explicit `-MediaGB` must fit in full.
You can lower `-SystemGB` to save space on the system drive. The system uses
about 6 GB after setup. Leave room for it to grow. Use `-Processors` and `-MemoryMB`
to change the hardware defaults, and `-KeyPath` for a login key in another place. The
check counts installed memory and
compares the processor count with the PC's logical processors.

Run it without `-CheckOnly`. It downloads Ubuntu (about 550 MB), starts the VM and
prints the address of Plex. Open that address and sign in to link the server to
your Plex account.

A test took 14 minutes. About 8 were the download, and 4 went to reading the whole media
disk, because setup only formats a disk that holds nothing but zeros.

From another PowerShell script, `-PassThru` returns one object with `Vmx`,
`Address`, `User`, `Key`, `KnownHosts` and `PlexUrl`. With `-CheckOnly` these
describe what the script would use.

## Continue setup

Run the script again with the same login key. If `plex.vmx` is outside
`VirtualMachines\plex`, give its folder with `-SystemDirectory`. The script
reads the media disk path from `plex.vmx`. If you give `-MediaDirectory`,
it must match that path's folder. If you give `-Processors` or `-MemoryMB`,
they must match the saved settings.

Once the script verifies the VM, it leaves backups and other files in both
folders alone. It starts the VM only if needed. If the VM is running and
setup failed, the script restarts setup over SSH. Setup keeps running if
the connection drops. The script waits for Plex and prints its address.

If the build stopped before it wrote `plex.vmx`, repeat any folder options
you used. The script refuses unrelated files and checks downloads and
completed disks before reusing them. Once it writes `plex.vmx`, it lists
the old `.plex-build-` folders you can delete.

## Connections

The VM has two:

| Connection | Address | For |
|---|---|---|
| Home network | From your router | TVs, and the internet |
| Private (VMnet8) | Printed by the script | This PC only |

The private address stays the same when you change routers or move house, so use
it from this PC. The first three numbers come from VMware's private network.
The last defaults to 10. Use `-PrivateHost`, from 3 to 127, to change it for a new VM.
For an older VM with no saved address, give `-PrivateHost` if the last number
differs from 10.

## Media folders

| Folder | For |
|---|---|
| `/srv/media/movies` | Films |
| `/srv/media/tv` | TV shows |
| `/srv/media/music` | Music |

## Log in to the VM

In PowerShell, with the private address and the folder that the script printed:

```
> ssh -i "$env:USERPROFILE\.ssh\homelab_plex" -o UserKnownHostsFile="C:\VirtualMachines\plex\known_hosts" plexadmin@VM-ADDRESS
```

The `known_hosts` file lets SSH check that it is talking to your VM. There is no password.
Whoever can read the key file controls the VM, so keep it private, and keep a copy
somewhere safe.

## If something goes wrong

- `cat /var/lib/plex-setup-result` in the VM says `ok`, or which step failed.
  Setup tries again each time the VM starts, until it succeeds.
- `console.log` beside `plex.vmx` has the VM's startup messages.
- If TVs cannot find Plex, run `ip -4 addr show ens192` in the VM. Without an `inet` line,
  the VM got no address. Some routers allow only one device over the PC's Wi-Fi, so try a
  network cable. With an address, the network may stop devices from seeing each other, as in many flats and
  hotels. Use a router of your own there. Everything except TVs keeps working.
