package main

import (
	"net"
	"testing"
)

func TestBuildAndroidSafeInterfacesWifiAndCell(t *testing.T) {
	ifaces, def := buildAndroidSafeInterfaces(func() []net.IP {
		return []net.IP{
			net.ParseIP("192.168.31.20"),
			net.ParseIP("100.101.1.2"), // Tailscale CGNAT must be ignored
			net.ParseIP("2409:8a00::1234"),
		}
	})
	if def != "wlan0" {
		t.Fatalf("expected default wlan0, got %q", def)
	}
	var sawLo, sawWifi bool
	for _, it := range ifaces {
		if it.Interface == nil || it.AltAddrs == nil {
			t.Fatalf("interface/AltAddrs must be non-nil: %+v", it)
		}
		switch it.Name {
		case "lo":
			sawLo = true
		case "wlan0":
			sawWifi = true
			if len(it.AltAddrs) != 2 {
				t.Fatalf("wlan0 should carry v4+v6, got %v", it.AltAddrs)
			}
		}
		for _, a := range it.AltAddrs {
			if n, ok := a.(*net.IPNet); ok && isTailscaleCGNATIP(n.IP) {
				t.Fatalf("CGNAT address leaked into %s", it.Name)
			}
		}
	}
	if !sawLo || !sawWifi {
		t.Fatalf("missing lo/wlan0: %+v", ifaces)
	}
}

func TestBuildAndroidSafeInterfacesCellularOnly(t *testing.T) {
	ifaces, def := buildAndroidSafeInterfaces(func() []net.IP {
		return []net.IP{net.ParseIP("39.144.10.8")}
	})
	if def != "rmnet0" {
		t.Fatalf("expected rmnet0, got %q", def)
	}
	if len(ifaces) != 2 {
		t.Fatalf("expected rmnet0 + lo, got %d", len(ifaces))
	}
}

func TestBuildAndroidSafeInterfacesNoNetworkPlaceholder(t *testing.T) {
	ifaces, def := buildAndroidSafeInterfaces(func() []net.IP { return nil })
	if def == "" {
		t.Fatalf("expected placeholder default interface")
	}
	if len(ifaces) < 2 {
		t.Fatalf("expected lo + placeholder, got %d", len(ifaces))
	}
}
