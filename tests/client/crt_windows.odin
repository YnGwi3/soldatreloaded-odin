#+build windows
package client_test

// The C runtime the client's tests link, as the game itself does: the Visual C++
// runtime inside, the Universal CRT from the system. The sound package pulls in
// miniaudio, which references the standard stdio imports; the default test runtime
// (/MD) left those unresolved against the vendored raylib, so the tests use the same
// hybrid runtime as apps/client/crt_windows.odin.
@(require, extra_linker_flags = "/NODEFAULTLIB:msvcrt.lib /NODEFAULTLIB:vcruntime.lib /NODEFAULTLIB:libucrt.lib")
foreign import crt {
	"system:libcmt.lib",
	"system:libvcruntime.lib",
	"system:ucrt.lib",
}
