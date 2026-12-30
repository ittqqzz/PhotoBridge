package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sync"
	"syscall"
	"time"
)

const exportWorkers = 3

type exportRequest struct {
	Version        int            `json:"version"`
	Operation      string         `json:"operation"`
	Selection      []string       `json:"selection,omitempty"`
	IncludeUnfiled bool           `json:"includeUnfiled,omitempty"`
	Members        []exportMember `json:"members,omitempty"`
	Batch          string         `json:"batch,omitempty"`
	Total          int            `json:"total,omitempty"`
}

type exportConnect func(context.Context) (*wire, func(), error)

func loadExportCatalog(ctx context.Context, connect exportConnect, request exportRequest) (exportCatalog, error) {
	w, close, err := connect(ctx)
	if err != nil {
		return exportCatalog{}, err
	}
	defer close()
	request.Version = 2
	request.IncludeUnfiled = request.Operation == "list"
	if err := sendExportJSON(w, request); err != nil {
		return exportCatalog{}, errExportLink
	}
	return receiveExportCatalog(w)
}

type exportMeter struct {
	mu      sync.Mutex
	value   exportProgress
	live    bool
	last    time.Time
	sampled int64
}

func (m *exportMeter) track(change func(*exportProgress), n int, force bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if change != nil {
		change(&m.value)
	}
	m.sampled += int64(n)
	m.value.TransferredBytes += int64(n)
	now := time.Now()
	elapsed := now.Sub(m.last).Seconds()
	if elapsed >= 0.75 || force {
		if !force {
			m.value.Speed = float64(m.sampled) / max(elapsed, 0.001) / 1e6
		}
		m.last, m.sampled = now, 0
		if m.live {
			data, _ := json.Marshal(m.value)
			fmt.Fprintln(os.Stderr, "PB", string(data))
		}
	}
}

func (m *exportMeter) resource(resource exportResource) {
	if resource.Error == "" && resource.Path != "" {
		m.track(func(p *exportProgress) { p.Files++; p.Bytes += resource.Source.Size }, 0, false)
	}
}

func (m *exportMeter) asset(asset exportedAsset, reused bool) {
	m.track(func(p *exportProgress) {
		p.Processed++
		if asset.Error != "" {
			p.Failed++
		} else {
			p.Verified++
			if reused {
				p.Reused++
			}
		}
	}, 0, false)
}

type exportWork struct {
	album   *exportedAlbum
	state   *exportAlbumState
	pending []exportMember
}

func runExportQueue(ctx context.Context, connect exportConnect, state *exportState, report *exportReport, live bool) error {
	meter := &exportMeter{value: report.Outcome.exportProgress, live: live, last: time.Now()}
	defer func() { report.Outcome.exportProgress = meter.value }()
	meter.track(nil, 0, true)
	legacy, err := state.legacyAlbums(ctx, report.Albums)
	if err != nil {
		return err
	}
	pending := 0
	jobs := make(chan exportWork, len(report.Albums))
	for i := range report.Albums {
		if err := ctx.Err(); err != nil {
			return err
		}
		album := &report.Albums[i]
		bound, err := state.bindAlbum(album, legacy[album.ID])
		if err != nil {
			return err
		}
		work := exportWork{album: album, state: bound}
		for _, member := range album.Members {
			if err := ctx.Err(); err != nil {
				return err
			}
			record, err := bound.load(member.ID)
			if err != nil {
				return err
			}
			complete := record.Complete
			if complete == nil || member.Revision == "" || complete.Revision != member.Revision ||
				complete.ID != member.ID || !complete.valid(bound.dir) {
				work.pending = append(work.pending, member)
				continue
			}
			album.Assets = append(album.Assets, *complete)
			for _, resource := range complete.Resources {
				meter.resource(resource)
			}
			meter.asset(*complete, true)
		}
		album.Members = nil
		if len(work.pending) == 0 {
			meter.track(func(p *exportProgress) { p.AlbumsDone++ }, 0, false)
			continue
		}
		pending += len(work.pending)
		jobs <- work
	}
	close(jobs)
	meter.track(nil, 0, true)
	workers := min(exportWorkers, len(jobs))
	batch := randomID()
	group, cancel := context.WithCancel(ctx)
	defer cancel()
	var running sync.WaitGroup
	errors := make(chan error, workers)
	for range workers {
		running.Add(1)
		go func() {
			defer running.Done()
			for work := range jobs {
				if group.Err() != nil {
					return
				}
				if err := exportOneAlbum(group, connect, work, batch, pending, meter); err != nil {
					errors <- err
					cancel()
					return
				}
			}
		}()
	}
	running.Wait()
	select {
	case err := <-errors:
		return err
	default:
		return ctx.Err()
	}
}

