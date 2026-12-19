//go:build bench

package main

import (
	"fmt"
	"github.com/pion/transport/v5"
	"github.com/pion/transport/v5/stdnet"
	"github.com/pion/webrtc/v4"
	"net"
	"os"
	"sync/atomic"
	"time"
)

// Only the synthetic test executable includes this in-process loopback fixture.
type testNet struct{ transport.Net }
type testConn struct {
	transport.UDPConn
	count atomic.Uint64
}

func (n testNet) ListenUDP(network string, addr *net.UDPAddr) (transport.UDPConn, error) {
	c, e := n.Net.ListenUDP(network, addr)
	if e != nil {
		return nil, e
	}
	return &testConn{UDPConn: c}, nil
}
func (c *testConn) WriteTo(b []byte, addr net.Addr) (int, error) {
	if a, ok := addr.(*net.UDPAddr); !ok || !a.IP.IsLoopback() {
		return 0, net.ErrClosed
	}
	index := c.count.Add(1)
	if index%701 == 0 {
		fmt.Fprintln(os.Stderr, "simulated packet loss", index)
		return len(b), nil
	}
	if index%67 == 0 {
		time.Sleep(time.Duration(1+index%5) * time.Millisecond)
	}
	return c.UDPConn.WriteTo(b, addr)
}
func init() {
	if os.Getenv("LOCAL_JITTER") == "1" {
		loopbackFixture = func(s *webrtc.SettingEngine) {
			n, e := stdnet.NewNet()
			if e != nil {
				panic(e)
			}
			s.SetNet(testNet{n})
		}
	}
}
