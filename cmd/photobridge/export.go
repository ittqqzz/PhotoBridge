package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"time"
	"unicode"
	"unicode/utf8"
)

const exportID = "PhotoBridge/export/1----------------------------"
const exportJSONLimit = 64 << 20

var errExportVersion = errors.New("请将 iPhone 端 PhotoBridge 更新到 0.9.1 或以上版本")

type exportFolder struct {
	ID    string `json:"id"`
	Title string `json:"title"`
}

type exportAlbum struct {
	exportFolder
	Folders []exportFolder `json:"folders"`
	Count   int            `json:"count"`
}

type exportCatalog struct {
	Version int           `json:"version"`
	Albums  []exportAlbum `json:"albums"`
	Error   string        `json:"error,omitempty"`
}

type exportAsset struct {
	ID        string `json:"id"`
	Resources int    `json:"resources"`
}

type exportResource struct {
	Name     string  `json:"name"`
	Type     int     `json:"type"`
	Source   *digest `json:"source,omitempty"`
	Received *digest `json:"received,omitempty"`
	Readback *digest `json:"readback,omitempty"`
	Path     string  `json:"path,omitempty"`
	Error    string  `json:"error,omitempty"`
}

type exportedAsset struct {
	ID        string           `json:"id"`
	Resources []exportResource `json:"resources"`
	Error     string           `json:"error,omitempty"`
}

type exportedAlbum struct {
	exportAlbum
	Path   string          `json:"path,omitempty"`
	Assets []exportedAsset `json:"assets"`
}

type exportProgress struct {
	Total     int     `json:"total"`
	Processed int     `json:"processed"`
	Verified  int     `json:"verified"`
	Failed    int     `json:"failed"`
	Files     int     `json:"files"`
	Bytes     int64   `json:"bytes"`
	Speed     float64 `json:"speed"`
}

type exportOutcome struct {
	exportProgress
	Status string `json:"status"`
	Error  string `json:"error,omitempty"`
	Report string `json:"report,omitempty"`
}

type exportReport struct {
	Version   int             `json:"version"`
	Transport string          `json:"transport"`
	Started   time.Time       `json:"started"`
	Finished  time.Time       `json:"finished"`
	Outcome   exportOutcome   `json:"outcome"`
	Albums    []exportedAlbum `json:"albums"`
}

func sendExportJSON(w *wire, value any) error {
	data, err := json.Marshal(value)
	if err != nil || len(data) > exportJSONLimit {
		return errPacket
	}
	for len(data) > 0 {
		n := min(len(data), packetSize)
		if err := w.send(data[:n]); err != nil {
			return err
		}
		data = data[n:]
	}
	return w.send(nil)
}

func receiveExportCatalog(w *wire) (exportCatalog, error) {
	var catalog exportCatalog
	var data bytes.Buffer
	for {
		frame, err := w.receive(packetSize)
		if err != nil {
			return catalog, errors.New("无法读取 iPhone 相簿，请保持 PhotoBridge 在前台并确认两端已更新")
		}
		if len(frame) == 0 {
			break
		}
		// Older receivers immediately send an import request instead of a catalog.
		if data.Len() == 0 {
			var legacy usbRequest
			if json.Unmarshal(frame, &legacy) == nil && strings.HasPrefix(legacy.Path, "/v1/") {
				return catalog, errExportVersion
			}
		}
		if data.Len()+len(frame) > exportJSONLimit {
			return catalog, errPacket
		}
		data.Write(frame)
	}
	if json.Unmarshal(data.Bytes(), &catalog) != nil || catalog.Version != 1 {
		return catalog, errExportVersion
	}
	if catalog.Error != "" {
		return catalog, errors.New(catalog.Error)
	}
	return catalog, nil
}

