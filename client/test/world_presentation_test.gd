## world_presentation_test.gd
##
## Tests for the client WorldPresentation seam. These focus on the pure
## presentation policy now extracted from main.gd: marker clamping, warp-tunnel
## easing, and sun-direction derivation from star data.
extends GdUnitTestSuite

const WorldPresentationScript = preload("res://scripts/world_presentation.gd")
const LensFlareEffectScript = preload("res://addons/lens_effects/lens_flare_compositor_effect.gd")


func test_projection_adapter_rejects_invalid_coordinate_shapes() -> void:
	assert_object(CelestialProjection.sun(PackedFloat64Array(), _position(100.0, 0.0, 0.0), 1.0)).is_null()
	assert_object(CelestialProjection.marker(_position(0.0, 0.0, 0.0), PackedFloat64Array([1.0]),
		Vector3.ZERO, null, 0.1, false, false, 0.0)).is_null()


func test_sun_flare_projection_uses_camera_and_rejects_invalid_directions() -> void:
	var camera: Camera3D = auto_free(Camera3D.new())
	add_child(camera)
	var projection := camera.get_camera_projection()
	var size := Vector2i(camera.get_viewport().get_visible_rect().size)
	var camera_transform := camera.global_transform
	assert_dict(LensFlareEffectScript.project_sun_direction(Vector3.BACK, 0.005, camera_transform, projection, size)).is_empty()
	assert_dict(LensFlareEffectScript.project_sun_direction(Vector3(10, 0, -1), 0.005, camera_transform, projection, size)).is_empty()
	assert_dict(LensFlareEffectScript.project_sun_direction(Vector3.ZERO, 0.005, camera_transform, projection, size)).is_empty()
	assert_dict(LensFlareEffectScript.project_sun_direction(Vector3.FORWARD, 0.0, camera_transform, projection, size)).is_empty()
	var source := LensFlareEffectScript.project_sun_direction(Vector3.FORWARD, 0.005, camera_transform, projection, size)
	assert_vector(source.position as Vector2).is_equal_approx(Vector2(0.5, 0.5), Vector2(0.001, 0.001))
	assert_float(source.visibility as float).is_equal(1.0)


func test_close_resolved_disc_keeps_the_same_camera_energy_partition() -> void:
	var root: Node3D = auto_free(Node3D.new())
	add_child(root)
	var camera := Camera3D.new()
	root.add_child(camera)
	var presentation: WorldPresentation = auto_free(WorldPresentationScript.new())
	presentation._camera = camera
	presentation._world = FakeWorld.new()
	presentation._setup_space_environment(root)
	if presentation._sun_flare == null:
		presentation._sun_flare = load(
			"res://resources/solar_anamorphic_lens.tres").duplicate(true) as CompositorEffect
	presentation._update_sun_flare(Vector3.FORWARD, Vector3.ONE, 0.005, 1.0, PackedVector4Array())
	assert_float(presentation._stellar_mat.get_shader_parameter("sun_direct_fraction")).is_less(1.0)
	presentation._update_sun_flare(Vector3.FORWARD, Vector3.ONE, 0.7, 1.0, PackedVector4Array())
	assert_float(presentation._stellar_mat.get_shader_parameter("sun_direct_fraction")).is_equal_approx(presentation._sun_flare.direct_fraction(), 0.0001)
	assert_bool(presentation._sun_flare.enabled).is_true()


func test_sun_flare_tracks_direction_and_apparent_radius() -> void:
	var camera: Camera3D = auto_free(Camera3D.new())
	add_child(camera)
	var projection := camera.get_camera_projection()
	var size := Vector2i(camera.get_viewport().get_visible_rect().size)
	var first := LensFlareEffectScript.project_sun_direction(Vector3.FORWARD, 0.005, camera.global_transform, projection, size)
	var moved := LensFlareEffectScript.project_sun_direction(Vector3(0.2, 0, -1), 0.01, camera.global_transform, projection, size)
	assert_float((moved.position as Vector2).x).is_greater((first.position as Vector2).x)
	assert_float(moved.radius as float).is_greater(first.radius as float)
	camera.rotation.y = PI
	assert_dict(LensFlareEffectScript.project_sun_direction(Vector3.FORWARD, 0.005, camera.global_transform,
		camera.get_camera_projection(), size)).is_empty()


