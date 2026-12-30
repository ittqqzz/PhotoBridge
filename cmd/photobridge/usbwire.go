package main

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"
)

const packetSize = 256 << 10

var errPair = errors.New("device authentication failed, check pairing key")
var errPacket = errors.New("invalid USB packet")

// The Mac opens the USB connection, then the phone pulls requests over it.
// Both peers contribute fresh random data for each connection. Separate
// directional counters are used only with the resulting per-session key.
type wire struct {
	conn           net.Conn
	aead           cipher.AEAD
	sent, received uint64
}

func handshake(conn net.Conn, key []byte, jobID, transport string) (*wire, error) {
	conn.SetDeadline(time.Now().Add(10 * time.Second))
	seed := make([]byte, 64)
	if _, err := rand.Read(seed[:32]); err != nil {
		return nil, err
	}
	if _, err := conn.Write(seed[:32]); err != nil {
		return nil, err
	}
	if _, err := io.ReadFull(conn, seed[32:]); err != nil {
		return nil, err
	}
	derive := hmac.New(sha256.New, key)
	if transport == "wifi" {
		derive.Write([]byte("PhotoBridge/WiFi/1"))
	} else {
		derive.Write([]byte("PhotoBridge/USB/1"))
	}
	derive.Write(seed)
	block, err := aes.NewCipher(derive.Sum(nil))
	if err != nil {
		return nil, err
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	w := &wire{conn: conn, aead: aead}
	hello, err := w.receive(16)
	if err != nil {
		return nil, err
	}
	if string(hello) != "PhotoBridge/1" {
		return nil, errPair
	}
	if err = w.send([]byte(jobID)); err != nil {
		return nil, err
	}
	return w, nil
}

func nonce(prefix string, seq uint64) []byte {
	n := make([]byte, 12)
	copy(n, prefix)
	binary.BigEndian.PutUint64(n[4:], seq)
	return n
}
func (w *wire) send(data []byte) error {
	if len(data) > packetSize {
		return errPacket
	}
	frame := make([]byte, 4, 4+len(data)+w.aead.Overhead())
	frame = w.aead.Seal(frame, nonce("mac1", w.sent), data, nil)
	w.sent++
	binary.BigEndian.PutUint32(frame, uint32(len(frame)-4))
	_, err := w.conn.Write(frame)
	return err
}
func (w *wire) receive(limit uint32) ([]byte, error) {
	var size uint32
	if err := binary.Read(w.conn, binary.BigEndian, &size); err != nil {
		return nil, err
	}
	tag := uint32(w.aead.Overhead())
	if size < tag || size > limit+tag {
		return nil, errPacket
	}
	data := make([]byte, size)
	if _, err := io.ReadFull(w.conn, data); err != nil {
		return nil, err
	}
	plain, err := w.aead.Open(data[:0], nonce("ios1", w.received), data, nil)
	if err != nil {
		return nil, errPair
	}
	w.received++
	return plain, nil
}

var errHistoryChanged = errors.New("原相簿或照片已变更。请勾选对应文件夹，点「重置任务」后重新同步。")
var errAlbumConflict = errors.New("无法安全选择相簿，请检查同名、只读或已变更的相簿")
var errUpgrade = errors.New("请先更新 iPhone 端 PhotoBridge，需要 0.9 或以上版本")

type usbRequest struct {
	Formats     []string `json:"formats,omitempty"`
	Available   *int64   `json:"available,omitempty"`
	AlbumPolicy string   `json:"albumPolicy"`
	Offset      int64    `json:"offset"`
	Path        string   `json:"path"`
	Method      string   `json:"method"`
	Body        []byte   `json:"body"`
	Match       string   `json:"match"`
	Receiver    string   `json:"receiver"`
	Command     string   `json:"command"`
}

// Adapt the existing handler in memory. Never expose a Mac TCP listener or
// create an arbitrary forwarding proxy. Stream file chunks straight to USB.
type usbResponse struct {
	meter      *progressMeter
	closeAfter bool
	header     http.Header
	wire       *wire
	status     int
	err        error
}

func (out *usbResponse) Header() http.Header { return out.header }
func (out *usbResponse) WriteHeader(code int) {
	if out.status != 0 {
		return
	}
	out.status = code
	data, _ := json.Marshal(struct {
		Status int    `json:"status"`
		ETag   string `json:"etag"`
		Length string `json:"length"`
		Close  bool   `json:"close,omitempty"`
	}{code, out.header.Get("ETag"), out.header.Get("Content-Length"), out.closeAfter && code == 204})
	out.err = out.wire.send(data)
}
func (out *usbResponse) Write(p []byte) (int, error) {
	out.WriteHeader(200)
	n := 0
	for len(p) > 0 && out.err == nil {
		count := min(len(p), packetSize)
		out.err = out.wire.send(p[:count])
		if out.err == nil {
			n += count
			if out.meter != nil {
				out.meter.sent(count, false)
			}
		}
		p = p[count:]
	}
	return n, out.err
}

// Samples contain file payload only, never manifest bytes or already
// downloaded ranges. Capacity is measured on the receiver, not estimated.
type progressMeter struct {
	last  time.Time
	bytes int64
	free  *int64
}

func (m *progressMeter) sent(n int, force bool) {
	m.bytes += int64(n)
	now := time.Now()
	seconds := now.Sub(m.last).Seconds()
	if seconds < 0.75 && !force {
		return
	}
	data, _ := json.Marshal(struct {
		Speed     float64 `json:"speed"`
		Available *int64  `json:"available,omitempty"`
	}{float64(m.bytes) / max(seconds, 0.001) / 1e6, m.free})
	fmt.Fprintln(os.Stderr, "PB", string(data))
	m.bytes = 0
	m.last = now
}

func (s *server) usbSession(w *wire, once bool) error {
	meter := progressMeter{last: time.Now()}
	for {
		w.conn.SetDeadline(time.Now().Add(5 * time.Minute))
		frame, err := w.receive(20 << 10)
		if err != nil {
			return err
		}
		var query usbRequest
		if json.Unmarshal(frame, &query) != nil || !strings.HasPrefix(query.Path, "/v1/") ||
			(query.Method != "GET" && query.Method != "POST") {
			return errPacket
		}
		if query.Path == "/v1/manifest" && s.j.Manifest.Mode == "usb" {
			if query.AlbumPolicy != "append-v1" || len(query.Formats) == 0 {
				return errUpgrade
			}
			if err := s.reconcileFormats(query.Formats); err != nil {
				return err
			}
		}
		if s.live {
			if query.Available != nil && *query.Available >= 0 {
				meter.free = query.Available
			}
			meter.sent(0, query.Path == "/v1/complete")
		}
		if query.Path == "/v1/permission-blocked" && query.Method == "POST" {
			logEvent(s.dir, event{Event: "permission_blocked"})
			return errPhotoAccess
		}
		if query.Path == "/v1/storage-blocked" && query.Method == "POST" {
			logEvent(s.dir, event{Event: "storage_blocked"})
			return errSpace
		}
		if query.Path == "/v1/album-conflict" && query.Method == "POST" {
			if query.Command == "history_changed" {
				logEvent(s.dir, event{Event: "history_changed"})
				return errHistoryChanged
			}
			logEvent(s.dir, event{Event: "album_conflict"})
			return errAlbumConflict
		}
		req, err := http.NewRequest(query.Method, query.Path, bytes.NewReader(query.Body))
		if err != nil {
			return errPacket
		}
		req.Header.Set("Authorization", "Bearer "+s.token)
		req.Header.Set("If-Match", query.Match)
		req.Header.Set("X-Receiver", query.Receiver)
		req.Header.Set("X-Command", query.Command)
		if query.Offset != 0 {
			if query.Offset < 0 || query.Method != "GET" || !strings.HasPrefix(query.Path, "/v1/files/") {
				return errPacket
			}
			req.Header.Set("Range", "bytes="+strconv.FormatInt(query.Offset, 10)+"-")
			if it, ok := s.byID[strings.TrimPrefix(query.Path, "/v1/files/")]; ok && it.Source != nil && query.Offset < it.Source.Size {
				logEvent(s.dir, event{Event: "resume_bytes", Item: it.ID, Bytes: query.Offset})
			}
		}
		out := &usbResponse{closeAfter: once && query.Path == "/v1/complete", header: make(http.Header), wire: w}
		if s.live && strings.HasPrefix(query.Path, "/v1/files/") {
			out.meter = &meter
		}
		s.ServeHTTP(out, req)
		out.WriteHeader(200)
		if out.err != nil {
			return out.err
		}
		if err = w.send(nil); err != nil {
			return err
		}
		if once && query.Path == "/v1/complete" && out.status == 204 {
			return nil
		}
	}
}
