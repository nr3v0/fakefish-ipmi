# The shared core: what every FakeFish provider has in common

The providers (`fakefish-ipmi`, `fakefish-jetkvm`, `fakefish-nanokvm`, `fakefish-pikvm`, `fakefish-supermicro`)
build FROM one base image, `fakefish-core`, made in this repository (`make core`): the Redfish app (`app/`), the
script library (`lib/`) and the UniFi PDU helper (`cmd/unifi-pdu`). This page describes that common part once.
Each provider's README covers only what is particular to its device.

## Settings

| Variable | Values | Meaning |
|---|---|---|
| `POWER_BACKEND` | per provider (`dc`, `atx`, `pdu`, `none`) | How power is switched and read. The provider README lists what it accepts and its default |
| `STATUS_PROBE` | `ping:<addr>`, `tcp:<addr>:<port>`, `fixed:On`, `fixed:Off` | With `POWER_BACKEND=none`: how `PowerState` is guessed. Unset means `GET Systems/1` returns 503 |
| `RESTART_OFF_SECONDS` | seconds | Off time during a restart |
| `BOOT_ONCE_STRATEGY` | `passive` (default), `macro` | See "Boot once from CD" |
| `BOOT_MACRO` | a name, default `default` | Which macro `macro` plays |
| `FAKEFISH_LOCK_DIR` | a directory | Where locks, and the record of the last accepted caller, live. Mount one shared volume here in every container that uses the same PDU |
| `FAKEFISH_SCRIPT_TIMEOUT` | seconds | Time allowed for a power, status or boot script |
| `FAKEFISH_MEDIA_STATE` | `memory` | Do not ask the device what is mounted; report what FakeFish mounted |
| `TLS_PIN` | `off` (default), `auto` | See "TLS: trust on first use" |
| `IS_DEBUG` | `true` | Debug logging from the scripts |

## Who may do what

FakeFish keeps no user list. The caller's Redfish Basic Auth is handed to the device, and the device decides:
a script exits **3** when the device rejects the user name or password, and FakeFish answers **401**. Any other
failure exits 1 (400, or 503 for a status read). A header that cannot be decoded is answered with 401.

