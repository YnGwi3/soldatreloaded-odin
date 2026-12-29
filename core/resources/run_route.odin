package resources

import "core:encoding/json"
import "core:log"
import "core:strings"

import "../utils"

// A run course: the ordered points a runner must pass for one map and one run mode.
// The first point is the start and the last the finish; the ones between are numbered
// checkpoints. The file is data/routes/<map>.<mode>.json, with mode "run" or "rope".
// The map itself is never changed: the course is a separate, versioned asset.

Run_Route :: struct {
	map_name: string,
	mode:     string,
	revision: i32,
	radius:   f32,
	points:   []utils.Vec2,
}

@(private = "file")
Run_Route_Point :: struct {
	x: f32,
	y: f32,
}

@(private = "file")
Run_Route_File :: struct {
	format:   i32,
	map_name: string `json:"map"`,
	mode:     string,
	revision: i32,
	radius:   f32,
	points:   []Run_Route_Point,
}

run_route_path :: proc(data_dir, map_name, mode: string) -> string {
	return utils.temp_path(data_dir, "routes", strings.concatenate({map_name, ".", mode, ".json"}, context.temp_allocator))
}

// Whether `map_name` has the route for `mode`.
run_route_available :: proc(data_dir, map_name, mode: string) -> bool {
	return utils.file_exists(run_route_path(data_dir, map_name, mode))
}

// The route for `map_name` and `mode`, loaded from the install's data folder. False,
// with the reason logged, when it is missing or malformed. A route with fewer than two
// points, no positive revision, or points too close to their neighbours is refused.
run_route_load :: proc(data_dir, map_name, mode: string, allocator := context.allocator) -> (route: Run_Route, ok: bool) {
	path := run_route_path(data_dir, map_name, mode)
	data, read := utils.read_file(path, context.temp_allocator)
	if !read {
		log.warnf("run route: %s is missing", path)
		return
	}
	file: Run_Route_File
	if err := json.unmarshal(data, &file, allocator = context.temp_allocator); err != nil {
		log.errorf("run route: %s isn't valid: %v", path, err)
		return
	}
	if file.format != 1 {
		log.errorf("run route: %s has unsupported format %d", path, file.format)
		return
	}
	if !strings.equal_fold(file.map_name, map_name) {
		log.errorf("run route: %s names map %q, not %q", path, file.map_name, map_name)
		return
	}
	if !strings.equal_fold(file.mode, mode) {
		log.errorf("run route: %s names mode %q, not %q", path, file.mode, mode)
		return
	}
	if file.revision < 1 || file.revision > 65535 {
		log.errorf("run route: %s has invalid revision %d", path, file.revision)
		return
	}
	if file.radius < 1 || file.radius > 200 {
		log.errorf("run route: %s has invalid radius %v", path, file.radius)
		return
	}
	if len(file.points) < 2 {
		log.errorf("run route: %s needs a start and a finish", path)
		return
	}
	points := make([]utils.Vec2, len(file.points), allocator)
	for point, i in file.points {
		points[i] = {point.x, point.y}
		if abs(point.x) >= 2_000_000 || abs(point.y) >= 2_000_000 {
			log.errorf("run route: %s point %d is out of the map", path, i + 1)
			delete(points, allocator)
			return
		}
		if i > 0 {
			a, b := points[i - 1], points[i]
			dx, dy := b.x - a.x, b.y - a.y
			if dx * dx + dy * dy < file.radius * file.radius {
				log.errorf("run route: %s points %d and %d are too close", path, i, i + 1)
				delete(points, allocator)
				return
			}
		}
	}
	route = {
		map_name = strings.clone(file.map_name, allocator),
		mode     = strings.clone(file.mode, allocator),
		revision = file.revision,
		radius   = file.radius,
		points   = points,
	}
	ok = true
	return
}

run_route_destroy :: proc(route: ^Run_Route, allocator := context.allocator) {
	delete(route.map_name, allocator)
	delete(route.mode, allocator)
	delete(route.points, allocator)
	route^ = {}
}