func (a exportedAsset) valid(dir string) bool {
	if a.Error != "" || len(a.Resources) == 0 {
		return false
	}
	for _, resource := range a.Resources {
		if !verifyExportResource(dir, resource) {
			return false
		}
	}
	return true
}

func exportOneAlbum(ctx context.Context, connect exportConnect, work exportWork, batch string, total int, meter *exportMeter) error {
	w, close, err := connect(ctx)
	if err != nil {
		return err
	}
	defer close()
	request := exportRequest{Version: 2, Operation: "album", Selection: []string{work.album.ID},
		Members: work.pending, Batch: batch, Total: total}
	if err := sendExportJSON(w, request); err != nil {
		return errExportLink
	}
	catalog, err := receiveExportCatalog(w)
	if err != nil {
		return err
	}
	if len(catalog.Albums) != 1 || catalog.Albums[0].ID != work.album.ID {
		return errPacket
	}
	dir, err := openSource(work.state.dir, ".", true)
	if err != nil {
		return errExportOutput
	}
	defer dir.Close()
	if err := sendExportReply(w, []byte("start")); err != nil {
		return err
	}
	failed := false
	for _, member := range work.pending {
		var asset exportAsset
		if err := receiveExportHeader(w, &asset); err != nil {
			return err
		}
		if asset.ID != member.ID || asset.Resources < 0 || asset.Resources > 128 {
			return errPacket
		}
		entry, err := exportOneAsset(ctx, w, work.state, dir, member, asset.Resources, meter)
		work.album.Assets = append(work.album.Assets, entry)
		if err != nil {
			return err
		}
		meter.asset(entry, false)
		ack := "ok"
		if entry.Error != "" {
			ack = "failed"
			failed = true
		}
		if err := sendExportReply(w, []byte(ack)); err != nil {
			return err
		}
	}
	w.conn.SetReadDeadline(time.Now().Add(30 * time.Second))
	end, err := w.receive(16)
	if err != nil || string(end) != "end" {
		return errExportLink
	}
	if !failed {
		meter.track(func(p *exportProgress) { p.AlbumsDone++ }, 0, false)
	}
	return sendExportReply(w, []byte("done"))
}

func sendExportReply(w *wire, data []byte) error {
	w.conn.SetWriteDeadline(time.Now().Add(30 * time.Second))
	if err := w.send(data); err != nil {
		return errExportLink
	}
	return nil
}

func exportOneAsset(ctx context.Context, w *wire, state *exportAlbumState, dir *os.File, member exportMember, count int,
	meter *exportMeter) (exportedAsset, error) {
	entry := exportedAsset{ID: member.ID, Revision: member.Revision, Resources: []exportResource{}}
	if count == 0 {
		entry.Error = "no_resources"
		return entry, nil
	}
	record, err := state.load(member.ID)
	if err != nil {
		return entry, err
	}
	old := state.legacy[member.ID]
	for index := range count {
		var resource exportResource
		if err := receiveExportHeader(w, &resource); err != nil {
			entry.Error = "incomplete"
			return entry, err
		}
		resource.Received, resource.Readback, resource.Path = nil, nil, ""
		if err := exportOneResource(ctx, w, state, dir, member.ID, &record, old.Resources, index, &resource, meter); err != nil {
			resource.Error, entry.Error = "incomplete", "incomplete"
			entry.Resources = append(entry.Resources, resource)
			return entry, err
		}
		if resource.Error != "" {
			entry.Error = "resource_failed"
		}
		entry.Resources = append(entry.Resources, resource)
		meter.resource(resource)
	}
	if entry.Error == "" {
		record.Complete = &entry
		return entry, state.save(member.ID, record)
	}
	return entry, nil
}

