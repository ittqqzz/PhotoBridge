package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestUSBSelection(t *testing.T) {
	first := usbDevice{ID: 1, Fingerprint: "first"}
	other := usbDevice{ID: 2, Fingerprint: "other"}
	for _, tc := range []struct {
		available []usbDevice
		want      string
		id        uint32
		err       error
	}{
		{nil, "", 0, errNoDevice},
		{[]usbDevice{first}, "", 1, nil},
		{[]usbDevice{first, other}, "", 0, errMultiple},
		{[]usbDevice{first, other}, "other", 2, nil},
		{[]usbDevice{other}, "first", 0, errNoDevice},
	} {
		d, err := selectUSB(tc.available, tc.want)
		if !errors.Is(err, tc.err) || d.ID != tc.id {
			t.Fatal("unexpected device selection", d.ID, err)
		}
	}
}

func TestUSBJobCannotBeServedOverHTTP(t *testing.T) {
	tmp := t.TempDir()
	src := filepath.Join(tmp, "images")
	if err := samples(src); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(tmp, "state")
	if _, err := scan(filepath.Join(src, "A 旅行"), dir, "usb"); err != nil {
		t.Fatal(err)
	}
	j, err := loadJob(dir)
	if err != nil || j.Manifest.Mode != "usb" {
		t.Fatal("USB job did not round trip")
	}
	if err := serve(dir, j, 0); err == nil || err.Error() != "use usb for a wired job" {
		t.Fatal(err)
	}
	if err := runUSB(dir, j, usbOptions{testMux: "x.test-mux"}); err == nil || err.Error() != "invalid test transport" {
		t.Fatal(err)
	}
	s, it := setup(t)
	if err := runUSB(s.dir, s.j, usbOptions{}); err == nil || err.Error() != "scan with --mode usb for a wired device job" {
		t.Fatal(err)
	}
	r := receipt{Status: "verified", Attempt: 1, Stage: it.Source, Library: it.Source, Album: it.Route[len(it.Route)-1].ID, Member: true, OriginalName: true, Asset: "asset"}
	for _, n := range it.Route {
		r.CollectionIDs = append(r.CollectionIDs, n.ID)
	}
	if !r.valid(it, "usb") {
		t.Fatal("rejected valid proof")
	}
	r.Status = "simulated"
	if r.valid(it, "usb") {
		t.Fatal("accepted simulated proof")
	}
}

func TestUSBKeyAndBinding(t *testing.T) {
	key, err := parseUSBKey("00112233 44556677-8899aabb ccDDEEff")
	if err != nil || len(key) != 16 {
		t.Fatal(err)
	}
	if _, err := parseUSBKey("1234"); err == nil {
		t.Fatal("accepted short key")
	}
	tmp := t.TempDir()
	path := filepath.Join(tmp, "pair.key")
	if err := os.WriteFile(path, []byte("00112233445566778899aabbccddeeff"), 0600); err != nil {
		t.Fatal(err)
	}
	loaded, err := readUSBKey(path)
	if err != nil || !bytes.Equal(key, loaded) {
		t.Fatal(err)
	}
	if err := os.Chmod(path, 0644); err != nil {
		t.Fatal(err)
	}
	if _, err := readUSBKey(path); err == nil {
		t.Fatal("accepted public key file")
	}
	data, _ := json.Marshal(usbDevice{ID: 43, Fingerprint: "abcdef"})
	if string(data) != `{"device":"abcdef"}` {
		t.Fatal("exposed internal identifier")
	}
}
