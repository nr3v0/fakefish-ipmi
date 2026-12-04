> One of four FakeFish provider repositories (`fakefish-ipmi`, `fakefish-jetkvm`, `fakefish-pikvm`,
> `fakefish-nanokvm`). Machine addresses are not in this repository: copy `.env.example` to `.env`.
> `upstream/app` is a plain copy of openshift-metal3/fakefish @ 526550a, kept only so `make patch` can regenerate the diff.


## Shared core

This folder is also the source of the core every other provider uses:

| Path | What |
|---|---|
| `app/` | The patched FakeFish app (upstream 526550a plus `patches/fakefish-tnf.patch`) |
| `lib/fakefish-lib.sh` | Shared shell library: logging, locks, wait-for-state, `POWER_BACKEND=none` probes, boot-once strategies and the key-macro engine |
| `lib/macros/` | Boot macro profiles shared by all providers |
| `cmd/unifi-pdu`, `internal/unifi` | The one UniFi PDU outlet helper, in Go (`make test`, `make unifi-pdu`). Built into the core image as `/opt/fakefish/bin/unifi-pdu`. API key only, given at run time |
| `core/Containerfile` | `make core` builds `localhost/fakefish-core`; `fakefish-jetkvm` and `fakefish-pikvm` build `FROM` it |

The IPMI image itself (`make build`) still copies `app/` directly and does not use `lib/` yet (F-052), so
building the core never touches the running `fakefish-micro1` / `fakefish-micro2` services.

# FakeFish for TNF fencing on IPMI-only BMCs