Some actions do not use the caller's login at all, because they use something the instance holds itself: a PDU
outlet (the instance's UniFi key) or keys sent over the instance's SSH key. Before any of those, the library
asks the device whether it accepts the caller (`caller_check` in the provider), and refuses the action if it
does not. Reading an outlet's state needs no login.

A device that is powered from the outlet it controls cannot answer while the outlet is off. For that case the
library remembers a fingerprint of the last login the device accepted (in `FAKEFISH_LOCK_DIR`, never the
password itself); a caller that matches it may switch the outlet. `PDU_ALLOW_UNVERIFIED=true` lets any caller
through when the device does not answer: only for a network where every caller is trusted.

## TLS: trust on first use

KVMs, BMCs and lab web servers have self-signed certificates, so there is no CA to check them against, and
collecting their certificates by hand is not something anybody keeps up.

- `TLS_PIN=off` (default): certificates are not checked at all.
- `TLS_PIN=auto`: the first time an instance contacts an `https://` host, it records the SHA-256 of that host's
  public key in `FAKEFISH_LOCK_DIR` (`tls-pin-<host>_<port>`, one line in the form curl's `--pinnedpubkey` takes).
  From then on a host that presents another key is refused, and the log names the file. After a certificate
  was replaced on purpose, delete that one file; the next contact records the new key.

This covers the calls the container makes itself with curl: to the device (NanoKVM, kvmd, Supermicro and AMI
BMCs) and to the server an ISO is fetched from. It is what SSH does with `known_hosts`: the first contact is
not protected, every later one is. Keep `FAKEFISH_LOCK_DIR` on a volume, or the record is lost with the
container. A device that makes a new certificate at every start cannot be pinned: leave it `off`. An ISO URL
that redirects to another host fails under `auto`: give the final URL.

The Go helpers do the same with the same files (`tlspin` in go-device-clients): `unifi-pdu` pins the UniFi
controller, so the API key is not sent to another server, and `jetkvmctl` pins a JetKVM reached over `https://`.
`UNIFI_VERIFY_TLS=true` (a certificate from a CA the system trusts) takes precedence over the pin.

## UniFi PDU outlet (`POWER_BACKEND=pdu`)

`unifi-pdu status|watts|on|off|cycle|list` (`/opt/fakefish/bin/unifi-pdu` in the images) is the single helper
every provider uses. It is a small Go program in the core.

| Variable | Meaning |
|---|---|
| `UNIFI_URL` | Controller, e.g. `https://unifi.example.lan` |
| `UNIFI_API_KEY` | A UniFi Network API key, supplied at run time (never built into the image). Or `UNIFI_API_KEY_FILE`, or a secret mounted at `/run/secrets/unifi_api_key` |
| `UNIFI_SITE` | Default `default` |
| `PDU` | The PDU's MAC, controller name or IP |
| `PDU_OUTLET` | Outlet index |
| `UNIFI_VERIFY_TLS` | `true` to verify the controller certificate |
| `UNIFI_DRY_RUN` | `1` prints what a switch would do and changes nothing |
| `PDU_ALLOW_UNVERIFIED` | See "Who may do what" |

A switch takes a lock per PDU, rewrites only its own outlet's entry, then waits until the PDU reports the new
relay state, re-applying up to three times if another writer undid it.

## Boot once from CD

Only a real BMC can set a one-time override. For KVMs, `bootfromcdonce.sh` follows `BOOT_ONCE_STRATEGY`:

- **`passive`**: does nothing. Put the USB CD ahead of the disk in the firmware boot order once, and mounting
  the ISO is what boots it. Also right for a blank disk.
- **`macro`**: *arms* a key macro. It is not played yet, because the caller sends its own `Reset` next.
  `poweron.sh` or `restart.sh` plays it right after the next real power-on, then disarms it. A macro that
  fails is logged; the power action itself still reports success, because the machine is on.

A macro is chosen by name with `BOOT_MACRO` and looked up as `<name>.sh` or `<name>.env`, first in the
provider's `custom_scripts/macros/`, then in the shared `lib/macros/`:

- **`<name>.env`** sets variables for the built-in sequence. Any of them can also be set on the instance,
  which wins over the profile.

  | Variable | `default` profile | Step |
  |---|---|---|
  | `BOOT_MACRO_START_DELAY_MS` | 2000 | wait after power-on |
  | `BOOT_MACRO_ENTER_KEY`, `_ENTER_COUNT`, `_ENTER_INTERVAL_MS` | `KpDelete`, 6, 1500 | hammer the key that opens setup or the boot menu |
  | `BOOT_MACRO_MENU_DELAY_MS` | 5000 | wait for the menu to draw |
  | `BOOT_MACRO_NAV_KEYS`, `_NAV_INTERVAL_MS` | `Left Up Up`, 300 | move to the CD entry |
  | `BOOT_MACRO_CONFIRM_DELAY_MS`, `_CONFIRM_KEYS`, `_CONFIRM_INTERVAL_MS` | 1000, `Enter Enter`, 500 | confirm |

- **`<name>.sh`** is a script for anything else. It is sourced with `hid_sequence`, `sleep_ms`, `log_info`
  and `BOOT_MODE` available: `hid_sequence wait:1500 F12x8 wait:3000 Down Enter`.

Shipped profiles: `default`, `f11-first-entry` and `example-script` (the last two are templates, not tried on
any machine).

### Key tokens

One table for every provider (`ff_key_steps` in `lib/fakefish-lib.sh`; the JetKVM's Go client has the same
table, and a test in `fakefish-jetkvm` compares the two):

| Token | Meaning |
|---|---|
| `Enter`, `Esc`, `Backspace`, `Tab`, `Space`, `Insert`, `Delete`, `Home`, `End`, `PageUp`, `PageDown`, `Up`, `Down`, `Left`, `Right`, `F1`-`F12`, `KpEnter`, `KpDelete`, letters, digits | a key |
| `0xNN` | a raw USB HID usage ID, exactly two hex digits (`0x63`) |
| `Ctrl+Alt+Delete` | a chord: `Ctrl`, `Shift`, `Alt`, `Meta` and `RCtrl`, `RShift`, `RAlt`, `RMeta` |
| `Downx3` | the same press three times |
| `wait:1500` | a pause in milliseconds |

An unknown token stops the sequence before anything is sent.

### Screen checks

A macro on timing alone sends its navigation keys whether or not the menu appeared: into a login prompt, if
the machine booted its disk instead. With a check the macro looks at the screen between the two halves:

| Variable | Meaning |
|---|---|
| `BOOT_MACRO_MENU_CHECK` | Checked after the enter keys. The navigation keys are only sent once it passes; otherwise the macro fails and sends nothing more |
| `BOOT_MACRO_MENU_TIMEOUT_MS` | How long to wait for it, default 20000 |
| `BOOT_MACRO_RESULT_CHECK` | Checked after the confirm keys; the macro fails if it does not pass |
| `BOOT_MACRO_RESULT_TIMEOUT_MS` | How long to wait for it, default 60000 |

A check is `bright:<n>` (mean screen brightness, 0 to 255, at least n), `dark:<n>` (at most n) or
`text:<regex>` (the text on the screen matches, case ignored). A `.sh` macro can call
`wait_for_screen <check> [timeout-ms]` itself. Both are off unless set. Which kinds a device can answer is in
its provider's README.

## Media state

`mediastatus.sh` prints what the device has attached as the virtual CD, or nothing. FakeFish runs it for
`GET VirtualMedia/Cd`, so the answer is right after a container restart and after a change made on the device
itself. `FAKEFISH_MEDIA_STATE=memory` turns that off.

## SSH to the device

Providers that reach their KVM as root over SSH (ISO copy, frame grab, key macro) use one helper, `ff_ssh`.
The key comes from a podman secret mounted as `fakefish_ssh_key`, or from `FAKEFISH_SSH_KEY`; the image's
entrypoint (`lib/entrypoint.sh`) installs it at start. Without a key those features report that it is missing;
everything else works.

## Running it

The same in every provider repository (`quadlet.mk`, `quadlet/`). Machines come from `INSTANCES` in `.env`:
`"<name>=<device address>=<port> ..."`.

```sh
cp .env.example .env
make run                  # throw-away containers named fakefish-run-<name>, to try something
make stop                 # remove them

make render               # one Quadlet unit per machine in out/, from quadlet/*.container.tpl (envsubst)
make diff                 # compare with the installed units
make install              # copy to ~/.config/containers/systemd/, restart the user services
make status
make uninstall
```

Each machine gets a rootless user unit `fakefish-<name>.service` that publishes its port, shares a lock folder
with the other instances on the host, and reads its settings from `~/.config/fakefish/fakefish-<name>.env`
(created from `quadlet/instance.env.example` on the first install; edit it, then restart the unit). `make run`
reads the same file when it exists; pass secrets and other podman options with `RUN_FLAGS`. An installed unit
that differs from the rendered one is not replaced unless you pass `FORCE=1`. `make install` refuses to run when
a podman secret named in the template is missing: create it, or delete that line. With linger enabled the
units start at boot. For a registry image set `IMAGE=<registry>/<org>/fakefish-...` on the make command line and
uncomment `AutoUpdate=registry` in the template.

A container started with `make run` is not a deployment: it is gone when it stops.

## Versions and releases

Each repository has a `VERSION` file (semantic versioning: `MAJOR.MINOR.PATCH`) and a `CHANGELOG.md`.

- **MAJOR**: a setting, a script's contract or a Redfish answer changes so that an existing deployment has to
  be changed with it.
- **MINOR**: something new that existing deployments can ignore.
- **PATCH**: a fix.

The number is written into the image as the label `org.opencontainers.image.version` (`make version` prints
it). An image is published as `v<VERSION>` and as `latest`; a number that has been published is never reused
for different contents. `PLATFORM=linux/arm64` on `make build` builds for another architecture (the build host
needs `qemu-user-static`).

`.github/workflows/release.yml` runs when a tag `vX.Y.Z` is pushed: it checks that the tag matches `VERSION`,
tests, builds the image and pushes it with that tag. By default it pushes to `ghcr.io/<owner>` with the
workflow's own token and does not touch `latest`. Repository variables change that: `REGISTRY`, `RUNNER` (a
registry that is not reachable from the internet needs a self-hosted runner), `PUSH_LATEST=true`, and the
secrets `REGISTRY_USER` / `REGISTRY_PASSWORD`. The workflow has not run yet.