func runAlbumExport(opts usbOptions, list bool, destination string) error {
	if opts.keyPath == "" || opts.device == "" || (!list && destination == "") {
		return errors.New("需要 USB 设备与配对文件，导出时还需指定 --out")
	}
	transport, mux := "usb", systemMux
	if opts.testMux != "" {
		if !strings.HasSuffix(opts.testMux, ".test-mux") {
			return errors.New("invalid test transport")
		}
		transport, mux = "test-mux", opts.testMux
	}
	var selection []string
	if !list {
		data, err := io.ReadAll(io.LimitReader(os.Stdin, exportJSONLimit+1))
		if err != nil || len(data) > exportJSONLimit || json.Unmarshal(data, &selection) != nil || len(selection) == 0 {
			return errors.New("请在标准输入提供非空的相簿 ID JSON 数组")
		}
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	dial, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	devices, err := usbDevices(dial, mux)
	if err != nil {
		return errLink
	}
	device, err := selectUSB(devices, opts.device)
	if err != nil {
		return err
	}
	key, err := readUSBKey(opts.keyPath)
	if err != nil {
		return err
	}
	conn, _, err := muxCall(dial, mux, device.ID)
	if err != nil {
		return errLink
	}
	defer conn.Close()
	disconnect := context.AfterFunc(ctx, func() { conn.Close() })
	defer disconnect()
	w, err := handshake(conn, key, exportID, "usb")
	if err != nil {
		return err
	}
	conn.SetDeadline(time.Now().Add(30 * time.Second))
	operation := "list"
	if !list {
		operation = "export"
	}
	if err = sendExportJSON(w, struct {
		Operation string   `json:"operation"`
		Selection []string `json:"selection,omitempty"`
	}{operation, selection}); err != nil {
		return err
	}
	catalog, err := receiveExportCatalog(w)
	if err != nil {
		return err
	}
	total, err := validateExportCatalog(catalog.Albums, selection)
	if err != nil {
		return err
	}
	if list {
		if catalog.Albums == nil {
			catalog.Albums = []exportAlbum{}
		}
		return printJSON(catalog)
	}
	destination, err = filepath.Abs(destination)
	if err != nil {
		return err
	}
	destination, err = filepath.EvalSymlinks(destination)
	if err != nil || destination == string(os.PathSeparator) {
		return errors.New("请选择存在的导出文件夹")
	}
	root, err := openSource(destination, ".", true)
	if err != nil {
		return errors.New("无法打开导出文件夹")
	}
	defer root.Close()
	report := exportReport{Version: 1, Transport: transport, Started: time.Now().UTC()}
	report.Outcome.Total = total
	for _, album := range catalog.Albums {
		report.Albums = append(report.Albums, exportedAlbum{exportAlbum: album, Assets: []exportedAsset{}})
	}
	conn.SetDeadline(time.Now().Add(6 * time.Minute))
	transferErr := receiveExport(ctx, w, root, &report, opts.progress)
	report.Finished = time.Now().UTC()
	switch {
	case ctx.Err() != nil:
		report.Outcome.Status = "stopped"
	case transferErr != nil:
		report.Outcome.Status = "interrupted"
	case report.Outcome.Failed > 0:
		report.Outcome.Status = "partial"
	default:
		report.Outcome.Status = "complete"
	}
	if transferErr != nil && ctx.Err() == nil {
		report.Outcome.Error = transferErr.Error()
	}
	report.Outcome.Speed = 0
	reportName := "PhotoBridge 导出报告 " + report.Started.Local().Format("20060102-150405") + ".json"
	reportPath, reportErr := writeExportReport(root, reportName, report)
	if reportErr == nil {
		report.Outcome.Report = reportPath
	} else {
		report.Outcome.Error = strings.TrimSpace(report.Outcome.Error + " 无法保存导出报告，请检查目标文件夹权限和剩余空间。")
	}
	if transferErr == nil && reportErr == nil {
		conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
		_ = w.send([]byte("done"))
	}
	return printJSON(report.Outcome)
}

func validateExportCatalog(albums []exportAlbum, selection []string) (int, error) {
	wanted := make(map[string]bool, len(selection))
	for _, id := range selection {
		if wanted[id] || id == "" {
			return 0, errPacket
		}
		wanted[id] = true
	}
	if selection != nil && len(albums) != len(selection) {
		return 0, errPacket
	}
	total := 0
	seen := make(map[string]bool)
	for _, album := range albums {
		if album.ID == "" || seen[album.ID] || album.Count < 0 || album.Count > 10_000_000-total ||
			len(album.Folders) > 64 || (selection != nil && !wanted[album.ID]) {
			return 0, errPacket
		}
		seen[album.ID] = true
		total += album.Count
		for _, folder := range album.Folders {
			if folder.ID == "" {
				return 0, errPacket
			}
		}
	}
	return total, nil
}

// Each round gets its own directories. Folder IDs are reused only inside this
// round, so equal titles and existing entries cannot merge album membership.
func receiveExport(ctx context.Context, w *wire, root *os.File, report *exportReport, live bool) error {
	out := &report.Outcome
	last := time.Now()
	var sampled int64
	pulse := func(n int, force bool) {
		sampled += int64(n)
		now := time.Now()
		seconds := now.Sub(last).Seconds()
		if seconds >= 0.75 || force {
			out.Speed = float64(sampled) / max(seconds, 0.001) / 1e6
			last, sampled = now, 0
			if live {
				data, _ := json.Marshal(out.exportProgress)
				fmt.Fprintln(os.Stderr, "PB", string(data))
			}
		}
	}
	pulse(0, true)
	if err := w.send([]byte("start")); err != nil {
		return errExportLink
	}
	folders := make(map[string]string)
	for i := range report.Albums {
		album := &report.Albums[i]
		if err := receiveExportAlbum(ctx, w, root.Name(), folders, album, out, pulse); err != nil {
			return err
		}
	}
	w.conn.SetReadDeadline(time.Now().Add(30 * time.Second))
	end, err := w.receive(16)
	if err != nil || string(end) != "end" {
		return errExportLink
	}
	return nil
}

var errExportLink = errors.New("导出连接中断，请保持 iPhone 解锁并打开 PhotoBridge")
var errExportOutput = errors.New("无法写入或核对导出文件，请检查目标文件夹权限和剩余空间")

func receiveExportAlbum(ctx context.Context, w *wire, root string, folders map[string]string, album *exportedAlbum,
	out *exportOutcome, pulse func(int, bool)) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	parent := root
	for _, folder := range album.Folders {
		key := parent + "\x00" + folder.ID
		dir, ok := folders[key]
		if !ok {
			var err error
			dir, err = makeExportDir(parent, folder.Title)
			if err != nil {
				return errExportOutput
			}
			folders[key] = dir
		}
		parent = dir
	}
	dir, err := makeExportDir(parent, album.Title)
	if err != nil {
		return errExportOutput
	}
	album.Path, _ = filepath.Rel(root, dir)
	open, err := openSource(dir, ".", true)
	if err != nil {
		return errExportOutput
	}
	defer open.Close()
	seen := make(map[string]bool)
	for range album.Count {
		var asset exportAsset
		if err := receiveExportHeader(w, &asset); err != nil {
			return err
		}
		if asset.ID == "" || seen[asset.ID] || asset.Resources < 0 || asset.Resources > 128 {
			return errPacket
		}
		seen[asset.ID] = true
		entry := exportedAsset{ID: asset.ID, Resources: []exportResource{}}
		err := receiveExportAsset(ctx, w, open, &entry, asset.Resources, out, pulse)
		album.Assets = append(album.Assets, entry)
		if err != nil {
			return err
		}
		out.Processed++
		ack := "ok"
		if entry.Error == "" {
			out.Verified++
		} else {
			out.Failed++
			ack = "failed"
		}
		pulse(0, false)
		w.conn.SetWriteDeadline(time.Now().Add(30 * time.Second))
		if err := w.send([]byte(ack)); err != nil {
			return errExportLink
		}
	}
	return nil
}

