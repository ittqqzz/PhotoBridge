//go:build darwin && cgo

package main

import (
	"encoding/json"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func TestSelectiveRetryFromLegacyJob(t *testing.T) {
	s, first := setup(t)
	j := s.j
	var sibling item
	for i, it := range j.Manifest.Items {
		if it.Type == "public.png" {
			sibling = it
		}
		j.Manifest.Items[i].Type = "" // v0.8 job
	}
	for _, it := range []item{first, sibling} {
		if it.Source == nil {
			t.Fatal("no test fixture")
		}
		r := receipt{Status: "failed", Reason: "bad_image", Attempt: 1, Stage: it.Source}
		if err := save(receiptPath(s.dir, it.ID), r); err != nil {
			t.Fatal(err)
		}
	}
	if err := save(s.dir+"/manifest.json", j); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(j.Root, "new.jpg"), []byte("not selected"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(j.Root, "ignored"), 0700); err != nil {
		t.Fatal(err)
	}
	before, _ := os.ReadFile(s.dir + "/manifest.json")
	if err := prepare(s.dir, j.Root, "public.jpeg", first.ID, func(string) (string, error) { return "拒绝", nil }); err == nil {
		t.Fatal("confirmation ignored")
	}
	after, _ := os.ReadFile(s.dir + "/manifest.json")
	if string(before) != string(after) {
		t.Fatal("cancel changed task")
	}
	agree := func(string) (string, error) { return "同意", nil }
	if err := prepare(s.dir, j.Root, "public.jpeg", first.ID, agree); err != nil {
		t.Fatal(err)
	}
	modified, err := loadJob(s.dir)
	if err != nil {
		t.Fatal(err)
	}
	sender := newServer(s.dir, modified)
	cmd, err := sender.command()
	if err != nil || len(cmd.Only) != 1 || !cmd.includes(first.ID) || cmd.includes(sibling.ID) {
		t.Fatal("incorrect scope")
	}
	if len(sender.byID) != len(j.Manifest.Items) || sender.byID[first.ID].Type != "public.jpeg" || sender.byID[sibling.ID].Type != "" {
		t.Fatal("unexpected rescan")
	}
	for _, name := range []string{"files", "receipts", "name-conflict"} {
		method := "POST"
		if name == "files" {
			method = "GET"
		}
		r := httptest.NewRequest(method, "/v1/"+name+"/"+sibling.ID, nil)
		r.Header.Set("Authorization", "Bearer "+sender.token)
		w := httptest.NewRecorder()
		sender.ServeHTTP(w, r)
		if w.Code != 403 {
			t.Fatal(name, w.Code)
		}
	}
	if err := prepare(s.dir, j.Root, "public.jpeg,public.png", "all", agree); err != nil {
		t.Fatal(err)
	}
	cmd, err = sender.command()
	if err != nil || len(cmd.Only) != 2 || !cmd.includes(first.ID) || !cmd.includes(sibling.ID) {
		t.Fatal("wrong batch", cmd)
	}
}

func TestReceiverFormatFilter(t *testing.T) {
	s, _ := setup(t)
	if err := s.reconcileFormats([]string{"public.jpeg"}); err != nil {
		t.Fatal(err)
	}
	r := httptest.NewRequest("GET", "/v1/manifest", nil)
	r.Header.Set("Authorization", "Bearer "+s.token)
	w := httptest.NewRecorder()
	s.ServeHTTP(w, r)
	var plan manifest
	if err := json.Unmarshal(w.Body.Bytes(), &plan); err != nil {
		t.Fatal(err)
	}
	if len(plan.Items) != 3 {
		t.Fatalf("expected only 3 JPEGs, got %v", plan.Items)
	}
	for _, it := range plan.Items {
		if it.Type != "public.jpeg" {
			t.Fatal("incompatible type offered")
		}
	}
	summary, err := summarize(s.dir, s.j, false, false)
	if err != nil || summary.Reasons["unsupported_format"] != 2 || summary.Reasons["bad_image"] != 1 {
		t.Fatal(summary, err)
	}
	var sum int64
	for _, it := range plan.Items {
		sum += it.Source.Size
	}
	if summary.PendingBytes != sum {
		t.Fatal("skipped files counted against capacity")
	}
}
