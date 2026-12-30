package main

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"syscall"
	"time"
)

type command struct {
	Only   []string `json:"only,omitempty"`
	ID     string   `json:"id"`
	Action string   `json:"action"`
}
type pairing struct {
	Port  int    `json:"port"`
	Token string `json:"token"`
	Job   string `json:"job"`
}
type server struct {
	live  bool
	j     *job
	dir   string
	token string
	byID  map[string]item
	links links
	mu    sync.Mutex
}

func newServer(dir string, j *job) *server {
	s := &server{dir: dir, j: j, token: randomID(), byID: make(map[string]item), links: newLinks()}
	for _, it := range j.Manifest.Items {
		s.byID[it.ID] = it
	}
	return s
}

func (s *server) restoreLinks() error {
	for _, it := range s.j.Manifest.Items {
		r, err := current(s.dir, it, s.j.Manifest.Mode)
		if err != nil {
			return err
		}
		if !s.links.accepts(it, r) {
			return errors.New("conflicting album or asset IDs")
		}
		s.links.add(it, r)
	}
	return nil
}
func (s *server) command() (command, error) {
	var c command
	err := read(filepath.Join(s.dir, "command.json"), &c)
	if errors.Is(err, os.ErrNotExist) {
		return command{ID: s.j.Manifest.Job, Action: "resume"}, nil
	}
	return c, err
}
func (s *server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), []byte("Bearer "+s.token)) != 1 {
		w.WriteHeader(401)
		return
	}
	if r.URL.RawPath != "" || r.URL.RawQuery != "" {
		w.WriteHeader(400)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	// Also constrain requests at the sender. A selective retry cannot read
	// any other file or rewrite its receipt, even on reconnect.
	for _, prefix := range []string{"/v1/files/", "/v1/receipts/", "/v1/name-conflict/"} {
		if id, found := strings.CutPrefix(r.URL.Path, prefix); found {
			c, err := s.command()
			if err != nil || !c.includes(id) || s.byID[id].Issue != "" {
				w.WriteHeader(403)
				return
			}
		}
	}
	switch {
	case r.Method == "POST" && r.URL.Path == "/v1/bind":
		s.bind(w, r.Header.Get("X-Receiver"))
	case r.Method == "GET" && r.URL.Path == "/v1/manifest":
		// Keep unsupported files and scan failures only in the Mac report.
		s.mu.Lock()
		defer s.mu.Unlock()
		// Once offered, preserve these item IDs through refresh, including
		// ambiguous commits and disconnects before a receipt reaches us.
		cmd, err := s.command()
		if err != nil {
			w.WriteHeader(500)
			return
		}
		remaining := make(map[string]bool)
		for id := range s.j.Unsent {
			if !cmd.includes(id) || s.byID[id].Issue != "" {
				remaining[id] = true
			}
		}
		if len(remaining) != len(s.j.Unsent) {
			offered := *s.j
			offered.Unsent = remaining
			if save(filepath.Join(s.dir, "manifest.json"), &offered) != nil {
				w.WriteHeader(500)
				return
			}
			s.j.Unsent = remaining
		}
		plan := s.j.Manifest
		plan.Items = make([]item, 0, len(s.j.Manifest.Items))
		for _, it := range s.j.Manifest.Items {
			if it.Source != nil && it.Issue == "" {
				plan.Items = append(plan.Items, it)
			}
		}
		json.NewEncoder(w).Encode(plan)
	case r.Method == "GET" && r.URL.Path == "/v1/command":
		c, err := s.command()
		if err != nil {
			w.WriteHeader(500)
			return
		}
		json.NewEncoder(w).Encode(c)
	case r.Method == "POST" && r.URL.Path == "/v1/complete":
		c, err := s.command()
		if err != nil || r.Header.Get("X-Command") != c.ID {
			w.WriteHeader(409)
			return
		}
		if save(filepath.Join(s.dir, "completed.json"), c.ID) != nil {
			w.WriteHeader(500)
			return
		}
		logEvent(s.dir, event{Event: "pass_complete"})
		w.WriteHeader(204)
	case r.Method == "POST" && strings.HasPrefix(r.URL.Path, "/v1/name-conflict/"):
		s.mu.Lock()
		defer s.mu.Unlock()
		id := strings.TrimPrefix(r.URL.Path, "/v1/name-conflict/")
		it, ok := s.byID[id]
		var receiver string
		if !ok || it.Source == nil || r.Header.Get("If-Match") != "\""+it.Source.SHA+"\"" ||
			read(filepath.Join(s.dir, "receiver.json"), &receiver) != nil || receiver == "" {
			w.WriteHeader(412)
			return
		}
		name, err := renameSource(s.dir, s.j, id)
		if err != nil {
			w.WriteHeader(409)
			return
		}
		json.NewEncoder(w).Encode(name)
	case r.Method == "GET" && strings.HasPrefix(r.URL.Path, "/v1/files/"):
		s.file(w, r, s.byID[strings.TrimPrefix(r.URL.Path, "/v1/files/")])
	case r.Method == "POST" && strings.HasPrefix(r.URL.Path, "/v1/receipts/"):
		s.record(w, r, s.byID[strings.TrimPrefix(r.URL.Path, "/v1/receipts/")])
	default:
		w.WriteHeader(404)
	}
}

