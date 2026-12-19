package main

import (
	"bytes"
	"encoding/json"
	"net"
	"net/http/httptest"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/pion/transport/v5/stdnet"
)

const testSecret = "TESTPAIRINGKEYLOCAL1"

func request(h *host, remote, path, body string) (int, string) {
	r := httptest.NewRequest("POST", "http://"+h.ip+":8966/"+path, strings.NewReader(body))
	r.RemoteAddr = remote + ":61000"
	r.Header.Set("Origin", "http://"+r.Host)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w.Code, w.Body.String()
}
func TestLANOnly(t *testing.T) {
	h := &host{ip: "127.0.0.1", secret: testSecret, tokens: make(map[string]time.Time)}
	for _, remote := range []string{"192.168.2.1", "10.0.0.1", "172.22.0.1", "203.0.113.12", "127.0.0.1"} {
		code, _ := request(h, remote, "challenge", "")
		if (code == 200) != (remote == "127.0.0.1") {
			t.Errorf("loopback host, remote %s received %d", remote, code)
		}
	}
}
func TestRejectTrailingData(t *testing.T) {
	h := &host{ip: "127.0.0.1", secret: testSecret, tokens: make(map[string]time.Time)}
	for _, body := range []string{"{} garbage", "{} {}", strings.Repeat(" ", 66000) + "{}", "{", "[]", string(bytes.Repeat([]byte{0xc0}, 500))} {
		code, _ := request(h, h.ip, "connect", body)
		if code != 400 {
			t.Errorf("size %d, prefix %.12q returned %d, want 400", len(body), body, code)
		}
	}
}
func signed(h *host, nonce, sdp string) string {
	b, _ := json.Marshal(map[string]string{"challenge": nonce, "sdp": sdp, "proof": h.sign("offer" + nonce + sdp)})
	return string(b)
}
func TestChallengeReplay(t *testing.T) {
	h := &host{ip: "127.0.0.1", secret: testSecret, tokens: make(map[string]time.Time)}
	_, nonce := request(h, h.ip, "challenge", "")
	if len(nonce) != 64 {
		t.Fatal("bad challenge")
	}
	body := signed(h, nonce, "invalid")
	for _, b := range []string{strings.Replace(body, "invalid", "changed", 1), body} {
		if code, _ := request(h, h.ip, "connect", b); code != 403 {
			t.Fatalf("replayed or tampered request %d", code)
		}
	}
}

func TestSubnetMatrix(t *testing.T) {
	_, block, _ := net.ParseCIDR("192.168.42.0/24")
	h := &host{ip: "192.168.42.10", subnet: block}
	for i := 0; i < 1000; i++ {
		a := net.IPv4(192, 168, byte(40+i%5), byte(1+i%253))
		if h.local(a) != (i%5 == 2) {
			t.Fatal(i, a)
		}
	}
	for _, a := range []string{"127.0.0.1", "10.0.0.7", "192.168.43.1", "::1", "bad"} {
		if h.local(net.ParseIP(a)) {
			t.Fatal(a)
		}
	}
}

func TestParallelPairing(t *testing.T) {
	h := &host{ip: "127.0.0.1", secret: testSecret, tokens: make(map[string]time.Time)}
	var wg sync.WaitGroup
	var seen sync.Map
	for i := 0; i < 16; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := 0; j < 64; j++ {
				code, nonce := request(h, h.ip, "challenge", "")
				if code != 200 || len(nonce) != 64 {
					t.Errorf("challenge response %d", code)
					return
				}
				if _, old := seen.LoadOrStore(nonce, true); old {
					t.Error("duplicate challenge")
				}
				if code, _ = request(h, h.ip, "connect", strings.Replace(signed(h, nonce, "demo"), "demo", "different", 1)); code != 403 {
					t.Error("malformed session accepted")
				}
			}
		}()
	}
	wg.Wait()
	if len(h.tokens) != 0 {
		t.Fatal("pending challenges", len(h.tokens))
	}
	if current.Load() != nil {
		t.Fatal("unexpected peer")
	}
}

