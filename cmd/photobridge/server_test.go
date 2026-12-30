package main

import (
	"bytes"
	"encoding/json"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func setup(t *testing.T) (*server, item) {
	t.Helper()
	tmp := t.TempDir()
	src, dir := filepath.Join(tmp, "src"), filepath.Join(tmp, "job")
	if err := samples(src); err != nil {
		t.Fatal(err)
	}
	src = filepath.Join(src, "A 旅行")
	if err := os.Symlink(filepath.Join(tmp, "outside"), filepath.Join(src, "link.jpg")); err != nil {
		t.Fatal(err)
	}
	j, err := scan(src, dir, "simulator")
	if err != nil {
		t.Fatal(err)
	}
	s := newServer(dir, j)
	return s, j.Manifest.Items[0]
}
func TestPlan(t *testing.T) {
	s, _ := setup(t)
	j := s.j
	items := j.Manifest.Items
	if len(items) != 8 || j.Manifest.Album.Title != "A 旅行" {
		t.Fatal(items)
	}
	var links int
	for _, it := range items {
		if it.Issue == "symlink" {
			links++
		}
		if len(it.Route) != 1 || it.Route[0] != j.Manifest.Album || j.Paths[it.ID] != it.Name {
			t.Fatal("not a direct file")
		}
	}
	if links != 1 {
		t.Fatal("missing symlink report")
	}
	if _, err := scan(j.Root, s.dir, "simulator"); err == nil {
		t.Fatal("overwrote job")
	}
	if _, err := scan(j.Root, filepath.Join(j.Root, "job"), "simulator"); err == nil {
		t.Fatal("wrote inside source")
	}
	if _, err := openSource(j.Root, "../outside", false); err == nil {
		t.Fatal("path traversal")
	}
	data, _ := json.Marshal(j.Manifest)
	if bytes.Contains(data, []byte(j.Root)) {
		t.Fatal("source path leaked")
	}
}

func call(s *server, method, path, token, tag, rng string, body []byte) *httptest.ResponseRecorder {
	w := httptest.NewRecorder()
	req := httptest.NewRequest(method, path, bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+token)
	if tag != "" {
		req.Header.Set("If-Match", tag)
	}
	if rng != "" {
		req.Header.Set("Range", rng)
	}
	s.ServeHTTP(w, req)
	return w
}

func TestOriginalAndSourceChanges(t *testing.T) {
	s, it := setup(t)
	u := "/v1/files/" + it.ID
	tag := `"` + it.Source.SHA + `"`
	path := filepath.Join(s.j.Root, s.j.Paths[it.ID])
	expected, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		path, token, tag, rng string
		code                  int
	}{
		{u, "wrong", tag, "", 401}, {u, s.token, "", "", 412},
		{u + "/../x", s.token, tag, "", 404}, {"/v1/files/%2e%2e%2f", s.token, tag, "", 400},
		{u, s.token, tag, "bytes=3-7", 206}, {u, s.token, tag, "", 200},
	} {
		w := call(s, "GET", c.path, c.token, c.tag, c.rng, nil)
		if w.Code != c.code {
			t.Errorf("%v, got %d", c, w.Code)
		}
		if w.Code == 206 && !bytes.Equal(expected[3:8], w.Body.Bytes()) {
			t.Error("bad range")
		}
		if w.Code == 200 && !bytes.Equal(expected, w.Body.Bytes()) {
			t.Error("not original bytes")
		}
	}
	expected[0] ^= 1
	if err = os.WriteFile(path, expected, 0600); err != nil {
		t.Fatal(err)
	}
	if w := call(s, "GET", u, s.token, tag, "", nil); w.Code != 409 {
		t.Fatal("changed source")
	}
}
func TestDirectoryReplacement(t *testing.T) {
	s, it := setup(t)
	path := filepath.Dir(filepath.Join(s.j.Root, s.j.Paths[it.ID]))
	moved := filepath.Join(t.TempDir(), "external")
	if err := os.Rename(path, moved); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(moved, path); err != nil {
		t.Fatal(err)
	}
	if w := call(s, "GET", "/v1/files/"+it.ID, s.token, `"`+it.Source.SHA+`"`, "", nil); w.Code != 409 {
		t.Fatal("followed parent symlink", w.Code)
	}
}
func TestProofAndIdempotence(t *testing.T) {
	s, it := setup(t)
	r := receipt{Status: "verified", Attempt: 1, Stage: it.Source, Library: it.Source, Album: it.Route[len(it.Route)-1].ID, Member: true, OriginalName: true, Asset: "asset1"}
	for _, n := range it.Route {
		r.CollectionIDs = append(r.CollectionIDs, "local-"+n.ID)
	}
	send := func(next receipt, want int) {
		t.Helper()
		b, _ := json.Marshal(next)
		w := call(s, "POST", "/v1/receipts/"+it.ID, s.token, "", "", b)
		if w.Code != want {
			t.Fatalf("%+v want %d got %d", next, want, w.Code)
		}
	}
	for _, change := range []func(*receipt){
		func(v *receipt) { v.CollectionIDs = nil },
		func(v *receipt) { v.Stage = nil }, func(v *receipt) { v.Library = &digest{"bad", it.Source.Size} },
		func(v *receipt) { v.Stage = &digest{it.Source.SHA, 1} }, func(v *receipt) { v.Album = "other" },
		func(v *receipt) { v.Member = false }, func(v *receipt) { v.OriginalName = false },
		func(v *receipt) { v.Status = "simulated" }, func(v *receipt) { v.Asset = "" },
	} {
		bad := r
		change(&bad)
		send(bad, 422)
	}
	if r.valid(it, "offline") {
		t.Fatal("offline counted as verified")
	}
	pending := r
	pending.Status = "pending"
	pending.Reason = "membership"
	send(pending, 204)
	send(r, 204)
	send(r, 204)
	send(pending, 409)
	r.Asset = "new"
	send(r, 409)
	out, err := summarize(s.dir, s.j, true, false)
	if err != nil || out.Verified != 1 || out.Pending != 5 || out.Failed != 2 {
		t.Fatal(out, err)
	}
	b, _ := json.Marshal(out)
	if bytes.Contains(b, []byte("旅行")) || bytes.Contains(b, []byte(s.token)) {
		t.Fatal("sensitive report")
	}
}

