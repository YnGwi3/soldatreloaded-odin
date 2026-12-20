package draw

import "core:math"

import rl "vendor:raylib"
import rlgl "vendor:raylib/rlgl"

import res "../../../core/resources"
import "../../../core/utils"

// The map: its sky, its polygons and its scenery. From the C client's render/map_view.c.

// The sky's colours: the map's, or the player's own on every map (graphics.force_sky).
Sky :: struct {
	top, bottom: utils.Rgba,
}

sky_of :: proc(polymap: ^res.Poly_Map, graphics: ^res.Graphics_Settings) -> (sky: Sky) {
	sky = {polymap.sky_top, polymap.sky_bottom}
	if graphics.force_sky do sky = {graphics.forced_sky_top, graphics.forced_sky_bottom}
	sky.top.a, sky.bottom.a = 255, 255 // as the original forces them
	return
}

// How the player has the map's polygons and their edges drawn: their colours, texture
// and all, more or less vivid and bright; and their corners in a colour of the player's
// own over the texture instead of the map's (graphics.force_polygon_color), each corner's
// opacity the map's.
Map_Look :: struct {
	saturation: f32, // 1 as the map has them, 0 grey
	brightness: f32, // 1 as the map has them
	forced:     bool,
	color:      utils.Rgba, // the corners', while forced
}

map_look_of :: proc(graphics: ^res.Graphics_Settings) -> (look: Map_Look) {
	look.saturation = f32(clamp(graphics.map_saturation, 0, res.MAP_SATURATION_HIGHEST)) / 100
	look.brightness = f32(clamp(graphics.map_brightness, res.MAP_BRIGHTNESS_LOWEST, res.MAP_BRIGHTNESS_HIGHEST)) / 100
	look.forced = graphics.force_polygon_color
	look.color = graphics.forced_polygon_color
	return
}

// A polygon's or an edge's corner's colour as `look` has it.
map_corner :: proc(look: Map_Look, color: utils.Rgba) -> utils.Rgba {
	if !look.forced do return color
	return {look.color.r, look.color.g, look.color.b, color.a}
}

// Whether `look` changes the colours past the corners': the map's shader is needed.
@(private = "file")
look_shaded :: proc(look: Map_Look) -> bool {
	return look.saturation != 1 || look.brightness != 1
}

// What is drawn with the map's shader, from the texture and the corner's colour, both
// premultiplied: the colour greyed or made vivid about its luma, then brightened, and kept
// within its opacity, as premultiplied colour must be.
@(private = "file")
MAP_FRAGMENT_SHADER :: `#version 330
in vec2 fragTexCoord;
in vec4 fragColor;
uniform sampler2D texture0;
uniform vec4 colDiffuse;
uniform float saturation;
uniform float brightness;
out vec4 finalColor;
void main() {
	vec4 c = texture(texture0, fragTexCoord) * colDiffuse * fragColor;
	float luma = dot(c.rgb, vec3(0.299, 0.587, 0.114));
	vec3 rgb = mix(vec3(luma), c.rgb, saturation) * brightness;
	finalColor = vec4(clamp(rgb, 0.0, c.a), c.a);
}
`

// The map's shader, made the first time a look needs it, with the look's numbers.
// raylib's default vertex shader feeds it.
Map_Shader :: struct {
	shader:     rl.Shader,
	saturation: i32, // the uniforms' locations
	brightness: i32,
}

// Draws what follows with `look`'s shader, where it needs one: ended by map_shade_end.
@(private = "file")
map_shade_begin :: proc(art: ^Art, look: Map_Look) {
	if !look_shaded(look) do return
	s := &art.map_shader
	if s.shader.id == 0 {
		s.shader = rl.LoadShaderFromMemory(nil, MAP_FRAGMENT_SHADER)
		s.saturation = rl.GetShaderLocation(s.shader, "saturation")
		s.brightness = rl.GetShaderLocation(s.shader, "brightness")
	}
	saturation, brightness := look.saturation, look.brightness
	rl.SetShaderValue(s.shader, s.saturation, &saturation, .FLOAT)
	rl.SetShaderValue(s.shader, s.brightness, &brightness, .FLOAT)
	rl.BeginShaderMode(s.shader)
}

@(private = "file")
map_shade_end :: proc(look: Map_Look) {
	if look_shaded(look) do rl.EndShaderMode()
}

map_shader_destroy :: proc(s: ^Map_Shader) {
	if s.shader.id != 0 do rl.UnloadShader(s.shader)
	s^ = {}
}

