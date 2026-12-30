package main

import (
	"net"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

// Only the simulator harness calls this test. It always creates fresh samples,
// so no existing source can be scanned by simulating a user's answer.
func TestPrepareSimulatorFolder(t *testing.T) {
	base := os.Getenv("PHOTOBRIDGE_SIM_FIXTURE")
	if base == "" {
		t.Skip("run scripts/simulator.sh")
	}
	prepareFolderFixture(t, base, "simulator", os.Getenv("PHOTOBRIDGE_NESTED_ONLY") == "1")
}

func prepareFolderFixture(t *testing.T, base, mode string, nestedOnly bool) (string, *job) {
	t.Helper()
	out := filepath.Join(base, "samples")
	if err := samples(out); err != nil {
		t.Fatal(err)
	}
	root := filepath.Join(out, "B 家庭")
	if mode == "simulator" && os.Getenv("PHOTOBRIDGE_APPEND") == "1" {
		// Same filename, different bytes, plus an unchanged PNG.
		photo, err := os.ReadFile(filepath.Join(out, "A 旅行", "01相机.jpg"))
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(root, "海边.jpg"), photo, 0600); err != nil {
			t.Fatal(err)
		}
	}
	if nestedOnly {
		for _, name := range []string{"海边.jpg", "合照.png"} {
			if err := os.Rename(filepath.Join(root, name), filepath.Join(out, name)); err != nil {
				t.Fatal(err)
			}
		}
	}
	prompts := 0
	dir := filepath.Join(base, "job")
	j, err := scanWithDialog(root, dir, mode, func(script string) (string, error) {
		if script != confirmFolderScript {
			t.Fatal("unexpected prompt")
		}
		prompts++
		return "同意", nil
	})
	if err != nil || prompts != 1 {
		t.Fatal("expected one confirmation", err)
	}
	return dir, j
}

// Exercise the actual importer using only new fixtures. Only the modal's reply
// and the photo library are replaced. The shipping CLI has no consent switch.
func TestFirstLevelImport(t *testing.T) {
	if os.Getenv("PHOTOBRIDGE_INTEGRATION") != "1" {
		t.Skip("run scripts/test.sh")
	}
	for _, tc := range []struct {
		name     string
		clearTop bool
		count    int
	}{
		{"direct and nested", false, 2}, {"nested only", true, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			tmp := t.TempDir()
			dir, j := prepareFolderFixture(t, tmp, "offline", tc.clearTop)
			if len(j.Manifest.Items) != tc.count {
				t.Fatal("unexpected number of direct images")
			}
			s := newServer(dir, j)
			service := httptest.NewServer(s)
			defer service.Close()
			pair := filepath.Join(tmp, "pair.json")
			if err := save(pair, pairing{service.Listener.Addr().(*net.TCPAddr).Port, s.token, j.Manifest.Job}); err != nil {
				t.Fatal(err)
			}
			base := filepath.Join(tmp, "receiver")
			for pass := 0; pass < 2; pass++ {
				if pass == 1 {
					if err := save(filepath.Join(dir, "command.json"), command{ID: randomID(), Action: "retry"}); err != nil {
						t.Fatal(err)
					}
				}
				cmd := exec.Command("../../.local/offline", base, pair, "none")
				if output, err := cmd.CombinedOutput(); err != nil {
					t.Fatalf("importer: %v %s", err, output)
				}
				albums, err := filepath.Glob(filepath.Join(base, "files", "*.album"))
				if err != nil || len(albums) != 1 {
					t.Fatal("expected one album", albums)
				}
				var title string
				if read(albums[0], &title) != nil || title != "B 家庭" {
					t.Fatal("wrong title")
				}
				assets, err := filepath.Glob(filepath.Join(base, "files", "*.asset"))
				if err != nil || len(assets) != tc.count {
					t.Fatal("unexpected assets")
				}
				report, err := summarize(dir, j, true, true)
				if err != nil || report.Total != tc.count || report.Simulated != tc.count || len(report.Albums) != 1 {
					t.Fatal(report, err)
				}
			}
		})
	}
}
