package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// fake is a stand-in UniFi controller with two PDUs. A PUT of outlet_overrides changes the
// relay state the next read reports, unless ignorePuts says to drop it first.
type fake struct {
	mu         sync.Mutex
	relay      map[int]bool
	puts       []map[string]any
	ignorePuts int
}

func (f *fake) server(t *testing.T) *httptest.Server {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /proxy/network/api/s/default/stat/device", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-API-KEY") != "key" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		f.mu.Lock()
		defer f.mu.Unlock()
		dev := map[string]any{"_id": "pdu1", "name": "USP PDU Pro - Mini", "mac": "02:00:5e:00:53:47", "ip": "192.0.2.151", "state": 1,
			"outlet_overrides": []map[string]any{{"name": "node-1", "index": 8, "relay_state": f.relay[8], "cycle_enabled": false}},
			"outlet_table": []map[string]any{
				{"index": 1, "relay_state": f.relay[1], "name": "USB Outlet 1"},
				{"index": 8, "relay_state": f.relay[8], "name": "node-1", "outlet_power": "43.279"},
				{"index": 9, "relay_state": f.relay[9], "name": "spare", "outlet_power": "0.000"}}}
		other := map[string]any{"_id": "pdu2", "name": "Rack PDU", "mac": "02:00:5e:00:53:99", "ip": "192.0.2.152", "state": 1,
			"outlet_table": []map[string]any{{"index": 1, "relay_state": true, "name": "x"}}}
		json.NewEncoder(w).Encode(map[string]any{"meta": map[string]any{"rc": "ok"}, "data": []any{map[string]any{"_id": "sw", "name": "Switch"}, dev, other}})
	})
	mux.HandleFunc("PUT /proxy/network/api/s/default/rest/device/{id}", func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		json.NewDecoder(r.Body).Decode(&body)
		f.mu.Lock()
		defer f.mu.Unlock()
		f.puts = append(f.puts, body)
		if r.PathValue("id") != "pdu1" {
			t.Errorf("PUT went to %s", r.PathValue("id"))
		}
		if f.ignorePuts > 0 {
			f.ignorePuts--
		} else {
			for _, ov := range body["outlet_overrides"].([]any) {
				m := ov.(map[string]any)
				f.relay[int(m["index"].(float64))] = m["relay_state"].(bool)
			}
		}
		io.WriteString(w, `{"meta":{"rc":"ok"},"data":[]}`)
	})
	ts := httptest.NewTLSServer(mux)
	t.Cleanup(ts.Close)
	return ts
}

// run executes one command against the fake and returns stdout, stderr and the exit code.
func run(t *testing.T, f *fake, cmd string, env map[string]string) (string, string, int) {
	t.Helper()
	ts := f.server(t)
	e := map[string]string{"UNIFI_URL": ts.URL, "UNIFI_API_KEY": "key", "PDU": "USP PDU Pro - Mini", "PDU_OUTLET": "8",
		"FAKEFISH_LOCK_DIR": t.TempDir(), "PDU_VERIFY_SECONDS": "3", "PDU_CYCLE_SECONDS": "1"}
	for k, v := range env {
		e[k] = v
	}
	var out, errw bytes.Buffer
	a := &app{env: func(k string) string { return e[k] }, out: &out, errw: &errw, poll: time.Millisecond, second: 10 * time.Millisecond}
	code := 0
	if err := a.run([]string{cmd}); err != nil {
		errw.WriteString(err.Error())
		code = 1
		var x exitErr
		if errors.As(err, &x) {
			code = x.code
		}
	}
	return strings.TrimSpace(out.String()), errw.String(), code
}

func newFake() *fake { return &fake{relay: map[int]bool{1: true, 8: true, 9: false}} }

