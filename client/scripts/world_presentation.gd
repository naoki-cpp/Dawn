## world_presentation.gd
##
## Client-side world presentation policy for one play session. This module owns
## the visual side effects that remain after state lives in WorldSession and
## interaction policy lives in WorldInteraction: floating-origin rebases,
## navigation-marker placement, sky/sun updates, warp-tunnel intensity, and
## player-ship presentation setup.
class_name WorldPresentation
extends Node

const NavigationMarkerRendererScript = preload("res://scripts/navigation_marker_renderer.gd")
const SkyBackgroundScript = preload("res://scripts/sky_background.gd")
const SolarProminencesScript = preload("res://scripts/solar_prominences.gd")
const StellarSource = preload("res://scripts/stellar_source.gd")

const WARP_TUNNEL_THRESHOLD : float = 2_000.0
const WARP_TUNNEL_FADE_IN_RATE : float = 3.0
const WARP_TUNNEL_FADE_OUT_RATE : float = 0.5
const WARP_TUNNEL_MAX_VISUAL_DELTA : float = 0.1
const WARP_TUNNEL_FOV_BOOST : float = 7.0
## Aerial perspective: distant objects wash toward the background colour, which
## is a depth cue no amount of star tuning provides. Distances are the ones
## EVE's Tr2PPFogEffect uses (2 km / 120 km), in server metres, converted with
## the same render scale every other transform uses.
const FOG_BEGIN_METRES : float = 5_000.0
const FOG_END_METRES : float = 120_000.0

var _world: RefCounted = null
var _session: RefCounted = null
var _ships: Dictionary = {}
var _bodies: Array = []
var _camera: Camera3D = null
var _warp_tunnel: ColorRect = null
var _gates_root: Node3D = null
var _bodies_root: Node3D = null
var _stellar_mat: ShaderMaterial = null
var _stellar_disc: MeshInstance3D = null
var _sun_flare: CompositorEffect = null
var _prominences: SolarProminencesScript = null
var _background: SkyBackground = null
var _directional_light: DirectionalLight3D = null
var _player_material: StandardMaterial3D = null
var _tactical_overlay: Node3D = null
## The ship currently wearing the player material/indicators, so
## attach_player_ship() can revert it when the active ship switches to a
## different one (ADR-0037 SelectActiveShip/Disembark/Assemble) instead of
## leaving a stale player-colored ship behind.
var _player_ship: Node3D = null
var _camera_base_fov: float = 60.0
var _warp_tunnel_amount: float = 0.0


func _ready() -> void:
	# Ship presentation runs first; main keeps HUD/proximity after this owner.
	process_priority = 10


func _process(delta: float) -> void:
	if _session == null:
		if _camera != null and _camera.has_method("update_view"):
			_camera.call("update_view", delta)
		if _background != null:
			_background.update_frame(_camera)
		return
	_refresh_frame(delta, _session.call("player_ship_id") as int)


func build(
	parent: Node,
	camera: Camera3D,
	warp_tunnel: ColorRect,
	gates_root: Node3D,
	bodies_root: Node3D,
	world: RefCounted,
	session: RefCounted,
	ships: Dictionary,
	bodies: Array,
	directional_light: DirectionalLight3D = null
) -> void:
	_camera = camera
	_warp_tunnel = warp_tunnel
	_gates_root = gates_root
	_bodies_root = bodies_root
	_world = world
	_session = session
	_ships = ships
	_bodies = bodies
	_directional_light = directional_light
	if _camera != null:
		_camera_base_fov = _camera.fov
	_build_player_material()
	_setup_space_environment(parent)


func _render_scale() -> float:
	return _world.call("render_scale") as float