func test_resolved_stellar_disc_expands_the_same_source_footprint() -> void:
	var camera: Camera3D = auto_free(Camera3D.new())
	add_child(camera)
	var size := Vector2i(camera.get_viewport().get_visible_rect().size)
	var distant := LensFlareEffectScript.project_sun_direction(Vector3.FORWARD, 0.005,
		camera.global_transform, camera.get_camera_projection(), size)
	var nearby := LensFlareEffectScript.project_sun_direction(Vector3.FORWARD, asin(1.0 / 1.5),
		camera.global_transform, camera.get_camera_projection(), size)
	assert_float(distant.visibility).is_equal(1.0)
	assert_float(nearby.visibility).is_equal(1.0)
	assert_float(nearby.projected_radius).is_greater(0.02)

func _position(x: float, y: float, z: float) -> PackedFloat64Array:
	return PackedFloat64Array([x, y, z])


class FakeWorld:
	extends RefCounted

	var rebase_shift := Vector3.ZERO
	var render_scale_value: float = 0.25

	func render_scale() -> float:
		return render_scale_value

	func rebase_to_components(_x: float, _y: float, _z: float) -> Vector3:
		return rebase_shift

	func to_godot_components(x: float, y: float, z: float) -> Vector3:
		return Vector3(x, y, -z) * render_scale_value

	func to_server_components(position: Vector3) -> PackedFloat64Array:
		return PackedFloat64Array([
			position.x / render_scale_value,
			position.y / render_scale_value,
			-position.z / render_scale_value,
		])


class FakeShip:
	extends Node3D

	var motion_rebase_calls: Array[PackedFloat64Array] = []
	var server_position_value := PackedFloat64Array([0.0, 0.0, 0.0])
	var world_presentation_position_value := PackedFloat64Array([0.0, 0.0, 0.0])

	func rebase_motion(new_origin: PackedFloat64Array) -> void:
		motion_rebase_calls.append(new_origin)

	func apply_origin_rebase(new_origin: PackedFloat64Array) -> void:
		rebase_motion(new_origin)

	func server_position() -> PackedFloat64Array:
		return server_position_value

	func world_presentation_position() -> PackedFloat64Array:
		return world_presentation_position_value


func test_render_scale_is_queried_from_world_space_authority() -> void:
	var presentation: WorldPresentation = auto_free(WorldPresentationScript.new())
	var world := FakeWorld.new()
	world.render_scale_value = 0.25
	presentation._world = world

	assert_float(presentation._render_scale()).is_equal_approx(0.25, 0.0001)


func test_distant_objects_wash_toward_the_background_but_close_combat_does_not() -> void:
	var presentation: WorldPresentation = auto_free(WorldPresentationScript.new())
	var world := FakeWorld.new()
	world.render_scale_value = 0.1
	presentation._world = world
	var root: Node3D = auto_free(Node3D.new()) as Node3D
	add_child(root)
	presentation._setup_space_environment(root)
	var environment: Environment = (root.get_child(0) as WorldEnvironment).environment

	assert_bool(environment.fog_enabled).is_true()
	assert_int(environment.fog_mode).is_equal(Environment.FOG_MODE_DEPTH)

	# Aerial perspective takes the haze colour from the sky, which is what ties a
	# distant object to the nebula behind it rather than to a flat constant.
	assert_float(environment.fog_aerial_perspective).is_greater(0.5)
	# Fogging the sky would wash the background into itself.
	assert_float(environment.fog_sky_affect).is_equal_approx(0.0, 0.0001)

	# Combat happens within a few km. Haze must start well beyond that, or every
	# engagement would be fought through fog.
	var combat_range_metres: float = 500.0
	assert_float(environment.fog_depth_begin) 		.is_greater(combat_range_metres * world.render_scale_value)
	assert_float(environment.fog_depth_end).is_greater(environment.fog_depth_begin)


func test_starfield_opts_out_of_fog() -> void:
	# The sprite shell sits at SHELL_RADIUS, hundreds of times past the fog's end
	# distance, so without an explicit opt-out every star renders as fog colour.
	# Godot exposes no way to read a shader's render_mode, so this checks the
	# source; the alternative is no coverage of a whole-sky failure.
	var shader: Shader = load("res://shaders/star_sprite.gdshader") as Shader
	assert_str(shader.code).contains("fog_disabled")
	assert_str(shader.code).not_contains("galactic_visual_extinction")


