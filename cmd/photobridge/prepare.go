package main

import (
	"errors"
	"path/filepath"
	"slices"
	"strings"
)

func inspectSource(root string, it *item) {
	f, err := openSource(root, it.Name, false)
	if err != nil {
		it.Issue = "source_unstable"
		return
	}
	defer f.Close()
	it.Type = imageType(f)
	if it.Type == "" {
		// Keep undecodable JPEG/PNG candidates in the offline fault tests.
		// The device gate below rejects unknown content before any payload.
		switch strings.ToLower(filepath.Ext(it.Name)) {
		case ".jpg", ".png", ".jpeg":
		default:
			it.Issue = "unsupported"
			return
		}
	}
	it.Source, err = hashFile(f)
	if err != nil {
		it.Issue = "source_unstable"
	}
}

func (c command) includes(id string) bool {
	return c.Action != "retry-selected" || slices.Contains(c.Only, id)
}

func formatsSet(formats []string) map[string]bool {
	types := make(map[string]bool)
	for _, t := range formats {
		if t != "" && t != "com.adobe.pdf" && len(t) < 256 {
			types[t] = true
		}
	}
	return types
}

// Prepare a new command under the job lock. Old scan-only failures have no
// digest or iPhone journal. Promote only the requested rows in place.
// Receipt-backed retries keep their original ID and phone reservation.
func prepare(dir, source, formats, failed string, dialog folderDialog) error {
	lock, err := lockJob(dir)
	if err != nil {
		return err
	}
	defer lock.Close()
	j, err := loadJob(dir)
	if err != nil {
		return err
	}
	if source != "" && filepath.Clean(source) != j.Root {
		return errors.New("任务与所选目录不匹配")
	}
	allow := formatsSet(strings.Split(formats, ","))
	if len(allow) == 0 {
		return errUpgrade
	}
	c := command{ID: randomID(), Action: "retry"}
	if failed != "" {
		c.Action = "retry-selected"
		// Confirm scope even on retry, but never enqueue new filenames.
		if _, err = firstLevel(j.Root, dialog); err != nil {
			return err
		}
	}
	plan := report{}
	found := false
	for n := range j.Manifest.Items {
		it := &j.Manifest.Items[n]
		if failed != "" && failed != "all" && it.ID != failed {
			continue
		}
		prior, e := current(dir, *it, j.Manifest.Mode)
		if e != nil {
			return e
		}
		if prior.done() || (failed != "" && prior.Status != "failed") {
			continue
		}
		found = true
		if prior.Status == "failed" {
			if prior.Asset != "" || it.Issue == "symlink" || it.Issue == "special_file" {
				continue
			}
			fresh := item{ID: it.ID, Name: it.Name, Route: it.Route, Retrying: true}
			inspectSource(j.Root, &fresh)
			if fresh.Source == nil {
				if it.Source == nil {
					*it = fresh
				} else {
					it.Issue = fresh.Issue
				}
				continue
			}
			if it.Source != nil && *it.Source != *fresh.Source {
				// Never substitute changed bytes for an offered version.
				it.Issue = "source_changed"
				continue
			}
			if it.Source == nil {
				if j.Unsent == nil {
					j.Unsent = map[string]bool{}
				}
				j.Unsent[it.ID] = true
			}
			*it = fresh
		}
		if it.Source == nil {
			continue
		}
		if it.Type == "" {
			it.Type = detectStoredType(j, *it)
		}
		if !allow[it.Type] && prior.Asset == "" && (prior.Status == "failed" || prior.Reason == "no_receipt") {
			it.Issue = "unsupported_format"
			if it.Type == "" {
				it.Issue = "bad_image"
			}
			continue
		}
		if failed != "" {
			c.Only = append(c.Only, it.ID)
		}
		if it.Source.Size < 0 || it.Source.Size > 1<<63-1-plan.PendingBytes {
			return errSpace
		}
		plan.PendingBytes += it.Source.Size
		plan.LargestPending = max(plan.LargestPending, it.Source.Size)
		plan.Total++
	}
	if failed != "" && !found {
		return errors.New("所选失败项已变化，请刷新后重试")
	}
	if err = save(filepath.Join(dir, "manifest.json"), j); err != nil {
		return err
	}
	if err = save(filepath.Join(dir, "command.json"), c); err != nil {
		return err
	}
	logEvent(dir, event{Event: c.Action})
	return printJSON(plan)
}

func detectStoredType(j *job, it item) string {
	f, err := openSource(j.Root, it.Name, false)
	if err != nil {
		return ""
	}
	defer f.Close()
	return imageType(f)
}

// The authenticated receiver is authoritative even for standalone CLI runs,
// an OS change after preflight, or a job opened by an older sender.
func (s *server) reconcileFormats(types []string) error {
	c, err := s.command()
	if err != nil {
		return err
	}
	allow := formatsSet(types)
	if len(allow) == 0 {
		return errUpgrade
	}
	changed := false
	for i := range s.j.Manifest.Items {
		it := &s.j.Manifest.Items[i]
		if it.Source == nil || it.Issue != "" || !c.includes(it.ID) {
			continue
		}
		if it.Type != "" && allow[it.Type] {
			continue
		}
		prior, e := current(s.dir, *it, s.j.Manifest.Mode)
		if e != nil {
			return e
		}
		if prior.done() {
			continue
		}
		if it.Type == "" {
			it.Type = detectStoredType(s.j, *it)
		}
		if !allow[it.Type] {
			if prior.Asset != "" || prior.Status == "pending" && prior.Reason != "no_receipt" {
				return errUpgrade
			}
			it.Issue = "unsupported_format"
			if it.Type == "" {
				it.Issue = "bad_image"
			}
		}
		s.byID[it.ID] = *it
		changed = true
	}
	if !changed {
		return nil
	}
	return save(filepath.Join(s.dir, "manifest.json"), s.j)
}
