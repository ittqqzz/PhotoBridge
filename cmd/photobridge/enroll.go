package main

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"strings"
	"time"
)

const enrollTag = "PBPair/1"
const wirelessEnrollTag = "PBPair/2"

func normalizeCode(input string) (string, error) {
	code := strings.ToUpper(strings.TrimSpace(input))
	if len(code) != 6 {
		return "", errors.New("请输入 6 位配对码")
	}
	for _, c := range code {
		if !strings.ContainsRune("ABCDEFGHJKLMNPQRSTUVWXYZ23456789", c) {
			return "", errors.New("配对码字符无效")
		}
	}
	return code, nil
}

// The short code authorizes a single USB enrollment. It is never used as
// the long-term transfer key. Each attempt uses new ephemeral X25519 keys.
func enrollSession(conn net.Conn, code string) ([]byte, error) {
	return enrollWithApproval(conn, code, nil)
}

func enrollWithApproval(conn net.Conn, code string, show func(string) error) ([]byte, error) {
	tag := enrollTag
	if show != nil {
		tag = wirelessEnrollTag
	}
	conn.SetDeadline(time.Now().Add(12 * time.Second))
	private, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	hello := make([]byte, 32, 64)
	copy(hello, tag)
	if _, err = rand.Read(hello[8:]); err != nil {
		return nil, err
	}
	hello = append(hello, private.PublicKey().Bytes()...)
	if _, err = conn.Write(hello); err != nil {
		return nil, err
	}
	peer := make([]byte, 32)
	if _, err = io.ReadFull(conn, peer); err != nil {
		return nil, errPair
	}
	pub, err := ecdh.X25519().NewPublicKey(peer)
	if err != nil {
		return nil, errPair
	}
	shared, err := private.ECDH(pub)
	if err != nil {
		return nil, errPair
	}
	derive := hmac.New(sha256.New, shared)
	derive.Write(hello)
	derive.Write(peer)
	derive.Write([]byte(code))
	block, err := aes.NewCipher(derive.Sum(nil))
	if err != nil {
		return nil, err
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	w := wire{conn: conn, aead: aead}
	if err = w.send([]byte(tag)); err != nil {
		return nil, err
	}
	if show != nil {
		confirmation := hmac.New(sha256.New, derive.Sum(nil))
		confirmation.Write([]byte("PhotoBridge/Confirm/2"))
		if err = show(fmt.Sprintf("%X", confirmation.Sum(nil)[:3])); err != nil {
			return nil, err
		}
		conn.SetDeadline(time.Now().Add(65 * time.Second))
	}
	key, err := w.receive(16)
	if err != nil || len(key) != 16 {
		return nil, errPair
	}
	return key, nil
}

func enrollUSB(opts usbOptions) error {
	if opts.keyPath == "" || opts.testMux != "" || opts.testWifi {
		return errors.New("请指定新密钥文件")
	}
	if _, e := os.Lstat(opts.keyPath); !errors.Is(e, os.ErrNotExist) {
		return errors.New("密钥文件已存在或不可访问")
	}
	if st, e := os.Stdin.Stat(); e == nil && st.Mode()&os.ModeCharDevice != 0 {
		_, _ = os.Stderr.WriteString("输入 iPhone 上的 6 位配对码并回车（不回显）\n")
	}
	cmd := exec.Command("/bin/bash", "-c", `IFS= read -rs code && printf '%s' "$code"`)
	cmd.Stdin = os.Stdin
	input, err := cmd.Output()
	if err != nil {
		return errors.New("无法读取配对码")
	}
	code, err := normalizeCode(string(input))
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if opts.wifi != "" {
		if opts.device != "" {
			return errors.New("无线配对请指定手机地址")
		}
		conn, err := dialWifi(ctx, opts)
		if err != nil {
			return errors.New("无法连接手机，请检查 IP 地址和两端本地网络权限")
		}
		defer conn.Close()
		path := opts.keyPath + ".confirm"
		created := false
		key, err := enrollWithApproval(conn, code, func(value string) error {
			if st, e := os.Stdout.Stat(); e == nil && st.Mode()&os.ModeCharDevice != 0 {
				fmt.Fprintln(os.Stdout, "请在手机上确认核对码一致", value)
			}
			f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
			if err != nil {
				return err
			}
			created = true
			defer f.Close()
			_, err = f.WriteString(value)
			return err
		})
		if created {
			os.Remove(path)
		}
		if err != nil {
			return errors.New("无线配对未完成，请在手机端 0.8.1 或更高版本打开配对码并确认核对码")
		}
		return writeUSBKey(opts.keyPath, key)
	}
	devices, err := usbDevices(ctx, systemMux)
	if err != nil {
		return err
	}
	device, err := selectUSB(devices, opts.device)
	if err != nil {
		return err
	}
	conn, _, err := muxCall(ctx, systemMux, device.ID)
	if err != nil {
		return errors.New("请打开手机接收端并显示配对码")
	}
	defer conn.Close()
	key, err := enrollSession(conn, code)
	if err != nil {
		return errors.New("配对未完成，请检查配对码或重新生成")
	}
	return writeUSBKey(opts.keyPath, key)
}
