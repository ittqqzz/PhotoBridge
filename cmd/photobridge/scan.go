package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"unicode/utf8"
)

type node struct {
	ID    string `json:"id"`
	Title string `json:"title"`
}
type digest struct {
	SHA  string `json:"sha256"`
	Size int64  `json:"size"`
}
type item struct {
	ID     string  `json:"id"`
	Name   string  `json:"name"`
	Route  []node  `json:"route"` // v2 always contains just the selected album
	Source *digest `json:"source,omitempty"`
	Issue  string  `json:"issue,omitempty"`
}

const manifestVersion = 2

type manifest struct {
	Album   node   `json:"album"`
	Version int    `json:"version"`
	Job     string `json:"job"`
	Mode    string `json:"mode"`
	Items   []item `json:"items"`
}
type job struct {
	// Local-only. A rejected capacity check can be followed by a smaller
	// selection without retaining items the phone has never been offered.
	Unsent   map[string]bool   `json:"unsent,omitempty"`
	Manifest manifest          `json:"manifest"`
	Root     string            `json:"root"`
	Paths    map[string]string `json:"paths"`
}

func randomID() string {
	b := make([]byte, 24)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return hex.EncodeToString(b)
}

func save(path string, v any) error {
	f, err := os.CreateTemp(filepath.Dir(path), ".saving-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if err = json.NewEncoder(f).Encode(v); err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(f.Name(), path)
}
func read(path string, v any) error {
	b, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return json.Unmarshal(b, v)
}

func openSource(root, rel string, dir bool) (*os.File, error) {
	if !filepath.IsLocal(rel) {
		return nil, errors.New("invalid relative path")
	}
	// macOS O_NOFOLLOW_ANY rejects symlinks in every path component at open.
	const noFollowAny = 0x20000000
	f, err := os.OpenFile(filepath.Join(root, rel), os.O_RDONLY|noFollowAny|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	st, err := f.Stat()
	if err != nil || (dir && !st.IsDir()) || (!dir && !st.Mode().IsRegular()) {
		f.Close()
		return nil, errors.New("unexpected file type")
	}
	return f, nil
}

func hashFile(f *os.File) (*digest, error) {
	before, err := f.Stat()
	if err != nil {
		return nil, err
	}
	h := sha256.New()
	n, err := io.Copy(h, f)
	if err != nil {
		return nil, err
	}
	after, err := f.Stat()
	if err != nil || before.Size() != n || after.Size() != n || !before.ModTime().Equal(after.ModTime()) {
		return nil, errors.New("source changed")
	}
	return &digest{hex.EncodeToString(h.Sum(nil)), n}, nil
}

func scan(source, state, mode string) (*job, error) {
	return scanWithDialog(source, state, mode, macDialog)
}

func checkAlbumSource(parent, source string) error {
	invalid := errors.New("只能选择父目录中的一级子文件夹作为相簿")
	if !filepath.IsAbs(parent) || !filepath.IsAbs(source) || filepath.Dir(source) != filepath.Clean(parent) {
		return invalid
	}
	resolved, err := filepath.EvalSymlinks(source)
	if err != nil || resolved != filepath.Clean(source) {
		return invalid
	}
	st, err := os.Lstat(source)
	if err != nil || !st.IsDir() {
		return invalid
	}
	return nil
}

func scanWithDialog(source, state, mode string, dialog folderDialog) (*job, error) {
	if mode != "offline" && mode != "simulator" && mode != "usb" {
		return nil, errors.New("mode must be offline, simulator or usb")
	}
	if source == "" {
		selected, err := dialog(chooseFolderScript)
		if err != nil {
			return nil, err
		}
		if selected == "" {
			return nil, errCanceled
		}
		source = selected
	}
	root, err := filepath.Abs(source)
	if err != nil {
		return nil, err
	}
	root, err = filepath.EvalSymlinks(root)
	if err != nil {
		return nil, err
	}
	st, err := os.Stat(root)
	if err != nil || !st.IsDir() {
		return nil, errors.New("source must be a directory")
	}
	parent, err := filepath.Abs(filepath.Dir(state))
	if err != nil {
		return nil, err
	}
	parent, err = filepath.EvalSymlinks(parent)
	if err != nil {
		return nil, errors.New("create job parent directory first")
	}
	// Use file identity as well as paths on case-insensitive volumes.
	for p := parent; ; p = filepath.Dir(p) {
		info, e := os.Stat(p)
		if e != nil {
			return nil, e
		}
		if os.SameFile(info, st) {
			return nil, errors.New("job must be outside source")
		}
		if filepath.Dir(p) == p {
			break
		}
	}
	// Read precisely one directory snapshot. No hashes, journal, device
	// connections or PhotoKit changes are allowed before explicit consent.
	entries, err := firstLevel(root, dialog)
	if err != nil {
		return nil, err
	}
	if current, e := os.Lstat(root); e != nil || !os.SameFile(st, current) {
		return nil, errors.New("所选文件夹已变更，请重新选择")
	}
	if err = os.Mkdir(state, 0700); err != nil {
		return nil, errors.New("job directory must be new")
	}
	album := node{randomID(), filepath.Base(root)}
	j := &job{
		Manifest: manifest{Version: manifestVersion, Job: randomID(), Mode: mode, Album: album, Items: []item{}},
		Root:     root, Paths: make(map[string]string),
	}
	for _, entry := range entries {
		j.addFile(entry)
	}
	if err = os.Mkdir(filepath.Join(state, "receipts"), 0700); err != nil {
		return nil, err
	}
	if err = save(filepath.Join(state, "manifest.json"), j); err != nil {
		return nil, err
	}
	logEvent(state, event{Event: "scan_complete"})
	return j, nil
}

func finderMetadata(name string) bool { return name == ".DS_Store" || name == ".localized" }

func firstLevel(root string, dialog folderDialog) ([]os.DirEntry, error) {
	d, err := openSource(root, ".", true)
	if err != nil {
		return nil, errors.New("cannot open directory safely")
	}
	entries, err := d.ReadDir(-1)
	d.Close()
	if err != nil {
		return nil, errors.New("cannot enumerate directory")
	}
	files := entries[:0]
	hasFolders := false
	for _, e := range entries {
		if e.IsDir() {
			hasFolders = true
			continue
		}
		if !utf8.ValidString(e.Name()) {
			return nil, errors.New("invalid UTF-8 filename")
		}
		if !finderMetadata(e.Name()) {
			files = append(files, e)
		}
	}
	if hasFolders {
		answer, err := dialog(confirmFolderScript)
		if err != nil {
			return nil, err
		}
		if answer != "同意" {
			return nil, errCanceled
		}
	}
	sort.Slice(files, func(i, k int) bool { return files[i].Name() < files[k].Name() })
	return files, nil
}

func (j *job) addFile(e os.DirEntry) {
	path := e.Name()
	route := []node{j.Manifest.Album}
	it := item{ID: randomID(), Name: e.Name(), Route: route}
	switch {
	case e.Type()&os.ModeSymlink != 0:
		it.Issue = "symlink"
	case !e.Type().IsRegular():
		it.Issue = "special_file"
	default:
		switch strings.ToLower(filepath.Ext(it.Name)) {
		case ".jpg", ".jpeg", ".png":
			f, err := openSource(j.Root, path, false)
			if err == nil {
				it.Source, err = hashFile(f)
				f.Close()
			}
			if err != nil {
				it.Issue = "source_unstable"
			}
		default:
			it.Issue = "unsupported"
		}
	}
	if it.Source != nil {
		if j.Unsent == nil {
			j.Unsent = make(map[string]bool)
		}
		j.Unsent[it.ID] = true
	}
	j.Paths[it.ID] = path
	j.Manifest.Items = append(j.Manifest.Items, it)
}

func loadJob(dir string) (*job, error) {
	var j job
	if err := read(filepath.Join(dir, "manifest.json"), &j); err != nil {
		return nil, err
	}
	if (j.Manifest.Version != 1 && j.Manifest.Version != manifestVersion) || (j.Manifest.Mode != "offline" && j.Manifest.Mode != "simulator" && j.Manifest.Mode != "usb") {
		return nil, fmt.Errorf("unknown job format")
	}
	if j.Manifest.Version == manifestVersion {
		album := j.Manifest.Album
		if len(album.ID) != 48 || album.Title != filepath.Base(j.Root) || album.Title == "" {
			return nil, errors.New("invalid selected album")
		}
	}
	for _, it := range j.Manifest.Items {
		if j.Manifest.Version == manifestVersion && (len(it.Route) != 1 || it.Route[0] != j.Manifest.Album ||
			j.Paths[it.ID] != it.Name || filepath.Base(it.Name) != it.Name || it.Name == ".") {
			return nil, errors.New("任务包含非第一层文件或其他相簿，已停止")
		}
		if len(it.ID) != 48 || len(it.Route) == 0 || !filepath.IsLocal(j.Paths[it.ID]) || (it.Issue == "" && it.Source == nil) {
			return nil, errors.New("invalid manifest")
		}
		if _, err := hex.DecodeString(it.ID); err != nil {
			return nil, errors.New("invalid item ID")
		}
	}
	// Correct v2 jobs created by older senders without rewriting history.
	if j.Manifest.Version == manifestVersion {
		items := j.Manifest.Items[:0]
		for _, it := range j.Manifest.Items {
			if it.Source == nil && it.Issue == "unsupported" && finderMetadata(it.Name) {
				delete(j.Paths, it.ID)
				continue
			}
			items = append(items, it)
		}
		j.Manifest.Items = items
	}
	return &j, nil
}
