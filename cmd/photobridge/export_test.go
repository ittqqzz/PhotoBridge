package main

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"testing"
)

func TestAlbumExportKeepsVerifiedResourcesWhenInterrupted(t *testing.T) {
	path, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	dir, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer dir.Close()
	mac, phone := net.Pipe()
	defer mac.Close()
	defer phone.Close()
	block, err := aes.NewCipher(make([]byte, 16))
	if err != nil {
		t.Fatal(err)
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		t.Fatal(err)
	}
	channel := &wire{conn: mac, aead: aead}
	original := bytes.Repeat([]byte("synthetic photo bytes"), 30_000)
	clip := []byte("synthetic paired video bytes")
	result := make(chan error, 1)
	go func() {
		defer phone.Close()
		result <- simulateExportInterruption(phone, aead, original, clip)
	}()
	report := exportReport{Outcome: exportOutcome{exportProgress: exportProgress{Total: 3}}, Albums: []exportedAlbum{{
		exportAlbum: exportAlbum{exportFolder: exportFolder{ID: "album", Title: "资料/照片"}, Count: 3},
	}}}
	err = receiveExport(context.Background(), channel, dir, &report, false)
	if err != errExportLink {
		t.Fatalf("expected interruption, got %v", err)
	}
	if err := <-result; err != nil {
		t.Fatal(err)
	}
	out := report.Outcome
	if out.Processed != 2 || out.Verified != 1 || out.Failed != 1 || out.Files != 2 ||
		out.Bytes != int64(len(original)+len(clip)) {
		t.Fatalf("unexpected progress: %+v", out)
	}
	album := report.Albums[0]
	if album.Path != "资料_照片" || len(album.Assets) != 3 || album.Assets[2].Error != "incomplete" {
		t.Fatalf("unexpected album: %+v", album)
	}
	for i, data := range [][]byte{original, clip} {
		resource := album.Assets[0].Resources[i]
		want := exportTestDigest(data)
		if *resource.Source != want || *resource.Received != want || *resource.Readback != want {
			t.Fatalf("unexpected proof: %+v", resource)
		}
		read, err := os.ReadFile(filepath.Join(path, album.Path, resource.Path))
		if err != nil || !bytes.Equal(read, data) {
			t.Fatal("published file mismatch", err)
		}
	}
	if failed := album.Assets[1].Resources[0]; failed.Error != "transfer_mismatch" || failed.Path != "" {
		t.Fatalf("mismatched resource was accepted: %+v", failed)
	}
	files, err := os.ReadDir(filepath.Join(path, album.Path))
	if err != nil || len(files) != 2 {
		t.Fatal("unverified or temporary files remain", files, err)
	}
	if _, err := writeExportReport(dir, "report.json", report); err != nil {
		t.Fatal(err)
	}
	if next, err := writeExportReport(dir, "report.json", report); err != nil || filepath.Base(next) != "report (2).json" {
		t.Fatal("report collision", next, err)
	}
}

func exportTestDigest(data []byte) digest {
	return digest{fmt.Sprintf("%x", sha256.Sum256(data)), int64(len(data))}
}

func simulateExportInterruption(conn net.Conn, aead cipher.AEAD, original, clip []byte) error {
	var sent, received uint64
	expect := func(want string) error {
		var size uint32
		if err := binary.Read(conn, binary.BigEndian, &size); err != nil {
			return err
		}
		frame := make([]byte, size)
		if _, err := io.ReadFull(conn, frame); err != nil {
			return err
		}
		actual, err := aead.Open(nil, nonce("mac1", received), frame, nil)
		received++
		if err != nil || string(actual) != want {
			return errors.New("unexpected Mac acknowledgement")
		}
		return nil
	}
	send := func(data []byte) error {
		frame := aead.Seal(make([]byte, 4), nonce("ios1", sent), data, nil)
		sent++
		binary.BigEndian.PutUint32(frame, uint32(len(frame)-4))
		_, err := conn.Write(frame)
		return err
	}
	sendJSON := func(v any) error {
		data, _ := json.Marshal(v)
		return send(data)
	}
	resource := func(name string, data, actual []byte, complete bool) error {
		source := exportTestDigest(data)
		if err := sendJSON(exportResource{Name: name, Type: 1, Source: &source}); err != nil {
			return err
		}
		for len(actual) > 0 {
			n := min(len(actual), packetSize)
			if err := send(actual[:n]); err != nil {
				return err
			}
			actual = actual[n:]
		}
		if complete {
			return send(nil)
		}
		return nil
	}
	if err := expect("start"); err != nil {
		return err
	}
	if err := sendJSON(exportAsset{ID: "live-photo", Resources: 2}); err != nil {
		return err
	}
	if err := resource("image.jpg", original, original, true); err != nil {
		return err
	}
	if err := resource("image.mov", clip, clip, true); err != nil {
		return err
	}
	if err := expect("ok"); err != nil {
		return err
	}
	if err := sendJSON(exportAsset{ID: "mismatch", Resources: 1}); err != nil {
		return err
	}
	if err := resource("image.jpg", []byte("one"), []byte("two"), true); err != nil {
		return err
	}
	if err := expect("failed"); err != nil {
		return err
	}
	if err := sendJSON(exportAsset{ID: "cut", Resources: 1}); err != nil {
		return err
	}
	return resource("image.jpg", original, original[:64], false)
}
