// unifi-pdu reads and switches one outlet of a UniFi PDU. Shared by every FakeFish provider.
//
//	unifi-pdu status          print On or Off (relay state the PDU reports)
//	unifi-pdu watts           print the outlet's power draw
//	unifi-pdu on|off|cycle    switch the outlet and wait until the PDU reports it
//	unifi-pdu list            print every outlet of the PDU
//
// Environment:
//
//	UNIFI_URL          controller, e.g. https://unifi.example.lan
//	UNIFI_API_KEY      a UniFi Network API key (the only login supported), or
//	UNIFI_API_KEY_FILE a file holding it; /run/secrets/unifi_api_key is read when neither is set.
//	                   The key is only ever supplied at run time: nothing is built into the image.
//	UNIFI_SITE         default "default"
//	UNIFI_VERIFY_TLS   1/true to verify the controller certificate against the system's CAs
//	TLS_PIN            auto: trust on first use. The controller's key is recorded in
//	                   FAKEFISH_LOCK_DIR at the first connection (tls-pin-<host>_<port>) and
//	                   required from then on. Ignored when UNIFI_VERIFY_TLS is set.
//	PDU                the PDU's MAC, controller name or IP   (PDU_MAC is accepted too)
//	PDU_OUTLET         outlet index on that PDU               (MY_DEVICE_ID is accepted too)
//	PDU_CYCLE_SECONDS  off time for "cycle", default 10
//	PDU_VERIFY_SECONDS how long to wait for the PDU to report a switch, default 20
//	UNIFI_DRY_RUN      1/true: say what a switch would do and change nothing
//	FAKEFISH_LOCK_DIR  directory for the per-PDU lock. Share it between the containers that use
//	                   the same PDU (a common volume), or they cannot see each other's lock.
//
// The controller stores all outlets of a PDU as one list, so a change is read-modify-write.
// Two things keep concurrent instances from losing each other's change: a lock per PDU held
// across the write, and a check afterwards that re-applies the change if the outlet did not
// end up in the requested state.
//
// The controller code is the unifi package of github.com/nr3v0/go-device-clients;
// this file adds only the command line, the lock and the verification.
package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/nr3v0/go-device-clients/unifi"
)

const usage = `usage: unifi-pdu status|watts|on|off|cycle|list
needs UNIFI_URL, UNIFI_API_KEY (or UNIFI_API_KEY_FILE), PDU and (except for list) PDU_OUTLET in the environment`

// Where a podman or Kubernetes secret named unifi_api_key lands when mounted as a file.
var defaultKeyFile = "/run/secrets/unifi_api_key"

// Exit codes: 1 failure, 2 usage, 3 the controller rejected the API key.
type exitErr struct {
	code int
	msg  string
}

func (e exitErr) Error() string { return e.msg }

func fail(format string, a ...any) error { return exitErr{1, fmt.Sprintf(format, a...)} }

type app struct {
	env    func(string) string
	out    io.Writer
	errw   io.Writer
	poll   time.Duration // pause between checks after a switch
	second time.Duration // length of one configured "second" (shortened in tests)
	client *unifi.Client
	ref    string
	outlet int
}

func (a *app) get(names ...string) string {
	for _, n := range names {
		if v := a.env(n); v != "" {
			return v
		}
	}
	return ""
}

func (a *app) seconds(name string, def int) time.Duration {
	n, err := strconv.Atoi(a.get(name))
	if err != nil || n < 0 {
		n = def
	}
	return time.Duration(n) * a.second
}

func truthy(v string) bool {
	switch strings.ToLower(v) {
	case "1", "true", "yes", "on":
		return true
	}
	return false
}

