package online

import "core:fmt"
import "core:strings"

import "../../../core/network"
import "../../../core/utils"

// The gather waiting room's party and queue rules, as the UI sees them. The server owns
// the truth (Msg_Gather_Party and Msg_Gather_State); this turns those two into what the
// three buttons and the party panel offer:
//
//   JOIN PUBLIC GATHER  solo, or a Friends party's leader, queues for the public gather.
//   JOIN FRIEND QUEUE   starts a Friends party (max 3, kept on one team).
//   CLAN GATHER         starts a clan party, or a full clan party enters the clan queue.
//
// It is shared by the Gather page (menu) and the in-match queue panel (match) so both
// enable the same actions and explain the same prerequisites.

Gather_Party_UI :: struct {
	known:         bool,
	in_party:      bool,
	kind:          network.Gather_Party_Kind,
	is_leader:     bool,
	leader_slot:   u8,
	leader_name:   string,
	member_count:  int,
	queued:        bool, // my party (or I, solo) has a place in a queue
	public_queued: bool,
	clan_queued:   bool,
	actions_open:  bool, // the waiting room is idle: actions are considered
	clan_waiting:  bool, // a clan party is waiting in the clan queue
	waiting_clan:  string,
	waiting_size:  int,

	// What the queue and the waiting clan are doing.
	public_status: string,
	clan_note:     string,
	actions_note:  string, // why the three buttons are all away (a gather is under way)

	// The three buttons. The first is LEAVE QUEUE once this player may unqueue.
	queue_leave:    bool,
	queue_enabled:  bool,
	queue_note:     string,
	friends_enabled: bool,
	friends_note:   string,
	clan_enabled:   bool,
	clan_action_note: string,

	// The party panel.
	queued_note:    string,
	show_candidates: bool,
	candidates_title: string,
	candidate_note: string,
	leave_party_enabled: bool,
	leave_party_note:    string,

	// An invitation to this player, if any.
	has_invite:    bool,
	invite:        network.Gather_Party_Invite,
	invite_title:  string,
	accept_enabled: bool,
	accept_note:   string,
}

@(private = "file")
party_size_text :: proc(size: int) -> string {
	return fmt.tprintf("%d player%s", size, "" if size == 1 else "s")
}

// How the public gather queue stands, in one line: how many of the six places are
// taken, how many are left, and whether this player (or their party) is in it.
Public_Queue_State :: enum {
	Empty,       // nobody waiting
	Waiting,     // others waiting, this player not in it
	In,          // this player (or their party) is in the queue
	Closed,      // a gather is under way
	Clan_Waiting, // a clan party is waiting; the public queue is closed until it fights
}

gather_public_queue_line :: proc(state: ^network.Msg_Gather_State, pui: ^Gather_Party_UI) -> (text: string, kind: Public_Queue_State) {
	count := int(state.queue_count)
	left := max(6 - count, 0)
	switch {
	case pui.clan_queued || state.queue_kind == .Clan && state.queue_count > 0:
		return "PUBLIC GATHER QUEUE · closed while a clan party waits", .Clan_Waiting
	case !pui.actions_open || state.phase != .Idle:
		return "PUBLIC GATHER QUEUE · gather under way", .Closed
	case pui.public_queued:
		return fmt.tprintf("PUBLIC GATHER QUEUE %d/6 · %d left · you're in", count, left), .In
	case count > 0:
		return fmt.tprintf("PUBLIC GATHER QUEUE %d/6 · %d left", count, left), .Waiting
	case:
		return "PUBLIC GATHER QUEUE 0/6 · 6 left", .Empty
	}
}

// The players in the queue, in queue order, separated by " - " for the lobby bar.
gather_queue_names_text :: proc(state: ^network.Msg_Gather_State) -> string {
	builder := strings.builder_make(context.temp_allocator)
	count := 0
	for i in 0 ..< min(int(state.queue_count), network.GATHER_ROSTER_MAX) {
		name := utils.short_string_text(&state.queue_names[i])
		if name == "" do continue
		if count > 0 do strings.write_string(&builder, " - ")
		strings.write_string(&builder, name)
		count += 1
	}
	return strings.to_string(builder)
}

