package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

type exportState struct {
	root, dir string
	Paths     map[string]string `json:"paths"`
}

type exportAlbumState struct {
	dir, stateDir string
	legacy        map[string]exportedAsset
}

type exportAssetState struct {
	Complete  *exportedAsset            `json:"complete,omitempty"`
	Resources map[string]exportResource `json:"resources"`
}

func (s *exportState) writeReport(name string, report exportReport) (string, error) {
	dir := filepath.Join(s.dir, "reports")
	if err := os.Mkdir(dir, 0700); err != nil && !errors.Is(err, os.ErrExist) {
		return "", err
	}
	output, err := openSource(dir, ".", true)
	if err != nil {
		return "", err
	}
	defer output.Close()
	return writeExportReport(output, name, report)
}

func exportStateKey(s string) string {
	digest := sha256.Sum256([]byte(s))
	return hex.EncodeToString(digest[:])
}

func directoryExportState(root, device string) (*exportState, error) {
	dir := root
	for _, name := range []string{".photobridge-export", exportStateKey(device)} {
		dir = filepath.Join(dir, name)
		if err := os.Mkdir(dir, 0700); err != nil && !errors.Is(err, os.ErrExist) {
			return nil, errExportOutput
		}
		checked, err := openSource(dir, ".", true)
		if err != nil {
			return nil, errExportOutput
		}
		checked.Close()
	}
	state := &exportState{root: root, dir: dir, Paths: make(map[string]string)}
	if err := readExportState(dir, "paths.json", state); err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	if state.Paths == nil {
		return nil, errExportOutput
	}
	return state, nil
}

func readExportState(dir, name string, v any) error {
	file, err := openSource(dir, name, false)
	if err != nil {
		return err
	}
	defer file.Close()
	return json.NewDecoder(io.LimitReader(file, 512<<20)).Decode(v)
}

// A v1 report had no asset revision or device binding. Use it only to find
// candidates. A fresh source digest is required before any v1 file can be reused.
func (s *exportState) legacyAlbums(ctx context.Context, albums []exportedAlbum) (map[string]exportedAlbum, error) {
	wanted := make(map[string]exportAlbum)
	for _, album := range albums {
		if s.Paths["album:"+album.ID] == "" {
			wanted[album.ID] = album.exportAlbum
		}
	}
	found := make(map[string]exportedAlbum)
	if len(wanted) == 0 {
		return found, nil
	}
	files, err := os.ReadDir(s.root)
	if err != nil {
		return nil, err
	}
	for i := len(files) - 1; i >= 0; i-- {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		name := files[i].Name()
		if !strings.HasPrefix(name, "PhotoBridge 导出报告 ") || !strings.HasSuffix(name, ".json") {
			continue
		}
		var report exportReport
		if readExportState(s.root, name, &report) != nil || report.Version != 1 {
			continue
		}
		for _, album := range report.Albums {
			target, ok := wanted[album.ID]
			// Only reuse the old path when it still corresponds to this
			// hierarchy and the exported path still exists.
			if !ok || !sameExportHierarchy(target, album.exportAlbum) || !safeExportRelative(album.Path) {
				continue
			}
			dir, err := openSource(s.root, album.Path, true)
			if err != nil {
				continue
			}
			dir.Close()
			if previous, exists := found[album.ID]; !exists || len(previous.Assets) < len(album.Assets) {
				found[album.ID] = album
			}
		}
	}
	return found, nil
}

func sameExportHierarchy(a, b exportAlbum) bool {
	if a.Title != b.Title || len(a.Folders) != len(b.Folders) {
		return false
	}
	for i, folder := range a.Folders {
		if folder != b.Folders[i] {
			return false
		}
	}
	return true
}

func safeExportRelative(path string) bool {
	return filepath.IsLocal(path) && filepath.Clean(path) == path && path != "." &&
		strings.Split(path, string(filepath.Separator))[0] != ".photobridge-export"
}

func pathInUse(paths map[string]string, key, path string) bool {
	for id, value := range paths {
		if key != id && value == path {
			return true
		}
	}
	return false
}

