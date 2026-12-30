package main

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// This measures the plan and the job ledger only, never throughput to a device.
func TestLargePlan(t *testing.T) {
	if os.Getenv("PHOTOBRIDGE_SCALE") != "1" {
		t.Skip("opt in to the 7,000-entry synthetic scan")
	}
	tmp := t.TempDir()
	src, dir := filepath.Join(tmp, "source"), filepath.Join(tmp, "state")
	fixtures := filepath.Join(tmp, "generated")
	if err := samples(fixtures); err != nil {
		t.Fatal(err)
	}
	original := filepath.Join(fixtures, "A 旅行", "海边.jpg")
	if err := os.Mkdir(src, 0700); err != nil {
		t.Fatal(err)
	}
	for n := 0; n < 7000; n++ {
		path := filepath.Join(src, fmt.Sprintf("照片 %04d.jpg", n))
		if err := os.Link(original, path); err != nil {
			t.Fatal(err)
		}
	}
	start := time.Now()
	if _, err := scan(src, dir, "offline"); err != nil {
		t.Fatal(err)
	}
	elapsed := time.Since(start)
	j, err := loadJob(dir)
	if err != nil {
		t.Fatal(err)
	}
	if len(j.Paths) != 7000 {
		t.Fatal("merged distinct paths")
	}
	out, err := summarize(dir, j, false, false)
	if err != nil {
		t.Fatal(err)
	}
	if out.Total != 7000 || out.Pending != 7000 || len(out.Albums) != 1 {
		t.Fatal("wrong job totals")
	}
	for _, album := range out.Albums {
		if album.Pending != 7000 {
			t.Fatal("wrong album total")
		}
	}
	t.Logf("7000 entries, 1 album, %d bytes, scan %v, reload + status %v", out.CandidateBytes, elapsed, time.Since(start)-elapsed)
}