func receiveExportAsset(ctx context.Context, w *wire, dir *os.File, asset *exportedAsset, count int,
	out *exportOutcome, pulse func(int, bool)) error {
	if count == 0 {
		asset.Error = "no_resources"
	}
	for range count {
		var resource exportResource
		if err := receiveExportHeader(w, &resource); err != nil {
			asset.Error = "incomplete"
			return err
		}
		// Output evidence belongs to the Mac, regardless of the wire values.
		resource.Received, resource.Readback, resource.Path = nil, nil, ""
		if err := receiveExportResource(ctx, w, dir, &resource, pulse); err != nil {
			resource.Error = "incomplete"
			asset.Error = "incomplete"
			asset.Resources = append(asset.Resources, resource)
			return err
		}
		if resource.Error == "" {
			out.Files++
			out.Bytes += resource.Source.Size
		} else {
			asset.Error = "resource_failed"
		}
		asset.Resources = append(asset.Resources, resource)
	}
	return nil
}

func receiveExportHeader(w *wire, value any) error {
	w.conn.SetReadDeadline(time.Now().Add(6 * time.Minute))
	frame, err := w.receive(20 << 10)
	if err != nil {
		return errExportLink
	}
	if json.Unmarshal(frame, value) != nil {
		return errPacket
	}
	return nil
}