func test_sky_material_only_sets_uniforms_the_shader_declares() -> void:
	var presentation: WorldPresentation = auto_free(WorldPresentationScript.new())
	var root: Node3D = auto_free(Node3D.new()) as Node3D
	add_child(root)
	presentation._world = FakeWorld.new()
	presentation._setup_space_environment(root)

	var world_environment: WorldEnvironment = root.get_child(0) as WorldEnvironment
	var sky_material: ShaderMaterial = world_environment.environment.sky.sky_material as ShaderMaterial
	var declared: Array[String] = []
	for uniform: Dictionary in sky_material.shader.get_shader_uniform_list():
		declared.append(uniform["name"] as String)
	var stellar_uniforms: Array[String] = []
	for uniform: Dictionary in presentation._stellar_mat.shader.get_shader_uniform_list():
		stellar_uniforms.append(uniform["name"] as String)
	assert_int(world_environment.environment.sky.process_mode).is_equal(Sky.PROCESS_MODE_QUALITY)
	assert_str(sky_material.shader.code).not_contains("TIME")
	assert_str(sky_material.shader.code).not_contains("sun_direction")

	# set_shader_parameter() accepts unknown names silently, so a uniform that
	# is renamed or dropped in the shader would otherwise take a presentation
	# setting with it and report nothing. An empty list also catches a shader
	# that failed to parse at all.
	for uniform_name: String in [
		"ambient_color",
		"background_panorama",
		"background_ready",
		"background_visible",
	]:
		assert_bool(declared.has(uniform_name)).is_true()
	for uniform_name: String in [
		"sun_direction",
		"sun_active",
		"sun_color",
		"sun_angular_radius",
	]:
		assert_bool(stellar_uniforms.has(uniform_name)).is_true()
		assert_bool(declared.has(uniform_name)).is_false()


func test_render_scale_authority_controls_spawned_navigation_geometry() -> void:
	var presentation: WorldPresentation = auto_free(WorldPresentationScript.new())
	var world := FakeWorld.new()
	world.render_scale_value = 0.25
	presentation._world = world

	var gates_root: Node3D = auto_free(Node3D.new())
	var bodies_root: Node3D = auto_free(Node3D.new())
	presentation._gates_root = gates_root
	presentation._bodies_root = bodies_root
	presentation.respawn_navigation_markers(
		[_gate(7, _position(4.0, 0.0, 8.0), 40.0, "Beta")],
		[_body(2, "Planet", "Forge", _position(12.0, 0.0, 16.0), 20.0, 0.0)],
		[_station(3, "Forge Station", _position(20.0, 0.0, 24.0), 80.0)],
		func() -> void:
			pass)

	var gate_marker: Node3D = gates_root.get_child(0) as Node3D
	var gate_ring: MeshInstance3D = gate_marker.get_child(0) as MeshInstance3D
	var gate_mesh: TorusMesh = gate_ring.mesh as TorusMesh
	assert_float(gate_mesh.outer_radius).is_equal_approx(10.0, 0.0001)

	var planet_marker: Node3D = bodies_root.get_child(0) as Node3D
	var planet_visual: MeshInstance3D = planet_marker.get_child(0) as MeshInstance3D
	var planet_mesh: SphereMesh = planet_visual.mesh as SphereMesh
	assert_float(planet_mesh.radius).is_equal_approx(5.0, 0.0001)

	var station_marker: Node3D = bodies_root.get_child(1) as Node3D
	var station_visual: MeshInstance3D = station_marker.get_child(0) as MeshInstance3D
	var station_mesh: SphereMesh = station_visual.mesh as SphereMesh
	assert_float(station_mesh.radius).is_equal_approx(NavigationMarkerRenderer.STATION_VISUAL_RADIUS * 0.25, 0.0001)


