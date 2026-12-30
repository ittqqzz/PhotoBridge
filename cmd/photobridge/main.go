package main

import (
	"bytes"
	"context"
	"errors"
	"flag"
	"fmt"
	"image"
	"image/color"
	"image/jpeg"
	"image/png"
	"os"
	"path/filepath"
)

func main() {
	if err := run(os.Args[1:]); err != nil {
		var pe *os.PathError
		if errors.As(err, &pe) {
			err = fmt.Errorf("%s: %v", pe.Op, pe.Err)
		}
		fmt.Fprintln(os.Stderr, "photobridge:", err)
		if errors.Is(err, errPair) {
			os.Exit(13)
		}
		if errors.Is(err, errVersion) || errors.Is(err, errExportVersion) {
			os.Exit(14)
		}
		if errors.Is(err, errSpace) {
			os.Exit(15)
		}
		if errors.Is(err, errHistoryChanged) {
			os.Exit(12)
		}
		os.Exit(1)
	}
}
func run(args []string) error {
	return runWithDialog(args, macDialog)
}
func runWithDialog(args []string, dialog folderDialog) error {
	if len(args) < 1 {
		return errors.New("use probe, wifi, samples, sync, scan, refresh, plan, enroll, pair, usb-devices, usb, export-albums, export, serve, status, report, resume or retry")
	}
	f := flag.NewFlagSet(args[0], flag.ContinueOnError)
	formats := f.String("formats", "", "image source UTIs of the paired receiver")
	failed := f.String("failed", "", "only retry failed item ID or all")
	dir := f.String("job", "", "job directory")
	source := f.String("source", "", "scan only this folder's first level (omit to choose in macOS)")
	parent := f.String("album-parent", "", "require source to be a real direct child of this folder")
	defaultMode := "offline"
	if args[0] == "sync" {
		defaultMode = "usb"
	}
	mode := f.String("mode", defaultMode, "offline, simulator or usb")
	var usb usbOptions
	f.BoolVar(&usb.progress, "progress", false, "stream live telemetry to stderr")
	required := f.Int64("required", 0, "requested bytes to check on receiver")
	f.StringVar(&usb.wifi, "wifi", "", "local PhotoBridge receiver IPv4 address")
	f.BoolVar(&usb.testWifi, "test-wifi", false, "only for an isolated loopback receiver")
	f.StringVar(&usb.keyPath, "key", "", "private pairing file")
	f.StringVar(&usb.device, "device", "", "USB device identifier from usb-devices")
	f.BoolVar(&usb.once, "once", args[0] == "sync", "stop after a transfer pass and print status")
	f.StringVar(&usb.testMux, "test-mux", "", "synthetic simulator/offline test socket only")
	out := f.String("out", "", "samples or album export directory")
	port := f.Int("port", 0, "loopback port (0 = dynamic)")
	paths := f.Bool("paths", false, "include titles in plan or relative paths and titles in report")
	f.Bool("json", true, "JSON is the default")
	if err := f.Parse(args[1:]); err != nil {
		return err
	}
	if f.NArg() != 0 {
		return errors.New("unexpected arguments")
	}
	if (usb.wifi != "" || usb.testWifi) && args[0] != "wifi" && args[0] != "probe" && args[0] != "enroll" && args[0] != "pair" {
		return errors.New("无线参数只适用于 wifi、probe 或配对")
	}
	switch args[0] {
	case "export-albums", "export":
		return runAlbumExport(usb, args[0] == "export-albums", *out)
	case "probe":
		return probeDevice(usb, *required)
	case "pair", "enroll":
		return enrollUSB(usb)
	case "usb-devices":
		devices, err := usbDevices(context.Background(), systemMux)
		if err != nil {
			return err
		}
		return printJSON(devices)
	}
	if args[0] == "samples" && *out != "" {
		return samples(*out)
	}
	if *dir == "" {
		return errors.New("--job is required")
	}
	if args[0] == "refresh" {
		j, err := refreshAlbum(*dir, *source, *parent, dialog)
		if err != nil {
			return err
		}
		result, err := summarize(*dir, j, false, *paths)
		if err != nil {
			return err
		}
		return printJSON(result)
	}
	var j *job
	var err error
	if args[0] == "sync" || args[0] == "scan" {
		if *parent != "" {
			if err := checkAlbumSource(*parent, *source); err != nil {
				return err
			}
		}
		if args[0] == "sync" && (*mode != "usb" || usb.keyPath == "" || usb.testMux != "") {
			return errors.New("sync 需要 USB 配对文件，请指定 --key")
		}
		j, err = scanWithDialog(*source, *dir, *mode, dialog)
	} else {
		j, err = loadJob(*dir)
	}
	if err != nil {
		return err
	}
	if j.Manifest.Version != manifestVersion && args[0] != "report" && args[0] != "status" && args[0] != "plan" {
		return errors.New("旧版多层任务仅供查看，已停止同步。请先核对历史报告，避免重复导入")
	}
	switch args[0] {
	case "prepare":
		return prepare(*dir, *source, *formats, *failed, dialog)
	case "scan", "plan", "status", "report":
		result, err := summarize(*dir, j, args[0] == "report", *paths && (args[0] == "plan" || args[0] == "report"))
		if err != nil {
			return err
		}
		return printJSON(result)
	case "serve":
		return serve(*dir, j, *port)
	case "wifi":
		return runWifi(*dir, j, usb)
	case "sync", "usb":
		return runUSB(*dir, j, usb)
	case "resume", "retry":
		c := command{ID: randomID(), Action: args[0]}
		if err := save(filepath.Join(*dir, "command.json"), c); err != nil {
			return err
		}
		logEvent(*dir, event{Event: c.Action})
		return printJSON(c)
	}
	return errors.New("unknown command")
}

