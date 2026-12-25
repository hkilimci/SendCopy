package server

import (
	"bufio"
	"net"
	"net/http"

	"github.com/gorilla/websocket"
)

// Engine.IO v2.5.0 writes OPEN before Socket.IO installs its data listener.
// Its WebSocket upgrade handler returns after listener registration. Keep
// incoming frames in the TCP buffer until then, without delaying writes.
func gateWebSocketReads(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !websocket.IsWebSocketUpgrade(r) || r.URL.Query().Get("sid") != "" {
			next.ServeHTTP(w, r)
			return
		}
		ready := make(chan struct{})
		defer close(ready)
		next.ServeHTTP(upgradeWriter{w, ready}, r)
	})
}

type upgradeWriter struct {
	http.ResponseWriter
	ready <-chan struct{}
}

func (w upgradeWriter) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	conn, rw, err := http.NewResponseController(w.ResponseWriter).Hijack()
	if err != nil {
		return nil, nil, err
	}
	return &handshakeConn{conn, w.ready}, rw, nil
}

type handshakeConn struct {
	net.Conn
	ready <-chan struct{}
}

func (c *handshakeConn) Read(p []byte) (int, error) {
	<-c.ready
	return c.Conn.Read(p)
}
