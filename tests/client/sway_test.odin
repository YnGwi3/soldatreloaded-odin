#+build linux
package client_test

import "core:testing"

import sway "../../apps/client/sway"

// Sway's RUN_COMMAND reply: every command in the chain must say success; an unrecognised
// shape is taken as reached (the socket did answer).
@(test)
sway_command_reply_success :: proc(t: ^testing.T) {
	testing.expect(t, sway.command_ok(`[{"success":true}]`), "a successful command")
	testing.expect(t, sway.command_ok(`[{"success":true},{"success":true}]`), "a successful chain")
	testing.expect(t, !sway.command_ok(`[{"success":true},{"success":false,"error":"No matching node"}]`), "a failed command")
	testing.expect(t, sway.command_ok(`not json`), "an unknown reply is taken as reached")
}
