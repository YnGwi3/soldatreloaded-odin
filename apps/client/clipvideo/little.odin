package clipvideo

// Little-endian reads for the RIFF/AVI and WAV bytes. Callers have checked the bounds:
// the parsers only read inside a chunk they have measured first.

@(private = "package")
le_u16 :: proc(data: []u8, at: int) -> u16 {
	return u16(data[at]) | u16(data[at + 1]) << 8
}

@(private = "package")
le_u32 :: proc(data: []u8, at: int) -> u32 {
	return u32(data[at]) | u32(data[at + 1]) << 8 | u32(data[at + 2]) << 16 | u32(data[at + 3]) << 24
}

@(private = "package")
le_i16 :: proc(data: []u8, at: int) -> i16 {
	return i16(le_u16(data, at))
}
