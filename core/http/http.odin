package http

// HTTPS through libcurl (vendor:curl), for every program that makes a request: the
// server's lobby and its scripts, the launcher, and the client's server list and mods'
// catalogue. Curl is started once, and each request's handle is made to trust what it
// should (secure): on Windows curl trusts what the system trusts; on Linux it is built
// on mbedTLS, which knows no certificates of its own, so it is given the distribution's
// bundle (ca_bundle_*.odin).
//
// A program with more to ask than `get` (a method, a body, a thread of its own) makes
// its own handle, and calls start and secure on it as get does.

import "base:runtime"
import "core:c"
import "core:strings"
import "core:sync"

import curl "vendor:curl"

// Curl's global state made ready, once, from any thread.
start :: proc() {
	@(static) once: sync.Once
	sync.once_do(&once, proc() {curl.global_init(curl.GLOBAL_DEFAULT)})
}

// A request's handle made to trust what it should.
secure :: proc(handle: ^curl.CURL) {
	when ODIN_OS == .Windows {
		// Schannel fails outright where a revocation list can't be reached (behind some
		// proxies).
		curl.easy_setopt(handle, .SSL_OPTIONS, c.long(curl.SSLOPT_REVOKE_BEST_EFFORT))
	}
	if bundle := ca_bundle(); bundle != nil do curl.easy_setopt(handle, .CAINFO, bundle)
}

// The body at `url`, following redirects, made with `allocator`. False for no answer,
// or an answer with an error status. `agent` is what the request says it is. With
// `progress`, the bytes received so far are stored there as they come (atomically, for
// another thread to read).
get :: proc(url: string, agent: cstring, allocator := context.allocator, progress: ^int = nil) -> (body: []byte, ok: bool) {
	start()
	handle := curl.easy_init()
	if handle == nil do return nil, false
	defer curl.easy_cleanup(handle)

	received := Received{bytes = make([dynamic]byte, allocator), progress = progress}
	curl.easy_setopt(handle, .URL, strings.clone_to_cstring(url, context.temp_allocator))
	curl.easy_setopt(handle, .USERAGENT, agent)
	curl.easy_setopt(handle, .FOLLOWLOCATION, c.long(1))
	curl.easy_setopt(handle, .FAILONERROR, c.long(1))
	curl.easy_setopt(handle, .CONNECTTIMEOUT, c.long(10))
	// Given up when it stalls: under a byte a second for half a minute. A slow line
	// still gets its whole download; one that has stopped doesn't hang the caller.
	curl.easy_setopt(handle, .LOW_SPEED_LIMIT, c.long(1))
	curl.easy_setopt(handle, .LOW_SPEED_TIME, c.long(30))
	curl.easy_setopt(handle, .NOSIGNAL, c.long(1))
	curl.easy_setopt(handle, .WRITEFUNCTION, curl.write_callback(receive))
	curl.easy_setopt(handle, .WRITEDATA, &received)
	secure(handle)

	if curl.easy_perform(handle) != .E_OK {
		delete(received.bytes)
		return nil, false
	}
	return received.bytes[:], true
}

// A JSON request through libcurl: the response body and HTTP status are returned even
// for a 4xx or 5xx, so the caller can read the API's error text. `bearer`, when not
// empty, goes in the Authorization header. Supports GET, POST, DELETE.
request_json :: proc(method, url, body, bearer: string, agent: cstring, allocator := context.allocator) -> (reply: []byte, status: int, ok: bool) {
	start()
	handle := curl.easy_init()
	if handle == nil do return nil, 0, false
	defer curl.easy_cleanup(handle)

	received := Received{bytes = make([dynamic]byte, allocator)}
	curl.easy_setopt(handle, .URL, strings.clone_to_cstring(url, context.temp_allocator))
	curl.easy_setopt(handle, .USERAGENT, agent)
	curl.easy_setopt(handle, .FOLLOWLOCATION, c.long(1))
	curl.easy_setopt(handle, .FAILONERROR, c.long(0)) // read the API's error body too
	curl.easy_setopt(handle, .CONNECTTIMEOUT, c.long(10))
	curl.easy_setopt(handle, .LOW_SPEED_LIMIT, c.long(1))
	curl.easy_setopt(handle, .LOW_SPEED_TIME, c.long(30))
	curl.easy_setopt(handle, .NOSIGNAL, c.long(1))
	curl.easy_setopt(handle, .WRITEFUNCTION, curl.write_callback(receive))
	curl.easy_setopt(handle, .WRITEDATA, &received)
	secure(handle)

	method_text := strings.clone_to_cstring(method, context.temp_allocator)
	curl.easy_setopt(handle, .CUSTOMREQUEST, method_text)
	if body != "" || method == "POST" || method == "PUT" {
		curl.easy_setopt(handle, .POST, c.long(1))
		if body != "" {
			curl.easy_setopt(handle, .POSTFIELDS, strings.clone_to_cstring(body, context.temp_allocator))
			curl.easy_setopt(handle, .POSTFIELDSIZE, c.long(len(body)))
		}
	}

	headers: ^curl.slist
	if body != "" {
		headers = curl.slist_append(headers, "Content-Type: application/json")
	}
	if bearer != "" {
		auth := strings.concatenate({"Authorization: Bearer ", bearer}, context.temp_allocator)
		headers = curl.slist_append(headers, strings.clone_to_cstring(auth, context.temp_allocator))
	}
	if headers != nil do curl.easy_setopt(handle, .HTTPHEADER, headers)
	defer if headers != nil do curl.slist_free_all(headers)

	if curl.easy_perform(handle) != .E_OK {
		delete(received.bytes)
		return nil, 0, false
	}
	code: c.long
	if curl.easy_getinfo(handle, .RESPONSE_CODE, &code) != .E_OK {
		status = 0
	} else {
		status = int(code)
	}
	return received.bytes[:], status, status >= 200 && status < 300
}

@(private = "file")
Received :: struct {
	bytes:    [dynamic]byte,
	progress: ^int,
}

@(private = "file")
receive :: proc "c" (data: [^]byte, one: c.size_t, n: c.size_t, user: rawptr) -> c.size_t {
	context = runtime.default_context() // the append uses the array's own allocator
	r := (^Received)(user)
	append(&r.bytes, ..data[:n])
	if r.progress != nil do sync.atomic_store(r.progress, len(r.bytes))
	return n
}