func TestIDsRemainUniqueAfterRestart(t *testing.T) {
	s, first := setup(t)
	var second item
	for _, it := range s.j.Manifest.Items {
		if it.ID != first.ID && it.Source != nil && it.Route[0] == first.Route[0] {
			second = it
			break
		}
	}
	proof := func(it item) receipt {
		r := receipt{Status: "verified", Attempt: 1, Stage: it.Source, Library: it.Source, Album: it.Route[len(it.Route)-1].ID, Member: true, OriginalName: true, Asset: "photo-" + it.ID}
		for _, n := range it.Route {
			r.CollectionIDs = append(r.CollectionIDs, "local-"+n.ID)
		}
		return r
	}
	post := func(it item, r receipt, want int) {
		t.Helper()
		data, _ := json.Marshal(r)
		resp := call(s, "POST", "/v1/receipts/"+it.ID, s.token, "", "", data)
		if resp.Code != want {
			t.Fatalf("want %d got %d", want, resp.Code)
		}
	}
	a := proof(first)
	post(first, a, 204)
	s = newServer(s.dir, s.j)
	if err := s.restoreLinks(); err != nil {
		t.Fatal(err)
	}
	b := proof(second)
	b.Asset = a.Asset
	post(second, b, 409)
	b = proof(second)
	b.CollectionIDs[0] = "other-album"
	post(second, b, 409)
	post(second, proof(second), 204)
}
