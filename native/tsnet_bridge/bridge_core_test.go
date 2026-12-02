package main

import (
	"context"
	"io"
	"net"
	"strings"
	"testing"
	"time"
)

func TestSanitizeHostname(t *testing.T) {
	if got := sanitizeHostname("PureRead_PC 01!!"); got != "PureRead-PC-01" {
		t.Fatalf("unexpected hostname: %q", got)
	}
	if got := sanitizeHostname("   "); got != "pureread-node" {
		t.Fatalf("expected fallback hostname, got %q", got)
	}
}

func TestAppendLogRedactsAuthKeyAndCapturesAuthURL(t *testing.T) {
	mgr := newBridgeManager()
	mgr.appendLog("using tskey-auth-secret-12345")
	mgr.appendLog("To authenticate, visit: https://login.tailscale.com/a/abc123def.")

	snap := mgr.getStatusSnapshot()
	if snap.AuthURL != "https://login.tailscale.com/a/abc123def" {
		t.Fatalf("expected captured auth URL, got %q", snap.AuthURL)
	}
	for _, line := range snap.RecentLogs {
		if strings.Contains(line, "tskey-auth-secret") {
			t.Fatalf("auth key leaked in logs: %q", line)
		}
	}
	if !snap.UserspaceNoVpn {
		t.Fatalf("expected userspaceNoVpn=true")
	}
}

func TestAcceptAndPipeRoundtrip(t *testing.T) {
	// Echo backend server
	backend, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer backend.Close()
	go func() {
		for {
			c, err := backend.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				_, _ = io.Copy(conn, conn)
			}(c)
		}
	}()

	// Front proxy listener
	front, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer front.Close()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	go acceptAndPipe(ctx, front, func(dialCtx context.Context) (net.Conn, error) {
		var d net.Dialer
		return d.DialContext(dialCtx, "tcp", backend.Addr().String())
	})

	conn, err := net.DialTimeout("tcp", front.Addr().String(), 2*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	payload := "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-15/16\r\n\r\nPureRead-Tsnet!!"
	if _, err := conn.Write([]byte(payload)); err != nil {
		t.Fatal(err)
	}
	if tc, ok := conn.(*net.TCPConn); ok {
		_ = tc.CloseWrite()
	}
	got, err := io.ReadAll(conn)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != payload {
		t.Fatalf("mismatch: got %q want %q", string(got), payload)
	}
}