The ASRock Rack D1541D4I BMCs in micro1 and micro2 have no Redfish service. TNF fencing only accepts
`redfish+https://` addresses, so this directory provides a patched build of
[openshift-metal3/fakefish](https://github.com/openshift-metal3/fakefish) (upstream commit 526550a, kept in `upstream/`).
It translates Redfish calls into `ipmitool` commands.

## Changes from upstream (`patches/fakefish-tnf.patch`)
- **PowerState is read from the hardware.** `GET /redfish/v1/Systems/1` runs `status.sh`
  (`ipmitool chassis power status`) on every call. Upstream kept the state in memory and started it at `On`.
  A stale `Off` could make a fence `off` report success without ever powering the node off.
  If the BMC can't be queried, the response is 503, so a failed fence is visible.
- **Every ResetType is mapped explicitly:**
  - On and ForceOn → `poweron.sh`
  - ForceOff → `poweroff.sh`
  - GracefulShutdown → `gracefulshutdown.sh`
  - ForceRestart, GracefulRestart and PowerCycle → `restart.sh`
  - Any other ResetType → 400. Upstream powered off on anything that wasn't `On`.
- Each script has a 60 s timeout, including `bootfromcdonce.sh`.
- **The boot override follows `BootSourceOverrideMode`** (UEFI or Legacy); see below.
- The Manager DateTime format is fixed (it used `%M`, minutes, where the month `%m` belongs).
- **Virtual media state is recorded only after success.** `InsertMedia` and `EjectMedia` update `Inserted`/`Image` only after `mountcd.sh` or `unmountcd.sh` succeeds. Upstream set them before running the script, so a failed mount still reported `Inserted: true`. These scripts get a separate timeout, `FAKEFISH_MEDIA_TIMEOUT` (default 1800 s), because they download and copy a whole ISO.
- The base image is Fedora 42 instead of the end-of-life Fedora 35, with `ipmitool`, `libnfs-utils` (`nfs-cp`), `curl` and `gzip` added.

## IPMI scripts (`ipmi_scripts/` → `/opt/fakefish/custom_scripts`)
- The caller's Basic Auth credentials are passed straight to the BMC, so the BMC validates them.
- The password reaches `ipmitool` through `IPMI_PASSWORD` (the `-E` option), so it never appears in argv.
- `poweroff.sh`, `poweron.sh` and `restart.sh` return only after the BMC reports the target state, or fail after 30 s.
- **Fencing is a hard reset, never a power-button press (2026-11-22).** This BMC implements `ipmitool chassis power off` as a held power button. The OS logs `Power key pressed short` and starts a graceful shutdown in the ~4 s before power is cut. Both nodes did this during the 2026-11-22 fence race. So:
  - `poweroff.sh` (ForceOff, the first half of `fence_redfish`'s off/on reboot) first runs `chassis power reset`, which stops the OS at once with no ACPI event, then `chassis power off`, which then lands during POST.
  - `restart.sh` uses `chassis power reset` when the node is on, and `power on` when it is off.
  - Only `gracefulshutdown.sh` (GracefulShutdown) still sends `chassis power soft`.
  - Not yet verified on hardware. The next fence test should show no `Power key pressed` in the fenced node's `journalctl -b -1`.
- `mountcd.sh` and `unmountcd.sh` implement virtual media through the BMC's Remote Media feature (see below).
- `bootfromcdonce.sh` sets a one-time boot from CD-ROM. Redfish `PATCH /Systems/1` with a `Boot` override runs it. It follows `BootSourceOverrideMode`, which FakeFish passes as `BOOT_MODE`: `UEFI` runs `ipmitool chassis bootdev cdrom options=efiboot`, and `Legacy` runs `chassis bootdev cdrom` (BIOS/CSM). A PATCH without a mode reuses the last mode requested, which starts at `FAKEFISH_DEFAULT_BOOT_MODE` (default `UEFI`). Any other mode returns 400. `GET /Systems/1` reports the current mode and lists `UEFI` and `Legacy` as allowed values. Upstream always forced EFI.

## Virtual media (Redfish `VirtualMedia.InsertMedia` / `EjectMedia`)
These BMCs can't stream an image from a URL. They can mount an ISO from an NFS share by themselves ("Remote Media", driven through the web UI's RPCs). `ipmi_scripts/vmedia.sh` holds that logic, and `bin/bmc-vmedia.sh` (needs `.env`, see `.env.example`) uses the same library.

`InsertMedia {"Image": "http(s)://…/x.iso"}` runs `mountcd.sh <url>`, which:
1. Logs into the BMC web UI with the caller's credentials and stops any attached virtual CD.
2. Downloads the URL into the container.
3. Copies it with `nfs-cp` (NFSv3, no mount, no root) to `$VMEDIA_NFS_SERVER:$VMEDIA_NFS_EXPORT/$VMEDIA_NFS_SUBDIR/fakefish-<bmc-ip>.iso`. Each BMC gets its own fixed file name, which stays under the BMC's 32-character limit.
4. Enables Remote Media pointing at that directory, registers the file as the CD/DVD image (add or replace), and starts it. It retries the start for about a minute, because the BMC answers HAPI -2 right after a config change.
5. Returns 204 only when the BMC reports the CD attached (`START_FLAG 1`, `STATUS_FLAG 0`).

`EjectMedia` runs `unmountcd.sh`, which stops the virtual CD. The ISO stays on the share and is overwritten by the next insert.

Neither script touches power or boot order. A typical Redfish boot sequence is: `InsertMedia`, then `PATCH Systems/1` with a `Boot` override (`bootfromcdonce.sh`), then `ComputerSystem.Reset` (`On` or `ForceRestart`).

Settings come from the Quadlet files: `VMEDIA_NFS_SERVER` (from `.env`), `VMEDIA_NFS_EXPORT=/bootstuff`, `VMEDIA_NFS_SUBDIR=ocp/tnf`, and `FAKEFISH_DEFAULT_BOOT_MODE=UEFI` (briefly Legacy on 2026-11-20 while the CD-boot fall-through was investigated). The export must allow writes from this workstation (unprivileged source ports, since the container isn't root) and reads from both BMCs. A download plus copy of a 1 GB ISO takes a few minutes, and the HTTP request stays open that whole time. Flask's server is threaded, so fencing calls are still answered meanwhile. The BMC web UI's legacy TLS settings are in `ipmi_scripts/bmc-legacy-openssl.cnf`; `etc/bmc-legacy-openssl.cnf` is a symlink to it.

## Build and run
```
make build                    # localhost/fakefish-ipmi:latest (uses --network host; rootless slirp4netns is broken here)
make run-micro1 run-micro2    # ports 9201 and 9202, BMC addresses from .env
make stop
```
The service uses an ad-hoc self-signed TLS certificate, so set `certificateVerification: Disabled`.

## install-config fencing
```yaml
controlPlane:
  fencing:
    credentials:
    - hostname: micro1
      address: redfish+https://<fakefish-host>:9201/redfish/v1/Systems/1
      username: admin
      password: <bmc password>
      certificateVerification: Disabled
    - hostname: micro2
      address: redfish+https://<fakefish-host>:9202/redfish/v1/Systems/1
      username: admin
      password: <bmc password>
      certificateVerification: Disabled
```

## Verified (2026-11-19, read-only)
- Both instances report the real `PowerState` (On).
- Wrong credentials are rejected with 503.
- `ResetType: Nmi` is rejected with 400 and no script runs.

**Power actions (2026-11-20, micro1):** Redfish `Reset` `On` and `ForceOff` both returned 204, and `PowerState` followed the real chassis state each time (IPMI confirmed Off afterwards).

**Not yet tested:** running against `fence_redfish`, and anything on micro2.

## Verified virtual media (2026-11-20, micro1's BMC only, host powered off)
- `InsertMedia` with a 2.8 MB ISO served over HTTP returned 204 after 13 s. The BMC showed `fakefish-10-2-2-201.iso` attached, replacing a previously registered image (the oper 2 path). `GET …/VirtualMedia/Cd` showed `Inserted: true`.
- `EjectMedia` returned 204, the BMC showed the CD stopped, and the GET showed `Inserted: false`.
- Full-size test: the RHCOS 4.19.10 live ISO (1.32 GB) took 42 s for `InsertMedia` (download, NFS copy and attach). The copy on the share was byte-for-byte the same size, and fencing GETs answered in about 0.15 s throughout. `EjectMedia` worked.
- **Boot test (Redfish only):** `InsertMedia` with the RHCOS 4.19.10 ISO, then `PATCH Systems/1` with `Boot` (`Cd`, `Once`, `UEFI`), which IPMI showed as a valid one-time EFI CD/DVD override, then `Reset` `On`. The BIOS used the override (the flag cleared to "No override"), and the user saw the RHCOS live ISO boot on the console. The live image brought up `d0:50:99:c1:a7:3d` on switch port 21.
- Serial-over-LAN shows nothing from the firmware or the RHCOS live image, so use the console (or the network) to watch an install.
- Not tested: micro2's BMC.

## Persistent service
`make install` copies `quadlet/fakefish-micro{1,2}.container` to `~/.config/containers/systemd/` and starts them as user services (linger enabled, so they start at boot). `make status` / `make uninstall`. Rebuild with `make build` then `make install` to pick up a new image.
