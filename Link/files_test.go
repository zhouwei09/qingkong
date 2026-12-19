package main

import (
	"bytes"
	"encoding/binary"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/pion/rtcp"
)

func TestInbox(t *testing.T) {
	dir := t.TempDir()
	f := transfers{inbox: dir}
	for _, name := range []string{"", ".", "..", "a/b", "../a", ".hidden", "文件:2", "a\\b", "t\nx"} {
		if f.begin(fileMeta{Name: name, Size: 0}) == nil {
			t.Fatal(name)
		}
	}
	if f.begin(fileMeta{Name: "large", Size: maxFile + 1}) == nil {
		t.Fatal("oversized file")
	}
	if f.begin(fileMeta{Name: "early", Size: 8}) != nil {
		t.Fatal("open")
	}
	if _, err := f.finish(); err == nil {
		t.Fatal("short write")
	}
	f.stop()
	if entries, _ := os.ReadDir(dir); len(entries) != 0 {
		t.Fatal("leaked partial file")
	}
	for _, want := range []string{"例子.txt", "1-例子.txt"} {
		if err := f.begin(fileMeta{Name: "例子.txt", Size: 1}); err != nil {
			t.Fatal(err)
		}
		if _, err := f.file.Write([]byte{42}); err != nil {
			t.Fatal(err)
		}
		f.used = 1
		name, err := f.finish()
		if err != nil || name != want {
			t.Fatal(name, err)
		}
		data, _ := os.ReadFile(filepath.Join(dir, name))
		if len(data) != 1 || data[0] != 42 {
			t.Fatal("mismatch")
		}
	}
}

func TestCancelDownloadSeqFilter(t *testing.T) {
	var f transfers
	// Idle transfer must ignore stray cancel-dl messages.
	if f.cancelDownload("cancel-dl") || f.cancelDownload("cancel-dl:1") || f.sendCancel.Load() {
		t.Fatal("idle transfer accepted cancel-dl")
	}
	f.busy.Store(true)
	f.sendSeq.Store(2)
	// Stale seq 1 from a previous transfer must NOT cancel active transfer 2.
	if f.cancelDownload("cancel-dl:1") || f.sendCancel.Load() {
		t.Fatal("stale cancel-dl:1 cancelled active transfer 2")
	}
	if f.cancelDownload("cancel-dl:bad") || f.sendCancel.Load() {
		t.Fatal("malformed cancel-dl cancelled transfer")
	}
	// Matching seq 2 cancels active transfer 2.
	if !f.cancelDownload("cancel-dl:2") || !f.sendCancel.Load() {
		t.Fatal("matching cancel-dl:2 failed to cancel active transfer 2")
	}
}

func TestCongestionWindow(t *testing.T) {
	p := &peer{}
	if p.isCongested() {
		t.Fatal("fresh peer should not be congested")
	}
	p.noteCongestion(60 * time.Millisecond)
	if !p.isCongested() {
		t.Fatal("peer should enter congestion window")
	}
	p.noteCongestion(10 * time.Millisecond)
	if !p.isCongested() {
		t.Fatal("shorter congestion note must not shorten existing window")
	}
	time.Sleep(80 * time.Millisecond)
	if p.isCongested() {
		t.Fatal("congestion window should expire")
	}
}

func TestVideoQueueNonBlockingAndKeySupersede(t *testing.T) {
	q := newVideoQueue(3)
	defer q.close()
	for i := int64(1); i <= 4; i++ {
		bp := acquireFrameBuf(16)
		dropped := q.push(videoFrame{buf: bp, size: 16, micros: i * 16667, isKey: false, enqueued: time.Now()})
		if i <= 3 && dropped {
			t.Fatalf("unexpected drop at frame %d", i)
		}
		if i == 4 && !dropped {
			t.Fatal("expected oldest non-keyframe drop when queue full")
		}
	}
	// Queue overflow enters awaitingKey and rejects subsequent broken-reference P-frames until IDR arrives.
	p2 := acquireFrameBuf(16)
	if !q.push(videoFrame{buf: p2, size: 16, micros: 80000, isKey: false, enqueued: time.Now()}) {
		t.Fatal("expected broken-reference P-frame to be dropped while awaitingKey")
	}
	// A fresh IDR keyframe must clear awaitingKey and be delivered immediately.
	kb := acquireFrameBuf(32)
	if q.push(videoFrame{buf: kb, size: 32, micros: 99999, isKey: true, enqueued: time.Now()}) {
		t.Fatal("fresh keyframe should not trigger needKey")
	}
	f, ok := q.pop()
	if !ok || !f.isKey || f.micros != 99999 {
		t.Fatalf("expected fresh keyframe at head, got ok=%v key=%v micros=%d", ok, f.isKey, f.micros)
	}
	releaseFrameBuf(f.buf)
	if _, more := q.pop(); more {
		t.Fatal("stale frames should have been cleared by keyframe")
	}
}

func TestBytePacerCleanVsCongested(t *testing.T) {
	var bp bytePacer
	t0 := time.Now()
	bp.init(t0)
	// Clean LAN: 150 KiB 4K P-frame must transmit with zero sub-ms sleep.
	for i := 0; i < 110; i++ {
		if w := bp.consume(1360, t0, false); w != 0 {
			t.Fatalf("clean LAN 150 KiB P-frame slept unexpectedly at pkt %d: %v", i, w)
		}
	}
	// Congested Wi-Fi: large 150 KiB burst must engage pacing with >=1.5ms sleep step.
	var bp2 bytePacer
	bp2.init(t0)
	bp2.tokens = 64 << 10
	slept := false
	for i := 0; i < 120; i++ {
		if w := bp2.consume(1360, t0, true); w > 0 {
			if w < 1500*time.Microsecond || w > 8*time.Millisecond {
				t.Fatalf("paced wait out of bounds: %v", w)
			}
			slept = true
			break
		}
	}
	if !slept {
		t.Fatal("congested mode should pace large burst")
	}
}

