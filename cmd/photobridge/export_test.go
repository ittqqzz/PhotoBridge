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

func TestAlbumExportResumesBytesAndSkipsVerifiedResource(t *testing.T) {
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	state, err := directoryExportState(root, "synthetic-phone")
	if err != nil {
		t.Fatal(err)
	}
	album := exportedAlbum{exportAlbum: exportAlbum{exportFolder: exportFolder{ID: "album", Title: "资料/照片"}}}
	bound, err := state.bindAlbum(&album, exportedAlbum{})
	if err != nil {
		t.Fatal(err)
	}
	dir, err := os.Open(bound.dir)
	if err != nil {
		t.Fatal(err)
	}
	defer dir.Close()
	original := bytes.Repeat([]byte("synthetic photo bytes"), 30_000)
	clip := []byte("synthetic paired video bytes")
	member := exportMember{ID: "live-photo", Revision: "revision-one"}

	for _, interrupted := range []bool{true, false} {
		mac, phone := net.Pipe()
		block, err := aes.NewCipher(make([]byte, 16))
		if err != nil {
			t.Fatal(err)
		}
		aead, err := cipher.NewGCM(block)
		if err != nil {
			t.Fatal(err)
		}
		channel := &wire{conn: mac, aead: aead}
		result := make(chan error, 1)
		go func() {
			defer phone.Close()
			result <- simulateExportInterruption(phone, aead, original, clip, interrupted)
		}()
		meter := &exportMeter{}
		entry, err := exportOneAsset(context.Background(), channel, bound, dir, member, 2, meter)
		mac.Close()
		if peerErr := <-result; peerErr != nil {
			t.Fatal(peerErr)
		}
		if interrupted {
			if err != errExportLink || entry.Error != "incomplete" || meter.value.Files != 1 {
				t.Fatal(entry, err)
			}
			continue
		}
		if err != nil || !entry.valid(bound.dir) || meter.value.ResumedBytes != packetSize {
			t.Fatal(entry, meter.value, err)
		}
		for i, wanted := range [][]byte{clip, original} {
			resource := entry.Resources[i]
			if *resource.Source != exportTestDigest(wanted) {
				t.Fatal("wrong source proof")
			}
			data, err := os.ReadFile(filepath.Join(bound.dir, resource.Path))
			if err != nil || !bytes.Equal(data, wanted) {
				t.Fatal("published file mismatch", err)
			}
		}
	}

	reopened, err := directoryExportState(root, "synthetic-phone")
	if err != nil {
		t.Fatal(err)
	}
	album.Count = 1
	album.Members = []exportMember{member}
	report := exportReport{Outcome: exportOutcome{exportProgress: exportProgress{Total: 1, AlbumsTotal: 1}}, Albums: []exportedAlbum{album}}
	connect := func(context.Context) (*wire, func(), error) {
		t.Fatal("opened a transfer connection for a complete album")
		return nil, nil, errExportLink
	}
	if err := runExportQueue(context.Background(), connect, reopened, &report, false); err != nil {
		t.Fatal(err)
	}
	if report.Outcome.Reused != 1 || report.Outcome.AlbumsDone != 1 || report.Albums[0].Path != album.Path {
		t.Fatal(report.Outcome, report.Albums[0].Path)
	}
	files, err := os.ReadDir(bound.dir)
	if err != nil || len(files) != 2 {
		t.Fatal("unverified, duplicate or temporary files remain", files, err)
	}
	output, err := os.Open(root)
	if err != nil {
		t.Fatal(err)
	}
	defer output.Close()
	if _, err := writeExportReport(output, "report.json", report); err != nil {
		t.Fatal(err)
	}
	if next, err := writeExportReport(output, "report.json", report); err != nil || filepath.Base(next) != "report (2).json" {
		t.Fatal("report collision", next, err)
	}
	edited := filepath.Join(bound.dir, report.Albums[0].Assets[0].Resources[0].Path)
	if err := os.WriteFile(edited, []byte("local edit"), 0600); err != nil {
		t.Fatal(err)
	}
	report = exportReport{Outcome: exportOutcome{exportProgress: exportProgress{Total: 1, AlbumsTotal: 1}}, Albums: []exportedAlbum{album}}
	if err := runExportQueue(context.Background(), func(context.Context) (*wire, func(), error) {
		return nil, nil, errExportLink
	}, reopened, &report, false); err != errExportLink || report.Outcome.Reused != 0 {
		t.Fatal("modified output was skipped", report.Outcome, err)
	}
	raw, err := os.ReadFile(edited)
	if err != nil || string(raw) != "local edit" {
		t.Fatal("modified output was changed", err)
	}
}

func exportTestDigest(data []byte) digest {
	return digest{fmt.Sprintf("%x", sha256.Sum256(data)), int64(len(data))}
}

func simulateExportInterruption(conn net.Conn, aead cipher.AEAD, original, clip []byte, interrupted bool) error {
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
	resource := func(name string, data []byte, offset int, complete bool) error {
		source := exportTestDigest(data)
		if err := sendJSON(exportResource{Name: name, Type: 1, Source: &source}); err != nil {
			return err
		}
		if err := expect(fmt.Sprint(offset)); err != nil {
			return err
		}
		if offset < 0 {
			return nil
		}
		data = data[offset:]
		if !complete {
			return send(data[:packetSize])
		}
		for len(data) > 0 {
			n := min(len(data), packetSize)
			if err := send(data[:n]); err != nil {
				return err
			}
			data = data[n:]
		}
		return send(nil)
	}
	if interrupted {
		if err := resource("image.mov", clip, 0, true); err != nil {
			return err
		}
		return resource("image.jpg", original, 0, false)
	}
	if err := resource("image.mov", clip, -1, true); err != nil {
		return err
	}
	return resource("image.jpg", original, packetSize, true)
}
