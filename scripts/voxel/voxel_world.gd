class_name VoxelWorld
extends Node3D
## Streams chunk columns around `focus`, generating and meshing them on worker threads.
## Holds the authoritative block data for loaded chunks and the edit deltas (mods) for the
## whole planet.

const Gen := preload("res://scripts/voxel/terrain_generator.gd")
const Mesher := preload("res://scripts/voxel/mesher.gd")
const CS := 16
const H := 128
const SECT := 8

signal block_changed(pos: Vector3i, old_id: int, new_id: int)


class Column:
	var key: Vector2i
	var blocks: PackedByteArray
	var meshes: Array = [null, null, null, null, null, null, null, null]
	var lights: Array = [[], [], [], [], [], [], [], []]
	var meshed := false
	var meshing := false
	var version := 0
	var dirty := {}


class TaskBox:
	## Isolated result container written exclusively by the worker thread and read on
	## the main thread only after WorkerThreadPool.wait_for_task_completion() returns.
	var out
	var dt := 0.0


var gen: Gen
var planet: Dictionary
var chunks: Dictionary = {}
var mods: Dictionary = {}
var radius := 6
var max_tasks := 3
var mesh_budget := 3
var focus := Vector3.ZERO
var lights_dirty := true

var mat_opaque: ShaderMaterial
var mat_cutout: ShaderMaterial
var mat_fluid: ShaderMaterial

var _kinds: PackedByteArray
var _tiles: PackedInt32Array
var _emis: PackedByteArray
var _lightr: PackedFloat32Array
var _solid: PackedByteArray
var _shapes: PackedByteArray

var _gen_pending: Dictionary = {}
var _gen_pool: Array = []
var _tasks: Array = []          # [{id, kind, key, version, box, gen}]
var _ready_meshes: Array = []
var _active := 0
var _center := Vector2i(1 << 30, 1 << 30)
var _want: Array = []
var _closing := false
var _paused := false
var stats := {"gen": 0, "mesh": 0, "gen_ms": 0.0, "mesh_ms": 0.0}


func setup(p: Dictionary, world_seed: int, saved_mods: Dictionary) -> void:
	planet = p
	gen = Gen.new(p, world_seed)
	mods = saved_mods
	_kinds = Reg.kind.duplicate()
	_tiles = Reg.face_tiles.duplicate()
	_emis = Reg.emissive.duplicate()
	_lightr = Reg.light_radius.duplicate()
	_solid = Reg.solid.duplicate()
	_shapes = Reg.shape.duplicate()
	var cores := OS.get_processor_count()
	# Cap workers on mobile to avoid thread contention & memory spikes on 8-core Android phones.
	# Each worker gets its own Gen instance (own FastNoiseLite/Dictionaries) so zero mutable
	# objects or mutexes are shared across threads.
	max_tasks = 2 if OS.has_feature("mobile") else clampi(cores - 2, 2, 4)
	_gen_pool.clear()
	for _i in max_tasks:
		_gen_pool.append(Gen.new(p, world_seed))
	mat_opaque = _mat("res://shaders/voxel_opaque.gdshader")
	mat_cutout = _mat("res://shaders/voxel_cutout.gdshader")
	mat_fluid = _mat("res://shaders/voxel_fluid.gdshader")


func _mat(path: String) -> ShaderMaterial:
	var m := ShaderMaterial.new()
	m.shader = load(path)
	m.set_shader_parameter("tiles", Reg.tile_array)
	return m


func materials() -> Array:
	return [mat_opaque, mat_cutout, mat_fluid]


func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_PAUSED:
		_paused = true
		_drain_tasks()
	elif what == NOTIFICATION_APPLICATION_RESUMED:
		_paused = false
	elif what == NOTIFICATION_PREDELETE:
		shutdown()


func _exit_tree() -> void:
	shutdown()


func _drain_tasks() -> void:
	for rec in _tasks:
		WorkerThreadPool.wait_for_task_completion(int(rec.id))
	_collect_finished(true)


func shutdown() -> void:
	if _closing and _tasks.is_empty():
		return
	_closing = true
	for rec in _tasks:
		WorkerThreadPool.wait_for_task_completion(int(rec.id))
	_tasks.clear()
	_ready_meshes.clear()
	_gen_pending.clear()
	_active = 0


# ------------------------------------------------------------------ streaming