// Refuse another installation that lacks the original import journal.
func (s *server) bind(w http.ResponseWriter, receiver string) {
	if ok, _ := regexp.MatchString("^[0-9A-Fa-f-]{36}$", receiver); !ok {
		w.WriteHeader(400)
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	path := filepath.Join(s.dir, "receiver.json")
	var known string
	err := read(path, &known)
	if errors.Is(err, os.ErrNotExist) {
		err = save(path, receiver)
	} else if err == nil && receiver != known {
		w.WriteHeader(409)
		return
	}
	if err != nil {
		w.WriteHeader(500)
		return
	}
	w.WriteHeader(204)
}

func (s *server) file(w http.ResponseWriter, r *http.Request, it item) {
	if it.Source == nil {
		w.WriteHeader(404)
		return
	}
	tag := `"` + it.Source.SHA + `"`
	if r.Header.Get("If-Match") != tag {
		w.WriteHeader(412)
		return
	}
	s.mu.Lock()
	f, err := openSource(s.j.Root, s.j.Paths[it.ID], false)
	s.mu.Unlock()
	if err != nil {
		w.WriteHeader(409)
		return
	}
	defer f.Close()
	h, err := hashFile(f)
	if err != nil || *h != *it.Source {
		logEvent(s.dir, event{Event: "source_changed", Item: it.ID})
		w.WriteHeader(409)
		return
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("ETag", tag)
	http.ServeContent(w, r, "", time.Time{}, f)
}
func (s *server) record(w http.ResponseWriter, r *http.Request, it item) {
	if it.Source == nil {
		w.WriteHeader(404)
		return
	}
	var next receipt
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8192))
	dec.DisallowUnknownFields()
	if dec.Decode(&next) != nil || dec.Decode(new(any)) != io.EOF || !next.valid(it, s.j.Manifest.Mode) {
		w.WriteHeader(422)
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	prev, err := current(s.dir, it, s.j.Manifest.Mode)
	if err != nil {
		w.WriteHeader(500)
		return
	}
	if !s.links.accepts(it, next) {
		w.WriteHeader(409)
		return
	}
	if prev.done() {
		if next.Status != prev.Status || next.Asset != prev.Asset {
			w.WriteHeader(409)
			return
		}
	} else {
		if next.Attempt < prev.Attempt || (prev.Asset != "" && prev.Asset != next.Asset) {
			w.WriteHeader(409)
			return
		}
		if err := save(receiptPath(s.dir, it.ID), next); err != nil {
			w.WriteHeader(500)
			return
		}
		s.links.add(it, next)
		logEvent(s.dir, event{Event: "receipt", Item: it.ID, Status: next.Status, Reason: next.Reason, Attempt: next.Attempt, Bytes: it.Source.Size})
	}
	w.WriteHeader(204)
}

func lockJob(dir string) (*os.File, error) {
	lock, err := os.Open(dir)
	if err != nil {
		return nil, err
	}
	if syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) != nil {
		lock.Close()
		return nil, errors.New("job already served")
	}
	return lock, nil
}

func serve(dir string, j *job, port int) error {
	if j.Manifest.Mode == "usb" {
		return errors.New("use usb for a wired job")
	}
	lock, err := lockJob(dir)
	if err != nil {
		return err
	}
	defer lock.Close()
	l, err := net.Listen("tcp4", fmt.Sprintf("127.0.0.1:%d", port))
	if err != nil {
		return err
	}
	defer l.Close()
	s := newServer(dir, j)
	if err := s.restoreLinks(); err != nil {
		return err
	}
	p := pairing{l.Addr().(*net.TCPAddr).Port, s.token, j.Manifest.Job}
	file := filepath.Join(dir, "pairing.json")
	if err := save(file, p); err != nil {
		return err
	}
	defer os.Remove(file)
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	srv := &http.Server{Handler: s, ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 30 * time.Second, WriteTimeout: 5 * time.Minute, IdleTimeout: 30 * time.Second}
	go func() { <-ctx.Done(); srv.Close() }()
	fmt.Println("PhotoBridge listening on loopback")
	err = srv.Serve(l)
	if err == http.ErrServerClosed {
		return nil
	}
	return err
}
