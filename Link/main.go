package main

/*
#include <stdint.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <pthread/qos.h>
extern void hostEvent(int64_t session, const char *msg);
static inline void boostSenderThread(void) {
	pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
}
*/
import "C"

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"embed"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"math/bits"
	"net"
	"net/http"
	"os"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"

	"github.com/pion/dtls/v3"
	"github.com/pion/ice/v4"
	"github.com/pion/interceptor"
	"github.com/pion/interceptor/pkg/nack"
	"github.com/pion/interceptor/pkg/report"
	"github.com/pion/rtcp"
	"github.com/pion/rtp"
	"github.com/pion/transport/v5"
	"github.com/pion/transport/v5/stdnet"
	"github.com/pion/webrtc/v4"
	"github.com/pion/webrtc/v4/pkg/media"
)

//go:embed Web/*
var assets embed.FS

const (
	videoCodecH264Baseline = 0
	videoCodecH264High     = 1
	videoCodecH265         = 2
	delayURI               = "http://www.webrtc.org/experiments/rtp-hdrext/playout-delay"
	h264FmtpBase           = "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id="
)

var (
	cleanPlayoutDelay     = []byte{0, 0, 2} // min=0ms, max=20ms on clean LAN (crisp 120Hz playout)
	congestedPlayoutDelay = []byte{0, 0, 4} // min=0ms, max=40ms during active burst loss recovery (avoids 100ms lag spike)
	framePool             = sync.Pool{
		New: func() any {
			b := make([]byte, 0, 256<<10)
			return &b
		},
	}
	staticFiles = map[string][2]string{
		"/": {"index.html", "text/html; charset=utf-8"}, "/app.js": {"app.js", "text/javascript; charset=utf-8"},
		"/style.css": {"style.css", "text/css; charset=utf-8"}, "/auth.js": {"auth.js", "text/javascript; charset=utf-8"},
		"/touch.js": {"touch.js", "text/javascript; charset=utf-8"}, "/manifest.json": {"manifest.json", "application/manifest+json; charset=utf-8"},
		"/icon.svg": {"icon.svg", "image/svg+xml"}, "/apple-touch-icon.png": {"apple-touch-icon.png", "image/png"},
	}
	live            atomic.Pointer[host]
	current         atomic.Pointer[peer]
	serial          atomic.Int64
	gate            sync.Mutex
	loopbackFixture func(*webrtc.SettingEngine)
)

type tunedNet struct{ transport.Net }

type boundNet struct {
	tunedNet
	ifIndex int
}

func tuneUDPSocket(c net.PacketConn, ifIndex int) {
	if u, ok := c.(*net.UDPConn); ok {
		_ = u.SetWriteBuffer(2 << 20)
		_ = u.SetReadBuffer(2 << 20)
		if raw, e := u.SyscallConn(); e == nil {
			_ = raw.Control(func(fd uintptr) {
				_ = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, C.SO_NET_SERVICE_TYPE, C.NET_SERVICE_TYPE_RV)
				_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, C.IP_TOS, 0x88) // DSCP AF41 interactive video
				if ifIndex > 0 {
					_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, C.IP_BOUND_IF, ifIndex)
				}
			})
		}
	}
}

func (n tunedNet) ListenUDP(network string, addr *net.UDPAddr) (transport.UDPConn, error) {
	c, err := n.Net.ListenUDP(network, addr)
	if err == nil {
		tuneUDPSocket(c, 0)
	}
	return c, err
}

func (n boundNet) ListenUDP(network string, addr *net.UDPAddr) (transport.UDPConn, error) {
	c, err := n.Net.ListenUDP(network, addr)
	if err == nil {
		tuneUDPSocket(c, n.ifIndex)
	}
	return c, err
}

type host struct {
	ip, secret, name string
	ifName           string
	ifIndex          int
	subnet           *net.IPNet
	server           *http.Server
	mu               sync.Mutex
	tokens           map[string]time.Time
	direct           atomic.Bool
}

type detailJob struct {
	seq  int32
	body []byte
}

type videoFrame struct {
	buf      *[]byte
	size     int
	micros   int64
	isKey    bool
	enqueued time.Time
}

func acquireFrameBuf(size int) *[]byte {
	bp := framePool.Get().(*[]byte)
	if cap(*bp) < size {
		b := make([]byte, size)
		*bp = b
	} else {
		*bp = (*bp)[:size]
	}
	return bp
}

func releaseFrameBuf(bp *[]byte) {
	if bp == nil || cap(*bp) > 4<<20 {
		return
	}
	*bp = (*bp)[:0]
	framePool.Put(bp)
}

type videoQueue struct {
	mu          sync.Mutex
	items       []videoFrame
	cap         int
	closed      bool
	awaitingKey bool
	notify      chan struct{}
}

func newVideoQueue(capacity int) *videoQueue {
	return &videoQueue{
		items:  make([]videoFrame, 0, capacity),
		cap:    capacity,
		notify: make(chan struct{}, 1),
	}
}

