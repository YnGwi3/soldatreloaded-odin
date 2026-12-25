package network

import "base:runtime"
import "core:strings"

import "../game"
import res "../resources"
import "../utils"

// Mach: the wire of v0.14.0, kept beside the current one. Its message kinds are the
// first sixteen of the current enum, in four bits, and its field tables are v0.14.0's:
// the same tables as today's minus the fields v0.14.0 did not have. A Mach server speaks
// only this to old v0.14.0 clients; with this tree's client it adds extension packets
// (message kind 0, which v0.14.0 drops, then a complete current-wire message) for what
// the old wire cannot carry.

MACH_EXT_RAW_KIND :: u32(0) // a Mach extension packet's kind in four bits

// The fields of the v0.14.0 wire, built from the current tables by dropping what was
// added since. Field order is the structs' own, which is v0.14.0's order.
MACH_SOLDIER_OWNED_FIELDS: Field_Table
MACH_SOLDIER_SERVED_FIELDS: Field_Table
MACH_SOLDIER_LOADOUT_FIELDS: Field_Table
MACH_THING_FIELDS: Field_Table
MACH_LOOK_FIELDS: Field_Table
MACH_WEAPONS_FIELDS: Field_Table

MACH_SHOT_FIELDS: Field_Table
MACH_GUN_DROP_FIELDS: Field_Table
MACH_KNIFE_LAND_FIELDS: Field_Table
MACH_PICKUP_FIELDS: Field_Table
MACH_THING_RESPAWN_FIELDS: Field_Table
MACH_SHOT_END_FIELDS: Field_Table

MACH_DAMAGE_FIELDS: Field_Table
MACH_KILL_FIELDS: Field_Table
MACH_RESPAWN_FIELDS: Field_Table
MACH_FLAG_THROW_FIELDS: Field_Table
MACH_FLAG_GRAB_FIELDS: Field_Table
MACH_FLAG_RETURN_FIELDS: Field_Table
MACH_FLAG_CAPTURE_FIELDS: Field_Table

MACH_HIT_CLAIM_FIELDS: Field_Table
MACH_SHOT_HIT_FIELDS: Field_Table
MACH_BLAST_CLAIM_FIELDS: Field_Table

// The old wire's own structs where the current ones have changed since v0.14.0.
Mach_Shot_End :: struct {
	owner:  game.Soldier_Id,
	shot:   u32,
	fired:  u32,
	weapon: res.Weapon,
	pos:    utils.Vec2,
	blast:  Maybe(game.Explosion_Kind),
	target: Maybe(game.Soldier_Id),
}

Mach_Damage :: struct {
	attacker: game.Soldier_Id,
	target:   game.Soldier_Id,
	weapon:   res.Weapon,
	amount:   f32,
	part:     u8,
}

Mach_Kill :: struct {
	killer:    game.Soldier_Id,
	target:    game.Soldier_Id,
	weapon:    res.Weapon,
	pos:       utils.Vec2,
	part:      u8,
	impact:    utils.Vec2,
	fire:      u8,
	distance:  f32,
	airtime:   i32,
	ricochets: u8,
}

Mach_Respawn :: struct {
	target:    game.Soldier_Id,
	life:      u8,
	team:      res.Team,
	primary:   res.Weapon,
	secondary: res.Weapon,
	pos:       utils.Vec2,
}

Mach_Flag_Throw :: struct {soldier: game.Soldier_Id}
Mach_Flag_Grab :: struct {soldier: game.Soldier_Id, flag: game.Thing_Id}
Mach_Flag_Return :: struct {flag: game.Thing_Id, returner: Maybe(game.Soldier_Id)}
Mach_Flag_Capture :: struct {soldier: game.Soldier_Id, flag: game.Thing_Id}

// v0.14.0's hit claims. A Mach server reads and drops them (its own hit judgement
// stands), but they have to be read to the end to find the next word.
Mach_Hit_Claim :: struct {
	owner:    game.Soldier_Id,
	shot:     u32,
	fired:    u32,
	airtime:  u16,
	weapon:   res.Weapon,
	target:   game.Soldier_Id,
	part:     u8,
	pos:      utils.Vec2,
	velocity: utils.Vec2,
	start:    utils.Vec2,
	point:    utils.Vec2,
	stopped:  bool,
	seen:     u8,
	taken:    u8,
	pre:      u8,
	steps:    u8,
}

Mach_Shot_Hit :: struct {
	owner:     game.Soldier_Id,
	shot:      u32,
	fired:     u32,
	weapon:    res.Weapon,
	target:    game.Soldier_Id,
	part:      u8,
	offset:    utils.Vec2,
	velocity:  utils.Vec2,
	push:      utils.Vec2,
	stopped:   bool,
	bloodless: bool,
	blast:     bool,
}

Mach_Blast_View :: struct {
	target: game.Soldier_Id,
	seen:   u8,
	taken:  u8,
	pre:    u8,
	steps:  u8,
}

Mach_Blast_Claim :: struct {
	owner:      game.Soldier_Id,
	shot:       u32,
	fired:      u32,
	airtime:    u16,
	weapon:     res.Weapon,
	kind:       game.Explosion_Kind,
	pos:        utils.Vec2,
	velocity:   utils.Vec2,
	direct:     Maybe(game.Soldier_Id),
	part:       u8,
	victims:    bit_set[0 ..< game.MAX_PLAYERS; u32],
	views:      [8]Mach_Blast_View,
	view_count: u8,
}

