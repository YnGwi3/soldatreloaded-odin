package server

import "core:fmt"

import "../../core/game"
import net "../../core/network"
import "../../core/utils"

// Waiting-room parties and the two queues.
//
// The Gather page has three ways in:
//   - FIND PUBLIC GATHER: a solo queues with .Join_Queue, or the leader of a friend party
//     queues the whole party with .Join_Queue. Six queued players open the accept window,
//     then split by MMR with every friend party kept whole on one team. At most two friend
//     parties may be in the public queue at once.
//   - PLAY WITH FRIENDS: a leader starts a friend party (.Start_Friend_Party; .Join_Friend_Queue
//     is an alias), invites online friends (.Party_Invite), who accept or decline
//     (.Party_Accept with target = the leader's slot, .Party_Decline). Up to three in a
//     party (leader + two); a party is not queued until the leader sends .Join_Queue.
//   - CLAN GATHER: .Join_Clan_Queue with no party starts a clan party (requires a clan);
//     the leader invites online clan members. Once the party has all three, the leader's
//     .Join_Clan_Queue enters the clan queue: it waits for another clan's full party. A
//     second full clan party from a different clan opens the accept window with the waiting
//     party as Alpha and the newcomer as Bravo (no MMR balancing); the gather starts once
//     all six accept.
//
// Only one waiting queue exists at a time: a public queue with players and a waiting clan
// party cannot coexist. Parties can still be formed alongside either. One party per player;
// a queued party's members can't leave the queue individually, the leader's .Leave_Queue
// unqueues the whole party (keeping it formed), and .Party_Leave removes the leaver (and
// their queue entry, or cancels a clan wait). The leader leaving disbands the party and
// unqueues everyone. All parties are dissolved when a gather starts and when the server
// returns to idle.
//
// The detailed party state travels in Msg_Gather_Party (on hello and on every gather
// broadcast); the existing Msg_Gather_State queue fields describe the waiting queue.

GATHER_FRIEND_PARTIES_PUBLIC_MAX :: 2

// One waiting-room party, kept at its leader's slot in Gather.parties.
Gather_Party_State :: struct {
	active:       bool,
	kind:         net.Gather_Party_Kind, // Friends or Clan
	leader:       game.Soldier_Id,
	members:      [net.GATHER_PARTY_MAX]game.Soldier_Id, // members[0] is the leader
	member_count: int,
	clan_id:      i64, // for Clan only
	clan:         net.Clan_Name, // for Clan only; empty for Friends
	queued:       bool, // in the public queue or waiting in the clan queue
}

// A pending invitation received by one target slot; one per target.
Gather_Party_Invite_State :: struct {
	active: bool,
	leader: game.Soldier_Id,
	kind:   net.Gather_Party_Kind,
	clan:   net.Clan_Name,
}

// No parties, no memberships, no invites (at startup, when a gather starts, and when the
// server returns to idle).
gather_parties_reset :: proc(g: ^Gather) {
	g.parties = {}
	g.party_of = {}
	g.invites = {}
}

// The queue is back to an empty open one.
gather_queue_reset_mode :: proc(g: ^Gather) {
	g.queue_kind = .Open
	g.queue_clan = {}
	g.queue_clan_id = 0
}

// A clan queue that just lost one of its two parties (a decline, a timeout, or a player
// leaving during the accept window) has the other full clan party left. That party is the
// waiting clan now: point the queue's clan metadata at it so the waiting UI and the next
// challenger see the right clan.
@(private = "file")
gather_clan_queue_normalize :: proc(g: ^Gather) {
	if g.queue_kind != .Clan || g.queue_count != net.GATHER_PARTY_MAX do return
	party, ok := gather_party_of(g, g.queue[0])
	if !ok || party.kind != .Clan || party.member_count != net.GATHER_PARTY_MAX || !party.queued do return
	for i in 0 ..< net.GATHER_PARTY_MAX {
		if g.queue[i] != party.members[i] do return
	}
	g.queue_clan_id = party.clan_id
	utils.short_string_set(&g.queue_clan, utils.short_string_text(&party.clan))
	g.dirty = true
}

