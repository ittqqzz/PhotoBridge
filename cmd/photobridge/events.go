package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

// Human diagnostics are append-only. Atomic manifests, receipts and the
// receiver journal are authoritative for recovery, even when this log is full.
type event struct {
	At      string `json:"at"`
	Event   string `json:"event"`
	Item    string `json:"item,omitempty"`
	Status  string `json:"status,omitempty"`
	Reason  string `json:"reason,omitempty"`
	Attempt int    `json:"attempt,omitempty"`
	Bytes   int64  `json:"bytes,omitempty"`
}

func logEvent(dir string, entry event) {
	f, err := os.OpenFile(filepath.Join(dir, "events.jsonl"), os.O_CREATE|os.O_APPEND|os.O_WRONLY|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return
	}
	defer f.Close()
	entry.At = time.Now().UTC().Format(time.RFC3339Nano)
	_ = json.NewEncoder(f).Encode(entry)
}
