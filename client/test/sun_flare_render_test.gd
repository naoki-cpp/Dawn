extends GdUnitTestSuite

const LensFlareEffectScript = preload("res://addons/lens_effects/lens_flare_compositor_effect.gd")


func before_test() -> void:
	assert_object(RenderingServer.get_rendering_device()) \
		.override_failure_message("Solar compositor tests require Forward+ or Mobile with a working Vulkan/RenderingDevice backend.") \
		.is_not_null()


func test_unresolved_solar_disc_remains_visible_without_lens_flare() -> void:
	var viewport: SubViewport = auto_free(SubViewport.new())
	viewport.size = Vector2i(321, 241)
	viewport.own_world_3d = true
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(viewport)
	var camera := Camera3D.new()
	camera.fov = 90.0
	viewport.add_child(camera)
	camera.current = true
	var sky_material := ShaderMaterial.new()
	sky_material.shader = load("res://shaders/space_sky.gdshader")
	sky_material.set_shader_parameter("ambient_color", Vector3.ZERO)
	var disc := WorldPresentation.build_stellar_disc(camera)
	disc.visible = true
	var material := disc.material_override as ShaderMaterial
	material.set_shader_parameter("sun_direction", Vector3(0.0004, 0.0002, -1.0).normalized())
	material.set_shader_parameter("sun_active", 1.0)
	material.set_shader_parameter("sun_radiance", preload("res://scripts/stellar_source.gd").SURFACE_RADIANCE)
	material.set_shader_parameter("sun_surface_color_scale", 1.0 / preload("res://scripts/stellar_source.gd").SURFACE_RADIANCE)
	var environment := WorldEnvironment.new()
	environment.environment = Environment.new()
	environment.environment.background_mode = Environment.BG_SKY
	environment.environment.sky = Sky.new()
	environment.environment.sky.process_mode = Sky.PROCESS_MODE_QUALITY
	environment.environment.sky.sky_material = sky_material
	viewport.add_child(environment)
	var previous := 2.0
	for radius: float in [0.00465, 0.000465, 0.0001]:
		material.set_shader_parameter("sun_angular_radius", radius)
		var image := await _capture_image(viewport)
		var light := image.get_pixel(160, 120).get_luminance()
		assert_float(light).is_greater(0.0001)
		assert_float(light).is_less(previous)
		previous = light
	# Opaque foreground geometry must occlude the far-depth stellar pass.
	material.set_shader_parameter("sun_angular_radius", 0.04)
	var blocker := MeshInstance3D.new()
	var box := BoxMesh.new()
	box.size = Vector3.ONE
	blocker.mesh = box
	var black := StandardMaterial3D.new()
	black.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	black.albedo_color = Color.BLACK
	blocker.material_override = black
	viewport.add_child(blocker)
	blocker.position = Vector3(0.0, 0.0, -4.0)
	var occulted := await _capture_image(viewport)
	assert_float(occulted.get_pixel(160, 120).get_luminance()).is_less(0.0001)
	blocker.free()
	material.set_shader_parameter("sun_active", 0.0)
	var dark := await _capture_image(viewport)
	assert_float(dark.get_pixel(160, 120).get_luminance()).is_less(0.0001)


func test_effect_dispatch_is_local_and_clipped_to_the_viewport() -> void:
	var effect: GDScript = load("res://addons/lens_effects/lens_flare_compositor_effect.gd")
	var size := Vector2i(1280, 720)
	var region: Rect2i = effect.effect_region(size, Vector2(0.5, 0.5), 0.06)
	assert_bool(Rect2i(Vector2i.ZERO, size).encloses(region)).is_true()
	assert_float(float(region.get_area())).is_less(size.x * size.y * 0.25)
	var edge: Rect2i = effect.effect_region(size, Vector2(0.001, 0.001), 0.32)
	assert_vector(edge.position).is_equal(Vector2i.ZERO)
	assert_bool(Rect2i(Vector2i.ZERO, size).encloses(edge)).is_true()
	var rays: Rect2i = effect.effect_region(size, Vector2(0.5, 0.5), 0.06, 0.0028, 0.028, 0.3)
	assert_bool(rays.encloses(effect.effect_region(size, Vector2(0.5, 0.5), 0.06))).is_true()
	assert_bool(rays.has_point(Vector2i(640, 550))).is_true()
	assert_bool(rays.has_point(Vector2i(640, 600))).is_false()


func _capture_image(viewport: SubViewport) -> Image:
	for frame in 5:
		await get_tree().process_frame
	RenderingServer.force_draw(false)
	# GdUnit's CLI can advance process frames without drawing. Render a second
	# frame after the first submission so scene/depth updates have been consumed.
	await get_tree().process_frame
	RenderingServer.force_draw(false)
	return viewport.get_texture().get_image()


func _capture(viewport: SubViewport) -> float:
	var image := await _capture_image(viewport)
	var luminance := 0.0
	for y in range(0, image.get_height(), 4):
		for x in range(0, image.get_width(), 4):
			luminance += image.get_pixel(x, y).get_luminance()
	return luminance