// TLS_PIN=auto records the controller's key in the lock folder at first contact; without it
// nothing is written there by a read.
func TestTLSPin(t *testing.T) {
	pins := func(dir string) int {
		m, _ := filepath.Glob(filepath.Join(dir, "tls-pin-*"))
		return len(m)
	}
	off, on := t.TempDir(), t.TempDir()
	if out, _, code := run(t, newFake(), "status", map[string]string{"FAKEFISH_LOCK_DIR": off}); out != "On" || code != 0 || pins(off) != 0 {
		t.Fatalf("without TLS_PIN: %q %d, %d pin files", out, code, pins(off))
	}
	if out, e, code := run(t, newFake(), "status", map[string]string{"FAKEFISH_LOCK_DIR": on, "TLS_PIN": "auto"}); out != "On" || code != 0 || pins(on) != 1 {
		t.Fatalf("TLS_PIN=auto: %q %q %d, %d pin files", out, e, code, pins(on))
	}
}

func TestReads(t *testing.T) {
	f := newFake()
	if out, _, code := run(t, f, "status", nil); out != "On" || code != 0 {
		t.Fatalf("status = %q, %d", out, code)
	}
	if out, _, _ := run(t, f, "status", map[string]string{"PDU_OUTLET": "9"}); out != "Off" {
		t.Fatalf("status of outlet 9 = %q", out)
	}
	if out, _, _ := run(t, f, "watts", nil); out != "43.279" {
		t.Fatalf("watts = %q", out)
	}
	out, _, _ := run(t, f, "list", map[string]string{"PDU_OUTLET": ""})
	if lines := strings.Split(out, "\n"); len(lines) != 3 || !strings.Contains(lines[1], "On") || !strings.Contains(lines[1], "node-1") || !strings.Contains(lines[0], "- W") {
		t.Fatalf("list = %q", out)
	}
	if len(f.puts) != 0 {
		t.Fatal("a read command wrote to the controller")
	}
}

func TestPDUReferences(t *testing.T) {
	for _, ref := range []string{"usppdupro-mini", "02:00:5E:00:53:47", "02005e005347", "192.0.2.151"} {
		if out, e, code := run(t, newFake(), "status", map[string]string{"PDU": ref}); out != "On" || code != 0 {
			t.Errorf("PDU=%s: %q %q %d", ref, out, e, code)
		}
	}
	if _, e, code := run(t, newFake(), "status", map[string]string{"PDU": "nope"}); code != 1 || !strings.Contains(e, "0 PDUs match") {
		t.Errorf("unknown PDU: %q %d", e, code)
	}
	if _, e, code := run(t, newFake(), "status", map[string]string{"PDU_OUTLET": "4"}); code != 1 || !strings.Contains(e, "no outlet 4") {
		t.Errorf("unknown outlet: %q %d", e, code)
	}
}

func TestSwitch(t *testing.T) {
	f := newFake()
	if _, e, code := run(t, f, "off", nil); code != 0 || f.relay[8] || len(f.puts) != 1 {
		t.Fatalf("off: %q %d relay=%v puts=%d", e, code, f.relay[8], len(f.puts))
	}
	if !f.relay[1] {
		t.Fatal("another outlet changed")
	}
	if _, _, code := run(t, f, "off", nil); code != 0 || len(f.puts) != 1 {
		t.Fatalf("off when already off wrote again (puts=%d)", len(f.puts))
	}
	if _, _, code := run(t, f, "on", nil); code != 0 || !f.relay[8] || len(f.puts) != 2 {
		t.Fatalf("on: relay=%v puts=%d", f.relay[8], len(f.puts))
	}
	// An outlet without an override entry gets one appended, with its name kept.
	if _, _, code := run(t, f, "on", map[string]string{"PDU_OUTLET": "9"}); code != 0 || !f.relay[9] {
		t.Fatalf("on for outlet 9 failed")
	}
	last := f.puts[len(f.puts)-1]["outlet_overrides"].([]any)
	if m := last[len(last)-1].(map[string]any); m["name"] != "spare" || m["index"].(float64) != 9 {
		t.Fatalf("appended override = %v", m)
	}
}

func TestCycle(t *testing.T) {
	f := newFake()
	if _, e, code := run(t, f, "cycle", nil); code != 0 || !f.relay[8] || len(f.puts) != 2 {
		t.Fatalf("cycle: %q %d relay=%v puts=%d", e, code, f.relay[8], len(f.puts))
	}
}