// Fixture encoding is isolated from the sender. Only newly generated pixels enter it.
func samples(out string) error {
	if err := os.Mkdir(out, 0700); err != nil {
		return err
	}
	render := func(seed uint8, isPNG bool) ([]byte, error) {
		width, height := 480, 320
		if seed == 21 {
			width, height = 1280, 960
		}
		img := image.NewRGBA(image.Rect(0, 0, width, height))
		for y := 0; y < height; y++ {
			for x := 0; x < width; x++ {
				blue := uint8(x^y) * seed
				if seed == 21 {
					blue = uint8((x*x + y*y) ^ (x * y >> 4))
				}
				img.SetRGBA(x, y, color.RGBA{uint8(x) + seed, uint8(y) + seed, blue, 255})
			}
		}
		var buf bytes.Buffer
		var err error
		if isPNG {
			err = png.Encode(&buf, img)
		} else {
			err = jpeg.Encode(&buf, img, &jpeg.Options{Quality: 91})
		}
		return buf.Bytes(), err
	}
	a, err := render(1, false)
	if err != nil {
		return err
	}
	b, err := render(9, false)
	if err != nil {
		return err
	}
	c, err := render(5, true)
	if err != nil {
		return err
	}
	d, err := render(21, true)
	if err != nil {
		return err
	}
	for rel, data := range map[string][]byte{
		"A 旅行/01相机.jpg":     b,
		"A 旅行/02损坏.jpg":     []byte("invalid fixture"),
		"A 旅行/合照.png":       d,
		"A 旅行/海边.jpg":       a,
		"A 旅行/海边副本.jpg":     a,
		"A 旅行/截图 1.PNG":     c,
		"A 旅行/说明.txt":       []byte("unsupported fixture"),
		"B 家庭/合照.png":       d,
		"B 家庭/海边.jpg":       a,
		"B 家庭/忽略/海边.jpg":    b,
		"B 家庭/忽略/深层/截图.png": c,
	} {
		path := filepath.Join(out, rel)
		if err = os.MkdirAll(filepath.Dir(path), 0700); err != nil {
			return err
		}
		if err = os.WriteFile(path, data, 0600); err != nil {
			return err
		}
	}
	return nil
}