func _brightest_pixel(image: Image) -> Vector2i:
	var brightest := Vector2i.ZERO
	var brightest_luminance := -1.0
	for y in image.get_height():
		for x in image.get_width():
			var luminance := image.get_pixel(x, y).get_luminance()
			if luminance > brightest_luminance:
				brightest = Vector2i(x, y)
				brightest_luminance = luminance
	return brightest


func _scene() -> Dictionary:
	var viewport: SubViewport = auto_free(SubViewport.new())
	viewport.size = Vector2i(321, 241)
	viewport.own_world_3d = true
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(viewport)
	var camera := Camera3D.new()
	viewport.add_child(camera)
	camera.current = true
	var environment := WorldEnvironment.new()
	environment.environment = Environment.new()
	environment.environment.background_mode = Environment.BG_COLOR
	environment.environment.background_color = Color.BLACK
	viewport.add_child(environment)
	var effect: CompositorEffect = load("res://addons/lens_effects/lens_flare_compositor_effect.gd").new()
	effect.Rays_Strength = 0.0
	effect.enabled = true
	environment.compositor = Compositor.new()
	environment.compositor.compositor_effects = [effect]
	var blocker := MeshInstance3D.new()
	blocker.mesh = QuadMesh.new()
	blocker.position.z = -2.0
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.albedo_color = Color.BLACK
	blocker.material_override = material
	viewport.add_child(blocker)
	return {"viewport": viewport, "camera": camera, "effect": effect, "blocker": blocker, "environment": environment.environment}


func test_saturated_region_emerges_from_source_energy_after_tonemapping() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var effect: CompositorEffect = scene.effect
	var environment: Environment = scene.environment
	(scene.blocker as MeshInstance3D).hide()
	environment.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	environment.tonemap_white = 6.0
	# Deliberately overexpose: this checks saturation, not the production preset.
	environment.tonemap_exposure = 1.1
	var counts: Array[int] = []
	for radius: float in [0.002, 0.008]:
		effect.set_sun(Vector2(0.5, 0.5), Color(1, 1, 1, 0.4), 1.0, 1.0, radius)
		var image := await _capture_image(viewport)
		var count := 0
		for x in range(140, 181):
			var color := image.get_pixel(x, 120)
			if minf(color.r, minf(color.g, color.b)) > 0.9:
				count += 1
		counts.append(count)
	assert_int(counts[1]).is_greater(counts[0])


## Real GPU coverage: source visibility, reverse-Z occlusion, MSAA resolve and
## non-workgroup-aligned viewport sizes. Projection itself has separate tests.
func test_flare_obeys_depth_and_source_visibility() -> void:
	# Vulkan guarantees 4x framebuffer samples; 2x is optional on software drivers.
	for msaa: int in [Viewport.MSAA_DISABLED, Viewport.MSAA_4X]:
		var scene := _scene()
		var viewport: SubViewport = scene.viewport
		var effect: CompositorEffect = scene.effect
		var blocker: MeshInstance3D = scene.blocker
		viewport.msaa_3d = msaa
		blocker.hide()
		effect.set_sun(Vector2(0.5, 0.5), Color(1, 1, 1, 40), 1.0, 1.0, 0.004)
		var visible_light := await _capture(viewport)
		assert_float(visible_light).is_greater(1.0)
		blocker.show()
		assert_float(await _capture(viewport)) \
			.override_failure_message("Solar source must be occluded with MSAA mode %d" % msaa) \
			.is_less(visible_light * 0.01)
		blocker.hide()
		effect.set_sun(Vector2(0.5, 0.5), Color(1, 1, 1, 40), -1.0, 1.0, 0.004)
		assert_float(await _capture(viewport)).is_less(visible_light * 0.01)
		effect.set_sun(Vector2(1.1, 0.5), Color(1, 1, 1, 40), 1.0, 1.0, 0.004)
		assert_float(await _capture(viewport)).is_less(visible_light * 0.01)


func test_optics_form_a_horizontal_streak_without_a_broad_round_ghost() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var effect: CompositorEffect = scene.effect
	(scene.blocker as MeshInstance3D).hide()
	effect.set_sun(Vector2(0.5, 0.5), Color(1, 1, 1, 40), 1.0, 1.0, 0.004)
	var image := await _capture_image(viewport)
	var horizontal := image.get_pixel(204, 120).get_luminance()
	assert_float(horizontal).is_greater(0.001)
	assert_float(image.get_pixel(160, 164).get_luminance()).is_less(horizontal * 0.5)
	var inner_glare := image.get_pixel(175, 135).get_luminance()
	assert_float(inner_glare).is_greater(0.001)