func (q *videoQueue) push(f videoFrame) (needKey bool) {
	q.mu.Lock()
	if q.closed {
		q.mu.Unlock()
		releaseFrameBuf(f.buf)
		return false
	}
	if f.isKey {
		// Fresh IDR clears all stale frames and resumes P-frame forwarding immediately.
		for _, old := range q.items {
			releaseFrameBuf(old.buf)
		}
		q.items = q.items[:0]
		q.awaitingKey = false
	} else if q.awaitingKey {
		// Drop broken-reference P-frames until fresh IDR arrives so we never waste Wi-Fi airtime.
		q.mu.Unlock()
		releaseFrameBuf(f.buf)
		return true
	} else if len(q.items) >= q.cap {
		// Queue saturated: flush stale P-frames and request an immediate IDR rather than sending broken P-chains.
		for _, old := range q.items {
			releaseFrameBuf(old.buf)
		}
		q.items = q.items[:0]
		q.awaitingKey = true
		q.mu.Unlock()
		releaseFrameBuf(f.buf)
		return true
	}
	q.items = append(q.items, f)
	q.mu.Unlock()
	select {
	case q.notify <- struct{}{}:
	default:
	}
	return false
}

func (q *videoQueue) markAwaitingKey() {
	q.mu.Lock()
	if !q.closed {
		q.awaitingKey = true
		kept := q.items[:0]
		for _, old := range q.items {
			if old.isKey {
				kept = append(kept, old)
				q.awaitingKey = false
			} else {
				releaseFrameBuf(old.buf)
			}
		}
		q.items = kept
	}
	q.mu.Unlock()
}

func (q *videoQueue) pop() (videoFrame, bool) {
	q.mu.Lock()
	defer q.mu.Unlock()
	if len(q.items) == 0 {
		return videoFrame{}, false
	}
	f := q.items[0]
	copy(q.items, q.items[1:])
	q.items = q.items[:len(q.items)-1]
	return f, true
}

func (q *videoQueue) close() {
	q.mu.Lock()
	q.closed = true
	for _, old := range q.items {
		releaseFrameBuf(old.buf)
	}
	q.items = nil
	q.mu.Unlock()
}

type bytePacer struct {
	tokens float64
	last   time.Time
}

func (bp *bytePacer) init(now time.Time) {
	bp.last = now
	bp.tokens = 512 << 10
}

func (bp *bytePacer) refill(now time.Time, congested bool) (rateBps float64, maxBurst float64) {
	if congested {
		rateBps = 14.0 * 1024 * 1024 // 112 Mbps smooth pacing under Wi-Fi jitter (supports 60 Mbps 4K + IDR headroom)
		maxBurst = 128 << 10         // ~96 packets per burst
	} else {
		rateBps = 32.0 * 1024 * 1024 // 256 Mbps clean LAN pacing
		maxBurst = 512 << 10         // ~380 packets: 4K P-frames & medium IDRs send with zero sleep
	}
	if !bp.last.IsZero() && now.After(bp.last) {
		dt := now.Sub(bp.last).Seconds()
		if dt > 0.25 {
			dt = 0.25
		}
		bp.tokens += dt * rateBps
		if bp.tokens > maxBurst {
			bp.tokens = maxBurst
		}
	}
	bp.last = now
	return rateBps, maxBurst
}

func (bp *bytePacer) consume(bytes int, now time.Time, congested bool) time.Duration {
	rateBps, _ := bp.refill(now, congested)
	bp.tokens -= float64(bytes)
	if bp.tokens >= 0 {
		return 0
	}
	wait := time.Duration((-bp.tokens / rateBps) * float64(time.Second))
	if wait < 1500*time.Microsecond {
		return 0
	}
	if wait > 8*time.Millisecond {
		wait = 8 * time.Millisecond
	}
	return wait
}

type peer struct {
	files          transfers
	id             int64
	pc             *webrtc.PeerConnection
	dc             *webrtc.DataChannel
	mouse          atomic.Pointer[webrtc.DataChannel]
	detail         atomic.Pointer[webrtc.DataChannel]
	congestedUntil atomic.Int64
	detailMu       sync.Mutex
	detailPending  *detailJob
	detailRunning  bool
	detailSeq      atomic.Int32
	videoCodec     int
	video          *webrtc.TrackLocalStaticRTP
	audio          *webrtc.TrackLocalStaticSample
	packets        rtp.Packetizer
	ready, key     atomic.Bool
	lastPLI        atomic.Int64
	lastPLICongest atomic.Int64
	lastDropSync   atomic.Int64
	rtcpRatePct    atomic.Int32
	clientRatePct  atomic.Int32
	appliedRatePct atomic.Int32
	lastRateStep   atomic.Int64
	delayID        uint8
	audioLock      sync.Mutex
	videoQ         *videoQueue
	txDone         chan struct{}
	txStopOnce     sync.Once
	timer, dcTimer *time.Timer
}

func main() {}

