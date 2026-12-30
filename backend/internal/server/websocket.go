package server

import (
	"bufio"
	"bytes"
	"errors"
	"net"
	"net/http"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"
	"github.com/zishang520/engine.io/v2/types"
	"github.com/zishang520/socket.io-go-parser/v2/parser"
)

// gateWebSocketReads works around a gap in Engine.IO v2.5.0, which writes OPEN
// before Socket.IO installs its data listener. Its WebSocket upgrade handler
// returns after listener registration. Keep incoming frames in the TCP buffer
// until then, without delaying writes.
func (s *Server) gateWebSocketReads(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !websocket.IsWebSocketUpgrade(r) || r.URL.Query().Get("sid") != "" {
			next.ServeHTTP(w, r)
			return
		}
		ready := make(chan struct{})
		defer close(ready)
		next.ServeHTTP(upgradeWriter{w, ready, &s.meters}, r)
	})
}

type upgradeWriter struct {
	http.ResponseWriter
	ready  <-chan struct{}
	meters *sync.Map
}

func (w upgradeWriter) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	conn, rw, err := http.NewResponseController(w.ResponseWriter).Hijack()
	if err != nil {
		return nil, nil, err
	}
	meter := &connMeter{}
	w.meters.Store(conn.RemoteAddr().String(), meter)
	return &meteredConn{conn, w.ready, meter, w.meters}, rw, nil
}

// writeTimeout ends a connection that takes nothing at all.
const writeTimeout = time.Minute

type meteredConn struct {
	net.Conn
	ready  <-chan struct{}
	meter  *connMeter
	meters *sync.Map
}

func (c *meteredConn) Read(p []byte) (int, error) {
	<-c.ready
	return c.Conn.Read(p)
}

func (c *meteredConn) Write(p []byte) (int, error) {
	if err := c.Conn.SetWriteDeadline(time.Now().Add(writeTimeout)); err != nil {
		return 0, err
	}
	n, err := c.Conn.Write(p)
	c.meter.written.Add(int64(n))
	return n, err
}

func (c *meteredConn) Close() error {
	c.meters.CompareAndDelete(c.RemoteAddr().String(), c.meter)
	return c.Conn.Close()
}

// connMeter estimates how much of what the relay has sent still waits in its
// memory, because the device reads slower than it asks. Socket.IO has no limit
// for that.
type connMeter struct {
	written  atomic.Int64
	expected int64 // what written will be when everything is out; under s.mu
}

func (m *connMeter) add(bytes int) {
	if m != nil {
		m.expected = max(m.expected, m.written.Load()) + int64(bytes)
	}
}

// sizeOf estimates how much memory an answer or an event needs until the device
// has read it.
func sizeOf(value any) int {
	size := 64
	switch v := value.(type) {
	case string:
		size += len(v)
	case []byte:
		size += len(v)
	case []string:
		for _, item := range v {
			size += 16 + len(item)
		}
	case []any:
		for _, item := range v {
			size += sizeOf(item)
		}
	case map[string]any:
		for _, item := range v {
			size += sizeOf(item)
		}
	}
	return size
}

func (m *connMeter) waiting() int64 {
	if m == nil {
		return 0
	}
	return max(m.expected-m.written.Load(), 0)
}

// strictParser refuses packets with more than one attachment. Socket.IO would
// collect any number of them in memory, also before the sign-in.
type strictParser struct{ parser.Parser }

func (p strictParser) NewDecoder() parser.Decoder { return strictDecoder{p.Parser.NewDecoder()} }

type strictDecoder struct{ parser.Decoder }

func (d strictDecoder) Add(data any) error {
	var head []byte
	switch t := data.(type) {
	case string:
		head = []byte(t[:min(len(t), 3)])
	case *types.StringBuffer:
		head = t.Bytes()
	}
	isBinary := len(head) > 0 && (head[0] == byte(parser.BINARY_EVENT) || head[0] == byte(parser.BINARY_ACK))
	if isBinary && !bytes.HasPrefix(head[1:], []byte("1-")) {
		return errors.New("only one attachment is allowed")
	}
	return d.Decoder.Add(data)
}