// Remove one slot from whichever queue holds it (a solo player from the public queue, or a
// member from the public/clan queue) and mark it not queued. Emptying the queue resets its
// mode. Party bookkeeping is the caller's.
gather_queue_remove :: proc(sv: ^Server, slot: game.Soldier_Id) {
	g := &sv.gather
	for i in 0 ..< g.queue_count {
		if g.queue[i] != slot do continue
		for j in i ..< g.queue_count - 1 do g.queue[j] = g.queue[j + 1]
		g.queue_count -= 1
		break
	}
	if int(slot) < MAX_PLAYERS do sv.players[slot].gather_queued = false
	if g.queue_count == 0 do gather_queue_reset_mode(g)
	gather_clan_queue_normalize(g)
	if g.phase == .Accept && g.queue_count < GATHER_QUEUE_SIZE {
		g.phase = .Idle
		g.accept_deadline = 0
		g.accept_done = {}
	}
	g.dirty = true
}

// The active party a slot belongs to, or nothing when the slot is not in one.
gather_party_of :: proc(g: ^Gather, slot: game.Soldier_Id) -> (party: ^Gather_Party_State, ok: bool) {
	if int(slot) >= MAX_PLAYERS do return
	leader, has := g.party_of[slot].?
	if !has do return
	if int(leader) >= MAX_PLAYERS do return
	party = &g.parties[leader]
	if !party.active || party.leader != leader do return
	return party, true
}

// Drop the one pending invite a target has, if any.
@(private = "file")
gather_party_clear_invite_to :: proc(g: ^Gather, target: game.Soldier_Id) {
	if int(target) >= MAX_PLAYERS do return
	if g.invites[target].active {
		g.invites[target] = {}
		g.dirty = true
	}
}

// Drop every pending invite a party (by its leader) has sent.
@(private = "file")
gather_party_clear_invites_from :: proc(g: ^Gather, leader: game.Soldier_Id) {
	for i in 0 ..< MAX_PLAYERS {
		if !g.invites[i].active do continue
		if g.invites[i].leader != leader do continue
		g.invites[i] = {}
		g.dirty = true
	}
}

// How many friend parties are queued in the public queue right now.
@(private = "file")
gather_public_queued_friend_parties :: proc(g: ^Gather) -> int {
	n := 0
	for &party in g.parties {
		if party.active && party.kind == .Friends && party.queued do n += 1
	}
	return n
}

// The online players the leader of `slot`'s party may invite now: eligible friends (friend
// party) or eligible clan members (clan party), not already in a party, queued, in a match
// or holding an invite, max 8.
@(private = "file")
gather_party_candidates :: proc(sv: ^Server, slot: game.Soldier_Id) -> (candidates: [net.GATHER_PARTY_CANDIDATES_MAX]net.Gather_Party_Candidate, count: int) {
	g := &sv.gather
	player := &sv.players[slot]
	party, in_party := gather_party_of(g, slot)
	if !in_party || party.leader != slot || party.queued do return
	if g.active || g.phase != .Idle || player.gather_in_match do return
	if party.member_count >= net.GATHER_PARTY_MAX do return
	for i in 0 ..< MAX_PLAYERS {
		if count >= net.GATHER_PARTY_CANDIDATES_MAX do break
		if game.Soldier_Id(i) == slot do continue
		other_slot := game.Soldier_Id(i)
		other := &sv.players[other_slot]
		if !other.joined || other.account_id == 0 do continue
		if other.gather_in_match || other.gather_queued do continue
		if _, other_in_party := gather_party_of(g, other_slot); other_in_party do continue
		if g.invites[other_slot].active do continue
		eligible := false
		switch party.kind {
		case .Friends:
			eligible = social_accounts_friends(&g.db, player.account_id, other.account_id)
		case .Clan:
			other_clan, has_clan := social_account_clan_id(&g.db, other.account_id)
			eligible = has_clan && other_clan == party.clan_id
		case .None:
		}
		if !eligible do continue
		candidates[count] = {slot = u8(other_slot), name = other.name}
		count += 1
	}
	return
}