func test_streak_follows_source_without_reflections_and_can_be_disabled() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var effect: CompositorEffect = scene.effect
	(scene.blocker as MeshInstance3D).hide()
	effect.set_sun(Vector2(0.75, 0.3), Color(1, 1, 1, 40), 1.0, 1.0, 0.004)
	var first := await _capture_image(viewport)
	assert_float(first.get_pixel(240, 72).get_luminance()).is_greater(0.01)
	assert_float(first.get_pixel(116, 147).get_luminance()).is_less(0.0001)
	effect.set_sun(Vector2(0.55, 0.6), Color(1, 1, 1, 40), 1.0, 1.0, 0.004)
	var moved := await _capture_image(viewport)
	assert_float(moved.get_pixel(176, 144).get_luminance()).is_greater(0.01)
	assert_float(moved.get_pixel(240, 72).get_luminance()).is_less(0.0001)
	effect.Streak_Fraction = 0.0
	effect.Glare_Fraction = 0.0
	assert_float(await _capture(viewport)).is_less(0.0001)
	# Disabled optics must not disable independently authored gas scattering.
	effect.Rays_Strength = 0.4
	assert_float(await _capture(viewport)).is_greater(0.01)
	effect.Rays_Strength = 0.0
	assert_float(await _capture(viewport)).is_less(0.0001)
	# Re-enable optics without recreating the compositor or viewport.
	effect.Streak_Fraction = 0.08
	var resumed := await _capture_image(viewport)
	assert_float(resumed.get_pixel(176, 144).get_luminance()).is_greater(0.01)


func test_world_direction_is_projected_with_the_current_render_camera() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var camera: Camera3D = scene.camera
	var effect: CompositorEffect = scene.effect
	(scene.blocker as MeshInstance3D).hide()
	effect.Streak_Fraction = 0.0
	effect.Glare_Fraction = 1.0
	var sun_direction := camera.project_ray_normal(Vector2(200.0, 70.0))
	# Keep the peak below saturation so its position is not a clipped plateau.
	effect.set_sun_direction(sun_direction, Color(1, 1, 1, 0.01), 0.01)
	var initial_image := await _capture_image(viewport)
	var initial_peak := _brightest_pixel(initial_image)
	var initial_expected := camera.unproject_position(camera.global_position + sun_direction * 100.0)
	assert_float(absf(float(initial_peak.x) - initial_expected.x)).is_less(8.0)
	assert_float(absf(float(initial_peak.y) - initial_expected.y)).is_less(8.0)

	camera.rotation.y = 0.2
	camera.rotation.x = 0.1
	var rotated_image := await _capture_image(viewport)
	var rotated_peak := _brightest_pixel(rotated_image)
	var rotated_expected := camera.unproject_position(camera.global_position + sun_direction * 100.0)
	assert_float(absf(float(rotated_peak.x) - rotated_expected.x)).is_less(8.0)
	assert_float(absf(float(rotated_peak.y) - rotated_expected.y)).is_less(8.0)
	assert_float(absf(float(rotated_peak.x - initial_peak.x) - (rotated_expected.x - initial_expected.x))) \
		.is_less(2.0)
	assert_int(abs(rotated_peak.x - initial_peak.x)).is_greater(10)


func test_ray_occlusion_weight_controls_shadows_without_dimming_clear_side() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var effect: CompositorEffect = scene.effect
	var blocker: MeshInstance3D = scene.blocker
	effect.Streak_Fraction = 0.0
	effect.Glare_Fraction = 0.0
	effect.Rays_Strength = 0.4
	effect.Rays_Radius = 0.4
	(blocker.mesh as QuadMesh).size = Vector2(0.15, 0.25)
	blocker.position = (scene.camera as Camera3D).project_position(Vector2(184.5, 120.5), 2.0)
	effect.Rays_Shadow_Weight = 0.0
	effect.set_sun(Vector2(0.5, 0.5), Color.WHITE, 1.0, 1.0, 0.004)
	var unmasked := await _capture_image(viewport)
	effect.Rays_Shadow_Weight = 2.0
	var masked := await _capture_image(viewport)
	assert_float(masked.get_pixel(204, 120).get_luminance()).is_less(unmasked.get_pixel(204, 120).get_luminance() * 0.8)
	assert_float(masked.get_pixel(116, 120).get_luminance()).is_equal_approx(unmasked.get_pixel(116, 120).get_luminance(), 0.001)
	effect.Rays_Samples = 96
	var refined := await _capture_image(viewport)
	assert_float(refined.get_pixel(116, 120).get_luminance()).is_equal_approx(masked.get_pixel(116, 120).get_luminance(), 0.001)


func test_streak_fades_outward_and_squeeze_extends_horizontal_response() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var effect: CompositorEffect = scene.effect
	(scene.blocker as MeshInstance3D).hide()
	effect.Squeeze = 1.0
	effect.Glare_Fraction = 0.0
	effect.set_sun(Vector2(0.5, 0.5), Color(1, 1, 1, 4), 1.0, 1.0, 0.004)
	var narrow := await _capture_image(viewport)
	assert_float(narrow.get_pixel(164, 120).get_luminance()).is_greater(narrow.get_pixel(180, 120).get_luminance())
	assert_float(narrow.get_pixel(180, 120).get_luminance()).is_greater(narrow.get_pixel(204, 120).get_luminance())
	effect.Squeeze = 2.4
	var wide := await _capture_image(viewport)
	assert_float(wide.get_pixel(220, 120).get_luminance()).is_greater(narrow.get_pixel(220, 120).get_luminance() * 1.5)
	assert_float(wide.get_pixel(160, 140).get_luminance()).is_less(0.0001)