func TestReappliesALostWrite(t *testing.T) {
	f := newFake()
	f.ignorePuts = 1
	_, e, code := run(t, f, "off", map[string]string{"PDU_VERIFY_SECONDS": "1"})
	if code != 0 || f.relay[8] || len(f.puts) != 2 || !strings.Contains(e, "attempt 1 of 3") {
		t.Fatalf("re-apply: %q %d relay=%v puts=%d", e, code, f.relay[8], len(f.puts))
	}
	f = newFake()
	f.ignorePuts = 99
	if _, e, code := run(t, f, "off", map[string]string{"PDU_VERIFY_SECONDS": "1"}); code != 1 || !strings.Contains(e, "did not switch off") || len(f.puts) != 3 {
		t.Fatalf("stuck outlet: %q %d puts=%d", e, code, len(f.puts))
	}
}

func TestDryRun(t *testing.T) {
	f := newFake()
	_, e, code := run(t, f, "off", map[string]string{"UNIFI_DRY_RUN": "1"})
	if code != 0 || len(f.puts) != 0 || !f.relay[8] || !strings.Contains(e, "would set USP PDU Pro - Mini outlet 8 (node-1) relay_state=false") {
		t.Fatalf("dry run: %q %d puts=%d", e, code, len(f.puts))
	}
}

func TestConfigErrors(t *testing.T) {
	f := newFake()
	if _, e, code := run(t, f, "status", map[string]string{"UNIFI_API_KEY": "wrong"}); code != 3 || !strings.Contains(e, "rejected") {
		t.Errorf("bad key: %q %d", e, code)
	}
	if _, e, code := run(t, f, "status", map[string]string{"UNIFI_API_KEY": "", "UNIFI_USERNAME": "u"}); code != 1 || !strings.Contains(e, "no longer supported") {
		t.Errorf("user/password only: %q %d", e, code)
	}
	if _, _, code := run(t, f, "status", map[string]string{"PDU": ""}); code != 1 {
		t.Errorf("missing PDU: %d", code)
	}
	if _, _, code := run(t, f, "status", map[string]string{"PDU_OUTLET": "x"}); code != 1 {
		t.Errorf("bad outlet: %d", code)
	}
	if _, _, code := run(t, f, "bogus", nil); code != 2 {
		t.Errorf("usage: %d", code)
	}
}

func TestKeyFromFile(t *testing.T) {
	f := newFake()
	file := t.TempDir() + "/key"
	os.WriteFile(file, []byte("key\n"), 0o600)
	if out, e, code := run(t, f, "status", map[string]string{"UNIFI_API_KEY": "", "UNIFI_API_KEY_FILE": file}); out != "On" || code != 0 {
		t.Errorf("key file: %q %q %d", out, e, code)
	}
	if _, e, code := run(t, f, "status", map[string]string{"UNIFI_API_KEY": "", "UNIFI_API_KEY_FILE": file + "x"}); code != 1 || !strings.Contains(e, "UNIFI_API_KEY_FILE") {
		t.Errorf("missing key file: %q %d", e, code)
	}
	defer func(old string) { defaultKeyFile = old }(defaultKeyFile)
	defaultKeyFile = file
	if out, _, code := run(t, f, "status", map[string]string{"UNIFI_API_KEY": ""}); out != "On" || code != 0 {
		t.Errorf("default secret file: %q %d", out, code)
	}
	defaultKeyFile = file + "x"
	if _, e, code := run(t, f, "status", map[string]string{"UNIFI_API_KEY": ""}); code != 1 || !strings.Contains(e, "no API key") {
		t.Errorf("no key at all: %q %d", e, code)
	}
}

func TestURLWithProxySuffix(t *testing.T) {
	f := newFake()
	ts := f.server(t)
	e := map[string]string{"UNIFI_URL": ts.URL + "/proxy/network/", "UNIFI_API_KEY": "key", "PDU": "02005e005347", "PDU_OUTLET": "8"}
	var out bytes.Buffer
	a := &app{env: func(k string) string { return e[k] }, out: &out, errw: io.Discard, poll: time.Millisecond, second: time.Millisecond}
	if err := a.run([]string{"status"}); err != nil || strings.TrimSpace(out.String()) != "On" {
		t.Fatalf("status = %q, %v", out.String(), err)
	}
}