func _refresh_frame(delta: float, player_ship_id: int) -> void:
	_maybe_rebase_origin(player_ship_id, _ships)
	var velocity := _update_camera_for_motion(delta, player_ship_id, _ships)
	if _background != null:
		_background.update_frame(_camera)
	var star := _find_star(_bodies)
	var observer := PackedFloat64Array()
	if _world != null and player_ship_id >= 0 and _ships.has(player_ship_id):
		observer = _ship_server_position(_ships[player_ship_id] as Node3D)
	var stellar_projection: CelestialSunProjection = null
	if star != null:
		stellar_projection = CelestialProjection.sun(observer, star.position, star.radius)
	_update_position_markers(_bodies_root, "nav_pos", player_ship_id, _ships,
		star.body_id if star != null else -1, stellar_projection)
	_update_position_markers(_gates_root, "nav_pos", player_ship_id, _ships)
	_update_sun_direction(player_ship_id, _ships, _bodies, star, observer, stellar_projection)
	if _warp_tunnel != null:
		_warp_tunnel.call("set_intensity", _warp_tunnel_amount)
		if _warp_tunnel_amount > 0.0 and _camera != null:
			_warp_tunnel.call("set_motion", velocity, _camera.global_basis, _camera.fov)


func update_stellar_view(direction: Vector3, color: Vector3, angular_radius: float,
		stellar_radius: float = StellarSource.SOLAR_RADIUS_M, source_scale: float = 1.0,
		planet_occluders := PackedVector4Array()) -> void:
	if _stellar_mat == null:
		return
	if _prominences != null:
		_prominences.update_view(_camera, direction, angular_radius)
	if _background != null:
		_background.set_stellar_disc(direction, angular_radius)
	_stellar_mat.set_shader_parameter("sun_direction", direction)
	_stellar_mat.set_shader_parameter("sun_radius_m", stellar_radius)
	_stellar_mat.set_shader_parameter("sun_active", 1.0)
	if _stellar_disc != null:
		_stellar_disc.visible = true
	_stellar_mat.set_shader_parameter("sun_color", color)
	_stellar_mat.set_shader_parameter("sun_radiance", StellarSource.SURFACE_RADIANCE * source_scale)
	_stellar_mat.set_shader_parameter("sun_angular_radius", angular_radius)
	_update_sun_flare(direction, color, angular_radius, source_scale, planet_occluders)


func respawn_navigation_markers(
	gates: Array,
	bodies: Array,
	stations: Array,
	clear_navigation_selection: Callable
) -> void:
	if _background != null:
		_background.request_background()
	if _gates_root != null:
		NavigationMarkerRendererScript.spawn_gate_markers(
			_gates_root, gates, _render_scale(), Callable(_world, "to_godot_components"))
	if _bodies_root == null:
		return
	clear_navigation_selection.call()
	NavigationMarkerRendererScript.spawn_body_markers(
		_bodies_root, bodies, _render_scale(), Callable(_world, "to_godot_components"))
	NavigationMarkerRendererScript.spawn_station_markers(
		_bodies_root, stations, _render_scale(), Callable(_world, "to_godot_components"))


func apply_origin_rebase_components(
	new_origin: PackedFloat64Array,
	keep_player_fixed: bool,
	ships: Dictionary
) -> void:
	if _world == null:
		return
	var shift: Vector3 = _world.call(
		"rebase_to_components", new_origin[0], new_origin[1], new_origin[2]) as Vector3
	for id: int in ships:
		var ship := ships[id] as Node3D
		if ship.has_method("apply_origin_rebase"):
			## Every track must adopt the same absolute origin, including the
			## player track. The new render frame keeps the player fixed when the
			## caller selected keep_player_fixed.
			ship.call("apply_origin_rebase", new_origin)
	if not keep_player_fixed and _camera != null:
		_camera.call("apply_origin_rebase", shift)


