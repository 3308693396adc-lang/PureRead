//go:build android

package main

import (
	"os"
	"strings"
	"sync"

	"tailscale.com/net/netmon"
)

var platformHookOnce sync.Once

// installPlatformHooks 必须在任何 tsnet.Server.Start()/netmon.New 之前调用：
//  1. 注册零 netlink 的网卡获取器，修复 Android 11+
//     "tsnet start: route ip+net: netlinkrib: permission denied"；
//  2. 关闭 Tailscale 遥测日志上传；补齐 Android 系统 CA 证书目录；
//  3. 将 HOME/TMPDIR 锁定到 App 私有目录，避免访问 /root、/tmp 失败。
func installPlatformHooks(stateDir string) {
	platformHookOnce.Do(func() {
		netmon.RegisterInterfaceGetter(func() ([]netmon.Interface, error) {
			ifaces, defaultIface := buildAndroidSafeInterfaces(nil)
			if defaultIface != "" {
				netmon.UpdateLastKnownDefaultRouteInterface(defaultIface)
			}
			return ifaces, nil
		})
		if _, defaultIface := buildAndroidSafeInterfaces(nil); defaultIface != "" {
			netmon.UpdateLastKnownDefaultRouteInterface(defaultIface)
		}

		_ = os.Setenv("TS_NO_LOGS_NO_SUPPORT", "true")
		if os.Getenv("SSL_CERT_DIR") == "" {
			_ = os.Setenv("SSL_CERT_DIR", "/apex/com.android.conscrypt/cacerts:/system/etc/security/cacerts")
		}
		dir := strings.TrimSpace(stateDir)
		if dir != "" {
			if os.Getenv("HOME") == "" || os.Getenv("HOME") == "/" {
				_ = os.Setenv("HOME", dir)
			}
			if os.Getenv("TMPDIR") == "" {
				_ = os.Setenv("TMPDIR", dir)
			}
			if os.Getenv("XDG_CONFIG_HOME") == "" {
				_ = os.Setenv("XDG_CONFIG_HOME", dir)
			}
			if os.Getenv("XDG_CACHE_HOME") == "" {
				_ = os.Setenv("XDG_CACHE_HOME", dir)
			}
		}
	})
}
