## ship_controller.gd
##
## 個々の Ship の表示・移動補間・各種ビジュアルエフェクトを担当する。
##
## 矢印の種類:
##   緑   : 速度ベクトル（大きさ ∝ speed）
##   橙   : 推力方向ベクトル（固定長・thrust が設定されている間だけ表示）
##
## エフェクト:
##   白フラッシュ : ロックオン選択時
##   赤フラッシュ : ダメージ被弾時
##   シアン枠線  : ロック中（点滅）
##   シアン枠線  : ロック完了（常時点灯）
##   爆発リング  : 破壊時

extends Node3D

# ── 設定 ─────────────────────────────────────────────────────────────────────

const LERP_SPEED      : float = 8.0
const VEL_VIS_SCALE   : float = 4.0
const THRUST_VIS_LEN  : float = 350.0

## ロック枠線のサイズ（Godot units、破壊エフェクトの膨張リング起点に使用）
const LOCK_RING_RADIUS: float = 250.0

## ロック中/ロック完了インジケーターの画面上サイズ。
const LOCK_RING_PIXEL_SIZE: float = 0.0015

# ── 内部状態 ─────────────────────────────────────────────────────────────────

var ship_id       : int     = 0
var _velocity     : Vector3 = Vector3.ZERO  ## Godot 座標系の速度（VelocityChanged から）
var _is_init      : bool    = false
var _is_player    : bool    = false
var _thrust_dir   : Vector3 = Vector3.ZERO
var _motion       := ShipMotion.new()
var _motion_ready : bool    = false

## ロック状態: "none" / "locking" / "locked"
var _lock_state   : String  = "none"
var _lock_blink_t : float   = 0.0  ## 点滅タイマー

# Player arrows share immutable line geometry; only their transforms change.
static var _arrow_shaft_mesh: ArrayMesh
static var _arrow_head_mesh: ArrayMesh
var _vel_instance: Node3D = null
var _thr_instance: Node3D = null

# ロック枠線（シアン、fixed_size ビルボード -- BillboardRing 参照）
var _lock_instance: Sprite3D = null

# ── ライフサイクル ────────────────────────────────────────────────────────────

func _ready() -> void:
	## 全 Ship に枠線インジケーターを生成（非表示で待機）
	_lock_instance = BillboardRing.build(Color(0.0, 1.0, 1.0), LOCK_RING_PIXEL_SIZE)  ## シアン
	add_child(_lock_instance)
	_lock_instance.visible = false

const TICKS_PER_SEC    : float = 10.0  ## Server tick rate
const ROT_THRESHOLD_SQ : float = 0.02  ## Min speed² before rotating (Godot units²/frame²)
const ROT_SPEED        : float = 4.0   ## Slerp speed toward velocity direction

func _process(delta: float) -> void:
	if not _is_init:
		return

	if not _motion_ready:
		return

	## Rust selects the motion mode and visibility; this adapter paints the result.
	_motion.advance(delta * TICKS_PER_SEC)
	_velocity = _motion.render_velocity()
	var predicted_pos := _motion.render_position()
	visible = _motion.render_visible()
	position = predicted_pos

	## Rotate the ship to face its velocity direction.
	## The Hull mesh tip is in local -Z after its -90° X rotation, which
	## aligns with Node3D.look_at() convention (-Z = forward).
	if _velocity.length_squared() > ROT_THRESHOLD_SQ:
		var vel_dir := _velocity.normalized()
		var up      := Vector3.UP if absf(vel_dir.dot(Vector3.UP)) < 0.95 else Vector3.RIGHT
		var target  := Basis.looking_at(vel_dir, up)
		basis        = basis.slerp(target, minf(delta * ROT_SPEED, 1.0))

	## Player indicators: transform world-space directions to local space
	## so they draw correctly even after the root node has rotated.
	if _is_player:
		var inv := basis.transposed()  ## Inverse of an orthonormal basis
		var local_vel := inv * _velocity
		_update_arrow(_vel_instance, local_vel, local_vel.length() * VEL_VIS_SCALE)
		_update_arrow(_thr_instance, inv * _thrust_dir, THRUST_VIS_LEN)

	_update_lock_indicator(delta)

# ── 公開 API ──────────────────────────────────────────────────────────────────