func _process(_dt: float) -> void:
	if gen == null or _closing or _paused:
		return
	var c := Vector2i(floori(focus.x / CS), floori(focus.z / CS))
	if c != _center:
		_center = c
		_rebuild_want()
		_unload_far()
	_collect_finished(false)
	_schedule()


func _rebuild_want() -> void:
	_want.clear()
	var r := radius + 2
	for dz in range(-r, r + 1):
		for dx in range(-r, r + 1):
			if dx * dx + dz * dz <= r * r:
				_want.append(_center + Vector2i(dx, dz))
	_want.sort_custom(func(a: Vector2i, b: Vector2i) -> bool:
		return (a - _center).length_squared() < (b - _center).length_squared())


func _unload_far() -> void:
	var lim := (radius + 3) * (radius + 3)
	for key in chunks.keys():
		if (key - _center).length_squared() > lim:
			var col: Column = chunks[key]
			for m in col.meshes:
				if m != null:
					m.queue_free()
			chunks.erase(key)
			lights_dirty = true


func _neighbors_ready(key: Vector2i) -> bool:
	for dz in range(-1, 2):
		for dx in range(-1, 2):
			if not chunks.has(key + Vector2i(dx, dz)):
				return false
	return true


func _in_radius(key: Vector2i) -> bool:
	var d := key - _center
	return d.x * d.x + d.y * d.y <= radius * radius + 1


func _schedule() -> void:
	# 1) edits first (responsiveness), 2) initial meshes, 3) generation
	for key in _want:
		if _active >= max_tasks:
			return
		var col: Column = chunks.get(key)
		if col != null and col.meshed and not col.meshing and not col.dirty.is_empty() and _neighbors_ready(key):
			_start_mesh(col, PackedInt32Array(col.dirty.keys()))
	for key in _want:
		if _active >= max_tasks:
			return
		var col: Column = chunks.get(key)
		if col != null and not col.meshed and not col.meshing and _in_radius(key) and _neighbors_ready(key):
			_start_mesh(col, PackedInt32Array([0, 1, 2, 3, 4, 5, 6, 7]))
	for key in _want:
		if _active >= max_tasks or _gen_pool.is_empty():
			return
		if not chunks.has(key) and not _gen_pending.has(key):
			_gen_pending[key] = true
			var m: Dictionary = mods.get(key, {}).duplicate()
			var worker_gen: Gen = _gen_pool.pop_back()
			var box := TaskBox.new()
			_active += 1
			var tid := WorkerThreadPool.add_task(_task_gen.bind(box, key, m, worker_gen), false, "gen")
			_tasks.append({"id": tid, "kind": "gen", "key": key, "box": box, "gen": worker_gen})


func _start_mesh(col: Column, sections: PackedInt32Array) -> void:
	col.dirty.clear()
	col.meshing = true
	var cols := []
	var ext := []
	for dz in range(-1, 2):
		for dx in range(-1, 2):
			var n: Column = chunks[col.key + Vector2i(dx, dz)]
			# Duplicate each column's byte array so main-thread set_block() can never race
			# with a worker thread reading PackedByteArray CowData.
			cols.append(n.blocks.duplicate())
			if dx == 0 and dz == 0:
				continue
			for s in SECT:
				for l in n.lights[s]:
					var lp := Vector4(l.x + dx * CS + 1, l.y, l.z + dz * CS + 1, minf(15.0, floorf(l.w) + 3.0))
					if lp.x > -15 and lp.x < 33 and lp.z > -15 and lp.z < 33:
						ext.append(lp)
	var box := TaskBox.new()
	_active += 1
	var tid := WorkerThreadPool.add_task(_task_mesh.bind(box, cols, sections, ext, _kinds.duplicate(), _tiles.duplicate(), _emis.duplicate(), _lightr.duplicate(), _shapes.duplicate()), sections.size() < 8, "mesh")
	_tasks.append({"id": tid, "kind": "mesh", "key": col.key, "version": col.version, "box": box})


static func _task_gen(box: TaskBox, key: Vector2i, m: Dictionary, worker_gen: Gen) -> void:
	var t0 := Time.get_ticks_usec()
	box.out = worker_gen.generate_chunk(key.x, key.y, m)
	box.dt = (Time.get_ticks_usec() - t0) / 1000.0