func attach_player_ship(ship: Node3D, weapon_range: float, weapon_falloff: float) -> void:
	if ship == null:
		return
	## Revert the previously-piloted ship (if any, and if it isn't the same
	## one) instead of leaving it with the player material/velocity-thrust
	## indicators forever -- regression: switching active ship left the old
	## ship permanently player-colored.
	if _player_ship != ship:
		detach_player_ship()
	_player_ship = ship
	_apply_player_material(ship)
	ship.call("set_as_player")
	if _camera != null:
		_camera.call("set_target", ship)
	if _tactical_overlay != null:
		_tactical_overlay.queue_free()
	var overlay_script: GDScript = load("res://scripts/tactical_overlay.gd") as GDScript
	if overlay_script != null:
		_tactical_overlay = Node3D.new()
		_tactical_overlay.set_script(overlay_script)
		ship.add_child(_tactical_overlay)
		update_tactical_overlay_ranges(weapon_range, weapon_falloff)


## Revert the tracked player ship's material/velocity-thrust indicators and
## forget it, without attaching a replacement -- the caller has no active
## ship at all (ADR-0037 Disembark, or the active ship despawned). Idempotent
## when there's no tracked ship, or it's already been freed. Camera framing
## is left untouched: staying on the last-piloted ship's position is a
## reasonable default for "no ship to fly" rather than snapping away.
func detach_player_ship() -> void:
	if _player_ship != null and is_instance_valid(_player_ship):
		_clear_player_material(_player_ship)
		_player_ship.call("clear_as_player")
	_player_ship = null


func update_tactical_overlay_ranges(weapon_range: float, weapon_falloff: float) -> void:
	if _tactical_overlay == null:
		return
	_tactical_overlay.call("set_ranges", weapon_range * _render_scale(), weapon_falloff * _render_scale())


func toggle_tactical_overlay() -> void:
	if _tactical_overlay != null:
		_tactical_overlay.call("toggle_visible")


static func next_warp_tunnel_amount(
	current: float,
	speed_godot: float,
	delta: float,
	threshold: float = WARP_TUNNEL_THRESHOLD,
	fade_in_rate: float = WARP_TUNNEL_FADE_IN_RATE,
	fade_out_rate: float = WARP_TUNNEL_FADE_OUT_RATE
) -> float:
	var target := 1.0 if speed_godot > threshold else 0.0
	if target > current:
		return lerpf(current, target, clampf(delta * fade_in_rate, 0.0, 1.0))
	var visual_delta := clampf(delta, 0.0, WARP_TUNNEL_MAX_VISUAL_DELTA)
	return move_toward(current, target, visual_delta * fade_out_rate)


## Direction from the star toward the illuminated scene. `sun_direction` is
## the opposite direction (observer -> star), so the light ray must be
## reversed before orienting DirectionalLight3D.
static func star_light_ray(sun_direction: Vector3) -> Vector3:
	if sun_direction.length_squared() <= 0.000001:
		return Vector3.FORWARD
	return -sun_direction.normalized()


static func light_up_axis(light_ray: Vector3) -> Vector3:
	return Vector3.RIGHT if absf(light_ray.dot(Vector3.UP)) > 0.95 else Vector3.UP


static func _find_star(bodies: Array) -> CelestialBodyRecord:
	for entry: Variant in bodies:
		var body: CelestialBodyRecord = entry as CelestialBodyRecord
		if body.kind == "Star":
			return body
	return null


func _update_position_markers(root: Node3D, meta_key: String, player_ship_id: int,
		ships: Dictionary, selected_star_id: int = -1,
		selected_star_projection: CelestialSunProjection = null) -> void:
	if root == null or player_ship_id < 0 or not ships.has(player_ship_id):
		return
	var player_ship: Node3D = ships[player_ship_id] as Node3D
	var player_godot: Vector3 = player_ship.global_position
	var player_server: PackedFloat64Array = _ship_server_position(player_ship)
	for child: Node in root.get_children():
		var marker: Node3D = child as Node3D
		if marker == null or not marker.has_meta(meta_key):
			continue
		var marker_server := marker.get_meta(meta_key) as PackedFloat64Array
		if marker.get_meta("body_kind", "") == "Star" and _camera != null:
			var sun: CelestialSunProjection = null
			if selected_star_id >= 0 and marker.get_meta("body_id", -1) == selected_star_id:
				sun = selected_star_projection
			else:
				sun = CelestialProjection.sun(player_server, marker_server,
					float(marker.get_meta("physical_extent", 0.0)))
			marker.visible = sun != null
			if sun != null:
				marker.global_position = _camera.global_position + sun.direction * minf(30_000.0, _camera.far * 0.5)
			continue
		var projected := CelestialProjection.marker(
			player_server, marker_server, player_godot, _camera, _render_scale(),
			bool(marker.get_meta("preserve_physical_position", false)),
			marker.has_meta("physical_visual_mesh"), float(marker.get_meta("physical_extent", 0.0)))
		if projected == null:
			continue
		marker.global_position = projected.position
		_update_visual_scale(marker, projected.body_scale)


