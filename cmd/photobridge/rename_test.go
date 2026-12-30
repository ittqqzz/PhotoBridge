//go:build darwin && cgo

package main

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"unicode/utf8"
)

func TestCollisionName(t *testing.T) {
	for _, name := range []string{"海边.2026.JpG", strings.Repeat("照", 83) + ".PNG"} {
		after, err := collisionName(name)
		if err != nil || !utf8.ValidString(after) || len(after) > 255 || filepath.Ext(after) != filepath.Ext(name) ||
			!regexp.MustCompile(`_[A-Z2-9]{6}\.`).MatchString(after) ||
			!strings.HasPrefix(name, after[:len(after)-7-len(filepath.Ext(after))]) {
			t.Fatalf("invalid alternate filename %q (%v)", after, err)
		}
	}
}

func TestRenameDoesNotOverwriteOrRepeat(t *testing.T) {
	for _, scenario := range []string{"occupied", "changed", "interrupted", "lost reply"} {
		t.Run(scenario, func(t *testing.T) {
			root, dir := t.TempDir(), filepath.Join(t.TempDir(), "job")
			src := filepath.Join(root, "海边.jpg")
			write := func(path, bytes string) {
				t.Helper()
				if err := os.WriteFile(path, []byte(bytes), 0600); err != nil {
					t.Fatal(err)
				}
			}
			check := func(path, want string) {
				t.Helper()
				if b, err := os.ReadFile(path); err != nil || string(b) != want {
					t.Fatalf("unexpected contents %q, %v", b, err)
				}
			}
			write(src, "source")
			j, err := scan(root, dir, "offline")
			if err != nil {
				t.Fatal(err)
			}
			it := j.Manifest.Items[0]
			plan := renamePlan{it.ID, it.Name, "海边_K7M2Q8.jpg"}
			dest := filepath.Join(root, plan.After)
			if err := save(filepath.Join(dir, "rename-"+it.ID+".json"), plan); err != nil {
				t.Fatal(err)
			}
			switch scenario {
			case "occupied":
				write(dest, "unrelated")
				if _, err = renameSource(dir, j, it.ID); err == nil {
					t.Fatal("replaced an existing destination")
				}
				check(src, "source")
				check(dest, "unrelated")
				return
			case "changed":
				write(src, "updated")
				if _, err = renameSource(dir, j, it.ID); err == nil {
					t.Fatal("renamed a different file")
				}
				check(src, "updated")
				return
			case "interrupted":
				// Crash after the disk rename, before manifest replacement.
				if err := os.Rename(src, dest); err != nil {
					t.Fatal(err)
				}
				j, err = refreshAlbum(dir, "", "", macDialog)
				if err != nil || len(j.Manifest.Items) != 1 || j.Paths[it.ID] != plan.After {
					t.Fatalf("failed to reconcile interrupted rename: %v", err)
				}
			case "lost reply":
				if _, err = renameSource(dir, j, it.ID); err != nil {
					t.Fatal(err)
				}
			}
			j, err = loadJob(dir)
			if err != nil {
				t.Fatal(err)
			}
			got, err := renameSource(dir, j, it.ID)
			if err != nil || got != plan.After || j.Manifest.Items[0].ID != it.ID {
				t.Fatalf("replay changed the item: %q %v", got, err)
			}
			check(dest, "source")
		})
	}
}