func (p *peer) event(msg string) {
	s := C.CString(msg)
	defer C.free(unsafe.Pointer(s))
	C.hostEvent(C.int64_t(p.id), s)
}

func (p *peer) noteCongestion(d time.Duration) {
	until := time.Now().Add(d).UnixMilli()
	for {
		cur := p.congestedUntil.Load()
		if cur >= until || p.congestedUntil.CompareAndSwap(cur, until) {
			return
		}
	}
}

func (p *peer) isCongested() bool {
	return time.Now().UnixMilli() < p.congestedUntil.Load()
}

func (p *peer) requestSyncThrottled(minIntervalMs int64) {
	now := time.Now().UnixMilli()
	if prev := p.lastDropSync.Load(); now-prev >= minIntervalMs && p.lastDropSync.CompareAndSwap(prev, now) {
		p.key.Store(true)
	}
}

func countNackPackets(pairs []rtcp.NackPair) int {
	n := 0
	for _, pair := range pairs {
		n += 1 + bits.OnesCount16(uint16(pair.LostPackets))
	}
	return n
}

func (p *peer) emitEffectiveRate() {
	r := p.rtcpRatePct.Load()
	if r <= 0 {
		r = 100
	}
	c := p.clientRatePct.Load()
	if c <= 0 {
		c = 100
	}
	eff := r
	if c < eff {
		eff = c
	}
	if prev := p.appliedRatePct.Swap(eff); prev != eff {
		p.event(fmt.Sprintf("{\"t\":\"rate\",\"ratio\":%.2f}", float64(eff)/100.0))
	}
}

func (p *peer) stepRTCPBitrate(down bool) {
	now := time.Now().UnixMilli()
	minGap := int64(250)
	if !down {
		minGap = 1200
	}
	prevT := p.lastRateStep.Load()
	if now-prevT < minGap || !p.lastRateStep.CompareAndSwap(prevT, now) {
		return
	}
	cur := p.rtcpRatePct.Load()
	if cur <= 0 {
		cur = 100
	}
	next := cur
	if down {
		next = cur * 86 / 100
		if next < 35 {
			next = 35
		}
	} else if cur < 100 {
		next = cur + 10
		if next > 100 {
			next = 100
		}
	}
	if next != cur {
		p.rtcpRatePct.Store(next)
		p.emitEffectiveRate()
	}
}

func (p *peer) stopVideoTx() {
	p.txStopOnce.Do(func() {
		if p.videoQ != nil {
			p.videoQ.close()
		}
		if p.txDone != nil {
			close(p.txDone)
		}
	})
}

func (p *peer) drainVideo() {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	C.boostSenderThread()

	var pacer bytePacer
	pacer.init(time.Now())
	timer := time.NewTimer(time.Hour)
	if !timer.Stop() {
		select {
		case <-timer.C:
		default:
		}
	}
	defer timer.Stop()

	for {
		frame, ok := p.videoQ.pop()
		if !ok {
			select {
			case <-p.txDone:
				return
			case <-p.videoQ.notify:
				continue
			}
		}
		if !frame.isKey && time.Since(frame.enqueued) > 220*time.Millisecond {
			releaseFrameBuf(frame.buf)
			p.videoQ.markAwaitingKey()
			p.requestSyncThrottled(180)
			continue
		}

		raw := (*frame.buf)[:frame.size]
		tsDelta := uint32(uint64(frame.micros) * 9 / 100)
		pkts := p.packets.Packetize(raw, 0)
		releaseFrameBuf(frame.buf)

		congested := p.isCongested()
		if !congested && p.rtcpRatePct.Load() < 100 {
			p.stepRTCPBitrate(false)
		}
		delayExt := cleanPlayoutDelay
		if congested {
			delayExt = congestedPlayoutDelay
		}

		// Batch bytePacer accounting every 8 packets to cut time.Now() overhead by 87% at 120 FPS.
		const paceBatch = 8
		batchBytes := 0
		for i, pkt := range pkts {
			pkt.Timestamp += tsDelta
			if p.delayID != 0 {
				_ = pkt.SetExtension(p.delayID, delayExt)
			}
			_ = p.video.WriteRTP(pkt)
			batchBytes += len(pkt.Payload) + 32
			if i+1 < len(pkts) && ((i+1)%paceBatch == 0) {
				if wait := pacer.consume(batchBytes, time.Now(), congested); wait > 0 {
					timer.Reset(wait)
					select {
					case <-p.txDone:
						return
					case <-timer.C:
					}
					congested = p.isCongested()
				}
				batchBytes = 0
			}
		}
		if batchBytes > 0 {
			_ = pacer.consume(batchBytes, time.Now(), congested)
		}
	}
}

func (p *peer) close() {
	gate.Lock()
	var notify bool
	if current.CompareAndSwap(p, nil) {
		for _, t := range []*time.Timer{p.timer, p.dcTimer} {
			if t != nil {
				t.Stop()
			}
		}
		p.dcTimer = nil
		notify = p.ready.Load()
		p.stopVideoTx()
		go func() { p.files.stop(); _ = p.pc.Close() }()
	}
	gate.Unlock()
	if notify {
		p.event("closed")
	}
}