func _ship_server_position(ship: Node3D) -> PackedFloat64Array:
	if ship.has_method("world_presentation_position"):
		return ship.call("world_presentation_position") as PackedFloat64Array
	if ship.has_method("server_position"):
		return ship.call("server_position") as PackedFloat64Array
	return _world.to_server_components(ship.global_position)


func _update_visual_scale(marker: Node3D, body_scale: float) -> void:
	if not marker.has_meta("physical_visual_mesh"):
		return
	var body_mesh: MeshInstance3D = marker.get_meta("physical_visual_mesh") as MeshInstance3D
	if body_mesh != null:
		body_mesh.scale = Vector3.ONE * body_scale
		body_mesh.visible = true


func _update_camera_for_motion(delta: float, player_ship_id: int, ships: Dictionary) -> Vector3:
	var speed_godot := 0.0
	var velocity := Vector3.ZERO
	if player_ship_id >= 0 and ships.has(player_ship_id):
		var player_ship: Node3D = ships[player_ship_id] as Node3D
		speed_godot = player_ship.call("get_speed_godot") as float
		if _camera != null and player_ship.has_method("get_velocity_godot"):
			velocity = player_ship.call("get_velocity_godot") as Vector3
	_warp_tunnel_amount = next_warp_tunnel_amount(_warp_tunnel_amount, speed_godot, delta)
	if _camera != null:
		_camera.fov = _camera_base_fov + WARP_TUNNEL_FOV_BOOST * _warp_tunnel_amount
		if _camera.has_method("update_view"):
			_camera.call("update_view", delta)
	return velocity


func _maybe_rebase_origin(player_ship_id: int, ships: Dictionary) -> void:
	if _world == null or player_ship_id < 0 or not ships.has(player_ship_id):
		return
	var player_ship := ships[player_ship_id] as Node3D
	if not player_ship.has_method("server_position"):
		return
	var player_server: PackedFloat64Array = player_ship.call("server_position") as PackedFloat64Array
	if not _world.should_rebase_components(player_server[0], player_server[1], player_server[2]):
		return
	apply_origin_rebase_components(player_server, false, ships)


func _update_sun_direction(player_ship_id: int, ships: Dictionary, bodies: Array,
		star: CelestialBodyRecord, observer: PackedFloat64Array,
		state: CelestialSunProjection) -> void:
	if _stellar_mat == null or player_ship_id < 0 or not ships.has(player_ship_id) \
			or _world == null or state == null:
		if _prominences != null:
			_prominences.visible = false
		if _background != null:
			_background.set_stellar_disc(Vector3.FORWARD, 0.0)
		if _sun_flare != null:
			_sun_flare.enabled = false
		if _stellar_mat != null:
			_stellar_mat.set_shader_parameter("sun_active", 0.0)
		if _stellar_disc != null:
			_stellar_disc.visible = false
		if _directional_light != null:
			_directional_light.light_energy = 0.0
		return
	var ship_node: Node3D = ships[player_ship_id] as Node3D
	var sun_direction := state.direction
	var color := NavigationMarkerRendererScript.spectral_color(star.spectral_type)
	var sun_color := Vector3(color.r, color.g, color.b)
	var source_scale := StellarSource.radiance_scale(star.spectral_type)
	var occluders := _stellar_planet_occluders(observer, star, state, bodies)
	update_stellar_view(sun_direction, sun_color, state.angular_radius, star.radius, source_scale,
		occluders)
	if _directional_light != null:
		var light_ray := star_light_ray(sun_direction)
		_directional_light.visible = true
		_directional_light.light_color = Color(sun_color.x, sun_color.y, sun_color.z)
		_directional_light.light_energy = StellarSource.directional_light_energy(
			state.angular_radius, source_scale)
		var target := ship_node.global_position
		_directional_light.global_position = target - light_ray * 1_000.0
		_directional_light.look_at(target, light_up_axis(light_ray))