func norm(s string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(s) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func onOff(on bool) string {
	if on {
		return "On"
	}
	return "Off"
}

// pdu returns the one PDU that PDU names.
func (a *app) pdu(ctx context.Context) (unifi.PDU, error) {
	pdus, err := a.client.PDUs(ctx)
	if err != nil {
		if strings.Contains(err.Error(), "API key rejected") {
			return unifi.PDU{}, exitErr{3, err.Error()}
		}
		return unifi.PDU{}, exitErr{1, err.Error()}
	}
	var found []unifi.PDU
	for _, p := range pdus {
		if p.Matches(a.ref) {
			found = append(found, p)
		}
	}
	if len(found) != 1 {
		return unifi.PDU{}, fail("%d PDUs match %q on the controller; expected exactly one", len(found), a.ref)
	}
	return found[0], nil
}

func (a *app) readOutlet(ctx context.Context) (unifi.PDU, unifi.Outlet, error) {
	p, err := a.pdu(ctx)
	if err != nil {
		return p, unifi.Outlet{}, err
	}
	o, ok := p.Outlet(a.outlet)
	if !ok {
		return p, o, fail("%s has no outlet %d", p.Name, a.outlet)
	}
	return p, o, nil
}

// apply sets the outlet and returns once the PDU reports the requested state.
func (a *app) apply(ctx context.Context, want bool) error {
	wait := a.seconds("PDU_VERIFY_SECONDS", 20)
	for attempt := 1; attempt <= 3; attempt++ {
		p, o, err := a.readOutlet(ctx)
		if err != nil {
			return err
		}
		if o.Relay == want && attempt == 1 {
			return nil
		}
		if truthy(a.get("UNIFI_DRY_RUN")) {
			fmt.Fprintf(a.errw, "dry run: would set %s outlet %d (%s) relay_state=%t\n", p.Name, a.outlet, o.Name, want)
			return nil
		}
		if err := a.client.SetRelay(ctx, p.ID, a.outlet, want); err != nil {
			return exitErr{1, err.Error()}
		}
		for deadline := time.Now().Add(wait); time.Now().Before(deadline); {
			time.Sleep(a.poll)
			if _, o, err := a.readOutlet(ctx); err == nil && o.Relay == want {
				return nil
			}
		}
		fmt.Fprintf(a.errw, "unifi-pdu: outlet %d not %s after %s (attempt %d of 3)\n", a.outlet, strings.ToLower(onOff(want)), wait, attempt)
	}
	return fail("outlet %d did not switch %s", a.outlet, strings.ToLower(onOff(want)))
}

func (a *app) lock() (func(), error) {
	dir := a.get("FAKEFISH_LOCK_DIR")
	if dir == "" {
		dir = os.TempDir()
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, fail("lock directory: %v", err)
	}
	f, err := os.OpenFile(filepath.Join(dir, "unifi-pdu-"+norm(a.ref)+".lock"), os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return nil, fail("lock file: %v", err)
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX); err != nil {
		f.Close()
		return nil, fail("lock: %v", err)
	}
	return func() { f.Close() }, nil
}

func (a *app) run(args []string) error {
	if len(args) != 1 {
		return exitErr{2, usage}
	}
	cmd := args[0]
	switch cmd {
	case "status", "watts", "on", "off", "cycle", "list":
	default:
		return exitErr{2, usage}
	}
	if a.ref = a.get("PDU", "PDU_MAC"); a.ref == "" {
		return fail("PDU is not set (MAC, name or IP of the PDU)")
	}
	url := a.get("UNIFI_URL")
	if url == "" {
		return fail("UNIFI_URL is not set")
	}
	key := a.get("UNIFI_API_KEY")
	if key == "" {
		file := a.get("UNIFI_API_KEY_FILE")
		if file == "" {
			file = defaultKeyFile
		}
		if b, err := os.ReadFile(file); err == nil {
			key = strings.TrimSpace(string(b))
		} else if a.get("UNIFI_API_KEY_FILE") != "" {
			return fail("UNIFI_API_KEY_FILE: %v", err)
		}
	}
	if key == "" {
		if a.get("UNIFI_USERNAME") != "" {
			return fail("UNIFI_API_KEY is not set. Logging in with UNIFI_USERNAME and UNIFI_PASSWORD is no longer supported: create an API key in UniFi Network (Settings, Control Plane, Integrations)")
		}
		return fail("no API key: set UNIFI_API_KEY or UNIFI_API_KEY_FILE, or mount a secret at %s", defaultKeyFile)
	}
	// The client adds /proxy/network itself; accept a URL that already has it.
	url = strings.TrimSuffix(strings.TrimRight(url, "/"), "/proxy/network")
	c, err := unifi.New(url, key, a.get("UNIFI_SITE", "SITE"), truthy(a.get("UNIFI_VERIFY_TLS")))
	if err != nil {
		return exitErr{1, err.Error()}
	}
	if !truthy(a.get("UNIFI_VERIFY_TLS")) && strings.EqualFold(a.get("TLS_PIN"), "auto") {
		dir := a.get("FAKEFISH_LOCK_DIR")
		if dir == "" {
			dir = os.TempDir()
		}
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return fail("TLS_PIN: %v", err)
		}
		c.PinTLS(dir)
	}
	a.client = c
	ctx := context.Background()

	if cmd == "list" {
		p, err := a.pdu(ctx)
		if err != nil {
			return err
		}
		for _, o := range p.Outlets {
			w := "-"
			if o.Metered {
				w = strconv.FormatFloat(o.Watts, 'f', -1, 64)
			}
			fmt.Fprintf(a.out, "%2d  %-3s  %6s W  %s\n", o.Index, onOff(o.Relay), w, o.Name)
		}
		return nil
	}
	n, err := strconv.Atoi(a.get("PDU_OUTLET", "MY_DEVICE_ID"))
	if err != nil {
		return fail("PDU_OUTLET is not set to an outlet number")
	}
	a.outlet = n
	switch cmd {
	case "status":
		_, o, err := a.readOutlet(ctx)
		if err != nil {
			return err
		}
		fmt.Fprintln(a.out, onOff(o.Relay))
		return nil
	case "watts":
		_, o, err := a.readOutlet(ctx)
		if err != nil {
			return err
		}
		fmt.Fprintln(a.out, strconv.FormatFloat(o.Watts, 'f', -1, 64))
		return nil
	}
	unlock, err := a.lock()
	if err != nil {
		return err
	}
	defer unlock()
	if cmd == "cycle" {
		if err := a.apply(ctx, false); err != nil {
			return err
		}
		time.Sleep(a.seconds("PDU_CYCLE_SECONDS", 10))
		return a.apply(ctx, true)
	}
	return a.apply(ctx, cmd == "on")
}

func main() {
	a := &app{env: os.Getenv, out: os.Stdout, errw: os.Stderr, poll: 2 * time.Second, second: time.Second}
	if err := a.run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "unifi-pdu: "+err.Error())
		var e exitErr
		if errors.As(err, &e) {
			os.Exit(e.code)
		}
		os.Exit(1)
	}
}