MACH_WEAPON_COUNT :: 17

Field_Patch :: struct {
	name: string,
	max:  u32,
}

// v0.14.0's weapon numbering: 0 to 14 the same, then the grenade and the thrown knife.
mach_weapon_to_wire :: proc(weapon: res.Weapon) -> res.Weapon {
	#partial switch weapon {
	case .Frag_Grenade: return res.Weapon(15)
	case .Thrown_Knife: return res.Weapon(16)
	case .Shuriken, .Lightsaber: return res.Weapon(0)
	case: return weapon if u32(weapon) <= 14 else res.Weapon(0)
	}
}

mach_weapon_from_wire :: proc(weapon: res.Weapon) -> res.Weapon {
	if u32(weapon) <= 14 do return weapon
	switch u32(weapon) {
	case 15: return .Frag_Grenade
	case 16: return .Thrown_Knife
	case: return .Punch
	}
}

@(private = "file")
mach_table_filter :: proc(src: Field_Table, drop: []string, drop_prefix: []string, patches: []Field_Patch) -> Field_Table {
	out := make([dynamic]Field, 0, len(src), runtime.default_allocator())
	for f in src {
		skip := false
		for d in drop do if f.name == d do skip = true
		for p in drop_prefix do if strings.has_prefix(f.name, p) do skip = true
		if skip do continue
		field := f
		for patch in patches do if field.name == patch.name do field.max = patch.max
		append(&out, field)
	}
	return out[:]
}

@(private = "file")
mach_table_weapons :: proc(src: Field_Table) -> Field_Table {
	out := make([dynamic]Field, 0, 238, runtime.default_allocator())
	for f in src {
		if strings.has_prefix(f.name, "weapons[17]") || strings.has_prefix(f.name, "weapons[18]") do continue
		append(&out, f)
	}
	return out[:]
}

@(private = "file")
mach_table_patch :: proc(src: Field_Table, patches: []Field_Patch) -> Field_Table {
	out := make([dynamic]Field, len(src), runtime.default_allocator())
	for f, i in src {
		field := f
		for patch in patches do if field.name == patch.name do field.max = patch.max
		out[i] = field
	}
	return out[:]
}

@(private = "file")
mach_fields_of :: proc(id: typeid, patches: []Field_Patch) -> Field_Table {
	return mach_table_patch(fields_of(id, "", runtime.default_allocator()), patches)
}

mach_tables_build :: proc() {
	weapon_patch := []Field_Patch{{"weapon", 16}}
	loaded_weapon_patch := []Field_Patch{{"arsenal.primary.weapon", 16}, {"arsenal.secondary.weapon", 16}}
	loadout_patch := []Field_Patch{{"loadout.primary", 16}, {"loadout.secondary", 16}}
	MACH_SOLDIER_OWNED_FIELDS = mach_table_filter(SOLDIER_OWNED_FIELDS,
		{"controls.glide_roll_dir", "controls.glide_roll_used"}, {"rope."}, loaded_weapon_patch)
	MACH_SOLDIER_SERVED_FIELDS = mach_table_filter(SOLDIER_SERVED_FIELDS,
		{"gear", "loadout.gear", "player.look.hair_custom"}, nil,
		{{"player.look.gostek", 4}, {"loadout.primary", 16}, {"loadout.secondary", 16}})
	MACH_SOLDIER_LOADOUT_FIELDS = mach_table_filter(SOLDIER_LOADOUT_FIELDS,
		{"loadout.gear"}, nil, loadout_patch)
	MACH_THING_FIELDS = mach_table_patch(THING_FIELDS, weapon_patch)
	MACH_LOOK_FIELDS = mach_table_filter(LOOK_FIELDS, {"hair_custom"}, nil,
		{{"gostek", 4}})
	MACH_WEAPONS_FIELDS = mach_table_weapons(WEAPONS_FIELDS)

	MACH_SHOT_FIELDS = mach_fields_of(game.Shot, weapon_patch)
	MACH_GUN_DROP_FIELDS = mach_fields_of(game.Gun_Drop, weapon_patch)
	MACH_KNIFE_LAND_FIELDS = mach_fields_of(game.Knife_Land, nil)
	MACH_PICKUP_FIELDS = mach_fields_of(game.Pickup, weapon_patch)
	MACH_THING_RESPAWN_FIELDS = mach_fields_of(game.Thing_Respawn, nil)
	MACH_SHOT_END_FIELDS = mach_fields_of(Mach_Shot_End, weapon_patch)

	MACH_DAMAGE_FIELDS = mach_fields_of(Mach_Damage, weapon_patch)
	MACH_KILL_FIELDS = mach_fields_of(Mach_Kill, weapon_patch)
	MACH_RESPAWN_FIELDS = mach_fields_of(Mach_Respawn, {{"primary", 16}, {"secondary", 16}})
	MACH_FLAG_THROW_FIELDS = mach_fields_of(Mach_Flag_Throw, nil)
	MACH_FLAG_GRAB_FIELDS = mach_fields_of(Mach_Flag_Grab, nil)
	MACH_FLAG_RETURN_FIELDS = mach_fields_of(Mach_Flag_Return, nil)
	MACH_FLAG_CAPTURE_FIELDS = mach_fields_of(Mach_Flag_Capture, nil)

	MACH_HIT_CLAIM_FIELDS = mach_fields_of(Mach_Hit_Claim, weapon_patch)
	MACH_SHOT_HIT_FIELDS = mach_fields_of(Mach_Shot_Hit, weapon_patch)
	MACH_BLAST_CLAIM_FIELDS = mach_fields_of(Mach_Blast_Claim, weapon_patch)
}