func test_star_bracket_tracks_the_sky_direction_and_remains_pickable() -> void:
	var presentation: WorldPresentation = auto_free(WorldPresentationScript.new())
	presentation._world = FakeWorld.new()
	var camera: Camera3D = auto_free(Camera3D.new())
	add_child(camera)
	camera.position = Vector3(120.0, 40.0, 300.0)
	camera.far = 100_000.0
	presentation._camera = camera
	var root: Node3D = auto_free(Node3D.new())
	add_child(root)
	NavigationMarkerRenderer.spawn_body_markers(root,
		[_body(1, "Star", "Helios", _position(0.0, 0.0, 1.0e12), 696_000_000.0, 0.5)],
		0.25, presentation._world.to_godot_components)
	var ship: FakeShip = auto_free(FakeShip.new())
	add_child(ship)
	for distance: float in [1.0e12, 1_044_000_000.0]:
		ship.world_presentation_position_value = _position(0.0, 0.0, 1.0e12 - distance)
		presentation._update_position_markers(root, "nav_pos", 7, {7: ship})
		var marker := root.get_child(0) as Node3D
		assert_vector((marker.global_position - camera.global_position).normalized()).is_equal_approx(
			Vector3.FORWARD, Vector3.ONE * 0.0001)
		assert_int(ShipPicking.pick_body_at(camera, camera.unproject_position(marker.global_position), root)).is_equal(1)


func test_warp_destination_approaches_before_the_arrival_snap() -> void:
	var presentation: WorldPresentation = auto_free(WorldPresentationScript.new())
	presentation._world = FakeWorld.new()
	var root: Node3D = auto_free(Node3D.new())
	add_child(root)
	var marker := Node3D.new()
	root.add_child(marker)
	marker.set_meta("nav_pos", _position(1.0e12, 0.0, 0.0))
	var ship: FakeShip = auto_free(FakeShip.new())
	add_child(ship)
	ship.position = Vector3(100.0, 0.0, 0.0)
	# The mesh's bounded track is far behind the observer during warp.
	ship.server_position_value = _position(400.0, 0.0, 0.0)
	ship.world_presentation_position_value = _position(1.0e12 - 40_000.0, 0.0, 0.0)
	presentation._update_position_markers(root, "nav_pos", 7, {7: ship})
	assert_vector(marker.global_position - ship.global_position).is_equal_approx(
		Vector3(10_000.0, 0.0, 0.0), Vector3.ONE * 0.01)
	ship.world_presentation_position_value = _position(1.0e12 - 4_000.0, 0.0, 0.0)
	presentation._update_position_markers(root, "nav_pos", 7, {7: ship})
	assert_vector(marker.global_position - ship.global_position).is_equal_approx(
		Vector3(1_000.0, 0.0, 0.0), Vector3.ONE * 0.01)


func test_next_warp_tunnel_amount_eases_toward_one_above_threshold() -> void:
	var amount: float = WorldPresentationScript.next_warp_tunnel_amount(0.0, 3000.0, 0.1, 2000.0, 3.0)

	assert_float(amount).is_equal_approx(0.3, 0.0001)


func test_warp_arrival_keeps_the_tunnel_visible_during_the_first_tenth_second() -> void:
	var amount: float = WorldPresentationScript.next_warp_tunnel_amount(1.0, 0.0, 0.1)

	assert_float(amount).is_equal_approx(0.95, 0.0001)


func test_warp_arrival_frame_hitch_cannot_clear_the_tunnel_in_one_step() -> void:
	var amount: float = WorldPresentationScript.next_warp_tunnel_amount(1.0, 0.0, 0.5)

	assert_float(amount).is_equal_approx(0.95, 0.0001)


func test_warp_overlay_draws_only_while_intensity_is_positive() -> void:
	var effect: ColorRect = auto_free(load("res://scripts/warp_tunnel_effect.gd").new())
	var shader_material := ShaderMaterial.new()
	shader_material.shader = load("res://shaders/warp_tunnel.gdshader")
	effect.material = shader_material
	for amount: float in [0.0, 1.0, 0.0001, 0.0, 0.5]:
		effect.set_intensity(amount)
		assert_bool(effect.visible).is_equal(amount > 0.0)
		assert_float(shader_material.get_shader_parameter("intensity") as float) \
			.is_equal_approx(amount, 0.000001)