func test_lens_weights_partition_camera_response_and_reject_overallocation() -> void:
	var lens := load("res://resources/solar_anamorphic_lens.tres").duplicate(true)
	assert_float(lens.direct_fraction() + lens.Glare_Fraction + lens.Streak_Fraction + lens.Ghost_Fraction + lens.Halo_Fraction).is_equal_approx(1.0, 0.00001)
	lens.Glare_Fraction = 2.0
	lens.Streak_Fraction = 2.0
	assert_float(lens.direct_fraction()).is_equal(0.0)


func _linear_energy(image: Image) -> float:
	var energy := 0.0
	for y in image.get_height():
		for x in image.get_width():
			energy += image.get_pixel(x, y).srgb_to_linear().get_luminance()
	return energy / (image.get_height() * image.get_height())


func test_psf_energy_follows_camera_response_not_squeeze_or_resolution() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var effect: CompositorEffect = scene.effect
	(scene.blocker as MeshInstance3D).hide()
	# Dim input keeps readback below clipping; compare scene-linear camera response,
	# not brightness after display saturation. Fractions/tint remain unchanged.
	var color := Color(1.0, 1.0, 1.0, 0.04)
	effect.set_sun(Vector2(0.5, 0.5), color, 1.0, 1.0, 0.002)
	var small := _linear_energy(await _capture_image(viewport))
	effect.set_sun(Vector2(0.5, 0.5), color, 1.0, 1.0, 0.004)
	var larger := _linear_energy(await _capture_image(viewport))
	var source := preload("res://scripts/stellar_source.gd")
	var expected_ratio: float = source.lens_flux(0.004) / source.lens_flux(0.002)
	assert_float(larger / small).is_equal_approx(expected_ratio, 0.15)
	var coating: Color = effect.Lens_Tint
	var transmitted: float = effect.Glare_Fraction * (0.7 + 0.3 * coating.get_luminance()) \
		+ effect.Streak_Fraction * coating.get_luminance()
	var expected: float = source.lens_flux(0.004) * color.a * transmitted
	assert_float(larger / expected).is_equal_approx(1.0, 0.15)
	effect.Squeeze = 2.6
	var stretched := _linear_energy(await _capture_image(viewport))
	assert_float(stretched / larger).is_equal_approx(1.0, 0.12)
	viewport.size = Vector2i(642, 482)
	var resized := _linear_energy(await _capture_image(viewport))
	assert_float(resized / stretched).is_equal_approx(1.0, 0.12)


func test_projected_source_radius_is_resolution_independent_and_follows_fov() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var camera: Camera3D = scene.camera
	var first := LensFlareEffectScript.project_sun_direction(Vector3.FORWARD, 0.00465,
		camera.global_transform, camera.get_camera_projection(), viewport.size)
	viewport.size = Vector2i(642, 482)
	var resized := LensFlareEffectScript.project_sun_direction(Vector3.FORWARD, 0.00465,
		camera.global_transform, camera.get_camera_projection(), viewport.size)
	assert_float(resized.projected_radius / first.projected_radius).is_equal_approx(1.0, 0.01)
	camera.fov = 35.0
	var zoomed := LensFlareEffectScript.project_sun_direction(Vector3.FORWARD, 0.00465,
		camera.global_transform, camera.get_camera_projection(), viewport.size)
	assert_float(zoomed.projected_radius).is_greater(resized.projected_radius)


func test_camera_lens_preset_instances_keep_independent_settings() -> void:
	var preset := load("res://resources/solar_anamorphic_lens.tres")
	var original_squeeze: float = preset.Squeeze
	var first := preset.duplicate(true)
	var second := preset.duplicate(true)
	first.Squeeze = 2.4
	first.Streak_Fraction = 0.0
	first.enabled = true
	assert_float(second.Squeeze).is_equal(original_squeeze)
	assert_float(second.Streak_Fraction).is_greater(0.0)
	assert_bool(second.enabled).is_false()


func test_source_size_does_not_change_the_depth_occlusion_footprint() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var effect: CompositorEffect = scene.effect
	var blocker: MeshInstance3D = scene.blocker
	(blocker.mesh as QuadMesh).size = Vector2(0.08, 0.08)
	for source_radius: float in [0.002, 0.008]:
		blocker.hide()
		effect.set_sun(Vector2(0.5, 0.5), Color(1, 1, 1, 40), 1.0, 1.0, source_radius)
		var visible_light := await _capture(viewport)
		assert_float(visible_light).is_greater(0.1)
		blocker.show()
		assert_float(await _capture(viewport)).is_less(visible_light * 0.01)