// ---------------------------------------------------------------------------------
// The kinds in four bits, and the extension wrapper

mach_kind_write :: proc(b: ^Buffer, kind: Msg_Kind) {
	raw := u32(kind)
	net_bits(b, &raw, 4)
}

mach_kind_read :: proc(b: ^Buffer) -> Msg_Kind {
	raw: u32
	net_bits(b, &raw, 4)
	if raw == 0 || raw > 15 {
		b.bad = true
		return .Invalid
	}
	return Msg_Kind(raw)
}

// A Mach extension packet: one zero byte (kind 0 in four bits and four padding bits),
// then a complete current-wire message. v0.14.0 reads kind 0 as Invalid and drops it.
mach_wrap_extension :: proc(out: []u8, inner: []u8) -> []u8 {
	if len(inner) + 1 > len(out) do return nil
	out[0] = 0
	copy(out[1:], inner)
	return out[:1 + len(inner)]
}

// The inner message of an extension packet, or nil if this is not one.
mach_unwrap_extension :: proc(data: []u8) -> []u8 {
	if len(data) < 2 || data[0] != 0 do return nil
	return data[1:]
}

// ---------------------------------------------------------------------------------
// Values the old wire carries differently

mach_name_write :: proc(b: ^Buffer, name: ^Name) {
	text := utils.short_string_text(name)
	n := min(len(text), 24)
	length := u32(n)
	net_bits(b, &length, 8)
	for i in 0 ..< n {
		byte := text[i]
		net_u8(b, &byte)
	}
}

mach_name_read :: proc(b: ^Buffer, name: ^Name) {
	length: u32
	net_bits(b, &length, 8)
	if length > 24 {
		b.bad = true
		return
	}
	name.length = u8(length)
	for i in 0 ..< int(length) do net_u8(b, &name.chars[i])
	for i in int(length) ..< len(name.chars) do name.chars[i] = 0
}

mach_look_to_wire :: proc(dst, src: ^game.Look) {
	dst^ = src^
	if u32(dst.gostek) > 4 do dst.gostek = .Male
	dst.hair_custom = 0
}

mach_look_from_wire :: proc(dst, src: ^game.Look) {
	dst^ = src^
	if u32(dst.gostek) > 4 do dst.gostek = .Male
	dst.hair_custom = 0
}

mach_soldier_to_wire :: proc(dst, src: ^game.Soldier) {
	dst^ = src^
	dst.gear = .Jets
	dst.rope = {}
	dst.controls.glide_roll_dir = 0
	dst.controls.glide_roll_used = false
	dst.arsenal.primary.weapon = mach_weapon_to_wire(dst.arsenal.primary.weapon)
	dst.arsenal.secondary.weapon = mach_weapon_to_wire(dst.arsenal.secondary.weapon)
	dst.loadout.primary = mach_weapon_to_wire(dst.loadout.primary)
	dst.loadout.secondary = mach_weapon_to_wire(dst.loadout.secondary)
	dst.loadout.gear = .Jets
	if u32(dst.player.look.gostek) > 4 do dst.player.look.gostek = .Male
	dst.player.look.hair_custom = 0
}

mach_soldier_from_wire :: proc(dst, src: ^game.Soldier) {
	dst^ = src^
	dst.gear = .Jets
	dst.rope = {}
	dst.controls.glide_roll_dir = 0
	dst.controls.glide_roll_used = false
	dst.arsenal.primary.weapon = mach_weapon_from_wire(dst.arsenal.primary.weapon)
	dst.arsenal.secondary.weapon = mach_weapon_from_wire(dst.arsenal.secondary.weapon)
	dst.loadout.primary = mach_weapon_from_wire(dst.loadout.primary)
	dst.loadout.secondary = mach_weapon_from_wire(dst.loadout.secondary)
	dst.loadout.gear = .Jets
	if u32(dst.player.look.gostek) > 4 do dst.player.look.gostek = .Male
	dst.player.look.hair_custom = 0
}

mach_thing_to_wire :: proc(dst, src: ^game.Thing) {
	dst^ = src^
	dst.weapon = mach_weapon_to_wire(dst.weapon)
}

mach_thing_from_wire :: proc(dst, src: ^game.Thing) {
	dst^ = src^
	dst.weapon = mach_weapon_from_wire(dst.weapon)
}

@(private = "file")
mach_weapons_to_wire :: proc(dst: ^Msg_Weapons, src: ^res.Weapon_Table) {
	dst^ = {}
	for old in 0 ..< MACH_WEAPON_COUNT {
		dst.weapons[res.Weapon(old)] = src[mach_weapon_from_wire(res.Weapon(old))]
	}
}