func exportOneResource(ctx context.Context, w *wire, state *exportAlbumState, dir *os.File, assetID string, record *exportAssetState,
	legacy []exportResource, index int, resource *exportResource, meter *exportMeter) error {
	if resource.Error == "resource_read_failed" && resource.Source == nil {
		return nil
	}
	source := resource.Source
	if resource.Error != "" || source == nil || source.Size < 0 || !validExportSHA(source.SHA) {
		return errPacket
	}
	key := exportResourceKey(index, *resource)
	previous := record.Resources[key]
	if previous.Source == nil && index < len(legacy) {
		previous = legacy[index]
	}
	if previous.Source != nil && *previous.Source == *source && previous.Name == resource.Name &&
		previous.Type == resource.Type && verifyExportResource(dir.Name(), previous) {
		*resource = previous
		record.Resources[key] = previous
		if err := state.save(assetID, *record); err != nil {
			return err
		}
		return sendExportReply(w, []byte("-1"))
	}

	name := ".photobridge-partial-" + exportStateKey(assetID+"\x00"+key)
	if !sameExportDir(dir) {
		return errExportOutput
	}
	part, err := os.OpenFile(filepath.Join(dir.Name(), name), os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0600)
	if err != nil {
		return errExportOutput
	}
	defer part.Close()
	info, err := part.Stat()
	if err != nil || !info.Mode().IsRegular() || !sameExportDir(dir) {
		return errExportOutput
	}
	if info.Size() > source.Size {
		if err := part.Truncate(0); err != nil {
			return errExportOutput
		}
	}
	hash := sha256.New()
	size, err := io.Copy(hash, part)
	if err != nil || size > source.Size {
		return errExportOutput
	}
	offset, _ := json.Marshal(size)
	if err := sendExportReply(w, offset); err != nil {
		return err
	}
	meter.track(func(p *exportProgress) { p.ResumedBytes += size }, 0, false)
	for {
		w.conn.SetReadDeadline(time.Now().Add(30 * time.Second))
		frame, err := w.receive(packetSize)
		if err != nil {
			return errExportLink
		}
		if len(frame) == 0 {
			break
		}
		if int64(len(frame)) > source.Size-size {
			return errPacket
		}
		if _, err := part.Write(frame); err != nil {
			return errExportOutput
		}
		hash.Write(frame)
		size += int64(len(frame))
		meter.track(nil, len(frame), false)
	}
	resource.Received = &digest{hex.EncodeToString(hash.Sum(nil)), size}
	if *resource.Received != *source {
		resource.Error = "transfer_mismatch"
		if err := part.Truncate(0); err != nil {
			return errExportOutput
		}
		return nil
	}
	if err := part.Sync(); err != nil {
		return errExportOutput
	}
	readback, err := openSource(dir.Name(), name, false)
	if err != nil {
		return errExportOutput
	}
	readInfo, statErr := readback.Stat()
	resource.Readback, err = hashFile(readback)
	readback.Close()
	if err != nil || statErr != nil || !os.SameFile(info, readInfo) {
		return errExportOutput
	}
	if *resource.Readback != *source {
		resource.Error = "readback_mismatch"
		if err := part.Truncate(0); err != nil {
			return errExportOutput
		}
		return nil
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	path, err := publishExport(dir, part, resource.Name, "未命名资源", func(base string) error {
		intent := *resource
		intent.Path = base
		record.Resources[key] = intent
		// A restart after rename can confirm the intended file against all
		// three proofs without creating a second copy.
		return state.save(assetID, *record)
	})
	if err != nil {
		return errExportOutput
	}
	resource.Path = filepath.Base(path)
	if err := os.Remove(part.Name()); err != nil && !errors.Is(err, os.ErrNotExist) {
		return errExportOutput
	}
	return nil
}
