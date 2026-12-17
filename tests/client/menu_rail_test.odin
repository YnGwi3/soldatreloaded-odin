package client_test

import "core:testing"

import "../../apps/client/menu"

// Gather was left out of the rail's first group, so after visiting any other page the
// menu could not get back to it. Every page must be on the rail exactly once, and Gather
// opens the PLAY group.
@(test)
every_page_is_on_the_rail :: proc(t: ^testing.T) {
	seen := [menu.Page]int{}
	for group in menu.RAIL_GROUPS {
		for page in menu.Page {
			if page >= group.first && page <= group.last do seen[page] += 1
		}
	}
	for page in menu.Page {
		testing.expectf(t, seen[page] == 1, "page %v is on the rail %d times", page, seen[page])
	}
	testing.expect_value(t, menu.RAIL_GROUPS[0].first, menu.Page.Gather)
}