@(private = "file")
mach_weapons_from_wire :: proc(dst: ^res.Weapon_Table, src: ^Msg_Weapons) {
	dst^ = {}
	for old in 0 ..< MACH_WEAPON_COUNT {
		dst[mach_weapon_from_wire(res.Weapon(old))] = src.weapons[res.Weapon(old)]
	}
	dst[.Shuriken] = src.weapons[mach_weapon_from_wire(res.Weapon(12))] // the knife's, unused
	dst[.Lightsaber] = src.weapons[mach_weapon_from_wire(res.Weapon(12))]
}

// ---------------------------------------------------------------------------------
// v0.14.0's message layouts

mach_msg_hello :: proc(b: ^Buffer, m: ^Msg_Hello, extended: bool) {
	net_u16(b, &m.version)
	if b.reading {
		mach_name_read(b, &m.name)
	} else {
		mach_name_write(b, &m.name)
	}
	net_string(b, &m.password)
	look: game.Look
	if b.reading {
		look = {}
		fields_serialize(b, MACH_LOOK_FIELDS, &look, nil)
		mach_look_from_wire(&m.look, &look)
	} else {
		mach_look_to_wire(&look, &m.look)
		fields_serialize(b, MACH_LOOK_FIELDS, &look, nil)
	}
	primary := m.primary
	secondary := m.secondary
	if b.reading {
		lookup: res.Weapon
		net_enum(b, &lookup)
		primary = mach_weapon_from_wire(lookup)
		net_enum(b, &lookup)
		secondary = mach_weapon_from_wire(lookup)
		m.primary, m.secondary = primary, secondary
	} else {
		lookup := mach_weapon_to_wire(primary)
		net_enum(b, &lookup)
		lookup = mach_weapon_to_wire(secondary)
		net_enum(b, &lookup)
	}
	net_string(b, &m.hwid)
	if b.reading {
		// A v0.14.0 client ends here. This tree's client appends the gear, its account
		// token and whether it is queueing.
		remaining := len(b.data) * 8 - b.bit
		if remaining > 8 {
			net_enum(b, &m.gear)
			net_string(b, &m.token)
			net_bool(b, &m.queue_only)
			if b.bad do m.gear = .Jets
			m.mach_extended = true
		} else {
			m.gear = .Jets
			m.token = {}
			m.queue_only = false
			m.mach_extended = false
		}
	} else if extended {
		m.mach_extended = true
		net_enum(b, &m.gear)
		net_string(b, &m.token)
		net_bool(b, &m.queue_only)
	} else {
		m.mach_extended = false
	}
}

mach_msg_welcome :: proc(b: ^Buffer, m: ^Msg_Welcome) {
	net_slot(b, &m.slot)
	net_u32(b, &m.tick)
}

mach_msg_denied :: proc(b: ^Buffer, m: ^Msg_Denied) {
	net_string(b, &m.reason)
}

mach_msg_chat :: proc(b: ^Buffer, m: ^Msg_Chat) {
	net_maybe_slot(b, &m.slot)
	if b.reading do m.name = {}
	net_bool(b, &m.team)
	net_bool(b, &m.taunt)
	net_enum(b, &m.kind)
	if m.kind == .Script {
		for &channel in m.color do net_u8(b, &channel)
	}
	net_string(b, &m.text)
}

mach_msg_map :: proc(b: ^Buffer, m: ^Msg_Map) {
	net_u16(b, &m.round)
	net_string(b, &m.map_name)
	if b.reading {
		mach_name_read(b, &m.hostname)
	} else {
		mach_name_write(b, &m.hostname)
	}
	net_u16(b, &m.limit)
	for &byte in m.hash do net_u8(b, &byte)
	net_u8(b, &m.art)
	if b.reading {
		m.mode = .CTF
		m.grenades = 2
		m.guns_off = {}
		m.rope = false
		m.downroll = false
		m.time_left = 0
	}
}

mach_msg_vote :: proc(b: ^Buffer, m: ^Msg_Vote) {
	net_enum(b, &m.kind)
	net_string(b, &m.target)
	if b.reading {
		mach_name_read(b, &m.starter)
	} else {
		mach_name_write(b, &m.starter)
	}
	net_string(b, &m.reason)
	net_u16(b, &m.seconds)
}

mach_msg_map_change :: proc(b: ^Buffer, m: ^Msg_Map_Change) {
	net_u16(b, &m.counter)
	net_string(b, &m.map_name)
}

mach_msg_map_query :: proc(b: ^Buffer, m: ^Msg_Map_Query) {
	net_u16(b, &m.index)
}

mach_msg_map_reply :: proc(b: ^Buffer, m: ^Msg_Map_Reply) {
	net_u16(b, &m.index)
	net_u16(b, &m.count)
	net_string(b, &m.map_name)
}

mach_msg_weapons :: proc(b: ^Buffer, m: ^Msg_Weapons) {
	if b.reading {
		old: Msg_Weapons
		fields_serialize(b, MACH_WEAPONS_FIELDS, &old, nil)
		mach_weapons_from_wire(&m.weapons, &old)
	} else {
		old: Msg_Weapons
		mach_weapons_to_wire(&old, &m.weapons)
		fields_serialize(b, MACH_WEAPONS_FIELDS, &old, nil)
	}
}

