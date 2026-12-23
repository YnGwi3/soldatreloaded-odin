package client_test

import "core:testing"

import "../../apps/client/menu"

// Every page must be on the rail exactly once, and News opens the HOME group (the page the
// game starts on).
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
	testing.expect_value(t, menu.RAIL_GROUPS[0].first, menu.Page.News)
}

// The game opens on the News page when it is started with no -page argument (the launcher
// no longer asks); explicit -page arguments still choose a page.
@(test)
default_page_is_news :: proc(t: ^testing.T) {
	testing.expect_value(t, menu.page_from_args(nil), menu.Page.News)
	testing.expect_value(t, menu.page_from_args([]string{"-page:gather"}), menu.Page.Gather)
	testing.expect_value(t, menu.page_from_args([]string{"-page:leaderboards"}), menu.Page.Ladder)
	testing.expect_value(t, menu.page_from_args([]string{"-page:clips"}), menu.Page.Clips)
}