func test_flare_survives_repeated_viewport_resize() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var effect: CompositorEffect = scene.effect
	(scene.blocker as MeshInstance3D).hide()
	for size: Vector2i in [Vector2i(321, 241), Vector2i(481, 319), Vector2i(321, 241)]:
		viewport.size = size
		effect.set_sun(Vector2(0.5, 0.5), Color(1, 1, 1, 40), 1.0, 1.0, 0.004)
		var image := await _capture_image(viewport)
		assert_vector(image.get_size()).is_equal(size)
		var visible_light := await _capture(viewport)
		assert_float(visible_light).is_greater(1.0)
		effect.set_sun(Vector2(0.5, 0.5), Color(1, 1, 1, 40), -1.0, 1.0, 0.004)
		assert_float(await _capture(viewport)).is_less(visible_light * 0.01)


func test_lens_artifact_can_overlay_foreground_without_casting_world_shadows() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var effect: CompositorEffect = scene.effect
	var blocker: MeshInstance3D = scene.blocker
	var camera: Camera3D = scene.camera
	(blocker.mesh as QuadMesh).size = Vector2(0.15, 0.25)
	blocker.position = camera.project_position(Vector2(204.5, 120.5), 2.0)
	effect.set_sun(Vector2(0.5, 0.5), Color(1, 1, 1, 40), 1.0, 1.0, 0.004)
	blocker.hide()
	var clear := await _capture_image(viewport)
	blocker.show()
	var foreground := await _capture_image(viewport)
	assert_float(clear.get_pixel(204, 120).get_luminance()).is_greater(0.001)
	assert_float(foreground.get_pixel(204, 120).get_luminance()).is_equal_approx(clear.get_pixel(204, 120).get_luminance(), 0.001)
	assert_float(foreground.get_pixel(0, 0).get_luminance()).is_less(0.0001)


func test_light_shafts_follow_occluders_without_brightening_foreground() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var effect: CompositorEffect = scene.effect
	var blocker: MeshInstance3D = scene.blocker
	var camera: Camera3D = scene.camera
	effect.Streak_Fraction = 0.0
	effect.Glare_Fraction = 0.0
	effect.Rays_Strength = 0.4
	effect.Rays_Radius = 0.4
	(blocker.mesh as QuadMesh).size = Vector2(0.15, 0.25)
	blocker.position = camera.project_position(Vector2(184.5, 120.5), 2.0)
	for msaa: int in [Viewport.MSAA_DISABLED, Viewport.MSAA_4X]:
		viewport.msaa_3d = msaa
		effect.set_sun(Vector2(0.5, 0.5), Color.WHITE, 1.0, 1.0, 0.004)
		blocker.hide()
		var clear := await _capture_image(viewport)
		blocker.show()
		var shadow := await _capture_image(viewport)
		var light := clear.get_pixel(204, 120).get_luminance()
		assert_float(light).is_greater(0.01)
		assert_float(shadow.get_pixel(204, 120).get_luminance()).is_less(light * 0.8)
		assert_float(shadow.get_pixel(116, 120).get_luminance()).is_greater(clear.get_pixel(116, 120).get_luminance() * 0.95)
		assert_float(shadow.get_pixel(184, 120).get_luminance()).is_less(0.0001)
		assert_float(shadow.get_pixel(0, 0).get_luminance()).is_less(0.0001)
	blocker.hide()
	for source: Vector2 in [Vector2(-0.1, 0.5), Vector2(1.1, 0.5)]:
		effect.set_sun(source, Color.WHITE, 1.0, 1.0, 0.004)
		assert_float(await _capture(viewport)).is_less(0.0001)
	effect.set_sun(Vector2(0.5, 0.5), Color.WHITE, -1.0, 1.0, 0.004)
	assert_float(await _capture(viewport)).is_less(0.0001)


func test_resolved_disc_glare_has_a_flat_interior_instead_of_a_central_peak() -> void:
	var scene := _scene()
	var effect: CompositorEffect = scene.effect
	(scene.blocker as MeshInstance3D).hide()
	effect.Streak_Fraction = 0.0
	effect.Glare_Fraction = 1.0
	effect.set_sun(Vector2(0.5, 0.5), Color(1, 1, 1, 0.01), 1.0, 1.0, 0.2)
	var image := await _capture_image(scene.viewport)
	var centre := image.get_pixel(160, 120).srgb_to_linear().get_luminance()
	var interior := image.get_pixel(190, 120).srgb_to_linear().get_luminance()
	assert_float(centre).is_greater(0.001)
	assert_float(interior / centre).is_greater(0.7)