func receiveExportResource(ctx context.Context, w *wire, dir *os.File, resource *exportResource, pulse func(int, bool)) error {
	if resource.Error == "resource_read_failed" && resource.Source == nil {
		return nil
	}
	source := resource.Source
	if resource.Error != "" || source == nil || source.Size < 0 || !validExportSHA(source.SHA) {
		return errPacket
	}
	temp, err := exportTemp(dir)
	if err != nil {
		return errExportOutput
	}
	defer os.Remove(temp.Name())
	defer temp.Close()
	hash := sha256.New()
	var size int64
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
		if _, err := temp.Write(frame); err != nil {
			return errExportOutput
		}
		hash.Write(frame)
		size += int64(len(frame))
		pulse(len(frame), false)
	}
	resource.Received = &digest{hex.EncodeToString(hash.Sum(nil)), size}
	if *resource.Received != *source {
		resource.Error = "transfer_mismatch"
		return nil
	}
	if err := temp.Sync(); err != nil {
		return errExportOutput
	}
	readback, err := openSource(dir.Name(), filepath.Base(temp.Name()), false)
	if err != nil {
		return errExportOutput
	}
	tempInfo, tempErr := temp.Stat()
	readInfo, readErr := readback.Stat()
	resource.Readback, err = hashFile(readback)
	readback.Close()
	if err != nil || tempErr != nil || readErr != nil || !os.SameFile(tempInfo, readInfo) {
		return errExportOutput
	}
	if *resource.Readback != *source {
		resource.Error = "readback_mismatch"
		return nil
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	path, err := publishExport(dir, temp, resource.Name, "未命名资源")
	if err != nil {
		return errExportOutput
	}
	resource.Path = filepath.Base(path)
	return nil
}

func validExportSHA(s string) bool {
	value, err := hex.DecodeString(s)
	return err == nil && len(value) == sha256.Size && strings.ToLower(s) == s
}

func makeExportDir(parent, title string) (string, error) {
	for i := 1; i <= 10_000; i++ {
		path := filepath.Join(parent, exportName(title, "未命名相簿", i, false))
		err := os.Mkdir(path, 0700)
		if !errors.Is(err, os.ErrExist) {
			return path, err
		}
	}
	return "", os.ErrExist
}

func exportName(name, fallback string, i int, file bool) string {
	name = strings.Map(func(r rune) rune {
		if strings.ContainsRune("/\\:", r) || unicode.IsControl(r) {
			return '_'
		}
		return r
	}, name)
	if strings.TrimSpace(name) == "" || name == "." || name == ".." {
		name = fallback
	}
	var ext string
	if file {
		ext = filepath.Ext(name)
		if len(ext) >= len(name) || len(ext) > 40 {
			ext = ""
		}
	}
	stem := strings.TrimSuffix(name, ext)
	suffix := ""
	if i > 1 {
		suffix = fmt.Sprintf(" (%d)", i)
	}
	limit := 220 - len(ext) - len(suffix)
	if len(stem) > limit {
		for !utf8.RuneStart(stem[limit]) {
			limit--
		}
		stem = stem[:limit]
	}
	return stem + suffix + ext
}

func sameExportDir(dir *os.File) bool {
	info, err := dir.Stat()
	current, openErr := openSource(dir.Name(), ".", true)
	if err != nil || openErr != nil {
		if current != nil {
			current.Close()
		}
		return false
	}
	defer current.Close()
	entry, err := current.Stat()
	return err == nil && os.SameFile(info, entry)
}

func exportTemp(dir *os.File) (*os.File, error) {
	if !sameExportDir(dir) {
		return nil, errExportOutput
	}
	return os.CreateTemp(dir.Name(), ".photobridge-export-*")
}

func publishExport(dir, input *os.File, name, fallback string) (string, error) {
	if !sameExportDir(dir) {
		return "", errExportOutput
	}
	info, err := input.Stat()
	entry, ls := os.Lstat(input.Name())
	if err != nil || ls != nil || !os.SameFile(info, entry) {
		return "", errExportOutput
	}
	for i := 1; i <= 10_000; i++ {
		base := exportName(name, fallback, i, true)
		path := filepath.Join(dir.Name(), base)
		if runtime.GOOS == "darwin" {
			err = exclusiveRename(dir.Fd(), filepath.Base(input.Name()), base)
		} else {
			err = os.Link(input.Name(), path)
		}
		if errors.Is(err, os.ErrExist) {
			continue
		}
		if err != nil {
			return "", err
		}
		published, err := os.Lstat(path)
		if err != nil || !os.SameFile(info, published) {
			return "", errExportOutput
		}
		return path, nil
	}
	return "", os.ErrExist
}

func writeExportReport(root *os.File, name string, report exportReport) (string, error) {
	temp, err := exportTemp(root)
	if err != nil {
		return "", err
	}
	defer os.Remove(temp.Name())
	defer temp.Close()
	encoder := json.NewEncoder(temp)
	encoder.SetIndent("", "  ")
	if err := encoder.Encode(report); err != nil {
		return "", err
	}
	if err := temp.Sync(); err != nil {
		return "", err
	}
	return publishExport(root, temp, name, "PhotoBridge 导出报告.json")
}
