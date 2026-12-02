//go:build cgo

package main

/*
#include <stdlib.h>
*/
import "C"
import "unsafe"

//export TsnetGetVersion
func TsnetGetVersion() *C.char {
	return C.CString(marshalJSON(map[string]any{
		"ok":             true,
		"bridgeVersion":  tsnetBridgeVersion,
		"userspaceNoVpn": true,
	}))
}

//export TsnetStartNode
func TsnetStartNode(stateDir *C.char, hostname *C.char, authKey *C.char) *C.char {
	res := globalBridge.startNode(
		C.GoString(stateDir),
		C.GoString(hostname),
		C.GoString(authKey),
	)
	return C.CString(marshalJSON(res))
}

//export TsnetStopNode
func TsnetStopNode() *C.char {
	return C.CString(marshalJSON(globalBridge.stopNode()))
}

//export TsnetGetNodeStatus
func TsnetGetNodeStatus() *C.char {
	return C.CString(marshalJSON(globalBridge.getStatusSnapshot()))
}

//export TsnetStartForwardServer
func TsnetStartForwardServer(tsPort C.int, localTargetAddr *C.char) *C.char {
	res := globalBridge.startForwardServer(int(tsPort), C.GoString(localTargetAddr))
	return C.CString(marshalJSON(res))
}

//export TsnetStopForwardServer
func TsnetStopForwardServer(tsPort C.int) *C.char {
	res := globalBridge.stopForwardServer(int(tsPort))
	return C.CString(marshalJSON(res))
}

//export TsnetStartLocalProxy
func TsnetStartLocalProxy(remoteTailscaleAddr *C.char) *C.char {
	res := globalBridge.startLocalProxy(C.GoString(remoteTailscaleAddr))
	return C.CString(marshalJSON(res))
}

//export TsnetStopLocalProxy
func TsnetStopLocalProxy(localPort C.int) *C.char {
	res := globalBridge.stopLocalProxy(int(localPort))
	return C.CString(marshalJSON(res))
}

//export TsnetDialCheck
func TsnetDialCheck(remoteTailscaleAddr *C.char, timeoutMs C.int) *C.char {
	res := globalBridge.dialCheck(C.GoString(remoteTailscaleAddr), int(timeoutMs))
	return C.CString(marshalJSON(res))
}

//export TsnetFreeString
func TsnetFreeString(ptr *C.char) {
	if ptr != nil {
		C.free(unsafe.Pointer(ptr))
	}
}

func main() {}