func TestExpiryAndResourceBound(t *testing.T) {
	h := &host{ip: "127.0.0.1", secret: testSecret, tokens: make(map[string]time.Time)}
	h.tokens["old"] = time.Now().Add(-time.Minute)
	if c, _ := request(h, h.ip, "connect", signed(h, "old", "")); c != 403 {
		t.Fatal(c)
	}
	for i := 0; i < 128; i++ {
		if c, _ := request(h, h.ip, "challenge", ""); c != 200 {
			t.Fatal(c)
		}
	}
	if c, _ := request(h, h.ip, "challenge", ""); c != 429 {
		t.Fatal(c)
	}
	for k := range h.tokens {
		h.tokens[k] = time.Now().Add(-time.Minute)
	}
	if c, _ := request(h, h.ip, "challenge", ""); c != 200 || len(h.tokens) != 1 {
		t.Fatal(c, len(h.tokens))
	}
}

func TestNoControlBeforePairing(t *testing.T) {
	h := &host{ip: "127.0.0.1", secret: testSecret, tokens: make(map[string]time.Time)}
	for _, path := range []string{"/", "/app.js", "/style.css", "/touch.js", "/auth.js", "/manifest.json", "/icon.svg", "/apple-touch-icon.png"} {
		r := httptest.NewRequest("GET", "http://127.0.0.1:8966"+path, nil)
		r.RemoteAddr = "127.0.0.1:50999"
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != 200 || strings.Contains(w.Body.String(), testSecret) {
			t.Fatal(path, w.Code)
		}
		if path == "/apple-touch-icon.png" {
			if ct := w.Header().Get("Content-Type"); ct != "image/png" {
				t.Fatalf("apple-touch-icon.png bad Content-Type: %q", ct)
			}
			body := w.Body.Bytes()
			if len(body) < 8 || !bytes.Equal(body[:8], []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}) {
				t.Fatalf("apple-touch-icon.png missing PNG signature (len=%d)", len(body))
			}
		}
	}
	r := httptest.NewRequest("POST", "http://127.0.0.1:8966/challenge", nil)
	r.RemoteAddr = "127.0.0.1:50999"
	r.Header.Set("Origin", "http://other.invalid")
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	if w.Code != 403 || len(h.tokens) > 0 {
		t.Fatal("unexpected origin accepted")
	}
}

func TestDirectHostEndpointAndConnect(t *testing.T) {
	h := &host{ip: "127.0.0.1", secret: testSecret, tokens: make(map[string]time.Time), name: "Test Mac"}
	h.direct.Store(true)
	// Same-LAN GET /host returns device info without secret.
	r := httptest.NewRequest("GET", "http://127.0.0.1:8966/host", nil)
	r.RemoteAddr = "127.0.0.1:50999"
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	if w.Code != 200 || strings.Contains(w.Body.String(), testSecret) {
		t.Fatalf("/host unexpected status %d body %s", w.Code, w.Body.String())
	}
	var info struct {
		Name     string `json:"name"`
		IP       string `json:"ip"`
		ClientIP string `json:"clientIP"`
		Direct   bool   `json:"direct"`
		Busy     bool   `json:"busy"`
	}
	if err := json.Unmarshal(w.Body.Bytes(), &info); err != nil || info.Name != "Test Mac" || info.ClientIP != "127.0.0.1" || !info.Direct || info.Busy {
		t.Fatalf("unexpected /host payload: %+v err=%v", info, err)
	}
	// Non-LAN GET /host must be rejected.
	r2 := httptest.NewRequest("GET", "http://127.0.0.1:8966/host", nil)
	r2.RemoteAddr = "192.168.1.99:50999"
	w2 := httptest.NewRecorder()
	h.ServeHTTP(w2, r2)
	if w2.Code != 403 {
		t.Fatalf("non-LAN /host returned %d", w2.Code)
	}
	// Direct mode allows empty proof with a fresh challenge (proceeds past auth into SDP parsing -> 503 on invalid SDP).
	code, nonce := request(h, h.ip, "challenge", "")
	if code != 200 {
		t.Fatalf("challenge failed: %d", code)
	}
	body, _ := json.Marshal(map[string]string{"challenge": nonce, "sdp": "invalid", "proof": ""})
	if c, _ := request(h, h.ip, "connect", string(body)); c != 503 {
		t.Fatalf("direct connect expected 503 on invalid SDP after auth pass, got %d", c)
	}
	// Replaying the same challenge must still be rejected with 403.
	if c, _ := request(h, h.ip, "connect", string(body)); c != 403 {
		t.Fatalf("replayed direct challenge returned %d", c)
	}
	// Disabling direct mode immediately rejects empty proof with 403.
	h.direct.Store(false)
	_, nonce2 := request(h, h.ip, "challenge", "")
	body2, _ := json.Marshal(map[string]string{"challenge": nonce2, "sdp": "invalid", "proof": ""})
	if c, _ := request(h, h.ip, "connect", string(body2)); c != 403 {
		t.Fatalf("non-direct empty proof returned %d", c)
	}
}

