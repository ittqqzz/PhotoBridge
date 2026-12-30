package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestFolderPreflight(t *testing.T) {
	tmp := t.TempDir()
	root := filepath.Join(tmp, "假期 2026")
	sub := filepath.Join(root, ".hidden")
	if err := os.MkdirAll(sub, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "同名.jpg"), []byte("first"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(sub, "同名.jpg"), []byte("excluded"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(root, "另一个子目录"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(sub, 0000); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(sub, 0700)
	dir := filepath.Join(tmp, "job")
	for _, reply := range []string{"拒绝", "", "unexpected", "同意\n", "error"} {
		prompts := 0
		j, err := scanWithDialog(root, dir, "usb", func(script string) (string, error) {
			prompts++
			if script != confirmFolderScript {
				t.Fatal("unexpected dialog")
			}
			if reply == "error" {
				return "", errors.New("window not available")
			}
			return reply, nil
		})
		if j != nil || err == nil || prompts != 1 {
			t.Fatalf("invalid reply %q created a task or missed prompt", reply)
		}
		if _, e := os.Lstat(dir); !errors.Is(e, os.ErrNotExist) {
			t.Fatal("cancelled task left state")
		}
	}
	n := 0
	j, err := scanWithDialog("", dir, "usb", func(script string) (string, error) {
		n++
		if n == 1 && script == chooseFolderScript {
			return root + "/", nil
		}
		if n != 2 || script != confirmFolderScript {
			t.Fatal("unexpected dialog")
		}
		if _, e := os.Lstat(dir); !errors.Is(e, os.ErrNotExist) {
			t.Fatal("created state before confirmation")
		}
		// Hashing must occur only after the user's decision.
		return "同意", os.WriteFile(filepath.Join(root, "同名.jpg"), []byte("after approval"), 0600)
	})
	if err != nil {
		t.Fatal(err)
	}
	if n != 2 || len(j.Manifest.Items) != 1 || len(j.Paths) != 1 {
		t.Fatal("wrong scope")
	}
	it := j.Manifest.Items[0]
	if j.Paths[it.ID] != "同名.jpg" || it.Source.Size != int64(len("after approval")) || len(it.Route) != 1 ||
		it.Route[0].Title != "假期 2026" || it.Route[0] != j.Manifest.Album {
		t.Fatal("wrong direct file or album")
	}
	data, err := os.ReadFile(filepath.Join(dir, "manifest.json"))
	if err != nil || bytes.Contains(data, []byte(".hidden")) || bytes.Contains(data, []byte("另一个子目录")) {
		t.Fatal("ignored directory leaked")
	}
	s := newServer(dir, j)
	w := call(s, "GET", "/v1/manifest", s.token, "", "", nil)
	var plan manifest
	if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &plan) != nil || len(plan.Items) != 1 || plan.Album != it.Route[0] {
		t.Fatal("bad receiver plan")
	}
}

func TestNoSubfoldersAndPickerCancellation(t *testing.T) {
	tmp := t.TempDir()
	src := filepath.Join(tmp, "纯图片")
	if err := os.Mkdir(src, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(src, "notes.txt"), []byte("test"), 0600); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(tmp, "job")
	_, err := scanWithDialog("", dir, "offline", func(string) (string, error) { return "", nil })
	if !errors.Is(err, errCanceled) {
		t.Fatal("cancelled picker proceeded")
	}
	j, err := scanWithDialog(src, dir, "offline", func(string) (string, error) { t.Fatal("unexpected prompt"); return "", nil })
	if err != nil {
		t.Fatal(err)
	}
	s := newServer(dir, j)
	w := call(s, "GET", "/v1/manifest", s.token, "", "", nil)
	if strings.Contains(w.Body.String(), "notes.txt") || !strings.Contains(w.Body.String(), `"items":[]`) {
		t.Fatal("sent non-photo metadata")
	}
}

func TestOnlySubfolders(t *testing.T) {
	tmp := t.TempDir()
	root := filepath.Join(tmp, "只有子目录")
	if err := os.MkdirAll(filepath.Join(root, "empty"), 0700); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(tmp, "job")
	seen := false
	j, err := scanWithDialog(root, dir, "simulator", func(string) (string, error) { seen = true; return "同意", nil })
	if err != nil {
		t.Fatal(err)
	}
	out, err := summarize(dir, j, true, true)
	if err != nil || !seen || out.Total != 0 || len(out.Albums) != 1 || j.Manifest.Album.Title != "只有子目录" {
		t.Fatal("bad empty plan")
	}
}

func TestNestedPathRejectedOnReload(t *testing.T) {
	s, it := setup(t)
	j := s.j
	path := filepath.Join(s.dir, "manifest.json")
	j.Paths[it.ID] = "nested/" + it.Name
	if err := save(path, j); err != nil {
		t.Fatal(err)
	}
	if _, err := loadJob(s.dir); err == nil {
		t.Fatal("accepted nested path")
	}
	j.Paths[it.ID] = it.Name
	j.Manifest.Items[0].Route = append(it.Route, node{randomID(), "subfolder"})
	if err := save(path, j); err != nil {
		t.Fatal(err)
	}
	if _, err := loadJob(s.dir); err == nil {
		t.Fatal("accepted nested route")
	}
	j.Manifest.Version = 1
	if err := save(path, j); err != nil {
		t.Fatal(err)
	}
	if _, err := loadJob(s.dir); err != nil {
		t.Fatal("legacy report unavailable", err)
	}
	for _, cmd := range []string{"resume", "retry", "serve", "usb"} {
		if err := run([]string{cmd, "--job", s.dir}); err == nil || !strings.Contains(err.Error(), "旧版") {
			t.Fatal("legacy job was not blocked")
		}
	}
}

func TestSyncDeclineBeforeUSB(t *testing.T) {
	tmp := t.TempDir()
	root, dir := filepath.Join(tmp, "选定文件夹"), filepath.Join(tmp, "job")
	if err := os.MkdirAll(filepath.Join(root, "子目录"), 0700); err != nil {
		t.Fatal(err)
	}
	for _, source := range []bool{false, true} {
		args := []string{"sync", "--job", dir, "--key", filepath.Join(tmp, "missing.key")}
		if source {
			args = append(args, "--source", root)
		}
		picked, confirmed := 0, 0
		err := runWithDialog(args, func(script string) (string, error) {
			if script == chooseFolderScript {
				picked++
				return root, nil
			}
			if script != confirmFolderScript {
				t.Fatal("wrong dialog")
			}
			confirmed++
			return "拒绝", nil
		})
		if !errors.Is(err, errCanceled) || confirmed != 1 || (!source && picked != 1) || (source && picked != 0) {
			t.Fatal("wrong preflight order", err)
		}
		if _, e := os.Stat(dir); !errors.Is(e, os.ErrNotExist) {
			t.Fatal("created a task after refusal")
		}
	}
}

func TestAlbumParentGuard(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	parent := filepath.Join(base, "parent")
	child := filepath.Join(parent, "album")
	nested := filepath.Join(child, "nested")
	if err := os.MkdirAll(nested, 0700); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(parent, "link")
	if err := os.Symlink(parent, link); err != nil {
		t.Fatal(err)
	}
	if err := checkAlbumSource(parent, child); err != nil {
		t.Fatal(err)
	}
	job := filepath.Join(base, "private")
	for _, src := range []string{"", parent, nested, link, base, filepath.Join(parent, "missing")} {
		for _, command := range []string{"scan", "sync"} {
			args := []string{command, "--album-parent", parent, "--source", src, "--job", job, "--key", "unused"}
			err := runWithDialog(args, func(string) (string, error) { t.Fatal("unexpected picker or confirmation"); return "", nil })
			if err == nil || !strings.Contains(err.Error(), "一级子文件夹") {
				t.Fatal("accepted invalid selection", err)
			}
			if _, err = os.Stat(job); !os.IsNotExist(err) {
				t.Fatal("created task for invalid parent")
			}
		}
	}
}