// The party state for one player, for Msg_Gather_Party.
gather_party_state_of :: proc(sv: ^Server, slot: game.Soldier_Id) -> net.Msg_Gather_Party {
	g := &sv.gather
	player := &sv.players[slot]
	m: net.Msg_Gather_Party
	m.kind = .None
	m.leader_slot = net.GATHER_PARTY_NONE
	if party, in_party := gather_party_of(g, slot); in_party {
		m.kind = party.kind
		m.leader_slot = u8(party.leader)
		m.member_count = u8(clamp(party.member_count, 0, net.GATHER_PARTY_MAX))
		for i in 0 ..< party.member_count {
			member_slot := party.members[i]
			e := &m.members[i]
			e.slot = u8(member_slot)
			if int(member_slot) < MAX_PLAYERS do e.name = sv.players[member_slot].name
			e.leader = i == 0
		}
		m.queued = party.queued
	} else {
		// A solo queued player has no party, but is still queued.
		m.queued = player.gather_queued
	}
	candidates, candidate_count := gather_party_candidates(sv, slot)
	m.candidate_count = u8(clamp(candidate_count, 0, net.GATHER_PARTY_CANDIDATES_MAX))
	for i in 0 ..< candidate_count do m.candidates[i] = candidates[i]
	if invite := g.invites[slot]; invite.active {
		m.invite_count = 1
		inv := &m.invites[0]
		inv.leader_slot = u8(invite.leader)
		if int(invite.leader) < MAX_PLAYERS && sv.players[invite.leader].joined {
			inv.leader_name = sv.players[invite.leader].name
		}
		inv.kind = invite.kind
		inv.clan = invite.clan
	}
	if g.queue_kind == .Clan && g.queue_count == net.GATHER_PARTY_MAX {
		m.clan_waiting = true
		m.waiting_clan = g.queue_clan
		m.waiting_size = net.GATHER_PARTY_MAX
	}
	return m
}

// Tell one peer its party state (on joining the gather server).
gather_tell_party :: proc(sv: ^Server, peer: net.Peer, slot: game.Soldier_Id) {
	m := gather_party_state_of(sv, slot)
	server_send_message(sv, peer, .Gather_Party, net.msg_gather_party, &m)
}

// Tell every joined player its party state (with the state broadcast and any change).
gather_broadcast_party :: proc(sv: ^Server) {
	for &player, i in sv.players {
		if !player.joined do continue
		m := gather_party_state_of(sv, game.Soldier_Id(i))
		server_send_message(sv, player.peer, .Gather_Party, net.msg_gather_party, &m)
	}
}

// Whether this player may enter the waiting queue now: already queued/waiting counts; a
// gather under way closes the queue; otherwise public entry (solo, or a friend-party leader
// with room and under the two-party limit, while no clan party waits) or clan entry (a full
// clan-party leader, while no public queue has players, and against a different clan).
gather_queue_eligible :: proc(sv: ^Server, slot: game.Soldier_Id) -> bool {
	g := &sv.gather
	player := &sv.players[slot]
	if g.active || g.phase != .Idle || player.gather_in_match do return false
	if player.gather_queued do return true
	party, in_party := gather_party_of(g, slot)
	clan_waiting := g.queue_kind == .Clan && g.queue_count > 0
	public_waiting := g.queue_kind == .Open && g.queue_count > 0
	public_ok := false
	if !clan_waiting {
		if in_party {
			if party.kind == .Friends && party.leader == slot && !party.queued {
				if g.queue_count + party.member_count <= GATHER_QUEUE_SIZE &&
				   gather_public_queued_friend_parties(g) < GATHER_FRIEND_PARTIES_PUBLIC_MAX {
					public_ok = true
				}
			}
		} else if g.queue_count < GATHER_QUEUE_SIZE {
			public_ok = true
		}
	}
	clan_ok := false
	if in_party && party.kind == .Clan && party.leader == slot && !party.queued &&
	   party.member_count == net.GATHER_PARTY_MAX && !public_waiting {
		if clan_waiting {
			clan_ok = g.queue_clan_id != party.clan_id
		} else {
			clan_ok = true
		}
	}
	return public_ok || clan_ok
}

// A player's party actions are only for the idle waiting room, never a running gather.
@(private = "file")
gather_party_idle_refusal :: proc(sv: ^Server, slot: game.Soldier_Id, text: string) -> bool {
	g := &sv.gather
	if g.active || g.phase != .Idle {
		tell(sv, slot, "A gather is already in progress. The queue opens when it finishes.")
		return true
	}
	if sv.players[slot].gather_in_match {
		tell(sv, slot, text)
		return true
	}
	return false
}

// .Start_Friend_Party (and .Join_Friend_Queue): a player with no party starts a friend
// party of one, to invite up to two online friends. It is not queued yet.
gather_party_start_friends :: proc(sv: ^Server, slot: game.Soldier_Id) {
	g := &sv.gather
	player := &sv.players[slot]
	if !player.joined || player.account_id == 0 do return
	if gather_party_idle_refusal(sv, slot, "You're in a gather right now.") do return
	if player.gather_queued {
		tell(sv, slot, "Leave the queue before starting a party.")
		return
	}
	if _, in_party := gather_party_of(g, slot); in_party {
		tell(sv, slot, "You're already in a party.")
		return
	}
	gather_party_clear_invite_to(g, slot)
	gather_party_clear_invites_from(g, slot)
	party := &g.parties[slot]
	party^ = {active = true, kind = .Friends, leader = slot, member_count = 1}
	party.members[0] = slot
	g.party_of[slot] = slot
	g.dirty = true
	tell(sv, slot, "Friend party started. Invite up to two friends.")
}

