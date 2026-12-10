extends GdUnitTestSuite

const ShipController = preload("res://scripts/ship_controller.gd")


func test_motion_correction_keeps_the_rendered_transform_for_smoothing() -> void:
	var ship := ShipController.new()
	add_child(ship)
	ship.initialize(1, PackedFloat64Array([0.0, 0.0, 0.0]), PackedFloat64Array([0.0, 0.0, 0.0]))
	ship.set_as_player()

	ship.reconcile_motion(PackedFloat64Array([10.0, 0.0, 0.0]), Vector3(1.0, 0.0, 0.0), 1)

	assert_vector(ship.global_position).is_equal(Vector3.ZERO)
	ship.free()


func test_rust_visibility_is_applied_to_the_ship_node() -> void:
	var ship := ShipController.new()
	add_child(ship)
	ship.initialize(1, PackedFloat64Array([0.0, 0.0, 0.0]), PackedFloat64Array([0.0, 0.0, 0.0]))
	ship.set_velocity(Vector3(30_000.0, 0.0, 0.0))
	ship._process(0.1)
	assert_bool(ship.visible).is_false()
	ship.set_as_player()
	ship._process(0.1)
	assert_bool(ship.visible).is_true()
	ship.clear_as_player()
	ship._process(0.1)
	assert_bool(ship.visible).is_false()
	ship.free()


func test_warp_exposes_continuous_world_position_for_celestial_parallax() -> void:
	var ship := ShipController.new()
	add_child(ship)
	ship.initialize(1, PackedFloat64Array([0.0, 0.0, 0.0]), PackedFloat64Array([0.0, 0.0, 0.0]))
	ship.set_as_player()

	ship.set_velocity(Vector3(30_000.0, 0.0, 0.0))
	ship._process(0.05)

	var capped_position: PackedFloat64Array = ship.server_position()
	var world_position: PackedFloat64Array = ship.world_presentation_position()
	assert_float(capped_position[0]).is_equal_approx(10_000.0, 0.001)
	assert_float(world_position[0]).is_equal_approx(15_000.0, 0.001)
	ship.free()


func test_arrow_meshes_are_shared_and_transforms_preserve_geometry() -> void:
	var ship := auto_free(ShipController.new()) as Node3D
	add_child(ship)
	ship.set_as_player()
	var arrow: Node3D = ship._vel_instance
	var shaft := arrow.get_child(0) as MeshInstance3D
	var head := arrow.get_child(1) as MeshInstance3D
	var shaft_mesh := shaft.mesh
	var head_mesh := head.mesh
	assert_object((ship._thr_instance.get_child(0) as MeshInstance3D).mesh).is_same(shaft_mesh)
	assert_object((ship._thr_instance.get_child(1) as MeshInstance3D).mesh).is_same(head_mesh)
	assert_bool(arrow.visible).is_false()
	for length: float in [10.0, 400.0, 1000.0]:
		for dir: Vector3 in [Vector3.FORWARD, Vector3.UP, Vector3(1, 2, 3).normalized()]:
			ShipController._update_arrow(arrow, dir, length)
			var tip := dir * length
			var head_size := minf(length * 0.2, 80.0)
			assert_bool(arrow.visible).is_true()
			assert_vector(arrow.transform * (shaft.transform * Vector3.BACK)).is_equal_approx(
				tip, Vector3.ONE * 0.001)
			assert_vector(arrow.transform * head.position).is_equal_approx(tip, Vector3.ONE * 0.001)
			var wing := arrow.transform * (head.transform * Vector3(1.0, 0.0, -2.0))
			assert_float((wing - tip).dot(dir)).is_equal_approx(-2.0 * head_size, 0.001)
			assert_float((wing - tip).slide(dir).length()).is_equal_approx(head_size, 0.001)
			assert_object(shaft.mesh).is_same(shaft_mesh)
			assert_object(head.mesh).is_same(head_mesh)
	ShipController._update_arrow(arrow, Vector3.ZERO, 350.0)
	assert_bool(arrow.visible).is_false()
	ShipController._update_arrow(arrow, Vector3.RIGHT, 0.49)
	assert_bool(arrow.visible).is_false()
	ship.set_as_player()
	assert_object(ship._vel_instance).is_same(arrow)
	ship.clear_as_player()
	assert_bool(arrow.visible).is_false()
	assert_object(ship._vel_instance).is_null()
	ship.set_as_player()
	assert_object((ship._vel_instance.get_child(0) as MeshInstance3D).mesh).is_same(shaft_mesh)