static func _distance_squared(from: PackedFloat64Array, to: PackedFloat64Array) -> float:
	var x := to[0] - from[0]
	var y := to[1] - from[1]
	var z := to[2] - from[2]
	return x * x + y * y + z * z


static func _stellar_planet_occluders(observer: PackedFloat64Array, star: CelestialBodyRecord,
		source: CelestialSunProjection, bodies: Array) -> PackedVector4Array:
	var discs := PackedVector4Array()
	var star_distance := _distance_squared(observer, star.position)
	for entry: Variant in bodies:
		var body := entry as CelestialBodyRecord
		if body == null or body.kind != "Planet" or body.radius <= 0.0:
			continue
		var disc := CelestialProjection.sun(observer, body.position, body.radius)
		if disc == null or _distance_squared(observer, body.position) >= star_distance:
			continue
		if disc.direction.dot(source.direction) < cos(disc.angular_radius + source.angular_radius):
			continue
		discs.append(Vector4(disc.direction.x, disc.direction.y, disc.direction.z,
			cos(disc.angular_radius)))
	return discs


static func configure_space_glow(env: Environment) -> void:
	env.glow_enabled = true
	env.glow_normalized = false
	env.glow_intensity = 2.0
	env.glow_bloom = 0.0
	env.glow_blend_mode = Environment.GLOW_BLEND_MODE_ADDITIVE
	env.glow_hdr_threshold = 1.8
	env.glow_hdr_scale = 1.0
	# Fine levels wrap the highlight; coarse levels carry the soft outer glow.
	var weights := [0.12, 0.38, 0.55, 0.20, 0.38, 0.27, 0.10]
	for level in weights.size():
		env.set_glow_level(level, weights[level])


func _setup_space_environment(parent: Node) -> void:
	var shader := load("res://shaders/space_sky.gdshader") as Shader
	if shader == null:
		push_warning("[WorldPresentation] space_sky.gdshader not found")
		return

	var sky_mat := ShaderMaterial.new()
	sky_mat.shader = shader
	sky_mat.set_shader_parameter("ambient_color", Color(0.0003, 0.0004, 0.0006))

	var sky := Sky.new()
	sky.sky_material = sky_mat
	sky.process_mode = Sky.PROCESS_MODE_QUALITY
	sky.radiance_size = Sky.RADIANCE_SIZE_256

	var env := Environment.new()
	env.background_mode = Environment.BG_SKY
	env.sky = sky
	# Background irradiance supplies local colour; a restrained neutral fill
	# retains readability without making the hull emissive.
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.ambient_light_sky_contribution = 0.35
	env.reflected_light_source = Environment.REFLECTION_SOURCE_SKY
	env.ambient_light_color = Color(0.28, 0.33, 0.42)
	env.ambient_light_energy = 0.65
	env.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	env.tonemap_exposure = 1.1
	env.tonemap_white = 6.0
	configure_space_glow(env)

	## Depth fog whose colour comes mostly from the sky, so the haze on a distant
	## object matches the nebula behind it. This is what EVE builds by hand in
	## Tr2PPFogEffect (nebulaInfluence 0.5 over three distance bands); Godot
	## exposes the same idea as fog_aerial_perspective over one curve.
	var scale: float = _render_scale()
	env.fog_enabled = true
	env.fog_mode = Environment.FOG_MODE_DEPTH
	env.fog_depth_begin = FOG_BEGIN_METRES * scale
	env.fog_depth_end = FOG_END_METRES * scale
	# Keep nearby hull contrast; let the sky supply most of the distant tint.
	env.fog_depth_curve = 1.15
	env.fog_aerial_perspective = 0.92
	env.fog_light_color = Color(0.32, 0.30, 0.28)
	env.fog_light_energy = 1.0
	env.fog_density = 0.8
	env.fog_sun_scatter = 0.0
	## The sky already IS the background. Fogging it would wash the nebula into
	## itself and flatten the very depth this is meant to create.
	env.fog_sky_affect = 0.0

	var world_env := WorldEnvironment.new()
	world_env.environment = env
	parent.add_child(world_env)
	_stellar_disc = build_stellar_disc(_camera if _camera != null else parent)
	_stellar_mat = _stellar_disc.material_override as ShaderMaterial
	# Compositors require a RenderingDevice (Forward+ or Mobile), not Compatibility.
	if RenderingServer.get_rendering_device() != null:
		_sun_flare = load("res://resources/solar_anamorphic_lens.tres").duplicate(true)
		_sun_flare.enabled = false
		var compositor := Compositor.new()
		compositor.compositor_effects = [_sun_flare]
		world_env.compositor = compositor

	_background = SkyBackgroundScript.new()
	parent.add_child(_background)
	_background.build(sky_mat)
	_prominences = SolarProminencesScript.new()
	parent.add_child(_prominences)