// The polygons drawn behind everything (the map's background ones) or in front of the
// soldiers (the rest).
Polygon_Layer :: enum {
	Background,
	Terrain,
}

// Beyond the sky's gradient: the window cleared to its colour at the camera's side.
@(private = "package")
draw_sky_behind :: proc(sky: Sky, camera: Camera) {
	rl.ClearBackground(rl.Color(sky.bottom if camera.pos.y > 0 else sky.top))
}

// The sky's gradient, anchored in the world from top to bottom, about the origin, as the
// original's is, and as wide as the view: it scrolls with the camera up and down.
@(private = "package")
draw_sky :: proc(sky: Sky, polymap: ^res.Poly_Map, camera: Camera) {
	d := f32(res.MAX_SECTORS) * max(f32(polymap.sector_size), math.ceil(0.5 * VIEW_HEIGHT / f32(res.MAX_SECTORS)))
	x0 := camera.pos.x - camera_world(camera).x / 2
	x1 := camera.pos.x + camera_world(camera).x / 2
	top, bottom := sky.top, sky.bottom

	rlgl.SetTexture(rlgl.GetTextureIdDefault())
	rlgl.Begin(rlgl.QUADS)
	vertex({x0, -d}, {}, top)
	vertex({x0, d}, {}, bottom)
	vertex({x1, d}, {}, bottom)
	vertex({x1, -d}, {}, top)
	rlgl.End()
	rlgl.SetTexture(0)
}

// The layer's polygons, each corner its own colour over the map's texture, as `look` has
// them.
@(private = "package")
draw_polygons :: proc(art: ^Art, polymap: ^res.Poly_Map, layer: Polygon_Layer, look: Map_Look) {
	map_shade_begin(art, look)
	defer map_shade_end(look)
	rlgl.SetTexture(art.map_texture.id if art.map_texture.id != 0 else rlgl.GetTextureIdDefault())
	for &polygon in polymap.polygons {
		if polygon_layer(polygon, art.fight_layers) != layer do continue
		rlgl.CheckRenderBatchLimit(3)
		rlgl.Begin(rlgl.TRIANGLES)
		for k in 0 ..< 3 {
			vertex(polygon.vertices[k], polygon.uvs[k], map_corner(look, polygon.colors[k]))
		}
		rlgl.End()
	}
	rlgl.SetTexture(0)
}

// A polygon's outer edge, as the original's smooth edges draw it: a strip of the edge
// texture along it, its middle on the edge, the polygons over it covering its inner half
// so its outer half softens the edge.
Map_Edge :: struct {
	corners: [4][2]f32, // clockwise from where the edge starts, on the strip's outer side
	colors:  [4]utils.Rgba,
}

EDGE_LENGTH :: 90 // the length of edge the edge texture's width stands for
EDGE_ALPHA :: 0.75 // of the polygon's corners'

// The polygon types no edge is hidden under (the original's CollisionTestExcept leaves
// them out): those a soldier passes through, and the backgrounds.
@(private = "file")
EDGE_SEE_THROUGH :: bit_set[res.Polygon_Type]{.Only_Bullets, .Only_Player, .Doesnt, .Red_Player, .Background, .Background_Transition}

// The edge texture, and each polygon's edges that lie on the map's outside: those whose
// middle is in no other polygon that isn't see-through, and whose corners are both more
// than half opaque (the original's LoadMapGraphics).
@(private = "package")
edges_load :: proc(art: ^Art, mod: res.Mod, polymap: ^res.Poly_Map, map_dirs: []string, fight_layers := false) {
	image, found := res.map_edge_texture_load(mod, polymap, map_dirs, context.temp_allocator)
	if !found do return
	art.edge_texture = texture_upload(image)
	rl.GenTextureMipmaps(&art.edge_texture)
	rl.SetTextureFilter(art.edge_texture, .TRILINEAR)
	size := [2]f32{f32(image.width), f32(image.height)}

	edges: [Polygon_Layer][dynamic]Map_Edge
	for &polygon, i in polymap.polygons {
		for k in 0 ..< 3 {
			// the original's order: each corner to the one before it
			a, b := k, (k + 2) % 3
			if min(polygon.colors[a].a, polygon.colors[b].a) <= 128 do continue
			if edge_covered(polymap, i, (polygon.vertices[a] + polygon.vertices[b]) / 2) do continue
			append(&edges[polygon_layer(polygon, fight_layers)], edge_strip(polygon.vertices[a], polygon.vertices[b], polygon.colors[a], polygon.colors[b], size))
		}
	}
	for layer in Polygon_Layer do art.edges[layer] = edges[layer][:]
}