func (h *host) sign(msg string) string {
	mac := hmac.New(sha256.New, []byte(h.secret))
	mac.Write([]byte(msg))
	return hex.EncodeToString(mac.Sum(nil))
}

func (h *host) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	hdr := w.Header()
	hdr.Set("Cache-Control", "no-store")
	hdr.Set("Referrer-Policy", "no-referrer")
	hdr.Set("Content-Security-Policy", "default-src 'self'; base-uri 'none'; object-src 'none'; frame-ancestors 'none'; style-src 'self' 'unsafe-inline'; media-src 'self' blob:; img-src 'self' blob:; connect-src 'self'")
	hdr.Set("X-Content-Type-Options", "nosniff")
	addr, _, _ := net.SplitHostPort(r.RemoteAddr)
	if r.Host != h.ip+":8966" || !h.local(net.ParseIP(addr)) {
		w.WriteHeader(403)
		return
	}
	if r.Method == "GET" {
		if r.URL.Path == "/favicon.ico" {
			w.WriteHeader(204)
		} else if r.URL.Path == "/host" {
			h.mu.Lock()
			name := h.name
			h.mu.Unlock()
			if name == "" {
				if hn, err := os.Hostname(); err == nil && hn != "" {
					name = strings.TrimSuffix(hn, ".local")
				} else {
					name = "我的 Mac"
				}
			}
			hdr.Set("Content-Type", "application/json; charset=utf-8")
			_ = json.NewEncoder(w).Encode(map[string]any{"name": name, "ip": h.ip, "clientIP": addr, "direct": h.direct.Load(), "busy": current.Load() != nil})
		} else if e, ok := staticFiles[r.URL.Path]; ok {
			if b, err := assets.ReadFile("Web/" + e[0]); err == nil {
				hdr.Set("Content-Type", e[1])
				_, _ = w.Write(b)
				return
			}
			http.NotFound(w, r)
		} else {
			http.NotFound(w, r)
		}
		return
	}
	if r.Method != "POST" || r.Header.Get("Origin") != "http://"+r.Host {
		w.WriteHeader(403)
		return
	}
	switch r.URL.Path {
	case "/challenge":
		h.mu.Lock()
		defer h.mu.Unlock()
		for k, t := range h.tokens {
			if time.Since(t) > 20*time.Second {
				delete(h.tokens, k)
			}
		}
		if len(h.tokens) >= 128 {
			w.WriteHeader(429)
			return
		}
		var buf [32]byte
		_, _ = rand.Read(buf[:])
		key := hex.EncodeToString(buf[:])
		h.tokens[key] = time.Now()
		_, _ = io.WriteString(w, key)
	case "/connect":
		var req struct{ Challenge, Proof, SDP string }
		if data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 65536)); err != nil || json.Unmarshal(data, &req) != nil {
			w.WriteHeader(400)
			return
		}
		h.mu.Lock()
		t, ok := h.tokens[req.Challenge]
		delete(h.tokens, req.Challenge)
		h.mu.Unlock()
		directAuth := h.direct.Load() && req.Proof == ""
		if !ok || time.Since(t) > 20*time.Second || (!directAuth && !hmac.Equal([]byte(h.sign("offer"+req.Challenge+req.SDP)), []byte(req.Proof))) {
			w.WriteHeader(403)
			return
		}
		if current.Load() != nil {
			w.WriteHeader(409)
			return
		}
		p, ans, err := h.connect(addr, req.SDP)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			w.WriteHeader(503)
			return
		}
		resp := map[string]any{"sdp": ans}
		if directAuth {
			resp["direct"] = true
		} else {
			resp["proof"] = h.sign("answer" + req.Challenge + ans)
		}
		if json.NewEncoder(w).Encode(resp) != nil {
			p.close()
		}
	default:
		http.NotFound(w, r)
	}
}

func fmtpParam(params, key string) (string, bool) {
	for _, part := range strings.Split(params, ";") {
		if k, v, _ := strings.Cut(strings.TrimSpace(part), "="); strings.EqualFold(k, key) {
			return strings.TrimSpace(v), true
		}
	}
	return "", false
}