func (s *exportState) bindAlbum(album *exportedAlbum, old exportedAlbum) (*exportAlbumState, error) {
	parent := s.root
	legacy := make(map[string]exportedAsset)
	var inherited []string
	if safeExportRelative(old.Path) {
		inherited = strings.Split(old.Path, string(filepath.Separator))
		if len(inherited) != len(album.Folders)+1 {
			inherited = nil
		}
	}
	bind := func(key, title string, depth int) error {
		rel := s.Paths[key]
		if rel == "" && inherited != nil {
			candidate := filepath.Join(inherited[:depth+1]...)
			if filepath.Dir(filepath.Join(s.root, candidate)) == parent && !pathInUse(s.Paths, key, candidate) {
				rel = candidate
			}
		}
		if rel == "" {
			dir, err := makeExportDir(parent, title)
			if err != nil {
				return err
			}
			rel, _ = filepath.Rel(s.root, dir)
		}
		if !safeExportRelative(rel) {
			return errExportOutput
		}
		dir, err := openSource(s.root, rel, true)
		if errors.Is(err, os.ErrNotExist) && filepath.Dir(filepath.Join(s.root, rel)) == parent {
			if err := os.Mkdir(filepath.Join(s.root, rel), 0700); err != nil {
				return err
			}
			dir, err = openSource(s.root, rel, true)
		}
		if err != nil {
			return err
		}
		defer dir.Close()
		s.Paths[key] = rel
		parent = dir.Name()
		return nil
	}
	for i, folder := range album.Folders {
		if err := bind("folder:"+folder.ID, folder.Title, i); err != nil {
			return nil, errExportOutput
		}
	}
	key := "album:" + album.ID
	if err := bind(key, album.Title, len(album.Folders)); err != nil {
		return nil, errExportOutput
	}
	album.Path = s.Paths[key]
	if album.Path == old.Path {
		for _, asset := range old.Assets {
			legacy[asset.ID] = asset
		}
	}
	dir := filepath.Join(s.dir, exportStateKey(album.ID))
	if err := os.Mkdir(dir, 0700); err != nil && !errors.Is(err, os.ErrExist) {
		return nil, errExportOutput
	}
	checked, err := openSource(dir, ".", true)
	if err != nil {
		return nil, errExportOutput
	}
	checked.Close()
	if len(legacy) > 0 {
		if err := save(filepath.Join(dir, "legacy.json"), legacy); err != nil {
			return nil, errExportOutput
		}
	} else if err := readExportState(dir, "legacy.json", &legacy); err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, errExportOutput
	}
	if err := save(filepath.Join(s.dir, "paths.json"), s); err != nil {
		return nil, errExportOutput
	}
	return &exportAlbumState{dir: parent, stateDir: dir, legacy: legacy}, nil
}

func (s *exportAlbumState) load(id string) (exportAssetState, error) {
	var record exportAssetState
	err := readExportState(s.stateDir, exportStateKey(id)+".json", &record)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return record, errExportOutput
	}
	if record.Resources == nil {
		record.Resources = make(map[string]exportResource)
	}
	return record, nil
}

func (s *exportAlbumState) save(id string, record exportAssetState) error {
	if err := save(filepath.Join(s.stateDir, exportStateKey(id)+".json"), record); err != nil {
		return errExportOutput
	}
	return nil
}

func exportResourceKey(index int, resource exportResource) string {
	return strconv.Itoa(index) + "\x00" + strconv.Itoa(resource.Type) + "\x00" + resource.Name + "\x00" + resource.Source.SHA
}

func verifyExportResource(dir string, resource exportResource) bool {
	if resource.Error != "" || resource.Path == "" || resource.Path != filepath.Base(resource.Path) ||
		resource.Source == nil || resource.Received == nil || resource.Readback == nil ||
		*resource.Received != *resource.Source || *resource.Readback != *resource.Source {
		return false
	}
	f, err := openSource(dir, resource.Path, false)
	if err != nil {
		return false
	}
	defer f.Close()
	digest, err := hashFile(f)
	return err == nil && *digest == *resource.Source
}