static func _task_mesh(box: TaskBox, cols: Array, sections: PackedInt32Array, ext: Array, kinds: PackedByteArray, tiles: PackedInt32Array, emis: PackedByteArray, lightr: PackedFloat32Array, shapes: PackedByteArray) -> void:
	var t0 := Time.get_ticks_usec()
	var pd := Mesher.pad(cols)
	box.out = Mesher.mesh_sections(pd, sections, kinds, tiles, emis, lightr, ext, shapes)
	box.dt = (Time.get_ticks_usec() - t0) / 1000.0


func _collect_finished(all_done: bool) -> void:
	var keep := []
	for rec in _tasks:
		var id: int = rec.id
		if all_done or WorkerThreadPool.is_task_completed(id):
			if not all_done:
				WorkerThreadPool.wait_for_task_completion(id)
			_active -= 1
			var box: TaskBox = rec.box
			if rec.kind == "gen":
				_gen_pool.append(rec.gen)
				var key: Vector2i = rec.key
				_gen_pending.erase(key)
				stats.gen += 1
				stats.gen_ms += box.dt
				if _closing or (key - _center).length_squared() > (radius + 3) * (radius + 3):
					continue
				var col := Column.new()
				col.key = key
				col.blocks = box.out
				chunks[key] = col
			else:
				stats.mesh += 1
				stats.mesh_ms += box.dt
				if not _closing:
					_ready_meshes.append({"key": rec.key, "out": box.out})
		else:
			keep.append(rec)
	_tasks = keep
	if _closing:
		_ready_meshes.clear()
		return
	var n := mini(_ready_meshes.size(), mesh_budget)
	for i in n:
		var rec: Dictionary = _ready_meshes[i]
		var col: Column = chunks.get(rec.key)
		if col == null:
			continue
		col.meshing = false
		col.meshed = true
		for sec in rec.out:
			_apply_section(col, sec)
	_ready_meshes = _ready_meshes.slice(n)


func _apply_section(col: Column, sec: Dictionary) -> void:
	var s: int = sec.s
	if col.meshed and col.lights[s] != sec.lights:
		# lamps in this section changed: neighbours sample them for block light
		for dz in range(-1, 2):
			for dx in range(-1, 2):
				var n: Column = chunks.get(col.key + Vector2i(dx, dz))
				if n != null and n != col and n.meshed:
					for k in range(maxi(0, s - 1), mini(SECT, s + 2)):
						n.dirty[k] = true
	col.lights[s] = sec.lights
	lights_dirty = true
	var layers: Array = sec.layers
	var mesh := ArrayMesh.new()
	var mats := [mat_opaque, mat_cutout, mat_fluid]
	for l in 3:
		var arr: Array = layers[l]
		if arr.is_empty():
			continue
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
		mesh.surface_set_material(mesh.get_surface_count() - 1, mats[l])
	var mi: MeshInstance3D = col.meshes[s]
	if mesh.get_surface_count() == 0:
		if mi != null:
			mi.queue_free()
			col.meshes[s] = null
		return
	if mi == null:
		mi = MeshInstance3D.new()
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		mi.position = Vector3(col.key.x * CS, s * CS, col.key.y * CS)
		add_child(mi)
		col.meshes[s] = mi
	mi.mesh = mesh


func pending_work() -> int:
	return _active + _ready_meshes.size()


func loaded_ratio() -> float:
	var total := 0
	var done := 0
	for key in _want:
		if _in_radius(key):
			total += 1
			var c: Column = chunks.get(key)
			if c != null and c.meshed:
				done += 1
	return float(done) / maxf(total, 1)


# ------------------------------------------------------------------ blocks

func get_block(x: int, y: int, z: int) -> int:
	if y < 0:
		return 12
	if y >= H:
		return 0
	var col: Column = chunks.get(Vector2i(x >> 4, z >> 4))
	if col == null:
		return -1
	return col.blocks[y + H * ((x & 15) + CS * (z & 15))]


func is_solid(x: int, y: int, z: int) -> bool:
	var id := get_block(x, y, z)
	if id < 0:
		return true
	return _solid[id] == 1


func has_chunk_at(p: Vector3) -> bool:
	return chunks.has(Vector2i(floori(p.x) >> 4, floori(p.z) >> 4))


