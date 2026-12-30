package main

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"math/bits"
	"net"
	"strconv"
	"time"
)

const systemMux = "/var/run/usbmuxd"
const receiverPort uint16 = 29843

type usbDevice struct {
	ID          uint32 `json:"-"`
	Fingerprint string `json:"device"`
}

// usbmuxd plist v1. Ignore unrelated device properties and never print serial numbers.
type plistNode struct {
	XMLName xml.Name
	Value   string      `xml:",chardata"`
	Fields  []plistNode `xml:",any"`
}

func (n plistNode) get(key string) plistNode {
	if n.XMLName.Local == "dict" {
		for i := 0; i+1 < len(n.Fields); i += 2 {
			if n.Fields[i].XMLName.Local == "key" && n.Fields[i].Value == key {
				return n.Fields[i+1]
			}
		}
	}
	return plistNode{}
}

var errMux = errors.New("invalid usbmuxd response")
var errNoDevice = errors.New("waiting for a matching USB device")
var errMultiple = errors.New("multiple USB devices, use usb-devices and --device")
var errReceiver = errors.New("waiting for PhotoBridge on the unlocked USB device")

// One request per Unix connection. Connect switches to an unframed byte stream,
// so never buffer or read past the declared response length.
func muxCall(ctx context.Context, socket string, device uint32) (net.Conn, plistNode, error) {
	var empty plistNode
	dialer := net.Dialer{Timeout: 4 * time.Second}
	conn, err := dialer.DialContext(ctx, "unix", socket)
	if err != nil {
		return nil, empty, err
	}
	ok := false
	defer func() {
		if !ok {
			conn.Close()
		}
	}()
	conn.SetDeadline(time.Now().Add(8 * time.Second))
	method, extra := "ListDevices", ""
	if device != 0 {
		method = "Connect"
		extra = fmt.Sprintf("<key>DeviceID</key><integer>%d</integer><key>PortNumber</key><integer>%d</integer>", device, bits.ReverseBytes16(receiverPort))
	}
	body := []byte(`<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>
<key>MessageType</key><string>` + method + `</string>
<key>ClientVersionString</key><string>PhotoBridge 0.2</string>
<key>ProgName</key><string>PhotoBridge</string>
<key>kLibUSBMuxVersion</key><integer>3</integer>` + extra + `</dict></plist>`)
	header := [4]uint32{uint32(16 + len(body)), 1, 8, 1}
	if err = binary.Write(conn, binary.LittleEndian, header); err != nil {
		return nil, empty, err
	}
	if _, err = conn.Write(body); err != nil {
		return nil, empty, err
	}
	if err = binary.Read(conn, binary.LittleEndian, &header); err != nil {
		return nil, empty, err
	}
	if header[0] <= 16 || header[0] > 4<<20 || header[1] != 1 || header[2] != 8 || header[3] != 1 {
		return nil, empty, errMux
	}
	reply := make([]byte, header[0]-16)
	if _, err = io.ReadFull(conn, reply); err != nil {
		return nil, empty, err
	}
	var root plistNode
	if xml.Unmarshal(reply, &root) != nil || root.XMLName.Local != "plist" || len(root.Fields) != 1 || root.Fields[0].XMLName.Local != "dict" {
		return nil, empty, errMux
	}
	value := root.Fields[0]
	if device != 0 {
		number := value.get("Number")
		if value.get("MessageType").Value != "Result" || number.XMLName.Local != "integer" {
			return nil, empty, errMux
		}
		if number.Value != "0" {
			return nil, empty, errReceiver
		}
	}
	conn.SetDeadline(time.Time{})
	ok = true
	return conn, value, nil
}

func usbDevices(ctx context.Context, socket string) ([]usbDevice, error) {
	conn, reply, err := muxCall(ctx, socket, 0)
	if err != nil {
		return nil, err
	}
	conn.Close()
	list := reply.get("DeviceList")
	if list.XMLName.Local != "array" {
		return nil, errMux
	}
	result := []usbDevice{}
	for _, entry := range list.Fields {
		props := entry.get("Properties")
		serial := props.get("SerialNumber").Value
		if props.get("ConnectionType").Value != "USB" || serial == "" {
			continue
		}
		inner, outer := props.get("DeviceID").Value, entry.get("DeviceID").Value
		if inner == "" {
			inner = outer
		} else if outer != "" && inner != outer {
			return nil, errMux
		}
		id, err := strconv.ParseUint(inner, 10, 32)
		if err != nil || id == 0 {
			continue
		}
		sum := sha256.Sum256([]byte(serial))
		result = append(result, usbDevice{uint32(id), fmt.Sprintf("%x", sum[:12])})
	}
	return result, nil
}

func selectUSB(devices []usbDevice, want string) (usbDevice, error) {
	var chosen usbDevice
	for _, d := range devices {
		if want != "" && d.Fingerprint != want {
			continue
		}
		if chosen.ID != 0 {
			return usbDevice{}, errMultiple
		}
		chosen = d
	}
	if chosen.ID == 0 {
		return usbDevice{}, errNoDevice
	}
	return chosen, nil
}