mach_msg_map_fetch :: proc(b: ^Buffer, m: ^Msg_Map_Fetch) {
	net_u16(b, &m.round)
	net_u8(b, &m.file)
	net_range(b, &m.part, MAP_MAX / MAP_PART)
	net_range(b, &m.count, MAP_FETCH_MAX)
}

mach_msg_map_part :: proc(b: ^Buffer, m: ^Msg_Map_Part) {
	net_u16(b, &m.round)
	net_u8(b, &m.file)
	net_range(b, &m.total, MAP_MAX)
	net_range(b, &m.part, MAP_MAX / MAP_PART)
	size := u32(m.size)
	net_range(b, &size, MAP_PART)
	m.size = u16(size)
	for i in 0 ..< m.size {
		if !buffer_ok(b) do break
		net_u8(b, &m.data[i])
	}
}

mach_msg_map_art :: proc(b: ^Buffer, m: ^Msg_Map_Art) {
	net_u16(b, &m.round)
	net_u8(b, &m.index)
	net_string(b, &m.path)
	net_range(b, &m.size, MAP_MAX)
	for &byte in m.hash do net_u8(b, &byte)
}

// One Mach message of a core kind, built into `buf`. Nil if the kind has no old layout
// or if it doesn't fit.
mach_build_message :: proc(buf: []u8, kind: Msg_Kind, m: rawptr, extended := true) -> []u8 {
	b := buffer_writer(buf)
	mach_kind_write(&b, kind)
	switch kind {
	case .Hello:       mach_msg_hello(&b, (^Msg_Hello)(m), extended)
	case .Welcome:     mach_msg_welcome(&b, (^Msg_Welcome)(m))
	case .Denied:      mach_msg_denied(&b, (^Msg_Denied)(m))
	case .Chat:        mach_msg_chat(&b, (^Msg_Chat)(m))
	case .Map:         mach_msg_map(&b, (^Msg_Map)(m))
	case .Vote:        mach_msg_vote(&b, (^Msg_Vote)(m))
	case .Map_Change:  mach_msg_map_change(&b, (^Msg_Map_Change)(m))
	case .Map_Query:   mach_msg_map_query(&b, (^Msg_Map_Query)(m))
	case .Map_Reply:   mach_msg_map_reply(&b, (^Msg_Map_Reply)(m))
	case .Weapons:     mach_msg_weapons(&b, (^Msg_Weapons)(m))
	case .Map_Fetch:   mach_msg_map_fetch(&b, (^Msg_Map_Fetch)(m))
	case .Map_Part:    mach_msg_map_part(&b, (^Msg_Map_Part)(m))
	case .Map_Art:     mach_msg_map_art(&b, (^Msg_Map_Art)(m))
	case .Client_State, .Snapshot, .Invalid, .Text, .Gather_Pool, .Gather_State, .Gather_Action,
	     .Gather_Summary, .Pause, .Gather_Party, .Voice, .SSM_Action, .SSM_State, .SSM_Frame,
	     .SSM_Input, .Gather_Redirect, .Mach_Extension, .Mach_Map_Info, .Voice_Status:
		return nil
	}
	return buffer_written(&b) if buffer_ok(&b) else nil
}

// A Mach core message read as this tree's struct.
mach_parse_message :: proc(kind: Msg_Kind, data: []u8, m: rawptr) -> bool {
	b := buffer_reader(data)
	got: Msg_Kind
	if b.reading {
		got = mach_kind_read(&b)
	} else {
		net_enum(&b, &got)
	}
	if !buffer_ok(&b) || got != kind do return false
	switch kind {
	case .Hello:       mach_msg_hello(&b, (^Msg_Hello)(m), true)
	case .Welcome:     mach_msg_welcome(&b, (^Msg_Welcome)(m))
	case .Denied:      mach_msg_denied(&b, (^Msg_Denied)(m))
	case .Chat:        mach_msg_chat(&b, (^Msg_Chat)(m))
	case .Map:         mach_msg_map(&b, (^Msg_Map)(m))
	case .Vote:        mach_msg_vote(&b, (^Msg_Vote)(m))
	case .Map_Change:  mach_msg_map_change(&b, (^Msg_Map_Change)(m))
	case .Map_Query:   mach_msg_map_query(&b, (^Msg_Map_Query)(m))
	case .Map_Reply:   mach_msg_map_reply(&b, (^Msg_Map_Reply)(m))
	case .Weapons:     mach_msg_weapons(&b, (^Msg_Weapons)(m))
	case .Map_Fetch:   mach_msg_map_fetch(&b, (^Msg_Map_Fetch)(m))
	case .Map_Part:    mach_msg_map_part(&b, (^Msg_Map_Part)(m))
	case .Map_Art:     mach_msg_map_art(&b, (^Msg_Map_Art)(m))
	case .Client_State, .Snapshot, .Invalid, .Text, .Gather_Pool, .Gather_State, .Gather_Action,
	     .Gather_Summary, .Pause, .Gather_Party, .Voice, .SSM_Action, .SSM_State, .SSM_Frame,
	     .SSM_Input, .Gather_Redirect, .Mach_Extension, .Mach_Map_Info, .Voice_Status:
		return false
	}
	return buffer_done(&b)
}