// Selects best mutually supported codec: H.265 Main > H.264 High (640c/6400) > H.264 Baseline.
func negotiateVideoCodec(sdp string) (int, string, string) {
	rtpmap, fmtpmap := map[string]string{}, map[string]string{}
	var pts []string
	inVideo := false
	for _, raw := range strings.Split(sdp, "\n") {
		line := strings.TrimSpace(raw)
		if strings.HasPrefix(line, "m=") {
			inVideo = strings.HasPrefix(line, "m=video ")
			if f := strings.Fields(line); inVideo && len(f) > 3 {
				pts = f[3:]
			}
		} else if inVideo {
			if rest, ok := strings.CutPrefix(line, "a=rtpmap:"); ok {
				if pt, val, ok := strings.Cut(rest, " "); ok {
					rtpmap[pt] = strings.ToLower(val)
				}
			} else if rest, ok := strings.CutPrefix(line, "a=fmtp:"); ok {
				if pt, val, ok := strings.Cut(rest, " "); ok {
					fmtpmap[pt] = strings.ToLower(val)
				}
			}
		}
	}
	if len(pts) == 0 {
		for pt := range rtpmap {
			pts = append(pts, pt)
		}
	}
	hasH265, highFmtp := false, ""
	for _, pt := range pts {
		name, params := rtpmap[pt], fmtpmap[pt]
		if strings.HasPrefix(name, "h265/90000") || strings.HasPrefix(name, "hevc/90000") {
			prof, hp := fmtpParam(params, "profile-id")
			tier, ht := fmtpParam(params, "tier-flag")
			tx, hx := fmtpParam(params, "tx-mode")
			hasH265 = hasH265 || ((!hp || prof == "1") && (!ht || tier == "0") && (!hx || strings.EqualFold(tx, "srst")))
		} else if strings.HasPrefix(name, "h264/90000") && highFmtp == "" {
			pmode, _ := fmtpParam(params, "packetization-mode")
			plid, _ := fmtpParam(params, "profile-level-id")
			if pmode == "1" && (strings.HasPrefix(plid, "640c") || strings.HasPrefix(plid, "6400")) {
				highFmtp = h264FmtpBase + plid[:4] + "1f"
			}
		}
	}
	if hasH265 {
		return videoCodecH265, webrtc.MimeTypeH265, ""
	}
	if highFmtp != "" {
		return videoCodecH264High, webrtc.MimeTypeH264, highFmtp
	}
	return videoCodecH264Baseline, webrtc.MimeTypeH264, h264FmtpBase + "42e01f"
}

func filterLANOfferSDP(sdp, allowIP string) string {
	if !strings.Contains(sdp, "a=candidate:") {
		return sdp
	}
	lines := strings.Split(sdp, "\n")
	out := make([]string, 0, len(lines))
	for _, raw := range lines {
		trimmed := strings.TrimSpace(raw)
		if strings.HasPrefix(trimmed, "a=candidate:") {
			f := strings.Fields(trimmed)
			if len(f) < 8 || !strings.EqualFold(f[2], "udp") || f[4] != allowIP {
				continue
			}
		}
		out = append(out, raw)
	}
	return strings.Join(out, "\n")
}