## server_pos remains an absolute f64 position until ShipMotion subtracts the
## floating origin and narrows the final render position to Vector3.
func initialize(
	id: int,
	server_pos: PackedFloat64Array,
	world_origin: PackedFloat64Array
) -> void:
	ship_id    = id
	_motion_ready = _motion.configure_dead_reckoning(
		500.0, 10_000_000.0, 0.3, server_pos, Vector3.ZERO, 0)
	if not _motion_ready or world_origin.size() != 3:
		_motion_ready = false
		return
	_motion.rebase_to_components(world_origin[0], world_origin[1], world_origin[2])
	position   = _motion.render_position()
	_velocity  = Vector3.ZERO
	_is_init   = true
	visible    = true
	_motion_ready = true

## Seed the Rust motion surface with the server's fitted movement profile.
## All positions and velocities remain in server space until frame sampling.
func configure_motion(
	max_speed: float,
	mass: float,
	inertia_modifier: float,
	server_pos: PackedFloat64Array,
	server_vel: Vector3,
	tick: int = 0
) -> void:
	_motion_ready = _motion.configure_dead_reckoning(
		max_speed,
		mass,
		inertia_modifier,
		server_pos,
		server_vel,
		tick)
	if not _motion_ready:
		return
	position   = _motion.render_position()
	_velocity  = _motion.render_velocity()

## VelocityChanged イベントで速度を更新する（ADR-0008）。
## server_vel はサーバー座標系の速度ベクトル（units/tick）。
func set_velocity(server_vel: Vector3, tick: int = 0) -> bool:
	if not _motion_ready or not _motion.set_velocity(server_vel, tick):
		return false
	_velocity = _motion.render_velocity()
	return true

## Snap the ship to an absolute server-space position (jump-gate teleport or
## warp-arrival snap).
func update_target(server_pos: PackedFloat64Array, tick: int = 0) -> void:
	reset_motion(server_pos, Vector3.ZERO, tick)

## The only presentation seam that applies a floating-origin rebase. The Rust
## motion surface updates its origin and returns the new render frame.
func apply_origin_rebase(new_origin: PackedFloat64Array) -> void:
	if _motion_ready:
		_motion.rebase_to_components(new_origin[0], new_origin[1], new_origin[2])
		position = _motion.render_position()

func set_as_player() -> void:
	_is_player = true
	if _motion_ready:
		_motion.set_locally_controlled(true)
	if _vel_instance == null:
		_vel_instance = _make_arrow(Color(0.0, 1.0, 0.4))
		_thr_instance = _make_arrow(Color(1.0, 0.55, 0.0))

## Undo set_as_player() when a different ship becomes the piloted one
## (ADR-0037 SelectActiveShip/Disembark/Assemble). Retire both arrow nodes;
## their shared meshes remain available for the next player ship.
func clear_as_player() -> void:
	if _motion_ready:
		_motion.set_locally_controlled(false)
	_is_player = false
	if _vel_instance != null:
		_vel_instance.hide()
		_vel_instance.queue_free()
		_vel_instance = null
	if _thr_instance != null:
		_thr_instance.hide()
		_thr_instance.queue_free()
		_thr_instance = null

## Apply local prediction input for a MoveCommand.
func set_thrust_direction(godot_dir: Vector3) -> void:
	_thrust_dir = godot_dir.normalized() if godot_dir.length_squared() > 0.0 else Vector3.ZERO
	if _motion_ready:
		if _thrust_dir.length_squared() > 0.0:
			_motion.set_thrust_direction(_thrust_dir)
		else:
			_motion.clear_input()

## Apply local prediction input for a StopCommand.
func set_braking() -> void:
	_thrust_dir = Vector3.ZERO
	if _motion_ready:
		_motion.set_braking()

## Reconcile normal flight to an authoritative state without discarding local
## input. The Rust module ignores stale ticks.
func reconcile_motion(server_pos: PackedFloat64Array, server_vel: Vector3, tick: int) -> void:
	if not _motion_ready:
		return
	## ShipMotion keeps the authoritative base and selects the correction policy
	## for both local prediction and remote dead reckoning. Writing position here
	## would bypass that policy; _process applies the next render frame.
	if not _motion.reconcile(server_pos, server_vel, tick):
		return
	_velocity = _motion.render_velocity()

## Reset prediction at a discontinuity such as warp arrival or docking.
func reset_motion(server_pos: PackedFloat64Array, server_vel: Vector3, tick: int) -> void:
	_thrust_dir = Vector3.ZERO
	if _motion_ready:
		_motion.reset(server_pos, server_vel, tick)
		position  = _motion.render_position()
		_velocity = _motion.render_velocity()

