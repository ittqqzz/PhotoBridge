package main

import (
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

type usbOptions struct {
	progress                       bool
	keyPath, device, testMux, wifi string
	testWifi                       bool
	once                           bool
}

func parseUSBKey(value string) ([]byte, error) {
	cleaned := strings.NewReplacer(" ", "", "-", "").Replace(strings.TrimSpace(value))
	key, err := hex.DecodeString(cleaned)
	if err != nil || len(key) != 16 {
		return nil, errors.New("expected 32 hexadecimal characters")
	}
	return key, nil
}

func writeUSBKey(path string, key []byte) error {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	_, err = f.WriteString(hex.EncodeToString(key) + "\n")
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	return err
}

func readUSBKey(path string) ([]byte, error) {
	st, err := os.Lstat(path)
	if err != nil || !st.Mode().IsRegular() || st.Mode().Perm()&0077 != 0 || st.Size() > 128 {
		return nil, errors.New("use pair --key to create an owner-only pairing file")
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return parseUSBKey(string(data))
}

func runUSB(dir string, j *job, options usbOptions) error {
	socket := systemMux
	// Test runs can never dial the real system daemon or report a device result.
	if options.testMux != "" {
		if j.Manifest.Mode == "usb" || !strings.HasSuffix(options.testMux, ".test-mux") {
			return errors.New("invalid test transport")
		}
		socket = options.testMux
	} else if j.Manifest.Mode != "usb" {
		return errors.New("scan with --mode usb for a wired device job")
	}
	key, err := readUSBKey(options.keyPath)
	if err != nil {
		return err
	}
	lock, err := lockJob(dir)
	if err != nil {
		return err
	}
	defer lock.Close()
	logEvent(dir, event{Event: "usb_start"})
	defer logEvent(dir, event{Event: "usb_stop"})
	server := newServer(dir, j)
	server.live = options.progress
	if err := server.restoreLinks(); err != nil {
		return err
	}
	target := options.device
	pin := filepath.Join(dir, "usb-device.json")
	var known string
	if err := read(pin, &known); err == nil {
		if known == wirelessProfile(key) && target != "" {
			// First USB use after wireless-only enrollment. Retain the key pin.
		} else if known == "" || target != "" && known != target {
			return errors.New("job is already paired to a different USB device")
		} else {
			target = known
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	last := ""
	logState := func(message string) {
		if last != message {
			fmt.Fprintln(os.Stderr, message)
			last = message
		}
	}
	for ctx.Err() == nil {
		devices, err := usbDevices(ctx, socket)
		if err != nil {
			return err
		}
		device, err := selectUSB(devices, target)
		if errors.Is(err, errMultiple) {
			return err
		}
		if err == nil {
			var conn net.Conn
			conn, _, err = muxCall(ctx, socket, device.ID)
			if err == nil {
				cancel := context.AfterFunc(ctx, func() { conn.Close() })
				var channel *wire
				channel, err = handshake(conn, key, j.Manifest.Job, "usb")
				if err == nil {
					if known == "" {
						known = device.Fingerprint
						target = known
						if e := save(pin, known); e != nil {
							cancel()
							conn.Close()
							return e
						}
					}
					if e := save(filepath.Join(dir, "transport.json"), "usb"); e != nil {
						cancel()
						conn.Close()
						return e
					}
					logEvent(dir, event{Event: "usb_authenticated"})
					logState("USB 已配对，正在处理任务")
					err = server.usbSession(channel, options.once)
				}
				cancel()
				conn.Close()
				if err == nil {
					result, e := summarize(dir, j, false, false)
					if e != nil {
						return e
					}
					return printJSON(result)
				}
				logEvent(dir, event{Event: "usb_disconnected"})
				if errors.Is(err, errPhotoAccess) || errors.Is(err, errSpace) || errors.Is(err, errHistoryChanged) || errors.Is(err, errAlbumConflict) || errors.Is(err, errUpgrade) {
					return err
				}
				if errors.Is(err, errPair) {
					logEvent(dir, event{Event: "pair_rejected"})
					return err
				}
			}
		}
		if errors.Is(err, errMux) {
			return err
		}
		if errors.Is(err, errNoDevice) {
			logState("等待匹配的 USB 设备")
		} else {
			logState("等待 USB 重连，请解锁并打开 PhotoBridge 接收")
		}
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(2 * time.Second):
		}
	}
	return nil
}