func (h *host) connect(addr, sdp string) (*peer, string, error) {
	var se webrtc.SettingEngine
	if h.ip == "127.0.0.1" && loopbackFixture != nil {
		loopbackFixture(&se)
	} else if baseNet, err := stdnet.NewNet(); err == nil {
		if h.ifIndex > 0 && h.ip != "127.0.0.1" {
			se.SetNet(boundNet{tunedNet: tunedNet{baseNet}, ifIndex: h.ifIndex})
		} else {
			se.SetNet(tunedNet{baseNet})
		}
	}
	se.SetNetworkTypes([]webrtc.NetworkType{webrtc.NetworkTypeUDP4})
	se.SetIncludeLoopbackCandidate(h.ip == "127.0.0.1")
	if h.ifName != "" {
		ifName := h.ifName
		se.SetInterfaceFilter(func(name string) bool { return name == ifName })
	}
	se.SetIPFilter(func(i net.IP) bool { return i.String() == h.ip })
	se.SetRemoteIPFilter(func(i net.IP) bool { return i.String() == addr })
	se.SetICEMulticastDNSMode(ice.MulticastDNSModeDisabled)
	se.SetICETimeouts(5*time.Second, 10*time.Second, time.Second)
	se.SetSRTPProtectionProfiles(dtls.SRTP_AEAD_AES_128_GCM, dtls.SRTP_AES128_CM_HMAC_SHA1_80)

	engine, ir := &webrtc.MediaEngine{}, &interceptor.Registry{}
	if err := engine.RegisterDefaultCodecs(); err != nil {
		return nil, "", err
	}
	fb := []webrtc.RTCPFeedback{{Type: "goog-remb"}, {Type: "ccm", Parameter: "fir"}, {Type: "nack"}, {Type: "nack", Parameter: "pli"}}
	_ = engine.RegisterCodec(webrtc.RTPCodecParameters{RTPCodecCapability: webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeH264, ClockRate: 90000, SDPFmtpLine: h264FmtpBase + "640c1f", RTCPFeedback: fb}, PayloadType: 114}, webrtc.RTPCodecTypeVideo)
	_ = engine.RegisterCodec(webrtc.RTPCodecParameters{RTPCodecCapability: webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeRTX, ClockRate: 90000, SDPFmtpLine: "apt=114"}, PayloadType: 115}, webrtc.RTPCodecTypeVideo)
	if err := engine.RegisterHeaderExtension(webrtc.RTPHeaderExtensionCapability{URI: delayURI}, webrtc.RTPCodecTypeVideo); err != nil {
		return nil, "", err
	}
	if r, err := nack.NewResponderInterceptor(nack.ResponderSize(8192)); err == nil {
		ir.Add(r)
	}
	if r, err := report.NewSenderInterceptor(); err == nil {
		ir.Add(r)
	}

	pc, err := webrtc.NewAPI(webrtc.WithSettingEngine(se), webrtc.WithMediaEngine(engine), webrtc.WithInterceptorRegistry(ir)).NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		return nil, "", err
	}
	sdp = filterLANOfferSDP(sdp, addr)
	vCodec, vMime, vFmtp := negotiateVideoCodec(sdp)
	p, success := &peer{id: serial.Add(1), pc: pc, videoCodec: vCodec, videoQ: newVideoQueue(8), txDone: make(chan struct{})}, false
	p.rtcpRatePct.Store(100)
	p.clientRatePct.Store(100)
	p.appliedRatePct.Store(100)
	defer func() {
		if !success {
			p.stopVideoTx()
			go pc.Close()
		}
	}()
	p.packets = rtp.NewPacketizer(1360, 96, 0, &avccPayloader{hevc: vCodec == videoCodecH265}, rtp.NewRandomSequencer(), 90000)
	p.video, _ = webrtc.NewTrackLocalStaticRTP(webrtc.RTPCodecCapability{MimeType: vMime, ClockRate: 90000, SDPFmtpLine: vFmtp}, "screen", "desk")
	p.audio, _ = webrtc.NewTrackLocalStaticSample(webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2}, "sound", "system-audio")
	for _, track := range []webrtc.TrackLocal{p.video, p.audio} {
		sender, err := pc.AddTrack(track)
		if err != nil {
			return nil, "", err
		}
		go func() {
			for {
				pkts, _, err := sender.ReadRTCP()
				if err != nil {
					return
				}
				for _, pkt := range pkts {
					switch r := pkt.(type) {
					case *rtcp.PictureLossIndication, *rtcp.FullIntraRequest:
						now := time.Now().UnixMilli()
						if prevC := p.lastPLICongest.Swap(now); prevC > 0 && now-prevC < 2500 {
							p.noteCongestion(900 * time.Millisecond)
							p.stepRTCPBitrate(true)
						}
						if prev := p.lastPLI.Load(); now-prev >= 900 && p.lastPLI.CompareAndSwap(prev, now) {
							p.key.Store(true)
						}
					case *rtcp.TransportLayerNack:
						lostPkts := countNackPackets(r.Nacks)
						if lostPkts >= 8 {
							p.noteCongestion(600 * time.Millisecond)
						}
						if lostPkts >= 16 {
							p.stepRTCPBitrate(true)
						}
					case *rtcp.ReceiverReport:
						for _, rep := range r.Reports {
							if rep.FractionLost >= 15 { // >= ~5.8% sustained packet loss
								p.noteCongestion(900 * time.Millisecond)
								p.stepRTCPBitrate(true)
							}
						}
					}
				}
			}
		}()
	}
	pc.OnDataChannel(func(dc *webrtc.DataChannel) {
		switch dc.Label() {
		case "files":
			p.fileChannel(dc)
		case "detail":
			dc.OnOpen(func() {
				if current.Load() == p {
					p.detail.CompareAndSwap(nil, dc)
				}
			})
			dc.OnClose(func() { p.detail.CompareAndSwap(dc, nil) })
		case "mouse":
			dc.OnOpen(func() {
				if current.Load() == p {
					p.mouse.CompareAndSwap(nil, dc)
				}
			})
			dc.OnClose(func() { p.mouse.CompareAndSwap(dc, nil) })
			dc.OnMessage(func(m webrtc.DataChannelMessage) {
				if len(m.Data) > 256 || !m.IsString || !p.ready.Load() || current.Load() != p || p.mouse.Load() != dc {
					return
				}
				if s := string(m.Data); strings.HasPrefix(s, "{\"t\":\"move\"") {
					p.event(s)
				}
			})
		case "control":
			dc.OnOpen(func() {
				gate.Lock()
				defer gate.Unlock()
				if current.Load() != p || p.ready.Load() {
					return
				}
				if p.timer != nil {
					p.timer.Stop()
				}
				p.dc = dc
				p.key.Store(true)
				p.ready.Store(true)
				p.event("open " + addr)
				_ = dc.SendText("ready")
			})
			dc.OnClose(func() {
				if p.ready.Load() && p.dc == dc {
					p.close()
				}
			})
			dc.OnMessage(func(m webrtc.DataChannelMessage) {
				if len(m.Data) > 65536 || !m.IsString || !p.ready.Load() || current.Load() != p || dc != p.dc {
					return
				}
				if s := string(m.Data); s == "bye" {
					p.close()
				} else if strings.HasPrefix(s, "{") {
					if strings.Contains(s, "\"t\":\"rate\"") {
						var rm struct {
							T     string  `json:"t"`
							Ratio float64 `json:"ratio"`
						}
						if json.Unmarshal(m.Data, &rm) == nil && rm.T == "rate" && rm.Ratio >= 0.1 && rm.Ratio <= 1.05 {
							pct := int32(rm.Ratio*100 + 0.5)
							if pct < 22 {
								pct = 22
							} else if pct > 100 {
								pct = 100
							}
							p.clientRatePct.Store(pct)
							if pct < 85 {
								p.noteCongestion(850 * time.Millisecond)
							}
							p.emitEffectiveRate()
							return
						}
					}
					p.event(s)
				}
			})
		}
	})
	pc.OnConnectionStateChange(func(s webrtc.PeerConnectionState) {
		switch s {
		case webrtc.PeerConnectionStateConnected:
			gate.Lock()
			if p.dcTimer != nil {
				p.dcTimer.Stop()
				p.dcTimer = nil
			}
			gate.Unlock()
		case webrtc.PeerConnectionStateDisconnected:
			gate.Lock()
			if current.Load() == p && p.dcTimer == nil {
				p.dcTimer = time.AfterFunc(3*time.Second, p.close)
			}
			gate.Unlock()
		case webrtc.PeerConnectionStateFailed, webrtc.PeerConnectionStateClosed:
			p.close()
		}
	})
	if err = pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: sdp}); err != nil {
		return nil, "", err
	}
	a, err := pc.CreateAnswer(nil)
	if err != nil {
		return nil, "", err
	}
	done := webrtc.GatheringCompletePromise(pc)
	if err = pc.SetLocalDescription(a); err != nil {
		return nil, "", err
	}
	select {
	case <-done:
	case <-time.After(4 * time.Second):
		return nil, "", fmt.Errorf("ICE timeout")
	}
	for _, sender := range pc.GetSenders() {
		if sender.Track() != p.video {
			continue
		}
		params := sender.GetParameters()
		for _, ext := range params.HeaderExtensions {
			if ext.URI == delayURI && ext.ID > 0 && ext.ID < 15 {
				p.delayID = uint8(ext.ID)
			}
		}
		if p.videoCodec == videoCodecH264High {
			matched := false
			for _, c := range params.Codecs {
				f := strings.ToLower(c.SDPFmtpLine)
				if strings.EqualFold(c.MimeType, webrtc.MimeTypeH264) && (strings.Contains(f, "profile-level-id=640c") || strings.Contains(f, "profile-level-id=6400")) {
					matched = true
					break
				}
			}
			if !matched {
				p.videoCodec = videoCodecH264Baseline
			}
		}
	}
	answer := pc.LocalDescription().SDP
	if !strings.Contains(answer, "a=candidate:") {
		return nil, "", fmt.Errorf("no LAN candidate")
	}
	gate.Lock()
	defer gate.Unlock()
	if live.Load() != h || !current.CompareAndSwap(nil, p) {
		return nil, "", fmt.Errorf("session unavailable")
	}
	success = true
	go p.drainVideo()
	p.timer = time.AfterFunc(12*time.Second, func() {
		if !p.ready.Load() {
			p.close()
		}
	})
	return p, answer, nil
}