func TestSDPProfileDetection(t *testing.T) {
	chromeHEVC := "m=video 9 UDP/TLS/RTP/SAVPF 116 112 106\r\na=rtpmap:116 H265/90000\r\na=fmtp:116 level-id=180;profile-id=1;tier-flag=0;tx-mode=SRST\r\na=rtpmap:112 H264/90000\r\na=fmtp:112 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=64001f\r\n"
	if c, mime, _ := negotiateVideoCodec(chromeHEVC); c != videoCodecH265 || mime != "video/H265" {
		t.Fatalf("expected H.265 for Chrome HEVC offer, got codec=%d mime=%s", c, mime)
	}
	safariHEVC := "m=video 9 UDP/TLS/RTP/SAVPF 96 35\r\na=rtpmap:96 H264/90000\r\na=fmtp:96 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=640c1f\r\na=rtpmap:35 H265/90000\r\n"
	if c, mime, _ := negotiateVideoCodec(safariHEVC); c != videoCodecH265 || mime != "video/H265" {
		t.Fatalf("expected H.265 for Safari HEVC offer, got codec=%d mime=%s", c, mime)
	}
	hevc10BitOnly := "m=video 9 UDP/TLS/RTP/SAVPF 116 112\r\na=rtpmap:116 H265/90000\r\na=fmtp:116 level-id=180;profile-id=2;tier-flag=0;tx-mode=SRST\r\na=rtpmap:112 H264/90000\r\na=fmtp:112 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=64001f\r\n"
	if c, _, fmtp := negotiateVideoCodec(hevc10BitOnly); c != videoCodecH264High || !strings.Contains(fmtp, "64001f") {
		t.Fatalf("expected H.264 High fallback when only 10-bit HEVC offered, got codec=%d fmtp=%s", c, fmtp)
	}
	safariConstrainedHigh := "m=video 9 UDP/TLS/RTP/SAVPF 96 98\r\na=rtpmap:96 H264/90000\r\na=fmtp:96 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=640c1f\r\na=rtpmap:98 H264/90000\r\na=fmtp:98 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f\r\n"
	if c, _, fmtp := negotiateVideoCodec(safariConstrainedHigh); c != videoCodecH264High || !strings.Contains(fmtp, "640c1f") {
		t.Fatalf("expected H.264 Constrained High 640c1f for Safari H.264 offer, got codec=%d fmtp=%s", c, fmtp)
	}
	chromeHigh := "m=video 9 UDP/TLS/RTP/SAVPF 112 106\r\na=rtpmap:112 H264/90000\r\na=fmtp:112 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=64001f\r\na=rtpmap:106 H264/90000\r\na=fmtp:106 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f\r\n"
	if c, _, fmtp := negotiateVideoCodec(chromeHigh); c != videoCodecH264High || !strings.Contains(fmtp, "64001f") {
		t.Fatalf("expected H.264 High 64001f for Chrome H.264 offer, got codec=%d fmtp=%s", c, fmtp)
	}
	baselineOnly := "m=video 9 UDP/TLS/RTP/SAVPF 106\r\na=rtpmap:106 H264/90000\r\na=fmtp:106 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f\r\n"
	if c, _, fmtp := negotiateVideoCodec(baselineOnly); c != videoCodecH264Baseline || !strings.Contains(fmtp, "42e01f") {
		t.Fatalf("expected H.264 Baseline fallback, got codec=%d fmtp=%s", c, fmtp)
	}
	mode0Only := "m=video 9 UDP/TLS/RTP/SAVPF 112\r\na=rtpmap:112 H264/90000\r\na=fmtp:112 packetization-mode=0;profile-level-id=64001f\r\n"
	if c, _, _ := negotiateVideoCodec(mode0Only); c != videoCodecH264Baseline {
		t.Fatalf("unexpected High detection for packetization-mode=0: codec=%d", c)
	}
}

