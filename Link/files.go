package main

/*
#include <stdint.h>
*/
import "C"

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"

	"github.com/pion/webrtc/v4"
)

const (
	maxFile   = 256 << 20
	chunkSize = 32 << 10
)

var errSendCancelled = errors.New("cancelled")

type fileMeta struct {
	Name string `json:"name"`
	Size int64  `json:"size"`
	Seq  int64  `json:"seq,omitempty"`
}

type transfers struct {
	mu         sync.Mutex
	channel    atomic.Pointer[webrtc.DataChannel]
	inbox      string
	file       *os.File
	expected   fileMeta
	used       int64
	busy       atomic.Bool
	sendCancel atomic.Bool
	sendSeq    atomic.Int64
}

func (t *transfers) cancelDownload(text string) bool {
	if !t.busy.Load() {
		return false
	}
	if text == "cancel-dl" {
		t.sendCancel.Store(true)
		return true
	}
	if raw, ok := strings.CutPrefix(text, "cancel-dl:"); ok {
		if seq, err := strconv.ParseInt(raw, 10, 64); err == nil && seq > 0 && seq == t.sendSeq.Load() {
			t.sendCancel.Store(true)
			return true
		}
	}
	return false
}

func validName(name string) bool {
	return name != "" && len(name) <= 220 && name == filepath.Base(name) && !strings.HasPrefix(name, ".") && !strings.ContainsAny(name, ":/\\") && strings.IndexFunc(name, unicode.IsControl) < 0
}

func (t *transfers) discard() {
	if t.file != nil {
		_ = t.file.Close()
		_ = os.Remove(t.file.Name())
		t.file = nil
	}
}

func (t *transfers) stop() { t.mu.Lock(); defer t.mu.Unlock(); t.discard() }

func (t *transfers) begin(m fileMeta) error {
	t.discard()
	if t.inbox == "" || !validName(m.Name) || m.Size < 0 || m.Size > maxFile {
		return errors.New("invalid file")
	}
	if err := os.MkdirAll(t.inbox, 0700); err != nil {
		return err
	}
	if info, err := os.Lstat(t.inbox); err != nil || !info.IsDir() {
		return errors.New("inbox unavailable")
	}
	f, err := os.CreateTemp(t.inbox, ".incomplete-*")
	if err != nil {
		return err
	}
	t.file, t.expected, t.used = f, m, 0
	return nil
}

func (t *transfers) finish() (string, error) {
	if t.file == nil || t.used != t.expected.Size {
		return "", errors.New("incomplete")
	}
	if err := t.file.Close(); err != nil {
		return "", err
	}
	for i := 0; i < 1000; i++ {
		name := t.expected.Name
		if i > 0 {
			name = fmt.Sprintf("%d-%s", i, name)
		}
		if err := os.Link(t.file.Name(), filepath.Join(t.inbox, name)); err == nil {
			t.discard()
			return name, nil
		} else if !os.IsExist(err) {
			return "", err
		}
	}
	return "", errors.New("duplicate name")
}

func (p *peer) fileChannel(dc *webrtc.DataChannel) {
	t := &p.files
	dc.OnOpen(func() {
		if current.Load() == p {
			t.channel.CompareAndSwap(nil, dc)
		}
	})
	dc.OnClose(func() {
		if t.channel.CompareAndSwap(dc, nil) {
			t.stop()
		}
	})
	dc.OnMessage(func(m webrtc.DataChannelMessage) {
		t.mu.Lock()
		defer t.mu.Unlock()
		if current.Load() != p || !p.ready.Load() || t.channel.Load() != dc {
			return
		}
		fail := func() { t.discard(); _ = dc.SendText("error") }
		if m.IsString {
			text := string(m.Data)
			switch {
			case text == "cancel-dl" || strings.HasPrefix(text, "cancel-dl:"):
				t.cancelDownload(text)
			case text == "cancel" || strings.HasPrefix(text, "cancel:"):
				t.discard()
				_ = dc.SendText("cancelled" + strings.TrimPrefix(text, "cancel"))
			case text == "end":
				if name, err := t.finish(); err != nil {
					fail()
				} else {
					_ = dc.SendText("saved")
					p.event("received " + name)
				}
			default:
				var meta fileMeta
				if len(m.Data) > 1024 || json.Unmarshal(m.Data, &meta) != nil || t.begin(meta) != nil {
					fail()
				} else {
					_ = dc.SendText("accept")
				}
			}
			return
		}
		if t.file == nil {
			return
		}
		if len(m.Data) > chunkSize || int64(len(m.Data))+t.used > t.expected.Size {
			fail()
			return
		}
		if n, err := t.file.Write(m.Data); err != nil {
			fail()
		} else {
			t.used += int64(n)
		}
	})
}

//export SetInbox
func SetInbox(id C.int64_t, dir *C.char) {
	if p := current.Load(); p != nil && p.id == int64(id) {
		p.files.mu.Lock()
		defer p.files.mu.Unlock()
		p.files.inbox = C.GoString(dir)
	}
}

//export OfferFile
func OfferFile(id C.int64_t, path *C.char) C.int {
	p := current.Load()
	if p == nil || p.id != int64(id) || !p.ready.Load() {
		return 0
	}
	dc := p.files.channel.Load()
	if dc == nil || !p.files.busy.CompareAndSwap(false, true) {
		return 0
	}
	filename, seq := C.GoString(path), p.files.sendSeq.Add(1)
	p.files.sendCancel.Store(false)
	go func() {
		defer p.files.busy.Store(false)
		if err := p.sendFile(dc, filename, seq); errors.Is(err, errSendCancelled) {
			p.event("file-cancelled")
		} else if err != nil {
			_ = dc.SendText("cancel")
			p.event("file-error")
		} else {
			p.event("file-sent")
		}
	}()
	return 1
}

func (p *peer) sendFile(dc *webrtc.DataChannel, filename string, seq int64) error {
	meta, err := os.Lstat(filename)
	if err != nil || !meta.Mode().IsRegular() || meta.Size() > maxFile || !validName(meta.Name()) {
		return errors.New("unsupported file")
	}
	f, err := os.Open(filename)
	if err != nil {
		return err
	}
	defer f.Close()
	head, _ := json.Marshal(fileMeta{Name: meta.Name(), Size: meta.Size(), Seq: seq})
	if err = dc.SendText(string(head)); err != nil {
		return err
	}
	buf := make([]byte, chunkSize)
	for left := meta.Size(); left > 0; {
		bufCap := uint64(512 << 10)
		if p.isCongested() {
			bufCap = 128 << 10
		}
		for limit := time.Now().Add(12 * time.Second); dc.BufferedAmount() > bufCap; time.Sleep(3 * time.Millisecond) {
			if p.files.sendCancel.Load() {
				return errSendCancelled
			}
			if current.Load() != p || time.Now().After(limit) {
				return errors.New("timeout")
			}
		}
		if p.files.sendCancel.Load() {
			return errSendCancelled
		}
		if current.Load() != p {
			return errors.New("closed")
		}
		n, err := io.ReadFull(f, buf[:min(left, int64(chunkSize))])
		if err != nil {
			return err
		}
		if err = dc.Send(buf[:n]); err != nil {
			return err
		}
		left -= int64(n)
		if p.isCongested() {
			time.Sleep(8 * time.Millisecond)
		} else if dc.BufferedAmount() > 256<<10 {
			time.Sleep(1 * time.Millisecond)
		}
	}
	if p.files.sendCancel.Load() {
		return errSendCancelled
	}
	return dc.SendText("end")
}