// Whether the point `p`, the middle of polygon `own`'s edge, is inside another polygon
// that isn't see-through, in its sector: an edge between two polygons, not on the outside.
@(private = "file")
edge_covered :: proc(polymap: ^res.Poly_Map, own: int, p: [2]f32) -> bool {
	for index in res.polygons_near(polymap, p) {
		if int(index) == own do continue
		other := &polymap.polygons[index]
		if other.type not_in EDGE_SEE_THROUGH && res.point_in_polygon(p, other) do return true
	}
	return false
}

// The strip along the edge from `a` to `b`: the texture's width stretched by the edge's
// length over EDGE_LENGTH, its height across it, centred on it; each end in its corner's
// colour, a quarter see-through.
@(private = "file")
edge_strip :: proc(a, b: [2]f32, color_a, color_b: utils.Rgba, size: [2]f32) -> (edge: Map_Edge) {
	angle := math.atan2(b.y - a.y, b.x - a.x)
	along := [2]f32{math.cos(angle), math.sin(angle)} * size.x * utils.length(b - a) / EDGE_LENGTH
	across := [2]f32{-math.sin(angle), math.cos(angle)} * size.y / 2
	edge.corners = {a - across, a + along - across, a + along + across, a + across}
	color_a, color_b := color_a, color_b
	color_a.a = u8(f32(color_a.a) * EDGE_ALPHA)
	color_b.a = u8(f32(color_b.a) * EDGE_ALPHA)
	edge.colors = {color_a, color_b, color_b, color_a}
	return
}

// The edges drawn under the polygons of `layer`, as `look` has them.
@(private = "package")
draw_edges :: proc(art: ^Art, layer: Polygon_Layer, look: Map_Look) {
	if art.edge_texture.id == 0 do return
	map_shade_begin(art, look)
	defer map_shade_end(look)
	rlgl.SetTexture(art.edge_texture.id)
	for &edge in art.edges[layer] {
		rlgl.CheckRenderBatchLimit(4)
		rlgl.Begin(rlgl.QUADS)
		uvs := [4][2]f32{{0, 0}, {1, 0}, {1, 1}, {0, 1}}
		for k in 0 ..< 4 do vertex(edge.corners[k], uvs[k], map_corner(look, edge.colors[k]))
		rlgl.End()
	}
	rlgl.SetTexture(0)
}

// The props on one level, each its scenery image on a quad. Those whose image the mod
// hasn't are left out.
@(private = "package")
draw_scenery :: proc(art: ^Art, polymap: ^res.Poly_Map, level: res.Prop_Level) {
	for &prop in polymap.props {
		if prop.level != level || prop.scenery == 0 do continue
		corners := prop_corners(prop)
		color := prop.color
		color.a = prop.alpha // the original's: the prop's own alpha, whatever its colour's says
		draw_quad(
			art.scenery[prop.scenery - 1],
			{corners[0], corners[3], corners[2], corners[1]},
			{{0, 0}, {0, 1}, {1, 1}, {1, 0}},
			{color, color, color, color},
		)
	}
}

@(private = "file")
// Which layer a polygon is drawn in. In a fight map the Smash-style maps' Doesnt
// polygons are their backdrop art (castles, arena floors, decorations): they go in the
// Background layer so the gosteks are drawn above them and never hidden by them.
polygon_layer :: proc(polygon: res.Polygon, fight_layers := false) -> Polygon_Layer {
	if fight_layers && polygon.type == .Doesnt do return .Background
	#partial switch polygon.type {
	case .Background, .Background_Transition: return .Background
	}
	return .Terrain
}

// A prop's corners, clockwise from its top-left, as the original's GfxMat3Transform
// places them: the prop's position is its top-left, its size the map's width and height
// times the scale (not the image's own size), turned about a pivot one unit below the
// position.
@(private = "file")
prop_corners :: proc(prop: res.Prop) -> (corners: [4][2]f32) {
	w, h := f32(prop.width), f32(prop.height)
	c, s := math.cos(-prop.rotation), math.sin(-prop.rotation)
	pivot := [2]f32{prop.pos.x + s, prop.pos.y - c + 1}
	for local, i in ([4][2]f32{{0, 0}, {w, 0}, {w, h}, {0, h}}) {
		x, y := local.x * prop.scale.x, local.y * prop.scale.y
		corners[i] = pivot + {c * x - s * y, s * x + c * y}
	}
	return
}