// .Join_Queue: join the public queue, as a solo or (leader only) with the whole friend
// party. Refused while a clan party waits; a queued party's leader cannot re-queue it.
gather_public_queue_join :: proc(sv: ^Server, slot: game.Soldier_Id) {
	g := &sv.gather
	player := &sv.players[slot]
	if !player.joined || player.account_id == 0 do return
	if gather_accept_cooldown_refuse(sv, slot) do return
	if g.active || g.phase != .Idle {
		tell(sv, slot, "A gather is already in progress. The queue opens when it finishes.")
		return
	}
	if player.gather_in_match {
		tell(sv, slot, "You're in a gather right now.")
		return
	}
	if player.gather_queued do return
	if g.queue_kind == .Clan && g.queue_count > 0 {
		tell(sv, slot, "A clan party is waiting for an opponent. The public queue opens when it fights or is cancelled.")
		return
	}
	if party, in_party := gather_party_of(g, slot); in_party {
		if party.kind != .Friends {
			tell(sv, slot, "A clan party enters the clan queue with the clan gather action.")
			return
		}
		if party.leader != slot {
			tell(sv, slot, "Only the party leader can queue the party.")
			return
		}
		if party.queued do return
		if g.queue_count + party.member_count > GATHER_QUEUE_SIZE {
			left := GATHER_QUEUE_SIZE - g.queue_count
			tell(sv, slot, fmt.tprintf("The public queue has room for %d more player%s; your party has %d.", left, "" if left == 1 else "s", party.member_count))
			return
		}
		if gather_public_queued_friend_parties(g) >= GATHER_FRIEND_PARTIES_PUBLIC_MAX {
			tell(sv, slot, "At most two friend parties can be in the public queue at once.")
			return
		}
		for i in 0 ..< party.member_count {
			m := &sv.players[party.members[i]]
			if !m.joined || m.account_id == 0 || m.gather_queued || m.gather_in_match {
				tell(sv, slot, "A party member can't join the queue right now.")
				return
			}
			if seconds := gather_accept_cooldown_left(sv, party.members[i]); seconds > 0 {
				member_name := utils.short_string_text(&m.name)
				tell(sv, slot, fmt.tprintf("%s didn't accept the last gather in time; the party can queue again in %d seconds.", member_name, seconds))
				return
			}
		}
		gather_party_clear_invites_from(g, slot) // invites are cleared when the party queues
		if g.queue_count == 0 do gather_queue_reset_mode(g)
		for i in 0 ..< party.member_count {
			m := party.members[i]
			g.queue[g.queue_count] = m
			g.queue_count += 1
			sv.players[m].gather_queued = true
		}
		party.queued = true
		g.dirty = true
		if g.queue_count == GATHER_QUEUE_SIZE do gather_start_match(sv)
		return
	}
	// A solo player.
	if g.queue_count >= GATHER_QUEUE_SIZE do return
	if g.queue_count == 0 do gather_queue_reset_mode(g)
	gather_party_clear_invite_to(g, slot) // entering the queue drops a pending invite
	g.queue[g.queue_count] = slot
	g.queue_count += 1
	player.gather_queued = true
	g.dirty = true
	if g.queue_count == GATHER_QUEUE_SIZE do gather_start_match(sv)
}

