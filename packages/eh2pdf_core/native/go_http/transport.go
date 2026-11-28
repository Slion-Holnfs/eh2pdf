package main

import (
	"context"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
)

type dialContextKey struct{}
type proxyHeaderKey struct{}

func newTransport(setting string) (*http.Transport, error) {
	dialer := &net.Dialer{KeepAlive: 30 * time.Second}
	dial := dialer.DialContext
	tr := &http.Transport{
		ForceAttemptHTTP2:     true,
		MaxIdleConns:          96,
		MaxIdleConnsPerHost:   16,
		IdleConnTimeout:       30 * time.Second,
		ExpectContinueTimeout: time.Second,
		// The response headers and their original lengths are part of Dio's
		// API. Decode gzip in the response reader, even if explicitly requested.
		DisableCompression: true,
		GetProxyConnectHeader: func(ctx context.Context, _ *url.URL, _ string) (http.Header, error) {
			if value, ok := ctx.Value(proxyHeaderKey{}).(string); ok {
				return http.Header{"Proxy-Authorization": {value}}, nil
			}
			return nil, nil
		},
	}
	tr.DialContext = func(ctx context.Context, network, address string) (net.Conn, error) {
		return pendingDial(ctx, network, address, dial)
	}
	switch setting {
	case "":
		return tr, nil
	case "@environment":
		tr.Proxy = http.ProxyFromEnvironment
		return tr, nil
	}
	proxy, err := url.Parse(setting)
	if err != nil || proxy.Hostname() == "" {
		return nil, errors.New("invalid proxy")
	}
	switch proxy.Scheme {
	case "http", "https", "socks5h":
		tr.Proxy = http.ProxyURL(proxy)
	case "socks5":
		// net/http sends the original hostname for both SOCKS schemes.
		// This setting promises local resolution, while TLS must still use
		// the original hostname and verify its certificate.
		dial = func(ctx context.Context, network, addr string) (net.Conn, error) {
			return dialLocalSOCKS(ctx, dialer, proxy, addr)
		}
	default:
		return nil, errors.New("unsupported proxy")
	}
	return tr, nil
}

type pendingConn struct {
	net.Conn
	once       sync.Once
	stop       func() bool
	beforeRead atomic.Pointer[smallHeaders]
}

func (c *pendingConn) Read(p []byte) (int, error) {
	if pending := c.beforeRead.Load(); pending != nil {
		pending.publish()
	}
	return c.Conn.Read(p)
}

// net/http detaches speculative dials from the request context for possible
// reuse. Interrupt DNS, proxy negotiation and TLS when the initiating request
// is cancelled, up to the point where a request takes the connection.
func pendingDial(ctx context.Context, network, addr string, dial func(context.Context, string, string) (net.Conn, error)) (net.Conn, error) {
	request, ok := ctx.Value(dialContextKey{}).(context.Context)
	if !ok {
		return dial(ctx, network, addr)
	}
	dialCtx, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(request, cancel)
	conn, err := dial(dialCtx, network, addr)
	stop()
	cancel()
	if err != nil {
		return nil, err
	}
	return &pendingConn{Conn: conn, stop: context.AfterFunc(request, func() { conn.Close() })}, nil
}

func releaseDial(conn net.Conn) *pendingConn {
	for {
		switch current := conn.(type) {
		case *tls.Conn:
			conn = current.NetConn()
		case *pendingConn:
			current.once.Do(func() {
				current.stop()
				current.stop = nil
			})
			return current
		default:
			return nil
		}
	}
}

func dialLocalSOCKS(ctx context.Context, dialer *net.Dialer, proxy *url.URL, addr string) (net.Conn, error) {
	host, portText, err := net.SplitHostPort(addr)
	if err != nil {
		return nil, err
	}
	port, err := strconv.ParseUint(portText, 10, 16)
	if err != nil {
		return nil, err
	}
	ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
	if err != nil {
		return nil, err
	}
	if len(ips) == 0 {
		return nil, errors.New("host lookup returned no addresses")
	}
	conn, err := dialer.DialContext(ctx, "tcp", proxy.Host)
	if err != nil {
		return nil, err
	}
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	err = socksConnect(conn, proxy.User, ips[0].Unmap(), uint16(port))
	if !stop() {
		err = ctx.Err()
	}
	if err != nil {
		conn.Close()
		return nil, err
	}
	return conn, nil
}

// RFC 1928 CONNECT with an IPv4/IPv6 address and optional RFC 1929 login.
// The remote-resolution variant is already supplied by net/http.
func socksConnect(conn net.Conn, user *url.Userinfo, ip netip.Addr, port uint16) error {
	denied := errors.New("SOCKS connection denied")
	greeting := []byte{5, 1, 0}
	if user != nil && user.Username() != "" {
		greeting = []byte{5, 2, 0, 2}
	}
	if _, err := conn.Write(greeting); err != nil {
		return err
	}
	var reply [4]byte
	if _, err := io.ReadFull(conn, reply[:2]); err != nil {
		return err
	}
	if reply[0] != 5 {
		return denied
	}
	switch reply[1] {
	case 0:
	case 2:
		if user == nil {
			return denied
		}
		name := user.Username()
		pass, _ := user.Password()
		if len(name) == 0 || len(name) > 255 || len(pass) > 255 {
			return denied
		}
		auth := append([]byte{1, byte(len(name))}, name...)
		auth = append(auth, byte(len(pass)))
		auth = append(auth, pass...)
		if _, err := conn.Write(auth); err != nil {
			return err
		}
		if _, err := io.ReadFull(conn, reply[:2]); err != nil {
			return err
		}
		if reply[0] != 1 || reply[1] != 0 {
			return denied
		}
	default:
		return denied
	}
	atyp := byte(4)
	if ip.Is4() {
		atyp = 1
	}
	command := append([]byte{5, 1, 0, atyp}, ip.AsSlice()...)
	command = binary.BigEndian.AppendUint16(command, port)
	if _, err := conn.Write(command); err != nil {
		return err
	}
	if _, err := io.ReadFull(conn, reply[:]); err != nil {
		return err
	}
	if reply[0] != 5 || reply[1] != 0 || reply[2] != 0 {
		return denied
	}
	var size int64
	switch reply[3] {
	case 1:
		size = 4
	case 4:
		size = 16
	case 3:
		if _, err := io.ReadFull(conn, reply[:1]); err != nil {
			return err
		}
		size = int64(reply[0])
	default:
		return denied
	}
	_, err := io.CopyN(io.Discard, conn, size+2)
	return err
}
