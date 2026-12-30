package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
)

// Refresh an existing album without losing any receipt, device binding or
// reservation. An unchanged file keeps its original ID. A new version gets
// a new ID, even when the original filename did not change.
func refreshAlbum(dir, source, parent string, dialog folderDialog) (*job, error) {
	lock, err := lockJob(dir)
	if err != nil {
		return nil, err
	}
	defer lock.Close()
	j, err := loadJob(dir)
	if err != nil {
		return nil, err
	}
	if j.Manifest.Version != manifestVersion {
		return nil, errors.New("旧版任务仅供查看")
	}
	if source != "" && filepath.Clean(source) != j.Root {
		return nil, errors.New("任务与所选目录不匹配")
	}
	if parent != "" {
		if err := checkAlbumSource(parent, j.Root); err != nil {
			return nil, err
		}
	}
	before, err := os.Lstat(j.Root)
	if err != nil || !before.IsDir() {
		return nil, errors.New("原目录已不可用")
	}
	entries, err := firstLevel(j.Root, dialog)
	if err != nil {
		return nil, err
	}
	after, err := os.Lstat(j.Root)
	if err != nil || !os.SameFile(before, after) {
		return nil, errors.New("所选文件夹已变更，请重新选择")
	}
	// Recover only renames already completed on disk. Never start a rename on rescan.
	files, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	for _, f := range files {
		if !strings.HasPrefix(f.Name(), "rename-") || !strings.HasSuffix(f.Name(), ".json") {
			continue
		}
		var plan renamePlan
		if err := read(filepath.Join(dir, f.Name()), &plan); err != nil {
			return nil, err
		}
		if f.Name() != "rename-"+plan.ID+".json" || j.Paths[plan.ID] != plan.Before || plan.Before == "" {
			continue
		}
		if _, e := os.Lstat(filepath.Join(j.Root, plan.Before)); errors.Is(e, os.ErrNotExist) {
			if _, err := renameSource(dir, j, plan.ID); err != nil {
				return nil, err
			}
		}
	}
	type identity struct {
		Name   string
		Digest digest
	}
	seen := make(map[identity]bool)
	present := make(map[identity]bool)
	// Keep old photo evidence even when the Mac file is no longer present.
	// Scan-only issues are recalculated from the current direct children.
	old := j.Manifest.Items
	j.Manifest.Items = make([]item, 0, len(old))
	for _, it := range old {
		if it.Source == nil {
			delete(j.Paths, it.ID)
			continue
		}
		seen[identity{it.Name, *it.Source}] = true
		j.Manifest.Items = append(j.Manifest.Items, it)
	}
	for _, e := range entries {
		j.addFile(e)
		n := len(j.Manifest.Items) - 1
		it := j.Manifest.Items[n]
		if it.Source == nil {
			continue
		}
		signature := identity{it.Name, *it.Source}
		present[signature] = true
		if seen[signature] {
			delete(j.Unsent, it.ID)
			delete(j.Paths, it.ID)
			j.Manifest.Items = j.Manifest.Items[:n]
		}
	}
	kept := j.Manifest.Items[:0]
	for _, it := range j.Manifest.Items {
		if j.Unsent[it.ID] && it.Source != nil && !present[identity{it.Name, *it.Source}] {
			delete(j.Paths, it.ID)
			delete(j.Unsent, it.ID)
			continue
		}
		kept = append(kept, it)
	}
	j.Manifest.Items = kept
	if err := save(filepath.Join(dir, "manifest.json"), j); err != nil {
		return nil, err
	}
	logEvent(dir, event{Event: "refresh_complete"})
	return j, nil
}
