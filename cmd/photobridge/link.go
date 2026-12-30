package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"time"
)

// Not a valid job ID. This authenticated exchange never serves a manifest.
const probeID = "PhotoBridge/status/1----------------------------"
const wifiPort = 29844

var errPhotoAccess = errors.New("请在 iPhone 设置中为 PhotoBridge 开启照片完整访问权限，再开始同步")
var errSpace = errors.New("iPhone 存储空间不足或无法核实，请减少待同步的图片或清理手机存储空间后重试")
var errLink = errors.New("未能连接目标设备，请在 iPhone 打开 PhotoBridge 并检查连接")
var errVersion = errors.New("请将 iPhone 端 PhotoBridge 升级到 0.9 再连接")

type deviceInfo struct {
	Formats       []string `json:"formats,omitempty"`
	ModelRevision int      `json:"modelRevision,omitempty"`
	Model         string   `json:"model"`
	System        string   `json:"system"`
	Available     *int64   `json:"available,omitempty"`
	Transport     string   `json:"transport"`
	Capacity      string   `json:"capacity"`
}

// A phone first paired without a cable has no USB fingerprint yet.
// An earlier job remains bound to the same authenticated key on promotion.
func wirelessProfile(key []byte) string {
	token := sha256.Sum256(append([]byte("PhotoBridge/Bonjour/1"), key...))
	return fmt.Sprintf("%x", token[:12])
}
func wifiAddress(value string, test bool) (string, error) {
	ip, err := netip.ParseAddr(value)
	if err != nil || !ip.Is4() {
		return "", errLink
	}
	if test {
		if ip.String() != "127.0.0.1" {
			return "", errLink
		}
	} else {
		if !ip.IsPrivate() && !ip.IsLinkLocalUnicast() {
			return "", errLink
		}
		// Never route discovery through a public host, VPN or proxy.
		ifaces, err := net.Interfaces()
		if err != nil {
			return "", errLink
		}
		attached := false
		for _, device := range ifaces {
			if len(device.Name) < 3 || device.Name[:2] != "en" || device.Flags&net.FlagUp == 0 {
				continue
			}
			addresses, _ := device.Addrs()
			for _, addr := range addresses {
				if network, ok := addr.(*net.IPNet); ok && network.Contains(net.IP(ip.AsSlice())) {
					attached = true
				}
			}
		}
		if !attached {
			return "", errLink
		}
	}
	return fmt.Sprintf("%s:%d", ip, wifiPort), nil
}

func dialWifi(ctx context.Context, opts usbOptions) (net.Conn, error) {
	addr, err := wifiAddress(opts.wifi, opts.testWifi)
	if err != nil {
		return nil, err
	}
	dialer := net.Dialer{Timeout: 3 * time.Second}
	return dialer.DialContext(ctx, "tcp4", addr)
}

func probeSession(conn net.Conn, key []byte, transport string, required int64) (deviceInfo, error) {
	var info deviceInfo
	w, err := handshake(conn, key, probeID, transport)
	if err != nil {
		return info, err
	}
	conn.SetDeadline(time.Now().Add(4 * time.Second))
	query, _ := json.Marshal(struct {
		Required int64 `json:"required"`
	}{required})
	if err = w.send(query); err != nil {
		return info, err
	}
	answer, err := w.receive(32 << 10)
	if err != nil {
		return info, err
	}
	if json.Unmarshal(answer, &info) != nil || info.Transport != transport || len(info.Model) == 0 || len(info.Model) > 80 || len(info.System) == 0 || len(info.System) > 40 ||
		info.Available != nil && *info.Available < 0 || (info.Capacity != "ok" && info.Capacity != "low" && info.Capacity != "unknown") {
		return deviceInfo{}, errVersion
	}
	return info, nil
}

func probeDevice(opts usbOptions, required int64) error {
	if opts.device == "" || opts.keyPath == "" || required < 0 || opts.testMux != "" || opts.testWifi && opts.wifi == "" {
		return errLink
	}
	key, err := readUSBKey(opts.keyPath)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
	defer cancel()
	var conn net.Conn
	transport := "usb"
	if opts.wifi != "" {
		transport = "wifi"
		conn, err = dialWifi(ctx, opts)
	} else {
		list, e := usbDevices(ctx, systemMux)
		if e != nil {
			return errLink
		}
		d, e := selectUSB(list, opts.device)
		if e != nil {
			return errLink
		}
		conn, _, err = muxCall(ctx, systemMux, d.ID)
	}
	if err != nil {
		return errLink
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	info, err := probeSession(conn, key, transport, required)
	if err != nil {
		if errors.Is(err, errVersion) {
			return errVersion
		}
		if errors.Is(err, errPair) {
			return errPair
		}
		return errLink
	}
	return printJSON(info)
}

func runWifi(dir string, j *job, opts usbOptions) error {
	if opts.wifi == "" || opts.device == "" || opts.testMux != "" || (opts.testWifi && j.Manifest.Mode == "usb") || (!opts.testWifi && j.Manifest.Mode != "usb") {
		return errors.New("无线任务与目标设备或传输模式不匹配")
	}
	if _, err := wifiAddress(opts.wifi, opts.testWifi); err != nil {
		return err
	}
	key, err := readUSBKey(opts.keyPath)
	if err != nil {
		return err
	}
	lock, err := lockJob(dir)
	if err != nil {
		return err
	}
	defer lock.Close()
	pin := dir + "/usb-device.json"
	var known string
	if err = read(pin, &known); err == nil {
		if known != opts.device && known != wirelessProfile(key) {
			return errors.New("任务已绑定到另一台手机")
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	s := newServer(dir, j)
	s.live = opts.progress
	if err = s.restoreLinks(); err != nil {
		return err
	}
	logEvent(dir, event{Event: "wifi_start"})
	defer logEvent(dir, event{Event: "wifi_stop"})
	// Stop after a bounded reconnect window. Resume with the same identity if DHCP changed.
	for attempt := 0; attempt < 4; attempt++ {
		if attempt > 0 {
			time.Sleep(2 * time.Second)
		}
		conn, e := dialWifi(context.Background(), opts)
		if e != nil {
			continue
		}
		w, e := handshake(conn, key, j.Manifest.Job, "wifi")
		if e == nil {
			if known == "" {
				if e = save(pin, opts.device); e != nil {
					conn.Close()
					return e
				}
				known = opts.device
			}
			if e = save(dir+"/transport.json", "wifi"); e != nil {
				conn.Close()
				return e
			}
			logEvent(dir, event{Event: "wifi_authenticated"})
			e = s.usbSession(w, opts.once)
		}
		conn.Close()
		if e == nil {
			result, e := summarize(dir, j, false, false)
			if e != nil {
				return e
			}
			return printJSON(result)
		}
		if errors.Is(e, errPhotoAccess) || errors.Is(e, errPair) || errors.Is(e, errHistoryChanged) || errors.Is(e, errAlbumConflict) || errors.Is(e, errUpgrade) || errors.Is(e, errSpace) {
			return e
		}
		logEvent(dir, event{Event: "wifi_disconnected"})
	}
	return errors.New("无线连接中断，请检查同一局域网并重新开始以续传")
}