func test_production_lens_preserves_source_colour_without_a_fixed_blue_cast() -> void:
	var scene := _scene()
	var effect: CompositorEffect = scene.effect
	(scene.blocker as MeshInstance3D).hide()
	var preset := load("res://resources/solar_anamorphic_lens.tres")
	assert_bool(preset.Lens_Tint == Color.WHITE).is_true()
	effect.Lens_Tint = preset.Lens_Tint
	effect.Ghost_Fraction = 0.1
	effect.Halo_Fraction = 0.1
	for colour: Color in [Color(1, 0, 0, 40), Color(0, 0, 1, 40)]:
		effect.set_sun(Vector2(0.5, 0.5), colour, 1.0, 1.0, 0.004)
		var image := await _capture_image(scene.viewport)
		var pixel := image.get_pixel(180, 120)
		if colour.r > 0.0:
			assert_float(pixel.r).is_greater(0.001)
			assert_float(pixel.b).is_less(0.0001)
		else:
			assert_float(pixel.b).is_greater(0.001)
			assert_float(pixel.r).is_less(0.0001)


func test_secondary_streak_gain_does_not_dim_the_primary_streak() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var effect: CompositorEffect = scene.effect
	(scene.blocker as MeshInstance3D).hide()
	effect.Glare_Fraction = 0.0
	effect.Streak_Diagonal_Gain = 0.0
	effect.Streak_Width = 0.0005
	effect.Streak_Fraction = 0.01
	effect.Streak_Secondary_Gain = 0.0
	effect.set_sun(Vector2(0.5, 0.5), Color.WHITE, 1.0, 1.0, 0.003)
	var primary_only := await _capture_image(viewport)
	var direct: float = effect.direct_fraction()
	effect.Streak_Secondary_Gain = 2.0
	var double_streak := await _capture_image(viewport)
	assert_float(effect.direct_fraction()).is_less(direct)
	assert_float(double_streak.get_pixel(178, 122).get_luminance()).is_greater(
		primary_only.get_pixel(178, 122).get_luminance() + 0.005)
	assert_float(double_streak.get_pixel(178, 120).get_luminance()).is_greater_equal(
		primary_only.get_pixel(178, 120).get_luminance())


func test_planet_disc_occludes_flare_without_a_depth_mesh() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var effect: CompositorEffect = scene.effect
	(scene.blocker as MeshInstance3D).hide()
	effect.set_sun_direction(Vector3.FORWARD, Color(1, 1, 1, 0.3), 0.05)
	var unobstructed := await _capture_image(viewport)
	var partial := Vector3(0.045, 0.0, -1.0).normalized()
	effect.set_sun_direction(Vector3.FORWARD, Color(1, 1, 1, 0.3), 0.05, 1.0,
		PackedVector4Array([Vector4(partial.x, partial.y, partial.z, cos(0.055))]))
	var eclipse := await _capture_image(viewport)
	effect.set_sun_direction(Vector3.FORWARD, Color(1, 1, 1, 0.3), 0.05, 1.0,
		PackedVector4Array([Vector4(0.0, 0.0, -1.0, cos(0.12))]))
	var total := await _capture_image(viewport)
	var point := Vector2i(190, 120)
	var clear_light := unobstructed.get_pixelv(point).get_luminance()
	var partial_light := eclipse.get_pixelv(point).get_luminance()
	assert_float(partial_light).is_greater(0.005)
	assert_float(partial_light).is_less(clear_light * 0.95)
	assert_float(total.get_pixelv(point).get_luminance()).is_less(0.001)


func test_eclipse_selection_keeps_only_overlapping_planets_in_front() -> void:
	var observer := PackedFloat64Array([0.0, 0.0, 0.0])
	var star := CelestialBodyRecord.new()
	star.position = PackedFloat64Array([0.0, 0.0, 1000.0])
	star.radius = 10.0
	var projection := CelestialProjection.sun(observer, star.position, star.radius)
	var planets: Array[CelestialBodyRecord] = []
	for position: Vector3 in [Vector3(0, 0, 500), Vector3(0, 0, 2000), Vector3(100, 0, 500)]:
		var planet := CelestialBodyRecord.new()
		planet.kind = "Planet"
		planet.position = PackedFloat64Array([position.x, position.y, position.z])
		planet.radius = 10.0
		planets.append(planet)
	var masks := WorldPresentation._stellar_planet_occluders(observer, star, projection, planets)
	assert_int(masks.size()).is_equal(1)
	if masks.size() == 1:
		assert_float(masks[0].w).is_equal_approx(cos(asin(10.0 / 500.0)), 0.000001)