## Camera-relative screen quad, sorted before additive background stars and
## all other transparent geometry. Its shader writes only background colour.
static func build_stellar_disc(parent: Node) -> MeshInstance3D:
	var material := ShaderMaterial.new()
	material.shader = preload("res://shaders/stellar_disc.gdshader")
	material.render_priority = -128
	material.set_shader_parameter("sun_radiance", StellarSource.SURFACE_RADIANCE)
	material.set_shader_parameter("sun_surface_color_scale", 1.0 / StellarSource.SURFACE_RADIANCE)
	var quad := QuadMesh.new()
	quad.size = Vector2(2.0, 2.0)
	var disc := MeshInstance3D.new()
	disc.name = "StellarDisc"
	disc.mesh = quad
	disc.material_override = material
	disc.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	disc.custom_aabb = AABB(Vector3.ONE * -1000000.0, Vector3.ONE * 2000000.0)
	disc.ignore_occlusion_culling = true
	disc.visible = false
	parent.add_child(disc)
	return disc


func _update_sun_flare(direction: Vector3, color: Vector3, angular_radius: float,
		source_scale: float, planet_occluders: PackedVector4Array) -> void:
	if _sun_flare == null:
		return
	_stellar_mat.set_shader_parameter("sun_direct_fraction", _sun_flare.direct_fraction())
	_sun_flare.set_sun_direction(direction, Color(color.x, color.y, color.z, 1.0),
		angular_radius, source_scale, planet_occluders)
	_sun_flare.enabled = true


func _build_player_material() -> void:
	_player_material = StandardMaterial3D.new()
	_player_material.albedo_color = Color(1.0, 0.5, 0.1, 1)
	_player_material.metallic = 0.9
	_player_material.roughness = 0.2
	_player_material.emission_enabled = true
	_player_material.emission = Color(1.0, 0.3, 0.0, 1)
	_player_material.emission_energy_multiplier = 1.5


func _apply_player_material(ship: Node3D) -> void:
	var hull: MeshInstance3D = ship.get_node_or_null("Hull") as MeshInstance3D
	if hull != null:
		hull.set_surface_override_material(0, _player_material)


## Undo _apply_player_material(): clearing the override lets the Hull mesh's
## own material (whatever a non-piloted ship normally uses) show again.
func _clear_player_material(ship: Node3D) -> void:
	var hull: MeshInstance3D = ship.get_node_or_null("Hull") as MeshInstance3D
	if hull != null:
		hull.set_surface_override_material(0, null)