// A Mach core message turned into the current-wire message of the same kind, in `buf`.
// The client and the server both hand the current handlers current-wire bytes, so only
// this file knows the old layouts. Nil if the kind has no old layout or it doesn't fit.
mach_to_nms_message :: proc(kind: Msg_Kind, data: []u8, buf: []u8) -> []u8 {
	b := buffer_reader(data)
	got := mach_kind_read(&b)
	if !buffer_ok(&b) || got != kind do return nil
	b.bit = 0 // parse_message reads the kind itself
	// Parse the old message into its current struct, then build it as NMS.
	switch kind {
	case .Hello:       return nil
	case .Welcome:
		m: Msg_Welcome
		if !mach_parse_message(kind, data, &m) do return nil
		return build(buf, kind, msg_welcome, &m)
	case .Denied:
		m: Msg_Denied
		if !mach_parse_message(kind, data, &m) do return nil
		return build(buf, kind, msg_denied, &m)
	case .Chat:
		m: Msg_Chat
		if !mach_parse_message(kind, data, &m) do return nil
		return build(buf, kind, msg_chat, &m)
	case .Map:
		m: Msg_Map
		if !mach_parse_message(kind, data, &m) do return nil
		return build(buf, kind, msg_map, &m)
	case .Vote:
		m: Msg_Vote
		if !mach_parse_message(kind, data, &m) do return nil
		return build(buf, kind, msg_vote, &m)
	case .Map_Change:
		m: Msg_Map_Change
		if !mach_parse_message(kind, data, &m) do return nil
		return build(buf, kind, msg_map_change, &m)
	case .Map_Query:
		m: Msg_Map_Query
		if !mach_parse_message(kind, data, &m) do return nil
		return build(buf, kind, msg_map_query, &m)
	case .Map_Reply:
		m: Msg_Map_Reply
		if !mach_parse_message(kind, data, &m) do return nil
		return build(buf, kind, msg_map_reply, &m)
	case .Weapons:
		m: Msg_Weapons
		if !mach_parse_message(kind, data, &m) do return nil
		return build(buf, kind, msg_weapons, &m)
	case .Map_Fetch:
		m: Msg_Map_Fetch
		if !mach_parse_message(kind, data, &m) do return nil
		return build(buf, kind, msg_map_fetch, &m)
	case .Map_Part:
		m := new(Msg_Map_Part, context.temp_allocator)
		if !mach_parse_message(kind, data, m) do return nil
		return build(buf, kind, msg_map_part, m)
	case .Map_Art:
		m: Msg_Map_Art
		if !mach_parse_message(kind, data, &m) do return nil
		return build(buf, kind, msg_map_art, &m)
	case .Client_State, .Snapshot, .Invalid, .Text, .Gather_Pool, .Gather_State, .Gather_Action,
	     .Gather_Summary, .Pause, .Gather_Party, .Voice, .SSM_Action, .SSM_State, .SSM_Frame,
	     .SSM_Input, .Gather_Redirect, .Mach_Extension, .Mach_Map_Info, .Voice_Status:
		return nil
	}
	return nil
}

// ---------------------------------------------------------------------------------
// The words

// The old word union's tags: the five shared kinds, then the three v0.14.0 claims.
Mach_Word_Tag :: enum u32 {
	Shot = 1,
	Gun_Drop,
	Flag_Throw,
	Shot_End,
	Ruling,
	Hit_Claim,
	Shot_Hit,
	Blast_Claim,
}

Mach_Ruling_Tag :: enum u32 {
	Damage = 1,
	Kill,
	Respawn,
	Gun_Drop,
	Knife_Land,
	Flag_Throw,
	Flag_Grab,
	Flag_Return,
	Flag_Capture,
	Pickup,
	Thing_Respawn,
}

// Writes one current word in the old union's layout. `fired` is Shot_End's firing tick,
// which v0.14.0's bullets match on. False if the word has no v0.14.0 variant (a shuriken
// pickup), so the sender can leave it out.
mach_word_write :: proc(b: ^Buffer, word: game.Word, fired: u32) -> bool {
	switch w in word {
	case game.Shot:
		tag := u32(Mach_Word_Tag.Shot)
		net_range(b, &tag, u32(len(Mach_Word_Tag)))
		copy := w
		copy.weapon = mach_weapon_to_wire(copy.weapon)
		fields_serialize(b, MACH_SHOT_FIELDS, &copy, nil)
		return true
	case game.Gun_Drop:
		tag := u32(Mach_Word_Tag.Gun_Drop)
		net_range(b, &tag, u32(len(Mach_Word_Tag)))
		copy := w
		copy.weapon = mach_weapon_to_wire(copy.weapon)
		fields_serialize(b, MACH_GUN_DROP_FIELDS, &copy, nil)
		return true
	case game.Flag_Throw:
		tag := u32(Mach_Word_Tag.Flag_Throw)
		net_range(b, &tag, u32(len(Mach_Word_Tag)))
		soldier := u8(w.soldier)
		net_u8(b, &soldier)
		return true
	case game.Shot_End:
		tag := u32(Mach_Word_Tag.Shot_End)
		net_range(b, &tag, u32(len(Mach_Word_Tag)))
		m := Mach_Shot_End{owner = w.owner, shot = w.shot, fired = fired, weapon = mach_weapon_to_wire(w.weapon), pos = w.pos, blast = w.blast, target = w.target}
		fields_serialize(b, MACH_SHOT_END_FIELDS, &m, nil)
		return true
	case game.Ruling:
		tag := u32(Mach_Word_Tag.Ruling)
		net_range(b, &tag, u32(len(Mach_Word_Tag)))
		return mach_ruling_write(b, w)
	}
	return false
}