func makeAVCC(nals ...[]byte) []byte {
	var out []byte
	for _, nal := range nals {
		var lenBuf [4]byte
		binary.BigEndian.PutUint32(lenBuf[:], uint32(len(nal)))
		out = append(out, lenBuf[:]...)
		out = append(out, nal...)
	}
	return out
}

func TestAVCCPayloaderH264AndH265(t *testing.T) {
	// H.264: AUD (type 9) filtered, small SPS kept single-NAL, large IDR (type 5) fragmented via FU-A (type 28).
	h264 := &avccPayloader{hevc: false}
	aud := []byte{0x09, 0x10}
	sps := []byte{0x67, 0x64, 0x00, 0x33}
	idrBody := bytes.Repeat([]byte{0xAB}, 3000)
	idr := append([]byte{0x65}, idrBody...)
	pkts := h264.Payload(1200, makeAVCC(aud, sps, idr))
	if len(pkts) != 4 {
		t.Fatalf("expected 1 SPS + 3 FU-A packets, got %d", len(pkts))
	}
	if !bytes.Equal(pkts[0], sps) {
		t.Fatal("SPS mismatch")
	}
	var rebuilt []byte
	for i, p := range pkts[1:] {
		if p[0] != ((0x65&0xE0)|28) {
			t.Fatalf("bad FU-A indicator: 0x%x", p[0])
		}
		if (p[1] & 0x1F) != 5 {
			t.Fatalf("bad FU-A nal type: %d", p[1]&0x1F)
		}
		wantS := i == 0
		wantE := i == len(pkts[1:])-1
		if ((p[1]&0x80) != 0) != wantS || ((p[1]&0x40) != 0) != wantE {
			t.Fatalf("bad FU-A S/E bits at %d: 0x%x", i, p[1])
		}
		rebuilt = append(rebuilt, p[2:]...)
	}
	if !bytes.Equal(rebuilt, idrBody) {
		t.Fatal("H.264 FU-A reassembly mismatch")
	}

	// H.265: AUD (type 35) filtered, VPS kept single-NAL, large IDR_W_RADL (type 19) fragmented via FU (type 49).
	h265 := &avccPayloader{hevc: true}
	hevcAud := []byte{35 << 1, 0x01, 0x50}
	vps := []byte{32 << 1, 0x01, 0x0C, 0x01}
	hevcIdrBody := bytes.Repeat([]byte{0xCD}, 3000)
	hevcIdr := append([]byte{(19 << 1), 0x01}, hevcIdrBody...)
	hpkts := h265.Payload(1200, makeAVCC(hevcAud, vps, hevcIdr))
	if len(hpkts) != 4 {
		t.Fatalf("expected 1 VPS + 3 HEVC FU packets, got %d", len(hpkts))
	}
	if !bytes.Equal(hpkts[0], vps) {
		t.Fatal("VPS mismatch")
	}
	var rebuiltH []byte
	for i, p := range hpkts[1:] {
		if ((p[0] >> 1) & 0x3F) != 49 || p[1] != 0x01 {
			t.Fatalf("bad HEVC FU header: 0x%x 0x%x", p[0], p[1])
		}
		if (p[2] & 0x3F) != 19 {
			t.Fatalf("bad HEVC FU nal type: %d", p[2]&0x3F)
		}
		wantS := i == 0
		wantE := i == len(hpkts[1:])-1
		if ((p[2]&0x80) != 0) != wantS || ((p[2]&0x40) != 0) != wantE {
			t.Fatalf("bad HEVC FU S/E bits at %d: 0x%x", i, p[2])
		}
		rebuiltH = append(rebuiltH, p[3:]...)
	}
	if !bytes.Equal(rebuiltH, hevcIdrBody) {
		t.Fatal("H.265 FU reassembly mismatch")
	}
}

func TestCountNackPacketsAndRateCoordination(t *testing.T) {
	if got := countNackPackets(nil); got != 0 {
		t.Fatalf("empty nacks expected 0, got %d", got)
	}
	pairs := []rtcp.NackPair{{PacketID: 100, LostPackets: 0b1011}, {PacketID: 200, LostPackets: 0}}
	if got := countNackPackets(pairs); got != 5 {
		t.Fatalf("expected 5 lost packets from bitmask, got %d", got)
	}
	p := &peer{id: 1}
	p.rtcpRatePct.Store(100)
	p.clientRatePct.Store(100)
	p.appliedRatePct.Store(100)
	p.clientRatePct.Store(60)
	p.emitEffectiveRate()
	if got := p.appliedRatePct.Load(); got != 60 {
		t.Fatalf("expected applied rate 60 when client=60 rtcp=100, got %d", got)
	}
	p.stepRTCPBitrate(true) // 100 -> 86, min(86, 60) must stay 60 without overriding client throttle
	if got := p.appliedRatePct.Load(); got != 60 {
		t.Fatalf("expected applied rate to stay 60 when rtcp=86 client=60, got %d", got)
	}
	p.rtcpRatePct.Store(45)
	p.emitEffectiveRate()
	if got := p.appliedRatePct.Load(); got != 45 {
		t.Fatalf("expected applied rate 45 when rtcp=45 client=60, got %d", got)
	}
	p.clientRatePct.Store(100)
	p.emitEffectiveRate()
	if got := p.appliedRatePct.Load(); got != 45 {
		t.Fatalf("client recovery to 100 must not override rtcp=45, got %d", got)
	}
}
