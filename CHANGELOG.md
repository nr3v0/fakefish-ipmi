# Changelog

Semantic versioning: MAJOR for a change an existing deployment has to follow, MINOR for something new, PATCH
for a fix. The number is in `VERSION`.

## 0.2.3 (2026-12-12)

### Fixed
- A login the BMC refuses was answered with 503 instead of 401 on BMCs that give no reason: ipmitool then
  prints only "Unable to establish IPMI v2 / RMCP+ session", the same line as for a BMC that is not there.
  When that line appears, `ipmi_scripts/ipmi-probe.py` now sends the first, unauthenticated message of an
  IPMI session ("Get Channel Authentication Capabilities"). If the BMC answers it, the failure is reported
  as a rejected login (exit 3, so 401); if not, it stays 503. The probe carries no user name or password.

## 0.2.2 (2026-12-08)

### Security
- `unifi-pdu` is built with Go 1.27 (the standard library of 1.24 had six advisories rated high) and
  go-device-clients v0.2.1.

## 0.2.1 (2026-12-08)

### Added
- `unifi-pdu` honours `TLS_PIN=auto`: the UniFi controller's key is recorded at first contact and required from
  then on (go-device-clients v0.2.0).

## 0.2.0 (2026-12-08)

### Added
- `TLS_PIN=auto`: trust on first use for every HTTPS call the container makes with curl (`ff_tls`, `ff_curl` in
  the library; `tests/tls-test.sh`). Default `off`, as before.
- `.github/workflows/test.yml`: the tests run on every pull request and on pushes to `main`.
- `docs/core.md`: what every provider has in common, described once.
- In the shared library: `caller_verified` (the caller is checked before a PDU outlet is switched), `ff_ssh`,
  `media_head` and `ff_key_steps` (one key-name table for the shell providers).
- `lib/entrypoint.sh`: one entrypoint for every image (installs the optional SSH key).
- `VERSION`, the image label `org.opencontainers.image.version`, `PLATFORM=` for other architectures.

### Changed
- A boot macro that fails no longer makes the power action report a failure.
- The Makefile reads only `INSTANCES` from `.env`. The NFS settings and the default boot mode moved from the
  unit template to the per-machine env file (`quadlet/instance.env.example`): **set them there before
  installing a unit rendered from this version.**
- `make run` / `make stop` moved to `quadlet.mk`; the containers are named `fakefish-run-<name>`.

### Fixed
- An `Authorization` header that cannot be decoded is answered with 401, and a request without a JSON body
  with 400, instead of a 500.

### Removed
- `etc/bmc-legacy-openssl.cnf` (a copy of `ipmi_scripts/bmc-legacy-openssl.cnf`).

## 0.1.0

Everything before version numbers were kept. Images of that time were published as `latest` only.
