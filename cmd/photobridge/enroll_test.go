package main

import (
	"bytes"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

func TestPairingCode(t *testing.T) {
	if code, e := normalizeCode(" k7m2q8\n"); e != nil || code != "K7M2Q8" {
		t.Fatal(code, e)
	}
	for _, v := range []string{"ABC", "1234567", "000000", "ABC$%#"} {
		if _, e := normalizeCode(v); e == nil {
			t.Fatal("accepted invalid input")
		}
	}
}
func TestSwiftEnroll(t *testing.T) {
	if os.Getenv("PHOTOBRIDGE_INTEGRATION") != "1" {
		t.Skip("run scripts/test.sh")
	}
	for _, scenario := range []string{"enroll", "wireless-enroll", "deny-enroll"} {
		for _, match := range []bool{false, true} {
			dir := t.TempDir()
			key := bytes.Repeat([]byte{23}, 16)
			keyPath := filepath.Join(dir, "fixture.key")
			if err := os.WriteFile(keyPath, key, 0600); err != nil {
				t.Fatal(err)
			}
			socket, err := net.Listen("tcp4", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			addr := socket.Addr().String()
			_, port, _ := net.SplitHostPort(addr)
			socket.Close()
			cmd := exec.Command("../../.local/offline", dir, keyPath, scenario, port)
			if err = cmd.Start(); err != nil {
				t.Fatal(err)
			}
			defer cmd.Process.Kill()
			var conn net.Conn
			for i := 0; i < 80; i++ {
				conn, err = net.DialTimeout("tcp4", addr, time.Second)
				if err == nil {
					break
				}
				time.Sleep(50 * time.Millisecond)
			}
			if err != nil {
				t.Fatal(err)
			}
			code := "K7M2Q8"
			if !match {
				code = "K7M2Q9"
			}
			var got []byte
			var compare string
			if scenario == "enroll" {
				got, err = enrollSession(conn, code)
			} else {
				got, err = enrollWithApproval(conn, code, func(check string) error { compare = check; return nil })
			}
			conn.Close()
			status := cmd.Wait()
			if match && scenario != "enroll" {
				phone, readErr := os.ReadFile(filepath.Join(dir, "comparison"))
				if readErr != nil || len(compare) != 6 || string(phone) != compare {
					t.Fatal("comparison mismatch", readErr)
				}
			}
			match = match && scenario != "deny-enroll"
			if match && (err != nil || !bytes.Equal(got, key) || status != nil) {
				t.Fatal("enroll failed", err, status)
			}
			if !match && (err == nil || len(got) > 0 || status == nil) {
				t.Fatal("accepted wrong code")
			}
		}
	}

}
func TestFinderMetadataOldAndNew(t *testing.T) {
	tmp := t.TempDir()
	root := filepath.Join(tmp, "A")
	if err := os.Mkdir(root, 0700); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{".DS_Store", ".localized", "valid.jpg"} {
		if err := os.WriteFile(filepath.Join(root, name), []byte("synthetic"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	dir := filepath.Join(tmp, "job")
	j, err := scan(root, dir, "usb")
	if err != nil || len(j.Manifest.Items) != 1 {
		t.Fatal("included Finder files", err)
	}
	id := randomID()
	j.Manifest.Items = append(j.Manifest.Items, item{ID: id, Name: ".DS_Store", Issue: "unsupported", Route: []node{j.Manifest.Album}})
	j.Paths[id] = ".DS_Store"
	path := filepath.Join(dir, "manifest.json")
	if err = save(path, j); err != nil {
		t.Fatal(err)
	}
	old, _ := os.ReadFile(path)
	parsed, err := loadJob(dir)
	if err != nil {
		t.Fatal(err)
	}
	report, err := summarize(dir, parsed, true, true)
	same, _ := os.ReadFile(path)
	if err != nil || report.Total != 1 || report.Failed != 0 || !bytes.Equal(old, same) {
		t.Fatal(report, err)
	}
}