//export StartHost
func StartHost(address, secret *C.char) C.int {
	ip, sec := C.GoString(address), C.GoString(secret)
	subnet, ifName, ifIndex := networkInterface(ip)
	if subnet == nil || len(sec) != 20 || live.Load() != nil {
		return 0
	}
	lc := net.ListenConfig{}
	if ifIndex > 0 && ip != "127.0.0.1" {
		idx := ifIndex
		lc.Control = func(_, _ string, raw syscall.RawConn) error {
			_ = raw.Control(func(fd uintptr) {
				_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, C.IP_BOUND_IF, idx)
			})
			return nil
		}
	}
	l, err := lc.Listen(context.Background(), "tcp4", ip+":8966")
	if err != nil {
		return 0
	}
	h := &host{ip: ip, ifName: ifName, ifIndex: ifIndex, subnet: subnet, secret: sec, tokens: map[string]time.Time{}}
	h.server = &http.Server{Handler: h, ReadTimeout: 6 * time.Second, WriteTimeout: 10 * time.Second, IdleTimeout: 10 * time.Second, MaxHeaderBytes: 8192}
	live.Store(h)
	go h.server.Serve(l)
	return 1
}

//export SetHostOptions
func SetHostOptions(name *C.char, direct C.int) {
	if h := live.Load(); h != nil {
		h.mu.Lock()
		if name != nil {
			h.name = strings.TrimSpace(C.GoString(name))
		}
		h.mu.Unlock()
		h.direct.Store(direct != 0)
	}
}

//export StopHost
func StopHost() {
	gate.Lock()
	h, p := live.Swap(nil), current.Load()
	gate.Unlock()
	if p != nil {
		p.close()
	}
	if h != nil {
		h.server.Close()
	}
}

