package main

import (
	"errors"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func TestWirelessIsolation(t *testing.T) {
	for _, ip := range []string{"", "127.0.0.1", "localhost", "8.8.8.8", "0.0.0.0", "224.0.0.1", "::1", "192.168.1.1:80"} {
		if _, err := wifiAddress(ip, false); !errors.Is(err, errLink) {
			t.Errorf("accepted %s", ip)
		}
	}
	if addr, err := wifiAddress("127.0.0.1", true); err != nil || addr != "127.0.0.1:29844" {
		t.Fatal(addr, err)
	}
	if _, err := wifiAddress("192.168.1.8", true); err == nil {
		t.Fatal("test could leave loopback")
	}
	s, _ := setup(t)
	opts := usbOptions{device: "synthetic", wifi: "127.0.0.1", testWifi: true}
	s.j.Manifest.Mode = "usb"
	if err := runWifi(s.dir, s.j, opts); err == nil {
		t.Fatal("device accepted test endpoint")
	}
	s.j.Manifest.Mode = "simulator"
	opts.testWifi = false
	if err := runWifi(s.dir, s.j, opts); err == nil {
		t.Fatal("simulator accepted production transport")
	}
	if err := run([]string{"usb-devices", "--wifi", "192.168.1.1"}); err == nil {
		t.Fatal("silently ignored wifi")
	}
	if len(probeID) != 48 {
		t.Fatal("old receivers require a 48-byte identifier")
	}
}

func TestStoragePlanAndTransport(t *testing.T) {
	s, it := setup(t)
	r, err := summarize(s.dir, s.j, false, false)
	if err != nil || r.PendingBytes != r.CandidateBytes || r.LargestPending < it.Source.Size || r.PendingBytes == 0 || r.Transport != "" {
		t.Fatal("bad plan", err)
	}
	if err = save(s.dir+"/transport.json", "wifi"); err != nil {
		t.Fatal(err)
	}
	r, err = summarize(s.dir, s.j, false, false)
	if err != nil || r.Transport != "wifi" {
		t.Fatal("transport missing", err)
	}
}

func TestShrinkUnsentPlan(t *testing.T) {
	root := t.TempDir()
	source := filepath.Join(root, "source")
	dir := filepath.Join(root, "task")
	if err := os.Mkdir(source, 0700); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(source, "A.jpg")
	write := func(name string, size int) {
		if err := os.WriteFile(name, make([]byte, size), 0600); err != nil {
			t.Fatal(err)
		}
	}
	write(file, 1000)
	if _, err := scan(source, dir, "usb"); err != nil {
		t.Fatal(err)
	}
	refresh := func(size int64) *job {
		j, err := refreshAlbum(dir, "", "", macDialog)
		if err != nil {
			t.Fatal(err)
		}
		r, err := summarize(dir, j, false, false)
		if err != nil || r.PendingBytes != size {
			t.Fatalf("expected %d pending, got %d (%v)", size, r.PendingBytes, err)
		}
		return j
	}
	write(file, 300)
	j := refresh(300)
	s := newServer(dir, j)
	request := httptest.NewRequest("GET", "/v1/manifest", nil)
	request.Header.Set("Authorization", "Bearer "+s.token)
	response := httptest.NewRecorder()
	s.ServeHTTP(response, request)
	if response.Code != 200 {
		t.Fatal(response.Code)
	}
	if err := os.Remove(file); err != nil {
		t.Fatal(err)
	}
	refresh(300) // offered IDs must remain recoverable after a lost reply
	second := filepath.Join(source, "B.jpg")
	write(second, 500)
	refresh(800)
	if err := os.Remove(second); err != nil {
		t.Fatal(err)
	}
	refresh(300)
}