func test_warp_effect_preserves_world_travel_direction_when_camera_turns() -> void:
	var effect: ColorRect = auto_free(load("res://scripts/warp_tunnel_effect.gd").new())
	var shader_material := ShaderMaterial.new()
	shader_material.shader = load("res://shaders/warp_tunnel.gdshader")
	effect.material = shader_material
	for angle in [0.0, PI * 0.5, PI]:
		var view := Basis(Vector3.UP, angle)
		effect.set_motion(Vector3.FORWARD * 3000.0, view, 67.0)
		assert_vector(shader_material.get_shader_parameter("travel_direction") as Vector3).is_equal(Vector3.FORWARD)
		var actual_basis: Basis = shader_material.get_shader_parameter("camera_basis")
		assert_bool(actual_basis.is_equal_approx(view)).is_true()
		assert_float(shader_material.get_shader_parameter("camera_fov") as float).is_equal(67.0)


func test_warp_effect_retains_arrival_axis_but_keeps_camera_live() -> void:
	var effect: ColorRect = auto_free(load("res://scripts/warp_tunnel_effect.gd").new())
	var shader_material := ShaderMaterial.new()
	shader_material.shader = load("res://shaders/warp_tunnel.gdshader")
	effect.material = shader_material
	effect.set_motion(Vector3.RIGHT * 3000.0, Basis.IDENTITY, 67.0)
	var view := Basis(Vector3.UP, PI)
	effect.set_motion(Vector3.ZERO, view, 60.0)
	assert_vector(shader_material.get_shader_parameter("travel_direction") as Vector3).is_equal(Vector3.RIGHT)
	var actual_basis: Basis = shader_material.get_shader_parameter("camera_basis")
	assert_bool(actual_basis.is_equal_approx(view)).is_true()


func test_sun_state_returns_inactive_when_no_star_exists() -> void:
	var sky := _present_sun([
		_body(2, "Planet", "Forge", _position(100.0, 0.0, 0.0), 200.0, 0.1),
	], _position(0.0, 0.0, 0.0))
	assert_float(sky.get_shader_parameter("sun_active") as float).is_equal(0.0)


func test_sun_state_returns_direction_and_color_from_star_data() -> void:
	var sky := _present_sun([
		_body(1, "Star", "Helios", _position(0.0, 0.0, 0.0), 1000.0, 0.0),
	], _position(5000.0, 0.0, 0.0))
	assert_float(sky.get_shader_parameter("sun_active") as float).is_equal(1.0)
	assert_vector(sky.get_shader_parameter("sun_direction") as Vector3) \
		.is_equal_approx(Vector3(-1.0, 0.0, 0.0), Vector3(0.0001, 0.0001, 0.0001))
	assert_vector(sky.get_shader_parameter("sun_color") as Vector3) \
		.is_equal_approx(Vector3(0.55, 0.65, 1.00), Vector3(0.0001, 0.0001, 0.0001))


func test_sun_state_is_inactive_inside_the_photosphere() -> void:
	var sky := _present_sun([
		_body(1, "Star", "Helios", _position(0.0, 0.0, 0.0), 1000.0, 0.6),
	], _position(0.0, 0.0, 0.0))
	assert_float(sky.get_shader_parameter("sun_active") as float).is_equal(0.0)


func test_directional_light_uses_the_ray_from_star_to_ship() -> void:
	var sun_direction := Vector3(0.6, 0.0, 0.8).normalized()

	assert_vector(WorldPresentationScript.star_light_ray(sun_direction)) \
		.is_equal_approx(-sun_direction, Vector3(0.0001, 0.0001, 0.0001))
	assert_vector(WorldPresentationScript.light_up_axis(Vector3.UP)) \
		.is_equal_approx(Vector3.RIGHT, Vector3(0.0001, 0.0001, 0.0001))


func test_sun_direction_uses_world_position_while_warp_render_position_is_fixed() -> void:
	var presentation: WorldPresentation = auto_free(WorldPresentationScript.new())
	var world := FakeWorld.new()
	presentation._world = world
	var sky_material := ShaderMaterial.new()
	sky_material.shader = load("res://shaders/stellar_disc.gdshader") as Shader
	presentation._stellar_mat = sky_material

	var ship := auto_free(FakeShip.new()) as FakeShip
	add_child(ship)
	ship.position = Vector3.ZERO
	ship.server_position_value = _position(0.0, 0.0, 0.0)
	ship.world_presentation_position_value = _position(25_000_000.0, 0.0, 0.0)
	var bodies: Array = [
		_body(1, "Star", "Helios", _position(0.0, 0.0, 0.0), 1000.0, 0.6),
	]
	var star := bodies[0] as CelestialBodyRecord
	var observer := ship.world_presentation_position_value
	var expected := CelestialProjection.sun(observer, star.position, star.radius)
	presentation._update_sun_direction(7, {7: ship}, bodies, star, observer, expected)

	assert_vector(sky_material.get_shader_parameter("sun_direction") as Vector3) \
		.is_equal_approx(
			expected.direction,
			Vector3(0.0001, 0.0001, 0.0001))
	assert_float(sky_material.get_shader_parameter("sun_angular_radius") as float) \
		.is_equal_approx(
			expected.angular_radius,
			0.0000001)