func column_top(x: int, z: int) -> int:
	var col: Column = chunks.get(Vector2i(x >> 4, z >> 4))
	if col == null:
		return -1
	var base := H * ((x & 15) + CS * (z & 15))
	for y in range(H - 1, -1, -1):
		if _solid[col.blocks[base + y]] == 1:
			return y
	return -1


func set_block(x: int, y: int, z: int, id: int) -> bool:
	if y < 1 or y >= H:
		return false
	var key := Vector2i(x >> 4, z >> 4)
	var col: Column = chunks.get(key)
	if col == null:
		return false
	var lx := x & 15
	var lz := z & 15
	var i := y + H * (lx + CS * lz)
	var old := col.blocks[i]
	if old == id:
		return false
	var old_top := column_top(x, z)
	col.blocks[i] = id
	col.version += 1
	if not mods.has(key):
		mods[key] = {}
	mods[key][i] = id
	var s := y >> 4
	var secs := [s]
	# light flood-fill reaches up to 15 blocks: refresh the sections above and below too
	if s > 0:
		secs.append(s - 1)
	if s < SECT - 1:
		secs.append(s + 1)
	if y >= old_top:
		# column top changed: sky light below may change
		for k in range(0, s + 1):
			if not secs.has(k):
				secs.append(k)
	var dxs := [0]
	var dzs := [0]
	var reach := 1
	if Reg.light_radius[id] > 0.0 or Reg.light_radius[old] > 0.0 or Reg.emissive[id] == 1 or Reg.emissive[old] == 1:
		reach = 13
	if lx < reach:
		dxs.append(-1)
	if lx > 15 - reach:
		dxs.append(1)
	if lz < reach:
		dzs.append(-1)
	if lz > 15 - reach:
		dzs.append(1)
	for dx in dxs:
		for dz in dzs:
			var n: Column = chunks.get(key + Vector2i(dx, dz))
			if n != null:
				for k in secs:
					n.dirty[k] = true
	if Reg.light_radius[id] > 0.0 or Reg.light_radius[old] > 0.0:
		lights_dirty = true
	block_changed.emit(Vector3i(x, y, z), old, id)
	return true


## DDA voxel raycast. Returns {} on miss or {pos, normal, id}.
func raycast(origin: Vector3, dir: Vector3, max_dist: float, include_fluid := false) -> Dictionary:
	dir = dir.normalized()
	var p := Vector3i(floori(origin.x), floori(origin.y), floori(origin.z))
	var step := Vector3i(signi(int(signf(dir.x))), signi(int(signf(dir.y))), signi(int(signf(dir.z))))
	var t_max := Vector3.ZERO
	var t_delta := Vector3.ZERO
	for a in 3:
		if dir[a] != 0.0:
			var nb := float(p[a] + (1 if step[a] > 0 else 0))
			t_max[a] = (nb - origin[a]) / dir[a]
			t_delta[a] = absf(1.0 / dir[a])
		else:
			t_max[a] = INF
			t_delta[a] = INF
	var normal := Vector3i.ZERO
	var t := 0.0
	while t <= max_dist:
		var id := get_block(p.x, p.y, p.z)
		if id > 0:
			var k := _kinds[id]
			if k != Mesher.K_FLUID or include_fluid:
				return {"pos": p, "normal": normal, "id": id, "dist": t}
		var a := 0
		if t_max.y < t_max[a]:
			a = 1
		if t_max.z < t_max[a]:
			a = 2
		t = t_max[a]
		t_max[a] += t_delta[a]
		p[a] += step[a]
		normal = Vector3i.ZERO
		normal[a] = -step[a]
	return {}


func nearest_lights(pos: Vector3, count: int) -> Array:
	var found := []
	var c := Vector2i(floori(pos.x) >> 4, floori(pos.z) >> 4)
	for dz in range(-2, 3):
		for dx in range(-2, 3):
			var col: Column = chunks.get(c + Vector2i(dx, dz))
			if col == null:
				continue
			var o := Vector3(col.key.x * CS, 0, col.key.y * CS)
			for s in SECT:
				for l in col.lights[s]:
					var wp := Vector3(l.x, l.y, l.z) + o
					found.append([wp.distance_squared_to(pos), Vector4(wp.x, wp.y, wp.z, l.w)])
	found.sort_custom(func(a: Array, b: Array) -> bool: return a[0] < b[0])
	var out := []
	for i in mini(count, found.size()):
		out.append(found[i][1])
	return out