func TestTunedUDPNetServiceType(t *testing.T) {
	base, err := stdnet.NewNet()
	if err != nil {
		t.Fatal(err)
	}
	conn, err := tunedNet{base}.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	u, ok := conn.(*net.UDPConn)
	if !ok {
		t.Fatal("expected *net.UDPConn")
	}
	raw, err := u.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var got int
	var sockErr error
	if err := raw.Control(func(fd uintptr) {
		got, sockErr = syscall.GetsockoptInt(int(fd), syscall.SOL_SOCKET, 0x1116)
	}); err != nil {
		t.Fatal(err)
	}
	if sockErr != nil {
		t.Fatal(sockErr)
	}
	if got != 5 {
		t.Fatalf("expected SO_NET_SERVICE_TYPE=NET_SERVICE_TYPE_RV(5), got %d", got)
	}
}

func TestBoundInterfaceUDPSocket(t *testing.T) {
	base, err := stdnet.NewNet()
	if err != nil {
		t.Fatal(err)
	}
	lo, err := net.InterfaceByName("lo0")
	if err != nil {
		t.Fatal(err)
	}
	conn, err := boundNet{tunedNet: tunedNet{base}, ifIndex: lo.Index}.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	raw, err := conn.(*net.UDPConn).SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var boundIf, tos int
	var errIf, errTos error
	if err := raw.Control(func(fd uintptr) {
		boundIf, errIf = syscall.GetsockoptInt(int(fd), syscall.IPPROTO_IP, 25) // IP_BOUND_IF
		tos, errTos = syscall.GetsockoptInt(int(fd), syscall.IPPROTO_IP, syscall.IP_TOS)
	}); err != nil {
		t.Fatal(err)
	}
	if errIf != nil || boundIf != lo.Index {
		t.Fatalf("expected IP_BOUND_IF=%d, got %d (err=%v)", lo.Index, boundIf, errIf)
	}
	if errTos != nil || tos != 0x88 {
		t.Fatalf("expected IP_TOS=0x88 (DSCP AF41), got 0x%x (err=%v)", tos, errTos)
	}
}

func TestFilterLANOfferSDPAndVirtualInterfaces(t *testing.T) {
	offer := strings.Join([]string{
		"v=0",
		"a=candidate:1 1 udp 2122260223 192.168.31.146 54321 typ host",
		"a=candidate:2 1 udp 2122194687 198.18.0.1 54322 typ host",
		"a=candidate:3 1 udp 2122129151 100.64.0.2 54323 typ host",
		"a=candidate:4 1 tcp 1518280447 192.168.31.146 9 typ host tcptype active",
		"a=candidate:5 1 udp 1686052607 203.0.113.5 60000 typ srflx raddr 192.168.31.146 rport 54321",
		"a=end-of-candidates",
	}, "\r\n")
	filtered := filterLANOfferSDP(offer, "192.168.31.146")
	if !strings.Contains(filtered, "192.168.31.146 54321 typ host") {
		t.Fatalf("expected LAN UDP host candidate to remain: %s", filtered)
	}
	for _, bad := range []string{"198.18.0.1", "100.64.0.2", " tcp ", "203.0.113.5"} {
		if strings.Contains(filtered, bad) {
			t.Fatalf("expected VPN/non-LAN/TCP candidate %q to be stripped: %s", bad, filtered)
		}
	}
	for _, virt := range []string{"utun4", "wg0", "tailscale0", "awdl0", "bridge0", "llw0"} {
		if !isVirtualInterface(virt) {
			t.Fatalf("expected %s to be classified as virtual", virt)
		}
	}
	for _, phys := range []string{"en0", "en1"} {
		if isVirtualInterface(phys) {
			t.Fatalf("expected %s to be classified as physical", phys)
		}
	}
}