gather_party_ui :: proc(
	state: ^network.Msg_Gather_State,
	party: ^network.Msg_Gather_Party,
	party_known: bool,
	my_slot: u8,
	signed_in: bool,
) -> (ui: Gather_Party_UI) {
	ui.known = party_known
	ui.leader_slot = network.GATHER_PARTY_NONE
	ui.actions_open = state.phase == .Idle

	if party_known {
		ui.in_party = party.kind != .None && party.member_count > 0
		ui.kind = party.kind
		if ui.in_party {
			ui.member_count = int(party.member_count)
			leader := party.leader_slot
			if leader == network.GATHER_PARTY_NONE {
				for i in 0 ..< ui.member_count {
					if party.members[i].leader {
						leader = party.members[i].slot
						break
					}
				}
			}
			if leader == network.GATHER_PARTY_NONE do leader = party.members[0].slot
			ui.leader_slot = leader
			for i in 0 ..< ui.member_count {
				member := &party.members[i]
				if member.slot == leader {
					ui.leader_name = utils.short_string_text(&member.name)
				}
				if member.slot == my_slot && (member.slot == leader || member.leader) do ui.is_leader = true
			}
			if ui.leader_slot == my_slot do ui.is_leader = true
		}
	}

	ui.queued = state.queued || (party_known && party.queued)
	ui.clan_queued = ui.in_party && ui.kind == .Clan && ui.queued
	ui.public_queued = ui.queued && !ui.clan_queued
	public_count := int(state.queue_count)
	public_open := state.queue_kind == .Open && state.queue_count > 0

	// The waiting clan: the party message says whether one is in the clan queue, and
	// who and how many; the state repeats it in queue_clan / queue_count for the queue.
	if party_known {
		ui.clan_waiting = party.clan_waiting || (state.queue_kind == .Clan && state.queue_count > 0)
		ui.waiting_clan = utils.short_string_text(&party.waiting_clan)
		ui.waiting_size = int(party.waiting_size)
	}
	if !party_known && state.queue_kind == .Clan && state.queue_count > 0 {
		ui.clan_waiting = true
	}
	if ui.waiting_clan == "" && state.queue_kind == .Clan do ui.waiting_clan = utils.short_string_text(&state.queue_clan)
	if ui.waiting_size == 0 && state.queue_kind == .Clan do ui.waiting_size = public_count

	// The queue status.
	ui.public_status, _ = gather_public_queue_line(state, &ui)

	if ui.clan_waiting {
		name := ui.waiting_clan
		size := party_size_text(ui.waiting_size) if ui.waiting_size > 0 else ""
		suffix := fmt.tprintf(" · %s", size) if size != "" else ""
		switch {
		case ui.clan_queued:
			if name != "" do ui.clan_note = fmt.tprintf("Waiting in the clan queue · %s%s.", name, suffix)
			else do ui.clan_note = "Waiting in the clan queue for another clan."
		case ui.in_party && ui.kind == .Clan:
			if name != "" do ui.clan_note = fmt.tprintf("CLAN GATHER fights the waiting clan: %s%s.", name, suffix)
			else do ui.clan_note = "A clan party is waiting · enter CLAN GATHER to fight."
		case:
			if name != "" do ui.clan_note = fmt.tprintf("Clan waiting: %s%s.", name, suffix)
			else do ui.clan_note = "A clan party is waiting in the clan queue."
		}
	}

	if !ui.actions_open {
		ui.actions_note = "A gather is under way. The queue opens when it finishes."
		ui.leave_party_enabled = false
	} else {
		// -------------------------------------------------------------------------
		// The first button: JOIN PUBLIC GATHER, or LEAVE QUEUE when this player may
		// unqueue (a solo player, or a party's leader). Members cannot unqueue.
		if ui.queued && (ui.is_leader || !ui.in_party) {
			ui.queue_leave = true
			ui.queue_enabled = true
		} else if !signed_in && !ui.in_party {
			ui.queue_note = "JOIN PUBLIC GATHER: sign in on the Gather page to queue."
		} else if ui.queued {
			ui.queue_note = "JOIN PUBLIC GATHER: only the party leader can unqueue."
		} else if ui.in_party {
			switch ui.kind {
			case .Clan:
				ui.queue_note = "JOIN PUBLIC GATHER: clan parties use CLAN GATHER, not the public queue."
			case .Friends:
				if !ui.is_leader {
					ui.queue_note = "JOIN PUBLIC GATHER: only the party leader can start the public queue."
				} else if ui.clan_waiting {
					ui.queue_note = "JOIN PUBLIC GATHER: a clan party is waiting; the public queue is closed until it fights."
				} else if int(state.queue_count) + ui.member_count > network.GATHER_ROSTER_MAX {
					ui.queue_note = "JOIN PUBLIC GATHER: the public queue doesn't have room for your whole party."
				} else if !state.queue_eligible {
					ui.queue_note = "JOIN PUBLIC GATHER: you can't start the public queue right now."
				} else {
					ui.queue_enabled = true
				}
			case .None:
			}
		} else if ui.clan_waiting {
			ui.queue_note = "JOIN PUBLIC GATHER: a clan party is waiting; the public queue is closed until it fights."
		} else if !state.queue_eligible {
			ui.queue_note = "JOIN PUBLIC GATHER: you can't join the public queue right now."
		} else {
			ui.queue_enabled = true
		}

		// -------------------------------------------------------------------------
		// JOIN FRIEND QUEUE: start a Friends party, or show it while in one.
		if ui.in_party {
			if ui.kind == .Friends {
				ui.friends_note = "JOIN FRIEND QUEUE: you are already in a Friends party."
			} else {
				ui.friends_note = "JOIN FRIEND QUEUE: leave your clan party first."
			}
		} else if ui.queued {
			ui.friends_note = "JOIN FRIEND QUEUE: leave the public queue before starting a Friends party."
		} else if !signed_in {
			ui.friends_note = "JOIN FRIEND QUEUE: sign in on the Gather page to play with friends."
		} else if !state.can_friend_queue {
			ui.friends_note = "JOIN FRIEND QUEUE: add friends on the website to play with friends."
		} else {
			ui.friends_enabled = true
		}

		// -------------------------------------------------------------------------
		// CLAN GATHER: 3 clan members vs another clan's 3.
		if ui.in_party {
			if ui.kind == .Friends {
				ui.clan_action_note = "CLAN GATHER: leave your Friends party first."
			} else if ui.kind == .Clan {
				if ui.queued {
					ui.clan_action_note = "CLAN GATHER: your clan party is waiting in the clan queue."
				} else if !ui.is_leader {
					ui.clan_action_note = "CLAN GATHER: only the party leader can enter the clan queue."
				} else if ui.member_count < network.GATHER_PARTY_MAX {
					ui.clan_action_note = fmt.tprintf("CLAN GATHER: needs 3 clan members (%d/3) to enter.", ui.member_count)
				} else if public_open {
					ui.clan_action_note = "CLAN GATHER: a public gather queue is open; wait for it to form, then enter."
				} else if !signed_in {
					ui.clan_action_note = "CLAN GATHER: sign in on the Gather page to enter the clan queue."
				} else if !state.queue_eligible {
					ui.clan_action_note = "CLAN GATHER: you can't enter the clan queue right now."
				} else {
					ui.clan_enabled = true
				}
			}
		} else if ui.queued {
			ui.clan_action_note = "CLAN GATHER: leave the public queue before starting a clan party."
		} else if !signed_in {
			ui.clan_action_note = "CLAN GATHER: sign in on the Gather page to use CLAN GATHER."
		} else if !state.can_clan_queue {
			ui.clan_action_note = "CLAN GATHER: join a clan on the website to use CLAN GATHER."
		} else {
			ui.clan_enabled = true
		}

		ui.leave_party_enabled = ui.in_party
	}

	if ui.in_party {
		// What the party is doing in the queue.
		switch {
		case ui.clan_queued && ui.is_leader:
			ui.queued_note = "In the clan queue. LEAVE QUEUE cancels the wait; the party stays formed."
		case ui.clan_queued:
			ui.queued_note = "In the clan queue. Only the leader can unqueue."
		case ui.public_queued && ui.is_leader:
			ui.queued_note = "Queued for the public gather · LEAVE QUEUE unqueues; party stays formed."
		case ui.public_queued:
			ui.queued_note = "Queued for the public gather · the leader can unqueue."
		case ui.kind == .Friends && ui.is_leader:
			ui.queued_note = "Not queued yet. JOIN PUBLIC GATHER queues the whole party."
		case ui.kind == .Friends:
			ui.queued_note = "Not queued yet. The leader starts the public queue."
		case ui.is_leader && ui.member_count >= network.GATHER_PARTY_MAX:
			ui.queued_note = "Not in the clan queue yet. CLAN GATHER enters the queue."
		case ui.is_leader:
			ui.queued_note = "Not in the clan queue yet. Invite clan members until the party has 3."
		case:
			ui.queued_note = "Not in the clan queue yet. The leader enters when the party has 3."
		}

		// The leader's candidates: online friends or clan members to invite.
		if ui.actions_open && ui.is_leader && !ui.queued {
			ui.candidates_title = fmt.tprintf("INVITE FRIENDS · %d/3", ui.member_count) if ui.kind == .Friends else fmt.tprintf("INVITE CLAN MEMBERS · %d/3", ui.member_count)
			if ui.member_count >= network.GATHER_PARTY_MAX {
				ui.candidate_note = "Your party is full (3/3)."
			} else if party_known && party.candidate_count > 0 {
				ui.show_candidates = true
			} else if ui.kind == .Friends {
				ui.candidate_note = "No eligible friends online to invite right now."
			} else {
				ui.candidate_note = "No eligible clan members online to invite right now."
			}
		}

		if ui.is_leader {
			ui.leave_party_note = "Leaving disbands the party and unqueues everyone."
		} else {
			ui.leave_party_note = "Leaving removes you from the party and its queue."
		}
	}

	// An invitation for this player. Accepting needs no queue and no party; declining is
	// always allowed so a stale invitation can be put away.
	if party_known && party.invite_count > 0 {
		ui.has_invite = true
		ui.invite = party.invites[0]
		leader := utils.short_string_text(&ui.invite.leader_name)
		if leader == "" do leader = "A player"
		switch ui.invite.kind {
		case .Friends:
			ui.invite_title = fmt.tprintf("%s invites you to a Friends party.", leader)
		case .Clan:
			clan := utils.short_string_text(&ui.invite.clan)
			if clan != "" {
				ui.invite_title = fmt.tprintf("%s invites you to a Clan party · %s.", leader, clan)
			} else {
				ui.invite_title = fmt.tprintf("%s invites you to a Clan party.", leader)
			}
		case .None:
			ui.invite_title = fmt.tprintf("%s invites you to a party.", leader)
		}
		ui.accept_enabled = true
		switch {
		case !ui.actions_open:
			ui.accept_enabled = false
			ui.accept_note = "Invitations wait until the gather ends."
		case ui.queued:
			ui.accept_enabled = false
			ui.accept_note = "Leave the queue before accepting an invite."
		case ui.in_party:
			ui.accept_enabled = false
			ui.accept_note = "Leave your party before accepting an invite."
		case ui.invite.kind == .Clan && !state.can_clan_queue:
			ui.accept_enabled = false
			ui.accept_note = "Join a clan before accepting a Clan party invite."
		}
	}
	return
}

// The auto-queue JOIN PUBLIC GATHER asked for: join the public gather queue as soon as the line
// is live and the gather state is known, waiting out a connection or a gather that is
// under way, and stopping once queued, signed out or disconnected. True while it is
// still pending; the caller clears its pending flag on false.
gather_auto_queue_step :: proc(n: ^Line) -> (pending: bool) {
	if n == nil || n.hello.token.length == 0 do return false
	if !line_live(n) do return n.state == .Connecting || n.state == .Joining
	if !n.gather_known do return true
	state := &n.gather
	if state.my_team != .None do return false // reconnected into the running gather
	pui := gather_party_ui(state, &n.gather_party, n.gather_party_known, u8(n.slot), true)
	if pui.queued do return false
	if state.phase != .Idle do return true // the queue opens when the gather finishes
	if !pui.queue_enabled do return true // e.g. a clan party is waiting; try again when it opens
	if line_gather_action(n, .Join_Queue) do return false
	return true
}