// .Join_Clan_Queue: with no party, starts a clan party (requires a clan); as the leader of
// a full clan party, enters the clan queue or challenges the waiting clan party to a 3v3.
gather_clan_queue_action :: proc(sv: ^Server, slot: game.Soldier_Id) {
	g := &sv.gather
	player := &sv.players[slot]
	if !player.joined || player.account_id == 0 do return
	if gather_accept_cooldown_refuse(sv, slot) do return
	if gather_party_idle_refusal(sv, slot, "You're in a gather right now.") do return
	clan, has_clan := social_account_clan(&g.db, player.account_id)
	party, in_party := gather_party_of(g, slot)
	if !in_party {
		if player.gather_queued {
			tell(sv, slot, "Leave the queue before starting a clan party.")
			return
		}
		if !has_clan {
			tell(sv, slot, "You need to be in a clan to start a clan party.")
			return
		}
		gather_party_clear_invite_to(g, slot)
		gather_party_clear_invites_from(g, slot)
		p := &g.parties[slot]
		p^ = {active = true, kind = .Clan, leader = slot, member_count = 1, clan_id = clan.id}
		p.members[0] = slot
		utils.short_string_set(&p.clan, clan.name)
		g.party_of[slot] = slot
		g.dirty = true
		tell(sv, slot, "Clan party started. Invite two clan members, then enter the clan queue.")
		return
	}
	if party.kind != .Clan {
		tell(sv, slot, "Your party is a friend party; queue it with the public gather.")
		return
	}
	if party.leader != slot {
		tell(sv, slot, "Only the party leader can enter the clan queue.")
		return
	}
	if party.queued {
		tell(sv, slot, "Your clan party is already waiting for an opponent.")
		return
	}
	if party.member_count != net.GATHER_PARTY_MAX {
		tell(sv, slot, fmt.tprintf("Your clan party needs %d members before entering the clan queue.", net.GATHER_PARTY_MAX))
		return
	}
	for i in 0 ..< party.member_count {
		m := party.members[i]
		mp := &sv.players[m]
		if !mp.joined || mp.account_id == 0 || mp.gather_in_match || mp.gather_queued {
			tell(sv, slot, "A party member can't enter the clan queue right now.")
			return
		}
		if seconds := gather_accept_cooldown_left(sv, m); seconds > 0 {
			member_name := utils.short_string_text(&mp.name)
			tell(sv, slot, fmt.tprintf("%s didn't accept the last gather in time; the party can enter the queue again in %d seconds.", member_name, seconds))
			return
		}
		m_clan, m_has := social_account_clan_id(&g.db, mp.account_id)
		if !m_has || m_clan != party.clan_id {
			tell(sv, slot, "All party members must be in the same clan.")
			return
		}
	}
	if g.queue_kind == .Open && g.queue_count > 0 {
		tell(sv, slot, "The public queue has players waiting; a clan party can enter once it is empty.")
		return
	}
	if g.queue_kind == .Clan && g.queue_count > 0 {
		// A clan party is already waiting. The same clan is refused; a different clan
		// challenges it: the waiting party is Alpha and this party Bravo, and all six
		// must accept before the gather starts.
		if g.queue_clan_id == party.clan_id {
			waiting_name := utils.short_string_text(&g.queue_clan)
			if waiting_name == "" do waiting_name = "your clan"
			tell(sv, slot, fmt.tprintf("A clan party from %s is already waiting. Challenge another clan.", waiting_name))
			return
		}
		waiting_leader := g.queue[0]
		waiting_party, has_waiting := gather_party_of(g, waiting_leader)
		waiting_ok := has_waiting && waiting_party.kind == .Clan && waiting_party.member_count == net.GATHER_PARTY_MAX
		if waiting_ok {
			for i in 0 ..< waiting_party.member_count {
				if !player_present(&sv.players[waiting_party.members[i]]) {
					waiting_ok = false
					break
				}
			}
		}
		if !waiting_ok {
			// A stale wait (normally prevented by disconnect handling): drop it and wait.
			gather_clan_wait_cancel(sv)
		} else {
			if g.lobby && !gather_lobby_assign_available(sv) {
				tell(sv, slot, "No gather server is free right now; try again in a moment.")
				return
			}
			// Both full parties are in the queue together: the waiting party first (Alpha),
			// the challenger second (Bravo). The teams are fixed but no match starts until
			// all six accept; a decline or timeout leaves the other party waiting.
			gather_party_clear_invites_from(g, slot)
			for i in 0 ..< net.GATHER_PARTY_MAX {
				g.queue[i] = waiting_party.members[i]
				g.queue[net.GATHER_PARTY_MAX + i] = party.members[i]
				sv.players[waiting_party.members[i]].gather_queued = true
				sv.players[party.members[i]].gather_queued = true
			}
			party.queued = true
			waiting_party.queued = true
			g.queue_count = GATHER_QUEUE_SIZE
			g.queue_kind = .Clan
			g.queue_clan_id = waiting_party.clan_id
			utils.short_string_set(&g.queue_clan, utils.short_string_text(&waiting_party.clan))
			g.dirty = true
			gather_accept_start(sv)
			return
		}
	}
	// This full clan party waits for another clan's party.
	gather_party_clear_invites_from(g, slot)
	g.queue_count = net.GATHER_PARTY_MAX
	for i in 0 ..< net.GATHER_PARTY_MAX {
		m := party.members[i]
		g.queue[i] = m
		sv.players[m].gather_queued = true
	}
	g.queue_kind = .Clan
	g.queue_clan_id = party.clan_id
	utils.short_string_set(&g.queue_clan, utils.short_string_text(&party.clan))
	party.queued = true
	g.dirty = true
	tell(sv, slot, "Your clan party is waiting for another clan.")
}