## Enter the explicit docked state. The Rust track owns the zero-velocity and
## no-integration invariant and the adapter applies its render frame.
func dock_motion(server_pos: PackedFloat64Array, tick: int) -> bool:
	if _motion_ready and not _motion.dock(server_pos, tick):
		return false
	position = _motion.render_position()
	_velocity = _motion.render_velocity()
	_thrust_dir = Vector3.ZERO
	return true

## Leave the explicit docked state; Rust retains the current control role.
func undock_motion(server_pos: PackedFloat64Array, server_vel: Vector3, tick: int) -> bool:
	if _motion_ready and not _motion.undock(server_pos, server_vel, tick):
		return false
	position  = _motion.render_position()
	_velocity = _motion.render_velocity()
	_thrust_dir = Vector3.ZERO
	return true

func get_speed_server() -> float:
	return _motion.server_speed()

## Godot-space speed in render units per tick. Used by main.gd
## to drive the warp-tunnel overlay (ADR-0029 lore pass).
func get_speed_godot() -> float:
	return _motion.render_speed()

## Godot-space velocity used by screen-space effects such as the warp tunnel.
func get_velocity_godot() -> Vector3:
	return _motion.render_velocity() if _motion_ready else _velocity

## Server-space form of the bounded render track used by floating-origin logic.
func server_position() -> PackedFloat64Array:
	return _motion.server_position()


## Continuous server-space observer position for direction-only world effects.
## It advances at true warp speed while the ship mesh stays bounded.
func world_presentation_position() -> PackedFloat64Array:
	return _motion.world_presentation_position()

## ロック状態を設定する。
## state: "none" / "locking" / "locked"
func set_lock_state(state: String) -> void:
	_lock_state   = state
	_lock_blink_t = 0.0
	if _lock_instance != null:
		_lock_instance.modulate.a = 1.0  ## reset breathing alpha from a previous "locked" phase
	_lock_instance.visible = (state != "none")

## ロックオン選択時に一瞬白く光らせる（視覚フィードバック）。
func flash_lock_indicator() -> void:
	_flash_hull(Color(1.0, 1.0, 1.0), Color(1.0, 1.0, 1.0), 0.15)

## ダメージ被弾時に赤くフラッシュさせる。
func flash_damage() -> void:
	_flash_hull(Color(1.0, 0.1, 0.1), Color(1.0, 0.0, 0.0), 0.1)

func flash_repair() -> void:
	_flash_hull(Color(0.15, 1.0, 0.45), Color(0.0, 1.0, 0.25), 0.12)

## 破壊エフェクト（膨張リング）を再生して自分自身を削除する。
func play_destroy_effect() -> void:
	## Hull を非表示にして爆発リングだけ残す
	var hull: MeshInstance3D = get_node_or_null("Hull") as MeshInstance3D
	if hull != null:
		hull.visible = false
	var light: OmniLight3D = get_node_or_null("EngineLight") as OmniLight3D
	if light != null:
		light.visible = false
	var glow: MeshInstance3D = get_node_or_null("EngineGlow") as MeshInstance3D
	if glow != null:
		glow.visible = false
	_lock_instance.visible = false

	## 膨張するリングを描画しながらフェードアウト
	var ring_inst: MeshInstance3D = _make_line_indicator(Color(1.0, 0.5, 0.0))
	var ring_mesh: ImmediateMesh  = ring_inst.mesh as ImmediateMesh
	var ring_mat : Material = ring_inst.get_surface_override_material(0)

	var elapsed: float = 0.0
	var duration: float = 0.6
	while elapsed < duration:
		elapsed += get_process_delta_time()
		var t    : float = elapsed / duration
		var r    : float = LOCK_RING_RADIUS * (1.0 + t * 6.0)
		var alpha: float = 1.0 - t
		if ring_mat is StandardMaterial3D:
			(ring_mat as StandardMaterial3D).albedo_color.a              = alpha
			(ring_mat as StandardMaterial3D).emission_energy_multiplier  = (1.0 - t) * 4.0
		_draw_ring(ring_mesh, r)
		await get_tree().process_frame

	queue_free()

# ── ロック枠線の更新 ──────────────────────────────────────────────────────────

func _update_lock_indicator(delta: float) -> void:
	if _lock_state == "none" or _lock_instance == null:
		return

	_lock_blink_t += delta

	if _lock_state == "locking":
		## 点滅: 0.4 秒周期
		_lock_instance.visible = (fmod(_lock_blink_t, 0.4) < 0.2)
	elif _lock_state == "locked":
		## 常時点灯 + ブリージング（じんわり明滅、alpha で表現）
		_lock_instance.visible = true
		_lock_instance.modulate.a = clampf(0.55 + sin(_lock_blink_t * 3.0) * 0.45, 0.0, 1.0)

