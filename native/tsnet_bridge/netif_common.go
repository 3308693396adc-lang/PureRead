package main

import (
	"net"
	"sync"
	"time"

	"tailscale.com/net/netmon"
)

// Android 11+ (API 30+) 禁止普通 App 使用 NETLINK_ROUTE 与 /proc/net，
// Go 的 net.Interfaces() 会直接报 "route ip+net: netlinkrib: permission denied"，
// 导致 tsnet.Server.Start() 在 netmon.New 阶段失败（手机端「内置 Tailscale」点不动）。
// 这里提供零 netlink 的网卡构建逻辑：通过 UDP connect（不发包）让内核选路，
// 拿到当前真实出网源地址，合成最小可用网卡列表交给 netmon。

var (
	udpProbeCacheMu   sync.Mutex
	udpProbeCacheIPs  []net.IP
	udpProbeCacheTime time.Time
)

// probeLocalIPsWithoutNetlink 并发探测 IPv4/IPv6 出网源地址（UDP Dial 不产生任何网络 I/O）。
func probeLocalIPsWithoutNetlink() []net.IP {
	udpProbeCacheMu.Lock()
	if len(udpProbeCacheIPs) > 0 && time.Since(udpProbeCacheTime) < 2500*time.Millisecond {
		cached := make([]net.IP, len(udpProbeCacheIPs))
		copy(cached, udpProbeCacheIPs)
		udpProbeCacheMu.Unlock()
		return cached
	}
	udpProbeCacheMu.Unlock()

	targets := []struct {
		network string
		addr    string
	}{
		{"udp4", "8.8.8.8:53"},
		{"udp4", "223.5.5.5:53"},
		{"udp6", "[2001:4860:4860::8888]:53"},
		{"udp6", "[2400:3200::1]:53"},
	}

	var (
		wg   sync.WaitGroup
		mu   sync.Mutex
		seen = make(map[string]bool)
		out  []net.IP
	)
	for _, t := range targets {
		wg.Add(1)
		go func(network, addr string) {
			defer wg.Done()
			conn, err := net.DialTimeout(network, addr, 300*time.Millisecond)
			if err != nil {
				return
			}
			localAddr := conn.LocalAddr()
			_ = conn.Close()
			ua, ok := localAddr.(*net.UDPAddr)
			if !ok || ua.IP == nil || ua.IP.IsUnspecified() || ua.IP.IsLoopback() {
				return
			}
			ip := ua.IP
			if v4 := ip.To4(); v4 != nil {
				ip = v4
			}
			key := ip.String()
			mu.Lock()
			if !seen[key] {
				seen[key] = true
				out = append(out, ip)
			}
			mu.Unlock()
		}(t.network, t.addr)
	}
	wg.Wait()

	udpProbeCacheMu.Lock()
	udpProbeCacheIPs = make([]net.IP, len(out))
	copy(udpProbeCacheIPs, out)
	udpProbeCacheTime = time.Now()
	udpProbeCacheMu.Unlock()
	return out
}

func isTailscaleCGNATIP(ip net.IP) bool {
	v4 := ip.To4()
	if v4 == nil {
		return false
	}
	return v4[0] == 100 && v4[1] >= 64 && v4[1] <= 127
}

// buildAndroidSafeInterfaces 根据探测到的出网 IP 合成 netmon 网卡列表，永不返回错误。
// 返回值第二项为默认路由网卡名。
func buildAndroidSafeInterfaces(probe func() []net.IP) ([]netmon.Interface, string) {
	if probe == nil {
		probe = probeLocalIPsWithoutNetlink
	}
	var (
		result      []netmon.Interface
		wifiAddrs   []net.Addr
		cellAddrs   []net.Addr
		defaultName string
	)
	for _, ip := range probe() {
		if ip == nil || ip.IsLoopback() || ip.IsUnspecified() || isTailscaleCGNATIP(ip) {
			continue
		}
		if v4 := ip.To4(); v4 != nil {
			ipNet := &net.IPNet{IP: v4, Mask: net.CIDRMask(24, 32)}
			if v4.IsPrivate() {
				wifiAddrs = append(wifiAddrs, ipNet)
			} else {
				cellAddrs = append(cellAddrs, ipNet)
			}
			continue
		}
		ipNet := &net.IPNet{IP: ip, Mask: net.CIDRMask(64, 128)}
		// IPv6 归入已有的物理网卡（优先 Wi-Fi），否则放入蜂窝网卡
		if len(wifiAddrs) > 0 {
			wifiAddrs = append(wifiAddrs, ipNet)
		} else {
			cellAddrs = append(cellAddrs, ipNet)
		}
	}

	nextIndex := 1
	addIface := func(name string, addrs []net.Addr) {
		result = append(result, netmon.Interface{
			Interface: &net.Interface{
				Index: nextIndex,
				MTU:   1500,
				Name:  name,
				Flags: net.FlagUp | net.FlagRunning | net.FlagBroadcast | net.FlagMulticast,
			},
			AltAddrs: addrs,
		})
		nextIndex++
		if defaultName == "" {
			defaultName = name
		}
	}
	if len(wifiAddrs) > 0 {
		addIface("wlan0", wifiAddrs)
	}
	if len(cellAddrs) > 0 {
		addIface("rmnet0", cellAddrs)
	}

	result = append(result, netmon.Interface{
		Interface: &net.Interface{
			Index: nextIndex,
			MTU:   65536,
			Name:  "lo",
			Flags: net.FlagUp | net.FlagLoopback | net.FlagRunning,
		},
		AltAddrs: []net.Addr{
			&net.IPNet{IP: net.IPv4(127, 0, 0, 1).To4(), Mask: net.CIDRMask(8, 32)},
			&net.IPNet{IP: net.IPv6loopback, Mask: net.CIDRMask(128, 128)},
		},
	})
	nextIndex++

	// 网络瞬时切换（Wi-Fi ↔ 5G）拿不到任何出网地址时，注入占位网卡，确保 tsnet 启动不报错；
	// 下一轮 netmon 轮询会自动刷新为真实地址。
	if defaultName == "" {
		addIface("rmnet0", []net.Addr{
			&net.IPNet{IP: net.IPv4(10, 0, 0, 2).To4(), Mask: net.CIDRMask(24, 32)},
		})
	}
	return result, defaultName
}