func test_planet_eclipse_attenuates_godray_without_lens_optics() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var effect: CompositorEffect = scene.effect
	(scene.blocker as MeshInstance3D).hide()
	effect.Glare_Fraction = 0.0
	effect.Streak_Fraction = 0.0
	effect.Rays_Strength = 0.4
	var point := Vector2i(200, 120)
	var partial := Vector3(0.045, 0.0, -1.0).normalized()
	var masks: Array[PackedVector4Array] = [
		PackedVector4Array(),
		PackedVector4Array([Vector4(partial.x, partial.y, partial.z, cos(0.055))]),
		PackedVector4Array([Vector4(0.0, 0.0, -1.0, cos(0.12))]),
	]
	var levels: Array[float] = []
	for mask in masks:
		effect.set_sun_direction(Vector3.FORWARD, Color.WHITE, 0.05, 1.0, mask)
		var image := await _capture_image(viewport)
		levels.append(image.get_pixelv(point).get_luminance())
	assert_float(levels[1]).is_greater(0.005)
	assert_float(levels[1]).is_less(levels[0] * 0.95)
	assert_float(levels[2]).is_less(0.001)
	# A small planet covers the physical disc, but not the one-pixel depth footprint.
	effect.set_sun_direction(Vector3.FORWARD, Color(1, 1, 1, 200), 0.001)
	var small_clear := await _capture_image(viewport)
	assert_float(small_clear.get_pixelv(point).get_luminance()).is_greater(0.005)
	effect.set_sun_direction(Vector3.FORWARD, Color(1, 1, 1, 200), 0.001, 1.0,
		PackedVector4Array([Vector4(0.0, 0.0, -1.0, cos(0.002))]))
	var small_eclipse := await _capture_image(viewport)
	assert_float(small_eclipse.get_pixelv(point).get_luminance()).is_less(0.001)


func test_stellar_lens_response_uses_surface_radiance_and_apparent_area() -> void:
	var source := preload("res://scripts/stellar_source.gd")
	var cool := source.radiance_scale(0.85)
	var hot := source.radiance_scale(0.30)
	assert_float(source.radiance_scale(0.60)).is_equal(1.0)
	assert_float(source.lens_flux(0.004, hot)).is_greater(source.lens_flux(0.004, cool))
	assert_float(source.lens_flux(0.012, cool)).is_greater(source.lens_flux(0.004, 1.0))


func test_stellar_irradiance_is_solar_at_one_au_and_quarters_at_two_au() -> void:
	var source := preload("res://scripts/stellar_source.gd")
	var ratio := source.SOLAR_RADIUS_M / source.ASTRONOMICAL_UNIT_M
	assert_float(source.relative_irradiance(asin(ratio), 1.0)).is_equal_approx(1.0, 0.00001)
	assert_float(source.relative_irradiance(asin(ratio * 0.5), 1.0)).is_equal_approx(0.25, 0.00001)
	assert_float(source.relative_irradiance(0.0, 1.0)).is_equal(0.0)


func test_hdr_glow_spreads_beyond_the_rendered_source() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var source: MeshInstance3D = scene.blocker
	(source.mesh as QuadMesh).size = Vector2(0.08, 0.08)
	var material := ShaderMaterial.new()
	var shader := Shader.new()
	shader.code = "shader_type spatial; render_mode unshaded; void fragment() { ALBEDO = vec3(30.0); }"
	material.shader = shader
	source.material_override = material
	scene.effect.enabled = false
	var environment: Environment = scene.environment
	var without_glow := await _capture_image(viewport)
	WorldPresentation.configure_space_glow(environment)
	var with_glow := await _capture_image(viewport)
	for x: int in [167, 172]:
		assert_float(with_glow.get_pixel(x, 120).get_luminance()).is_greater(
			without_glow.get_pixel(x, 120).get_luminance() + 0.001)


func test_production_godray_reaches_the_outer_screen() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	viewport.size = Vector2i(427, 241)
	(scene.blocker as MeshInstance3D).hide()
	var lens: CompositorEffect = load("res://resources/solar_anamorphic_lens.tres").duplicate(true)
	lens.enabled = true
	lens.Streak_Fraction = 0.0
	lens.Ghost_Fraction = 0.0
	lens.Halo_Fraction = 0.0
	var environment := viewport.find_children("*", "WorldEnvironment", false, false)[0] as WorldEnvironment
	environment.compositor.compositor_effects = [lens]
	lens.set_sun(Vector2(0.5, 0.5), Color.WHITE, 1.0, 1.0, 0.004)
	var image := await _capture_image(viewport)
	for point: Vector2i in [Vector2i(22, 120), Vector2i(404, 120), Vector2i(213, 228)]:
		assert_float(image.get_pixelv(point).get_luminance()).is_greater(0.004)


func test_resolved_source_remains_visible_when_only_its_centre_is_blocked() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var effect: CompositorEffect = scene.effect
	var blocker: MeshInstance3D = scene.blocker
	(blocker.mesh as QuadMesh).size = Vector2(0.4, 0.4)
	effect.set_sun(Vector2(0.5, 0.5), Color(1, 1, 1, 0.4), 1.0, 50.0, 50.0 / 241.0)
	blocker.hide()
	var clear := await _capture(viewport)
	blocker.show()
	var partial := await _capture(viewport)
	assert_float(clear).is_greater(0.001)
	assert_float(partial).is_greater(clear * 0.3)
	assert_float(partial).is_less(clear * 0.99)


