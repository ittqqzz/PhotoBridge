package main

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
)

type metadata struct {
	Date        bool `json:"date"`
	GPS         bool `json:"gps"`
	Orientation bool `json:"orientation"`
}
type receipt struct {
	Reused        bool      `json:"reused,omitempty"`
	Status        string    `json:"status"`
	Reason        string    `json:"reason,omitempty"`
	Attempt       int       `json:"attempt"`
	Stage         *digest   `json:"stage,omitempty"`
	Library       *digest   `json:"library,omitempty"`
	Album         string    `json:"album,omitempty"`
	CollectionIDs []string  `json:"collectionIDs,omitempty"`
	Member        bool      `json:"member"`
	OriginalName  bool      `json:"originalName"`
	Asset         string    `json:"asset,omitempty"`
	Metadata      *metadata `json:"metadata,omitempty"`
}

func (r receipt) done() bool { return r.Status == "verified" || r.Status == "simulated" }
func (r receipt) valid(it item, mode string) bool {
	if it.Source == nil || r.Attempt < 1 {
		return false
	}
	if r.Status == "pending" || r.Status == "failed" {
		switch r.Reason {
		case "unsupported_format", "photo_rejected", "name_conflict", "network", "source_changed", "stage_mismatch", "bad_image", "no_space", "library_error", "readback_mismatch", "membership", "filename", "unresolved", "storage":
			return true
		}
	}
	expected := "verified"
	if mode == "offline" {
		expected = "simulated"
	}
	if len(r.CollectionIDs) != len(it.Route) {
		return false
	}
	seen := make(map[string]bool)
	for _, id := range r.CollectionIDs {
		if strings.TrimSpace(id) == "" || seen[id] {
			return false
		}
		seen[id] = true
	}
	return r.Status == expected && r.Reason == "" && r.Stage != nil && r.Library != nil &&
		*it.Source == *r.Stage && *it.Source == *r.Library && r.Member && r.OriginalName &&
		r.Album == it.Route[len(it.Route)-1].ID && strings.TrimSpace(r.Asset) != ""
}

func receiptPath(dir, id string) string { return filepath.Join(dir, "receipts", id+".json") }
func current(dir string, it item, mode string) (receipt, error) {
	if it.Issue != "" {
		return receipt{Status: "failed", Reason: it.Issue}, nil
	}
	var r receipt
	err := read(receiptPath(dir, it.ID), &r)
	if errors.Is(err, os.ErrNotExist) {
		if it.Retrying {
			return receipt{Status: "failed", Reason: "retry_ready"}, nil
		}
		return receipt{Status: "pending", Reason: "no_receipt"}, nil
	}
	if err != nil || !r.valid(it, mode) {
		return receipt{}, errors.New("invalid receipt on disk")
	}
	return r, nil
}

type counts struct {
	Reused    int `json:"reused,omitempty"`
	Total     int `json:"total"`
	Verified  int `json:"verified"`
	Simulated int `json:"simulated"`
	Failed    int `json:"failed"`
	Pending   int `json:"pending"`
}

func (c *counts) add(status string) {
	c.Total++
	switch status {
	case "verified":
		c.Verified++
	case "simulated":
		c.Simulated++
	case "failed":
		c.Failed++
	default:
		c.Pending++
	}
}

type detail struct {
	Type   string  `json:"type,omitempty"`
	ID     string  `json:"id"`
	Path   string  `json:"path,omitempty"`
	Target string  `json:"target"`
	Source *digest `json:"source,omitempty"`
	receipt
}
type report struct {
	Transport string `json:"transport,omitempty"`
	Job       string `json:"job"`
	Mode      string `json:"mode"`
	counts
	PendingBytes     int64              `json:"pendingBytes"`
	LargestPending   int64              `json:"largestPending"`
	CandidateBytes   int64              `json:"candidateBytes"`
	Routes           map[string][]node  `json:"routes,omitempty"`
	Albums           map[string]*counts `json:"albums"`
	Reasons          map[string]int     `json:"reasons"`
	Items            []detail           `json:"items,omitempty"`
	CompletedCommand string             `json:"completedCommand,omitempty"`
}

func summarize(dir string, j *job, details, paths bool) (report, error) {
	out := report{Job: j.Manifest.Job, Mode: j.Manifest.Mode, Albums: map[string]*counts{}, Reasons: map[string]int{}}
	if err := read(filepath.Join(dir, "transport.json"), &out.Transport); err != nil && !errors.Is(err, os.ErrNotExist) {
		return report{}, err
	}
	if paths {
		out.Routes = make(map[string][]node)
	}
	if j.Manifest.Version == manifestVersion {
		album := j.Manifest.Album
		out.Albums[album.ID] = &counts{}
		if paths {
			out.Routes[album.ID] = []node{album}
		}
	}
	links := newLinks()
	for _, it := range j.Manifest.Items {
		r, err := current(dir, it, j.Manifest.Mode)
		if err != nil {
			return report{}, err
		}
		target := it.Route[len(it.Route)-1].ID
		if paths {
			out.Routes[target] = it.Route
		}
		if it.Source != nil {
			if it.Source.Size < 0 || it.Source.Size > (1<<63-1)-out.CandidateBytes {
				return report{}, errors.New("invalid plan size")
			}
			out.CandidateBytes += it.Source.Size
			if !r.done() && it.Issue == "" {
				out.PendingBytes += it.Source.Size
				out.LargestPending = max(out.LargestPending, it.Source.Size)
			}
		}
		if !links.accepts(it, r) {
			return report{}, errors.New("conflicting album or asset IDs")
		}
		links.add(it, r)
		if out.Albums[target] == nil {
			out.Albums[target] = &counts{}
		}
		if r.done() && r.Reused {
			out.Reused++
			out.Albums[target].Reused++
		}
		out.add(r.Status)
		out.Albums[target].add(r.Status)
		if r.Reason != "" {
			out.Reasons[r.Reason]++
		}
		if details {
			d := detail{Type: it.Type, ID: it.ID, Source: it.Source, Target: target, receipt: r}
			if paths {
				d.Path = j.Paths[it.ID]
			}
			out.Items = append(out.Items, d)
		}
	}
	err := read(filepath.Join(dir, "completed.json"), &out.CompletedCommand)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return report{}, err
	}
	return out, nil
}

// A logical node maps to one localIdentifier and vice versa, even when titles
// collide. One physical photo may not stand in for two distinct source files.
type links struct {
	nodes, collections, assets map[string]string
}

func newLinks() links {
	return links{map[string]string{}, map[string]string{}, map[string]string{}}
}
func (l links) accepts(it item, r receipt) bool {
	if owner := l.assets[r.Asset]; owner != "" && owner != it.ID {
		return false
	}
	if r.done() {
		for i, id := range r.CollectionIDs {
			node := it.Route[i].ID
			if actual := l.nodes[node]; actual != "" && actual != id {
				return false
			}
			if logical := l.collections[id]; logical != "" && logical != node {
				return false
			}
		}
	}
	return true
}
func (l links) add(it item, r receipt) {
	if r.Asset != "" {
		l.assets[r.Asset] = it.ID
	}
	if r.done() {
		for i, id := range r.CollectionIDs {
			node := it.Route[i].ID
			l.nodes[node], l.collections[id] = id, node
		}
	}
}
func printJSON(v any) error { return json.NewEncoder(os.Stdout).Encode(v) }