// Drop a waiting clan queue without touching the party (used when its state is stale).
@(private = "file")
gather_clan_wait_cancel :: proc(sv: ^Server) {
	g := &sv.gather
	for &party in g.parties {
		if party.active && party.kind == .Clan && party.queued do party.queued = false
	}
	for i in 0 ..< g.queue_count {
		slot := g.queue[i]
		if int(slot) < MAX_PLAYERS do sv.players[slot].gather_queued = false
	}
	g.queue_count = 0
	gather_queue_reset_mode(g)
	g.dirty = true
}

// Unqueue a party from the public queue or the clan queue, keeping the party formed.
gather_party_unqueue :: proc(sv: ^Server, party: ^Gather_Party_State) {
	if !party.active do return
	for i in 0 ..< party.member_count {
		gather_queue_remove(sv, party.members[i])
	}
	party.queued = false
	sv.gather.dirty = true
}

// Remove a non-leader member from their party. In the public queue only their entry goes
// (the rest stays queued); in the clan queue the wait is cancelled and the party stays
// formed with the remaining members.
gather_party_remove_member :: proc(sv: ^Server, slot: game.Soldier_Id, notice: string) {
	g := &sv.gather
	party, in_party := gather_party_of(g, slot)
	if !in_party do return
	leader_slot := party.leader
	index := -1
	for i in 0 ..< party.member_count {
		if party.members[i] == slot {
			index = i
			break
		}
	}
	if index < 0 do return
	was_clan_wait := party.queued && g.queue_kind == .Clan && party.kind == .Clan
	if was_clan_wait {
		gather_party_unqueue(sv, party)
	} else if party.queued {
		gather_queue_remove(sv, slot)
	}
	for i in index ..< party.member_count - 1 do party.members[i] = party.members[i + 1]
	party.member_count -= 1
	party.members[party.member_count] = 0
	g.party_of[slot] = nil
	gather_party_clear_invite_to(g, slot)
	g.dirty = true
	if notice != "" && int(leader_slot) < MAX_PLAYERS && sv.players[leader_slot].joined && leader_slot != slot {
		tell(sv, leader_slot, notice)
	}
}

// Dissolve the party led by `leader`: unqueue everyone, clear its invites, clear every
// member's party membership. `reason` (when not "") is told to the remaining members.
gather_party_dissolve :: proc(sv: ^Server, leader: game.Soldier_Id, reason: string) {
	g := &sv.gather
	if int(leader) >= MAX_PLAYERS do return
	party := &g.parties[leader]
	if !party.active do return
	members := party.members
	count := party.member_count
	if party.queued do gather_party_unqueue(sv, party)
	gather_party_clear_invites_from(g, leader)
	for i in 0 ..< count {
		s := members[i]
		if int(s) >= MAX_PLAYERS do continue
		g.party_of[s] = nil
		gather_party_clear_invite_to(g, s)
		if s != leader && sv.players[s].joined && reason != "" {
			tell(sv, s, fmt.tprintf("Your party was disbanded: %s.", reason))
		}
	}
	g.parties[leader] = {}
	g.dirty = true
}

// A player leaving the server: clear any invite to them, then disband their party (leader)
// or remove them from it (member), unqueuing or cancelling a clan wait as needed. True when
// the player was in a party (their queue entry handled here); false for a solo player.
gather_party_player_left :: proc(sv: ^Server, slot: game.Soldier_Id) -> bool {
	g := &sv.gather
	if int(slot) >= MAX_PLAYERS do return false
	gather_party_clear_invite_to(g, slot)
	party, in_party := gather_party_of(g, slot)
	if !in_party do return false
	if party.leader == slot {
		gather_party_dissolve(sv, slot, "the leader left the server")
	} else {
		name := utils.short_string_text(&sv.players[slot].name)
		gather_party_remove_member(sv, slot, fmt.tprintf("%s left the server.", name))
	}
	g.dirty = true
	return true
}

