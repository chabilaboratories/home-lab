# Contributing

Open an issue before a large change. Keep a pull request to one topic, and say how you
checked it. Add a test for each bug you fix, and a line to `CHANGELOG.md` for what people will
notice. Setup compares that file to see whether an installed dashboard is out of date.

Use made-up values in examples, such as `you@example.com` and `192.0.2.10`. Issues that ask
for sources of films and shows are closed.

## Tests

On Windows, with [Rust](https://rustup.rs) and [Node.js](https://nodejs.org):

```
> powershell -ExecutionPolicy Bypass -File tests\setup.ps1
> powershell -ExecutionPolicy Bypass -File plex\tests\create-vm.ps1
> powershell -ExecutionPolicy Bypass -File dashboard\tests\start-with-windows.ps1
> node dashboard\tests\page.js
> cd dashboard
> cargo test
```

On Linux, with Python 3, PyYAML and jq:

```
$ bash media/tests/test-setup.sh
$ bash media/tests/test-recovery.sh
```

None of these need a VM, a VPN or an account. Try changes to the firewall or the VPN on a
spare VM too, with `media/check-vpn.sh --drop`.