func test_physical_body_marker_keeps_its_true_render_position() -> void:
	var presentation: WorldPresentation = auto_free(WorldPresentationScript.new())
	var world := FakeWorld.new()
	world.render_scale_value = 0.1
	presentation._world = world
	var bodies_root: Node3D = auto_free(Node3D.new())
	add_child(bodies_root)
	presentation._bodies_root = bodies_root
	presentation.respawn_navigation_markers(
		[],
		[_body(2, "Planet", "Forge", _position(400_000.0, 0.0, 0.0), 6_400_000.0, 0.0)],
		[],
		func() -> void:
			pass)
	var ship := auto_free(FakeShip.new()) as FakeShip
	add_child(ship)
	ship.server_position_value = _position(0.0, 0.0, 0.0)
	presentation._update_position_markers(bodies_root, "nav_pos", 7, {7: ship})
	assert_vector((bodies_root.get_child(0) as Node3D).global_position) \
		.is_equal_approx(Vector3(40_000.0, 0.0, 0.0), Vector3(0.0001, 0.0001, 0.0001))


func test_distant_planet_remains_visible_at_its_true_angular_size() -> void:
	var presentation: WorldPresentation = auto_free(WorldPresentationScript.new())
	var world := FakeWorld.new()
	world.render_scale_value = 0.1
	presentation._world = world
	var camera: Camera3D = auto_free(Camera3D.new())
	add_child(camera)
	camera.far = 100_000.0
	presentation._camera = camera
	var bodies_root: Node3D = auto_free(Node3D.new())
	add_child(bodies_root)
	presentation._bodies_root = bodies_root
	presentation.respawn_navigation_markers([], [
		_body(2, "Planet", "Forge", _position(0.0, 0.0, 1.0e9), 6_400_000.0, 0.0)
	], [], func() -> void: pass)
	var ship: FakeShip = auto_free(FakeShip.new())
	add_child(ship)
	var marker: Node3D = bodies_root.get_child(0)
	var mesh: MeshInstance3D = marker.get_meta("physical_visual_mesh")
	for distance: float in [1.0e9, 1.0e8, 1.0e7]:
		ship.world_presentation_position_value = _position(0.0, 0.0, 1.0e9 - distance)
		presentation._update_position_markers(bodies_root, "nav_pos", 7, {7: ship})
		assert_bool(mesh.visible).is_true()
		var radius: float = (mesh.mesh as SphereMesh).radius * mesh.scale.x
		var rendered_distance := marker.global_position.distance_to(camera.global_position)
		assert_float(radius / rendered_distance).is_equal_approx(6_400_000.0 / distance, 0.00001)
		assert_float(rendered_distance + radius).is_less(camera.far)