// .Leave_Queue: a solo player leaves the public queue; a queued party's leader unqueues the
// whole party (keeping it formed); a non-leader member can't leave the queue alone.
gather_queue_leave :: proc(sv: ^Server, slot: game.Soldier_Id) {
	g := &sv.gather
	player := &sv.players[slot]
	if !player.joined || player.account_id == 0 do return
	if party, in_party := gather_party_of(g, slot); in_party {
		if !party.queued {
			return
		}
		if party.leader != slot {
			tell(sv, slot, "Only the party leader can leave the queue. Leave the party to leave the queue.")
			return
		}
		was_clan := g.queue_kind == .Clan && party.kind == .Clan
		gather_party_unqueue(sv, party)
		if was_clan {
			tell(sv, slot, "Your clan party left the clan queue; the party is still formed.")
		} else {
			tell(sv, slot, "Your party left the public queue; the party is still formed.")
		}
		g.dirty = true
		return
	}
	if !player.gather_queued do return
	gather_queue_remove(sv, slot)
	g.dirty = true
}

// .Party_Invite: a party leader invites an eligible online friend (friend party) or clan
// member (clan party), by target slot. One pending invite per target.
gather_party_invite :: proc(sv: ^Server, slot: game.Soldier_Id, target_u8: u8) {
	g := &sv.gather
	player := &sv.players[slot]
	if !player.joined || player.account_id == 0 do return
	if gather_party_idle_refusal(sv, slot, "You're in a gather right now.") do return
	party, in_party := gather_party_of(g, slot)
	if !in_party {
		tell(sv, slot, "You're not in a party.")
		return
	}
	if party.leader != slot {
		tell(sv, slot, "Only the party leader can invite players.")
		return
	}
	if party.queued {
		tell(sv, slot, "The party can't invite while it's in the queue.")
		return
	}
	if party.member_count >= net.GATHER_PARTY_MAX {
		tell(sv, slot, "Your party is full.")
		return
	}
	if int(target_u8) >= MAX_PLAYERS {
		tell(sv, slot, "That player isn't online.")
		return
	}
	target_slot := game.Soldier_Id(target_u8)
	if target_slot == slot {
		tell(sv, slot, "You can't invite yourself.")
		return
	}
	target := &sv.players[target_slot]
	target_name := utils.short_string_text(&target.name)
	if !target.joined || target.account_id == 0 {
		tell(sv, slot, "That player isn't online.")
		return
	}
	if target.gather_in_match || target.gather_queued {
		tell(sv, slot, fmt.tprintf("%s is busy right now.", target_name))
		return
	}
	if _, target_in_party := gather_party_of(g, target_slot); target_in_party {
		tell(sv, slot, fmt.tprintf("%s is already in a party.", target_name))
		return
	}
	if g.invites[target_slot].active {
		tell(sv, slot, fmt.tprintf("%s already has a pending party invite.", target_name))
		return
	}
	switch party.kind {
	case .Friends:
		if !social_accounts_friends(&g.db, player.account_id, target.account_id) {
			tell(sv, slot, fmt.tprintf("%s isn't on your friends list.", target_name))
			return
		}
	case .Clan:
		target_clan, target_has_clan := social_account_clan_id(&g.db, target.account_id)
		if !target_has_clan || target_clan != party.clan_id {
			tell(sv, slot, fmt.tprintf("%s isn't in your clan.", target_name))
			return
		}
	case .None:
		return
	}
	g.invites[target_slot] = {active = true, leader = slot, kind = party.kind, clan = party.clan}
	g.dirty = true
	tell(sv, slot, fmt.tprintf("Invited %s to your party.", target_name))
	kind_label := "clan" if party.kind == .Clan else "friend"
	tell(sv, target_slot, fmt.tprintf("%s invited you to their %s party.", utils.short_string_text(&player.name), kind_label))
}