@(private = "file")
mach_ruling_write :: proc(b: ^Buffer, ruling: game.Ruling) -> bool {
	switch r in ruling {
	case game.Shuriken_Pickup:
		return false
	case game.Damage:
		tag := u32(Mach_Ruling_Tag.Damage)
		net_range(b, &tag, u32(len(Mach_Ruling_Tag)))
		m := Mach_Damage{attacker = r.attacker, target = r.target, weapon = mach_weapon_to_wire(r.weapon), amount = r.amount, part = r.part}
		fields_serialize(b, MACH_DAMAGE_FIELDS, &m, nil)
	case game.Kill:
		tag := u32(Mach_Ruling_Tag.Kill)
		net_range(b, &tag, u32(len(Mach_Ruling_Tag)))
		m := Mach_Kill{killer = r.killer, target = r.target, weapon = mach_weapon_to_wire(r.weapon), pos = r.pos, part = r.part, impact = r.impact, fire = r.fire, distance = r.distance, airtime = r.airtime, ricochets = r.ricochets}
		fields_serialize(b, MACH_KILL_FIELDS, &m, nil)
	case game.Respawn:
		tag := u32(Mach_Ruling_Tag.Respawn)
		net_range(b, &tag, u32(len(Mach_Ruling_Tag)))
		m := Mach_Respawn{target = r.target, life = r.life, team = r.team, primary = mach_weapon_to_wire(r.primary), secondary = mach_weapon_to_wire(r.secondary), pos = r.pos}
		fields_serialize(b, MACH_RESPAWN_FIELDS, &m, nil)
	case game.Gun_Drop:
		tag := u32(Mach_Ruling_Tag.Gun_Drop)
		net_range(b, &tag, u32(len(Mach_Ruling_Tag)))
		copy := r
		copy.weapon = mach_weapon_to_wire(copy.weapon)
		fields_serialize(b, MACH_GUN_DROP_FIELDS, &copy, nil)
	case game.Knife_Land:
		tag := u32(Mach_Ruling_Tag.Knife_Land)
		net_range(b, &tag, u32(len(Mach_Ruling_Tag)))
		copy := r
		fields_serialize(b, MACH_KNIFE_LAND_FIELDS, &copy, nil)
	case game.Flag_Throw:
		tag := u32(Mach_Ruling_Tag.Flag_Throw)
		net_range(b, &tag, u32(len(Mach_Ruling_Tag)))
		m := Mach_Flag_Throw{soldier = r.soldier}
		fields_serialize(b, MACH_FLAG_THROW_FIELDS, &m, nil)
	case game.Flag_Grab:
		tag := u32(Mach_Ruling_Tag.Flag_Grab)
		net_range(b, &tag, u32(len(Mach_Ruling_Tag)))
		m := Mach_Flag_Grab{soldier = r.soldier, flag = r.flag}
		fields_serialize(b, MACH_FLAG_GRAB_FIELDS, &m, nil)
	case game.Flag_Return:
		tag := u32(Mach_Ruling_Tag.Flag_Return)
		net_range(b, &tag, u32(len(Mach_Ruling_Tag)))
		m := Mach_Flag_Return{flag = r.flag, returner = r.returner}
		fields_serialize(b, MACH_FLAG_RETURN_FIELDS, &m, nil)
	case game.Flag_Capture:
		tag := u32(Mach_Ruling_Tag.Flag_Capture)
		net_range(b, &tag, u32(len(Mach_Ruling_Tag)))
		m := Mach_Flag_Capture{soldier = r.soldier, flag = r.flag}
		fields_serialize(b, MACH_FLAG_CAPTURE_FIELDS, &m, nil)
	case game.Pickup:
		tag := u32(Mach_Ruling_Tag.Pickup)
		net_range(b, &tag, u32(len(Mach_Ruling_Tag)))
		copy := r
		copy.weapon = mach_weapon_to_wire(copy.weapon)
		fields_serialize(b, MACH_PICKUP_FIELDS, &copy, nil)
	case game.Thing_Respawn:
		tag := u32(Mach_Ruling_Tag.Thing_Respawn)
		net_range(b, &tag, u32(len(Mach_Ruling_Tag)))
		copy := r
		fields_serialize(b, MACH_THING_RESPAWN_FIELDS, &copy, nil)
	}
	return true
}