func test_far_gate_and_station_preserve_direction_and_visual_angular_size() -> void:
	var presentation: WorldPresentation = auto_free(WorldPresentationScript.new())
	var world := FakeWorld.new()
	world.render_scale_value = 0.1
	presentation._world = world
	var camera: Camera3D = auto_free(Camera3D.new())
	add_child(camera)
	camera.near = 10.0
	camera.far = 5000000.0
	camera.position = Vector3(500000.0, 20000.0, 0.0)
	presentation._camera = camera
	var gates: Node3D = auto_free(Node3D.new())
	var bodies: Node3D = auto_free(Node3D.new())
	add_child(gates)
	add_child(bodies)
	presentation._gates_root = gates
	presentation._bodies_root = bodies
	presentation.respawn_navigation_markers(
		[_gate(1, _position(0, 0, 1.0e12), 1500.0, "Other")], [],
		[_station(2, "Station", _position(0, 0, 1.0e12), 2000.0)], func() -> void: pass)
	var ship: FakeShip = auto_free(FakeShip.new())
	add_child(ship)
	var physical := Vector3(0, 0, -1.0e11)
	var physical_distance := camera.global_position.distance_to(physical)
	var expected_direction := (physical - camera.global_position).normalized()
	for root: Node3D in [gates, bodies]:
		presentation._update_position_markers(root, "nav_pos", 7, {7: ship})
		var marker := root.get_child(0) as Node3D
		var relative := marker.global_position - camera.global_position
		assert_vector(relative.normalized()).is_equal_approx(expected_direction, Vector3.ONE * 0.000001)
		var mesh := marker.get_meta("physical_visual_mesh") as MeshInstance3D
		assert_float(mesh.scale.x / relative.length() * physical_distance).is_equal_approx(1.0, 0.00001)
		for child: Node in marker.get_children():
			if child is Sprite3D:
				assert_vector((child as Sprite3D).scale).is_equal(Vector3.ONE)
	assert_int(ShipPicking.pick_gate_at(camera, camera.unproject_position(
		(gates.get_child(0) as Node3D).global_position), gates)).is_equal(1)
	assert_int(ShipPicking.pick_station_at(camera, camera.unproject_position(
		(bodies.get_child(0) as Node3D).global_position), bodies)).is_equal(2)


func test_origin_rebase_moves_ship_and_motion_track_together() -> void:
	var presentation: WorldPresentation = auto_free(WorldPresentationScript.new())
	var world := FakeWorld.new()
	world.rebase_shift = Vector3(100.0, 2.0, -3.0)
	presentation._world = world

	var camera: Camera3D = auto_free(load("res://scripts/camera_controller.gd").new())
	add_child(camera)
	camera.set_process(false)
	presentation._camera = camera
	for keep_fixed: bool in [false, true]:
		var ship := FakeShip.new()
		camera.position = Vector3(10, 20, 30)
		camera._target_pos = Vector3.ZERO
		presentation.apply_origin_rebase_components(
			PackedFloat64Array([100.0, 2.0, -3.0]), keep_fixed, {7: ship})
		assert_array(ship.motion_rebase_calls).contains_exactly([
			PackedFloat64Array([100.0, 2.0, -3.0]),
		])
		var shift := Vector3.ZERO if keep_fixed else world.rebase_shift
		assert_vector(camera.global_position).is_equal(Vector3(10, 20, 30) + shift)
		assert_vector(camera._target_pos).is_equal(shift)
		ship.free()


func _present_sun(bodies: Array, observer: PackedFloat64Array) -> ShaderMaterial:
	var presentation: WorldPresentation = auto_free(WorldPresentationScript.new())
	presentation._world = FakeWorld.new()
	var sky := ShaderMaterial.new()
	sky.shader = load("res://shaders/stellar_disc.gdshader")
	presentation._stellar_mat = sky
	var ship: FakeShip = auto_free(FakeShip.new())
	add_child(ship)
	ship.world_presentation_position_value = observer
	var star := WorldPresentationScript._find_star(bodies)
	var state: CelestialSunProjection = null
	if star != null:
		state = CelestialProjection.sun(observer, star.position, star.radius)
	presentation._update_sun_direction(7, {7: ship}, bodies, star, observer, state)
	return sky


## Typed fixture builders matching the navigation records returned by WorldSession.
func _gate(gate_id: int, pos: PackedFloat64Array, activation_radius: float, to_system_name: String) -> GateRecord:
	var gate := GateRecord.new()
	gate.gate_id = gate_id
	gate.position = pos
	gate.activation_radius = activation_radius
	gate.to_system_name = to_system_name
	return gate


func _station(station_id: int, station_name: String, pos: PackedFloat64Array, docking_radius: float) -> StationRecord:
	var station := StationRecord.new()
	station.station_id = station_id
	station.name = station_name
	station.position = pos
	station.docking_radius = docking_radius
	return station


func _body(body_id: int, kind: String, body_name: String, pos: PackedFloat64Array, radius: float, spectral_type: float) -> CelestialBodyRecord:
	var b := CelestialBodyRecord.new()
	b.body_id = body_id
	b.kind = kind
	b.name = body_name
	b.position = pos
	b.radius = radius
	b.spectral_type = spectral_type
	return b
