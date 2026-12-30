package main

import (
	"crypto/rand"
	"errors"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"unicode/utf8"
)

type renamePlan struct {
	ID     string `json:"id"`
	Before string `json:"before"`
	After  string `json:"after"`
}

func collisionName(name string) (string, error) {
	const alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
	ext := filepath.Ext(name)
	stem := strings.TrimSuffix(name, ext)
	for len(stem)+len(ext)+7 > 255 {
		_, n := utf8.DecodeLastRuneInString(stem)
		if n == 0 {
			return "", errors.New("invalid filename")
		}
		stem = stem[:len(stem)-n]
	}
	var suffix [6]byte
	for i := range suffix {
		n, err := rand.Int(rand.Reader, big.NewInt(int64(len(alphabet))))
		if err != nil {
			return "", err
		}
		suffix[i] = alphabet[n.Int64()]
	}
	return stem + "_" + string(suffix[:]) + ext, nil
}

// Acknowledged receipts are immutable. A rename request is allowed only
// after a staged transfer and an explicit, rolled-back filename collision.
// The intent is persisted first so retrying a lost reply uses the same name.
func renameSource(dir string, j *job, id string) (string, error) {
	invalid := errors.New("cannot safely rename this source")
	var it *item
	for i := range j.Manifest.Items {
		if j.Manifest.Items[i].ID == id {
			it = &j.Manifest.Items[i]
			break
		}
	}
	if it == nil || it.Source == nil || j.Manifest.Version != manifestVersion {
		return "", invalid
	}
	planPath := filepath.Join(dir, "rename-"+id+".json")
	var plan renamePlan
	err := read(planPath, &plan)
	if err == nil {
		if plan.ID != id || !filepath.IsLocal(plan.After) || filepath.Base(plan.After) != plan.After || plan.After == plan.Before {
			return "", invalid
		}
		if it.Name == plan.After {
			return plan.After, nil
		}
		if it.Name != plan.Before {
			return "", invalid
		}
	} else if errors.Is(err, os.ErrNotExist) {
		name, err := collisionName(it.Name)
		if err != nil {
			return "", err
		}
		plan = renamePlan{id, it.Name, name}
	} else {
		return "", err
	}
	r, err := current(dir, *it, j.Manifest.Mode)
	if err != nil || r.done() || r.Asset != "" {
		return "", invalid
	}
	folder, err := openSource(j.Root, ".", true)
	if err != nil {
		return "", err
	}
	defer folder.Close()
	matches := func(name string) bool {
		f, err := openSource(j.Root, name, false)
		if err != nil {
			return false
		}
		defer f.Close()
		d, e := hashFile(f)
		st, fs := f.Stat()
		entry, ls := os.Lstat(filepath.Join(j.Root, name))
		cur, cs := os.Lstat(j.Root)
		parent, ps := folder.Stat()
		return e == nil && *d == *it.Source && fs == nil && ls == nil && os.SameFile(st, entry) && cs == nil && ps == nil && os.SameFile(cur, parent)
	}
	if _, e := os.Lstat(filepath.Join(j.Root, plan.Before)); errors.Is(e, os.ErrNotExist) {
		// The process stopped between the exclusive rename and manifest save.
		if _, e := os.Stat(planPath); e != nil || !matches(plan.After) {
			return "", invalid
		}
	} else {
		if !matches(plan.Before) {
			return "", invalid
		}
		if err := save(planPath, plan); err != nil {
			return "", err
		}
		if err := exclusiveRename(folder.Fd(), plan.Before, plan.After); err != nil {
			return "", err
		}
		if !matches(plan.After) {
			return "", invalid
		}
	}
	it.Name = plan.After
	j.Paths[id] = plan.After
	if err := save(filepath.Join(dir, "manifest.json"), j); err != nil {
		return "", err
	}
	logEvent(dir, event{Event: "mac_name_conflict_resolved", Item: id})
	return plan.After, nil
}