//export PeerStatus
func PeerStatus(id C.int64_t, msg *C.char) {
	if p := current.Load(); p != nil && p.id == int64(id) && p.ready.Load() {
		_ = p.dc.SendText(C.GoString(msg))
	}
}

//export NeedSync
func NeedSync(id C.int64_t) C.int {
	if p := current.Load(); p != nil && p.id == int64(id) && p.key.Swap(false) {
		return 1
	}
	return 0
}

//export PeerVideoProfile
func PeerVideoProfile(id C.int64_t) C.int {
	if p := current.Load(); p != nil && p.id == int64(id) {
		return C.int(p.videoCodec)
	}
	return 0
}

//export SendMedia
func SendMedia(id C.int64_t, data unsafe.Pointer, size C.int, micros C.int64_t, video C.int) {
	p := current.Load()
	if p == nil || p.id != int64(id) || !p.ready.Load() || size < 0 || (size > 0 && data == nil) {
		return
	}
	var raw []byte
	if size > 0 {
		raw = unsafe.Slice((*byte)(data), int(size))
	}
	if video == 0 {
		p.audioLock.Lock()
		defer p.audioLock.Unlock()
		_ = p.audio.WriteSample(media.Sample{Data: raw, Duration: time.Duration(micros) * time.Microsecond})
		return
	}
	if size == 0 {
		return
	}
	bp := acquireFrameBuf(int(size))
	copy(*bp, raw)
	isKey := video >= 3
	if p.videoQ.push(videoFrame{buf: bp, size: int(size), micros: int64(micros), isKey: isKey, enqueued: time.Now()}) {
		p.requestSyncThrottled(180)
	}
}

func isVirtualInterface(name string) bool {
	n := strings.ToLower(name)
	for _, p := range []string{"utun", "tun", "tap", "ppp", "ipsec", "wg", "tailscale", "bridge", "awdl", "llw", "ap", "anpi", "gif", "stf", "feth", "vmenet"} {
		if strings.HasPrefix(n, p) {
			return true
		}
	}
	return false
}

func networkInterface(hostIP string) (*net.IPNet, string, int) {
	i := net.ParseIP(hostIP)
	if i == nil || i.To4() == nil || (!i.IsPrivate() && hostIP != "127.0.0.1") {
		return nil, "", 0
	}
	ifaces, err := net.Interfaces()
	if err != nil {
		return nil, "", 0
	}
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 {
			continue
		}
		if hostIP != "127.0.0.1" && (iface.Flags&net.FlagLoopback != 0 || isVirtualInterface(iface.Name)) {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, a := range addrs {
			if n, ok := a.(*net.IPNet); ok && n.IP.Equal(i) {
				return n, iface.Name, iface.Index
			}
		}
	}
	return nil, "", 0
}

func network(hostIP string) *net.IPNet {
	n, _, _ := networkInterface(hostIP)
	return n
}

func (h *host) local(i net.IP) bool {
	if h.ip == "127.0.0.1" {
		return i.Equal(net.IPv4(127, 0, 0, 1))
	}
	return i.IsPrivate() && h.subnet != nil && h.subnet.Contains(i)
}

//export SendDetail
func SendDetail(id C.int64_t, seq C.int, data unsafe.Pointer, size C.int) {
	p := current.Load()
	if p == nil || p.id != int64(id) || !p.ready.Load() || size < 1 || size > 5<<20 || data == nil || p.detail.Load() == nil {
		return
	}
	job := &detailJob{seq: int32(seq), body: C.GoBytes(data, size)}
	p.detailSeq.Store(job.seq)
	p.detailMu.Lock()
	p.detailPending = job
	run := !p.detailRunning
	p.detailRunning = true
	p.detailMu.Unlock()
	if run {
		go p.drainDetail()
	}
}

func (p *peer) drainDetail() {
	for {
		p.detailMu.Lock()
		job := p.detailPending
		p.detailPending = nil
		if job == nil {
			p.detailRunning = false
			p.detailMu.Unlock()
			return
		}
		p.detailMu.Unlock()
		dc := p.detail.Load()
		if dc == nil || current.Load() != p || p.detailSeq.Load() != job.seq || dc.SendText(fmt.Sprintf("%d %d", job.seq, len(job.body))) != nil {
			continue
		}
		for body, deadline := job.body, time.Now().Add(3*time.Second); len(body) > 0; {
			if current.Load() != p || dc.ReadyState() != webrtc.DataChannelStateOpen || time.Now().After(deadline) || p.detailSeq.Load() != job.seq {
				break
			}
			bufCap := uint64(256 * 1024)
			if p.isCongested() {
				bufCap = 64 * 1024
			}
			if dc.BufferedAmount() > bufCap {
				time.Sleep(5 * time.Millisecond)
				continue
			}
			n := min(len(body), 16384)
			if dc.Send(body[:n]) != nil {
				break
			}
			body = body[n:]
			if p.isCongested() {
				time.Sleep(4 * time.Millisecond)
			}
		}
	}
}
