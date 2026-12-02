//go:build !android

package main

// installPlatformHooks 非 Android 平台可直接使用系统原生 netlink / IP Helper API。
func installPlatformHooks(_ string) {}
