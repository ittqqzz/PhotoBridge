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

var errExportVersion = errors.New("请将 iPhone 端 PhotoBridge 更新到 0.9.2 或以上版本")

type exportFolder struct {
	ID    string `json:"id"`
	Title string `json:"title"`
}

type exportAlbum struct {
	exportFolder
	Folders []exportFolder `json:"folders"`
	Count   int            `json:"count"`
	Members []exportMember `json:"members,omitempty"`
	Unfiled bool           `json:"unfiled,omitempty"`
}

type exportCatalog struct {
	Version int           `json:"version"`
	Albums  []exportAlbum `json:"albums"`
	Error   string        `json:"error,omitempty"`
}

type exportMember struct {
	ID       string `json:"id"`
	Revision string `json:"revision"`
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
	Revision  string           `json:"revision,omitempty"`
	Resources []exportResource `json:"resources"`
	Error     string           `json:"error,omitempty"`
}

type exportedAlbum struct {
	exportAlbum
	Path   string          `json:"path,omitempty"`
	Assets []exportedAsset `json:"assets"`
}

type exportProgress struct {
	Total            int     `json:"total"`
	Processed        int     `json:"processed"`
	Verified         int     `json:"verified"`
	Failed           int     `json:"failed"`
	Files            int     `json:"files"`
	Bytes            int64   `json:"bytes"`
	Speed            float64 `json:"speed"`
	Reused           int     `json:"reused"`
	ResumedBytes     int64   `json:"resumedBytes"`
	TransferredBytes int64   `json:"transferredBytes"`
	AlbumsDone       int     `json:"albumsDone"`
	AlbumsTotal      int     `json:"albumsTotal"`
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
	if json.Unmarshal(data.Bytes(), &catalog) != nil || catalog.Version != 2 {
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
	key, err := readUSBKey(opts.keyPath)
	if err != nil {
		return err
	}
	discovery, cancelDiscovery := context.WithTimeout(ctx, 6*time.Second)
	devices, err := usbDevices(discovery, mux)
	cancelDiscovery()
	if err != nil {
		return errLink
	}
	device, err := selectUSB(devices, opts.device)
	if err != nil {
		return errLink
	}
	connect := func(ctx context.Context) (*wire, func(), error) {
		dial, cancel := context.WithTimeout(ctx, 6*time.Second)
		defer cancel()
		conn, _, err := muxCall(dial, mux, device.ID)
		if err != nil {
			return nil, nil, errLink
		}
		stop := context.AfterFunc(ctx, func() { conn.Close() })
		close := func() { stop(); conn.Close() }
		w, err := handshake(conn, key, exportID, "usb")
		if err != nil {
			close()
			return nil, nil, err
		}
		conn.SetDeadline(time.Now().Add(2 * time.Minute))
		return w, close, nil
	}
	operation := "list"
	if !list {
		operation = "plan"
	}
	catalog, err := loadExportCatalog(ctx, connect, exportRequest{Operation: operation, Selection: selection})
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
	lock, err := lockJob(destination)
	if err != nil {
		return errors.New("目标文件夹中已有导出任务正在运行")
	}
	defer lock.Close()
	state, err := directoryExportState(destination, opts.device)
	if err != nil {
		return err
	}
	report := exportReport{Version: 2, Transport: transport, Started: time.Now().UTC()}
	report.Outcome.Total = total
	report.Outcome.AlbumsTotal = len(catalog.Albums)
	for _, album := range catalog.Albums {
		report.Albums = append(report.Albums, exportedAlbum{exportAlbum: album, Assets: []exportedAsset{}})
	}
	transferErr := runExportQueue(ctx, connect, state, &report, opts.progress)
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
	reportPath, reportErr := state.writeReport(reportName, report)
	if reportErr == nil {
		report.Outcome.Report = reportPath
	} else {
		report.Outcome.Error = strings.TrimSpace(report.Outcome.Error + " 无法保存导出报告，请检查目标文件夹权限和剩余空间。")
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
		if selection != nil {
			if len(album.Members) != album.Count {
				return 0, errPacket
			}
			members := make(map[string]bool, len(album.Members))
			for _, member := range album.Members {
				if member.ID == "" || members[member.ID] {
					return 0, errPacket
				}
				members[member.ID] = true
			}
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

var errExportLink = errors.New("导出连接中断，请保持 iPhone 解锁并打开 PhotoBridge")
var errExportOutput = errors.New("无法写入或核对导出文件，请检查目标文件夹权限和剩余空间")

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

func publishExport(dir, input *os.File, name, fallback string, reserve func(string) error) (string, error) {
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
		if reserve != nil {
			if _, err := os.Lstat(path); err == nil {
				continue
			} else if !errors.Is(err, os.ErrNotExist) {
				return "", err
			}
			if err := reserve(base); err != nil {
				return "", err
			}
		}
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
	return publishExport(root, temp, name, "PhotoBridge 导出报告.json", nil)
}