// .Party_Accept: the invitee accepts the pending invite by naming the leader's slot
// (target). Validates the invite, party and capacity, then joins the party; a full party
// clears its other pending invites.
gather_party_accept :: proc(sv: ^Server, slot: game.Soldier_Id, target_u8: u8) {
	g := &sv.gather
	player := &sv.players[slot]
	if !player.joined || player.account_id == 0 do return
	if gather_party_idle_refusal(sv, slot, "You're in a gather right now.") do return
	invite := g.invites[slot]
	if !invite.active {
		tell(sv, slot, "You have no pending party invite.")
		return
	}
	if int(target_u8) != int(invite.leader) {
		tell(sv, slot, "That party invite is no longer valid.")
		return
	}
	leader := invite.leader
	party, has_party := gather_party_of(g, leader)
	if !has_party || party.leader != leader || party.kind != invite.kind {
		gather_party_clear_invite_to(g, slot)
		tell(sv, slot, "That party is no longer available.")
		return
	}
	if party.queued || sv.players[leader].gather_in_match {
		gather_party_clear_invite_to(g, slot)
		tell(sv, slot, "That party is no longer taking members.")
		return
	}
	if player.gather_queued || player.gather_in_match {
		gather_party_clear_invite_to(g, slot)
		tell(sv, slot, "Leave the queue before joining a party.")
		return
	}
	if _, in_party := gather_party_of(g, slot); in_party {
		gather_party_clear_invite_to(g, slot)
		tell(sv, slot, "You're already in a party.")
		return
	}
	if party.member_count >= net.GATHER_PARTY_MAX {
		gather_party_clear_invite_to(g, slot)
		tell(sv, slot, "That party is full.")
		return
	}
	// The friendship or clan membership may have changed since the invite was sent.
	switch party.kind {
	case .Friends:
		if !social_accounts_friends(&g.db, sv.players[leader].account_id, player.account_id) {
			gather_party_clear_invite_to(g, slot)
			tell(sv, slot, "That party invite is no longer valid.")
			return
		}
	case .Clan:
		player_clan, player_has_clan := social_account_clan_id(&g.db, player.account_id)
		if !player_has_clan || player_clan != party.clan_id {
			gather_party_clear_invite_to(g, slot)
			tell(sv, slot, "That party invite is no longer valid.")
			return
		}
	case .None:
		gather_party_clear_invite_to(g, slot)
		return
	}
	party.members[party.member_count] = slot
	party.member_count += 1
	g.party_of[slot] = leader
	gather_party_clear_invite_to(g, slot)
	if party.member_count >= net.GATHER_PARTY_MAX {
		gather_party_clear_invites_from(g, leader)
	}
	g.dirty = true
	tell(sv, slot, fmt.tprintf("You joined %s's party.", utils.short_string_text(&sv.players[leader].name)))
	if int(leader) < MAX_PLAYERS && sv.players[leader].joined {
		tell(sv, leader, fmt.tprintf("%s joined your party.", utils.short_string_text(&player.name)))
	}
}

// .Party_Decline: clears the invitee's pending invite.
gather_party_decline :: proc(sv: ^Server, slot: game.Soldier_Id, target_u8: u8) {
	g := &sv.gather
	player := &sv.players[slot]
	if !player.joined || player.account_id == 0 do return
	_ = target_u8 // one pending invite per target: declining clears it
	if !g.invites[slot].active {
		tell(sv, slot, "You have no pending party invite.")
		return
	}
	gather_party_clear_invite_to(g, slot)
	g.dirty = true
	tell(sv, slot, "Party invite declined.")
}

// .Party_Leave: a member leaves their party (and their public queue entry, or cancels a
// waiting clan party's wait); the leader leaving disbands the party and unqueues everyone.
gather_party_leave :: proc(sv: ^Server, slot: game.Soldier_Id) {
	g := &sv.gather
	player := &sv.players[slot]
	if !player.joined || player.account_id == 0 do return
	party, in_party := gather_party_of(g, slot)
	if !in_party {
		tell(sv, slot, "You're not in a party.")
		return
	}
	if party.leader == slot {
		gather_party_dissolve(sv, slot, "the leader left the party")
		return
	}
	name := utils.short_string_text(&player.name)
	gather_party_remove_member(sv, slot, fmt.tprintf("%s left the party.", name))
	tell(sv, slot, "You left the party.")
}

// Kept for older callers/tests: join the queue by action (public, clan or friend-party start;
// no target for invites, which go through gather_action / the party functions directly).
gather_queue_join :: proc(sv: ^Server, slot: game.Soldier_Id, action := net.Gather_Action.Join_Queue) {
	switch action {
	case .Join_Queue:
		gather_public_queue_join(sv, slot)
	case .Join_Clan_Queue:
		gather_clan_queue_action(sv, slot)
	case .Join_Friend_Queue, .Start_Friend_Party:
		gather_party_start_friends(sv, slot)
	case .Leave_Queue, .Vote, .Join_Deathmatch, .Leave_Deathmatch, .Honour, .Dishonour, .Honour_Ready,
	     .Party_Invite, .Party_Accept, .Party_Decline, .Party_Leave, .Accept_Gather, .Decline_Gather:
	}
}