# ── ハルフラッシュ共通処理 ───────────────────────────────────────────────────

func _flash_hull(color: Color, emission: Color, duration: float) -> void:
	var hull: MeshInstance3D = get_node_or_null("Hull") as MeshInstance3D
	if hull == null:
		return
	var orig_mat: Material = hull.get_surface_override_material(0)
	var flash_mat := StandardMaterial3D.new()
	flash_mat.albedo_color               = color
	flash_mat.emission_enabled           = true
	flash_mat.emission                   = emission
	flash_mat.emission_energy_multiplier = 6.0
	flash_mat.shading_mode               = BaseMaterial3D.SHADING_MODE_UNSHADED
	hull.set_surface_override_material(0, flash_mat)
	await get_tree().create_timer(duration).timeout
	if is_instance_valid(hull):
		hull.set_surface_override_material(0, orig_mat)

# ── リング描画 ────────────────────────────────────────────────────────────────

func _draw_ring(mesh: ImmediateMesh, radius: float) -> void:
	mesh.clear_surfaces()
	mesh.surface_begin(Mesh.PRIMITIVE_LINES)
	var segments: int = 24
	for i: int in segments:
		var a0: float = (i       as float) / segments * TAU
		var a1: float = ((i + 1) as float) / segments * TAU
		mesh.surface_add_vertex(Vector3(cos(a0) * radius, 0.0, sin(a0) * radius))
		mesh.surface_add_vertex(Vector3(cos(a1) * radius, 0.0, sin(a1) * radius))
	mesh.surface_end()

# ── 矢印描画 ──────────────────────────────────────────────────────────────────

## The old arrow had a shaft of length L and a four-wing head of size
## min(0.2 L, 80). Independent transforms preserve both, including the cap.
static func _update_arrow(arrow: Node3D, dir: Vector3, length: float) -> void:
	if arrow == null:
		return
	arrow.visible = length >= 0.5 and dir.length_squared() >= 0.001
	if not arrow.visible:
		return
	var unit := dir.normalized()
	var ref := Vector3.UP if absf(unit.dot(Vector3.UP)) < 0.9 else Vector3.RIGHT
	var perp := unit.cross(ref).normalized()
	arrow.basis = Basis(perp, unit.cross(perp), unit)
	var shaft := arrow.get_child(0) as MeshInstance3D
	var head := arrow.get_child(1) as MeshInstance3D
	shaft.scale = Vector3(1.0, 1.0, length)
	head.position = Vector3.BACK * length
	head.scale = Vector3.ONE * minf(length * 0.2, 80.0)


static func _line_mesh(vertices: PackedVector3Array) -> ArrayMesh:
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_LINES, arrays)
	return mesh


func _make_arrow(color: Color) -> Node3D:
	if _arrow_shaft_mesh == null:
		_arrow_shaft_mesh = _line_mesh(PackedVector3Array([Vector3.ZERO, Vector3.BACK]))
		var vertices := PackedVector3Array()
		for wing: Vector3 in [Vector3.RIGHT, Vector3.UP, Vector3.LEFT, Vector3.DOWN]:
			vertices.append(Vector3.ZERO)
			vertices.append(wing - Vector3.BACK * 2.0)
		_arrow_head_mesh = _line_mesh(vertices)
	var arrow := Node3D.new()
	arrow.visible = false
	var material := _indicator_material(color)
	for mesh: ArrayMesh in [_arrow_shaft_mesh, _arrow_head_mesh]:
		var instance := MeshInstance3D.new()
		instance.mesh = mesh
		instance.material_override = material
		arrow.add_child(instance)
	add_child(arrow)
	return arrow


func _make_line_indicator(color: Color) -> MeshInstance3D:
	var imesh := ImmediateMesh.new()
	var inst  := MeshInstance3D.new()
	inst.mesh = imesh
	inst.material_override = _indicator_material(color)
	add_child(inst)
	return inst


static func _indicator_material(color: Color) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color               = color
	mat.emission_enabled           = true
	mat.emission                   = color
	mat.emission_energy_multiplier = 3.0
	mat.shading_mode               = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.vertex_color_use_as_albedo = false
	mat.cull_mode                  = BaseMaterial3D.CULL_DISABLED
	return mat