// Reads one old word into the current union. Claims are read and returned as nil.
mach_word_read :: proc(b: ^Buffer) -> (word: game.Word, claimed: bool, ok: bool) {
	tag: u32
	net_range(b, &tag, u32(len(Mach_Word_Tag)))
	if !buffer_ok(b) do return
	switch Mach_Word_Tag(tag) {
	case .Shot:
		m: game.Shot
		fields_serialize(b, MACH_SHOT_FIELDS, &m, nil)
		m.weapon = mach_weapon_from_wire(m.weapon)
		return m, false, buffer_ok(b)
	case .Gun_Drop:
		m: game.Gun_Drop
		fields_serialize(b, MACH_GUN_DROP_FIELDS, &m, nil)
		m.weapon = mach_weapon_from_wire(m.weapon)
		return m, false, buffer_ok(b)
	case .Flag_Throw:
		soldier: u8
		net_u8(b, &soldier)
		return game.Flag_Throw{soldier = game.Soldier_Id(soldier)}, false, buffer_ok(b)
	case .Shot_End:
		m: Mach_Shot_End
		fields_serialize(b, MACH_SHOT_END_FIELDS, &m, nil)
		return game.Shot_End{owner = m.owner, shot = m.shot, weapon = mach_weapon_from_wire(m.weapon), pos = m.pos, blast = m.blast, target = m.target}, false, buffer_ok(b)
	case .Ruling:
		ruling, ruling_ok := mach_ruling_read(b)
		return ruling, false, ruling_ok
	case .Hit_Claim:
		m: Mach_Hit_Claim
		fields_serialize(b, MACH_HIT_CLAIM_FIELDS, &m, nil)
		return {}, true, buffer_ok(b)
	case .Shot_Hit:
		m: Mach_Shot_Hit
		fields_serialize(b, MACH_SHOT_HIT_FIELDS, &m, nil)
		return {}, true, buffer_ok(b)
	case .Blast_Claim:
		m: Mach_Blast_Claim
		fields_serialize(b, MACH_BLAST_CLAIM_FIELDS, &m, nil)
		return {}, true, buffer_ok(b)
	}
	return
}

@(private = "file")
mach_ruling_read :: proc(b: ^Buffer) -> (ruling: game.Ruling, ok: bool) {
	tag: u32
	net_range(b, &tag, u32(len(Mach_Ruling_Tag)))
	if !buffer_ok(b) do return
	switch Mach_Ruling_Tag(tag) {
	case .Damage:
		m: Mach_Damage
		fields_serialize(b, MACH_DAMAGE_FIELDS, &m, nil)
		return game.Damage{attacker = m.attacker, target = m.target, weapon = mach_weapon_from_wire(m.weapon), amount = m.amount, part = m.part}, buffer_ok(b)
	case .Kill:
		m: Mach_Kill
		fields_serialize(b, MACH_KILL_FIELDS, &m, nil)
		return game.Kill{killer = m.killer, target = m.target, weapon = mach_weapon_from_wire(m.weapon), pos = m.pos, part = m.part, impact = m.impact, fire = m.fire, distance = m.distance, airtime = m.airtime, ricochets = m.ricochets}, buffer_ok(b)
	case .Respawn:
		m: Mach_Respawn
		fields_serialize(b, MACH_RESPAWN_FIELDS, &m, nil)
		return game.Respawn{target = m.target, life = m.life, team = m.team, primary = mach_weapon_from_wire(m.primary), secondary = mach_weapon_from_wire(m.secondary), pos = m.pos}, buffer_ok(b)
	case .Gun_Drop:
		m: game.Gun_Drop
		fields_serialize(b, MACH_GUN_DROP_FIELDS, &m, nil)
		m.weapon = mach_weapon_from_wire(m.weapon)
		return m, buffer_ok(b)
	case .Knife_Land:
		m: game.Knife_Land
		fields_serialize(b, MACH_KNIFE_LAND_FIELDS, &m, nil)
		return m, buffer_ok(b)
	case .Flag_Throw:
		m: Mach_Flag_Throw
		fields_serialize(b, MACH_FLAG_THROW_FIELDS, &m, nil)
		return game.Flag_Throw{soldier = m.soldier}, buffer_ok(b)
	case .Flag_Grab:
		m: Mach_Flag_Grab
		fields_serialize(b, MACH_FLAG_GRAB_FIELDS, &m, nil)
		return game.Flag_Grab{soldier = m.soldier, flag = m.flag}, buffer_ok(b)
	case .Flag_Return:
		m: Mach_Flag_Return
		fields_serialize(b, MACH_FLAG_RETURN_FIELDS, &m, nil)
		return game.Flag_Return{flag = m.flag, returner = m.returner}, buffer_ok(b)
	case .Flag_Capture:
		m: Mach_Flag_Capture
		fields_serialize(b, MACH_FLAG_CAPTURE_FIELDS, &m, nil)
		return game.Flag_Capture{soldier = m.soldier, flag = m.flag}, buffer_ok(b)
	case .Pickup:
		m: game.Pickup
		fields_serialize(b, MACH_PICKUP_FIELDS, &m, nil)
		m.weapon = mach_weapon_from_wire(m.weapon)
		return m, buffer_ok(b)
	case .Thing_Respawn:
		m: game.Thing_Respawn
		fields_serialize(b, MACH_THING_RESPAWN_FIELDS, &m, nil)
		return m, buffer_ok(b)
	}
	return
}