func test_off_axis_reflections_preserve_energy_and_mirror_with_the_source() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var effect: CompositorEffect = scene.effect
	(scene.blocker as MeshInstance3D).hide()
	effect.Streak_Fraction = 0.0
	effect.Glare_Fraction = 0.0
	effect.Lens_Tint = Color.WHITE
	for component: String in ["Ghost_Fraction", "Halo_Fraction"]:
		effect.set(component, 0.3)
		effect.set_sun(Vector2(0.3, 0.4), Color(1, 1, 1, 0.4), 1.0, 1.0, 0.004)
		var left := await _capture_image(viewport)
		effect.set_sun(Vector2(0.7, 0.6), Color(1, 1, 1, 0.4), 1.0, 1.0, 0.004)
		var right := await _capture_image(viewport)
		var expected: float = preload("res://scripts/stellar_source.gd").lens_flux(0.004) * 0.4 * 0.3
		assert_float(_linear_energy(left) / expected).is_equal_approx(1.0, 0.18)
		for y in range(0, left.get_height(), 4):
			for x in range(0, left.get_width(), 4):
				assert_float(left.get_pixel(x, y).get_luminance()).is_equal_approx(
					right.get_pixel(right.get_width() - 1 - x, right.get_height() - 1 - y).get_luminance(), 0.005)
		effect.set(component, 0.0)


func test_internal_reflections_are_independent_normalized_and_occluded() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var effect: CompositorEffect = scene.effect
	var blocker: MeshInstance3D = scene.blocker
	blocker.hide()
	effect.Streak_Fraction = 0.0
	effect.Glare_Fraction = 0.0
	effect.Lens_Tint = Color.WHITE
	effect.set_sun(Vector2(0.5, 0.5), Color(1.0, 1.0, 1.0, 0.4), 1.0, 1.0, 0.004)
	assert_float(await _capture(viewport)).is_less(0.0001)
	for component: String in ["Ghost_Fraction", "Halo_Fraction"]:
		effect.set(component, 0.3)
		assert_float(effect.direct_fraction()).is_equal_approx(0.7, 0.0001)
		var image := await _capture_image(viewport)
		var expected: float = preload("res://scripts/stellar_source.gd").lens_flux(0.004) * 0.4 * 0.3
		assert_float(_linear_energy(image) / expected).is_equal_approx(1.0, 0.22)
		if component == "Halo_Fraction":
			assert_float(image.get_pixel(160, 120).get_luminance()).is_less(0.0001)
			assert_float(image.get_pixel(182, 120).get_luminance()).is_greater(0.001)
		blocker.show()
		assert_float(await _capture(viewport)).is_less(0.0001)
		blocker.hide()
		effect.set(component, 0.0)
	effect.Ghost_Fraction = 2.0
	effect.Halo_Fraction = 2.0
	assert_float(effect.direct_fraction()).is_equal_approx(0.0, 0.0001)


func test_wide_lens_scatter_redistributes_glare_without_adding_energy() -> void:
	var scene := _scene()
	var effect: CompositorEffect = scene.effect
	var viewport: SubViewport = scene.viewport
	(scene.blocker as MeshInstance3D).hide()
	effect.Streak_Fraction = 0.0
	effect.Glare_Fraction = 0.2
	effect.Lens_Tint = Color.WHITE
	effect.set_sun(Vector2(0.5, 0.5), Color(1, 1, 1, 0.04), 1.0, 1.0, 0.003)
	var compact := await _capture_image(viewport)
	effect.Veil_Share = 1.0
	effect.Veil_Width = 0.12
	effect.set_sun(Vector2(0.5, 0.5), Color(1, 1, 1, 0.04), 1.0, 1.0, 0.003)
	var wide := await _capture_image(viewport)
	assert_float(_linear_energy(wide) / _linear_energy(compact)).is_equal_approx(1.0, 0.18)
	assert_float(wide.get_pixel(160, 120).get_luminance()).is_less(compact.get_pixel(160, 120).get_luminance())
	assert_float(wide.get_pixel(160, 150).get_luminance()).is_greater(compact.get_pixel(160, 150).get_luminance())
	(scene.blocker as MeshInstance3D).show()
	assert_float(await _capture(viewport)).is_less(0.0001)


func test_radial_light_fades_progressively_without_a_bright_outer_rim() -> void:
	var scene := _scene()
	var viewport: SubViewport = scene.viewport
	var effect: CompositorEffect = scene.effect
	(scene.blocker as MeshInstance3D).hide()
	effect.Streak_Fraction = 0.0
	effect.Glare_Fraction = 0.0
	effect.Rays_Strength = 0.5
	effect.Rays_Radius = 0.4
	effect.set_sun(Vector2(0.5, 0.5), Color.WHITE, 1.0, 1.0, 0.004)
	var image := await _capture_image(viewport)
	var previous := image.get_pixel(160, 120).get_luminance()
	for offset: int in [8, 16, 24, 32, 48, 64, 80, 96]:
		var light := image.get_pixel(160, 120 + offset).get_luminance()
		assert_float(light).is_less_equal(previous)
		previous = light
	assert_float(image.get_pixel(160, 200).get_luminance()).is_less(
		image.get_pixel(160, 168).get_luminance() * 0.55)
	assert_float(image.get_pixel(160, 217).get_luminance()).is_less(0.0001)
