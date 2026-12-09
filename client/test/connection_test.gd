## Inbound connection and presentation-seam contract tests.
##
## The Rust outcome commits typed client state and calls the final world target
## once. connection.gd owns only connection lifecycle and transport callbacks.
extends GdUnitTestSuite

const Connection = preload("res://test/fixtures/connection_socket.gd")
const Main = preload("res://scripts/main.gd")


func _state() -> Array:
	return [WorldSession.new(), PlayerLoadout.new()]


func test_sector_and_market_requests_share_welcome_gating_without_changing_bytes() -> void:
	var connection: Node = auto_free(Connection.new())
	connection.start_connection("ws://127.0.0.1:7878", "")
	connection.open_socket()
	var socket: RefCounted = connection.sockets[0]
	assert_int(socket.sent.size()).is_equal(1)  # Hello is allowed before Welcome.
	connection.send_move_command(Vector3(1, 2, 3))
	connection.send_market_refresh_command()
	assert_int(socket.sent.size()).is_equal(1)
	connection._accept_welcome(1, 2, PackedByteArray())
	connection.send_move_command(Vector3(1, 2, 3))
	connection.send_market_refresh_command()
	var command := ClientCommand.new()
	assert_int(socket.sent.size()).is_equal(3)
	assert_array(socket.sent[1]).contains_exactly(command.move_command(1, 2, 3).bytes)
	assert_array(socket.sent[2]).contains_exactly(command.market_refresh_command().bytes)
	connection.cancel_connection()
	connection.send_move_command(Vector3(1, 2, 3))
	connection.send_market_refresh_command()
	assert_int(socket.sent.size()).is_equal(3)


func test_send_reports_local_queue_result_without_retrying_gameplay_commands() -> void:
	var connection: Node = auto_free(Connection.new())
	connection.start_connection("ws://127.0.0.1:7878", "")
	connection.open_socket()
	var socket: RefCounted = connection.sockets[0]
	assert_bool(connection.send_move_command(Vector3.ONE)).is_false()
	connection._accept_welcome(1, 2, PackedByteArray())
	assert_bool(connection.send_move_command(Vector3.ONE)).is_true()
	socket.send_error = ERR_BUSY
	assert_bool(connection.send_move_command(Vector3.ONE)).is_false()
	assert_bool(connection.send_market_refresh_command()).is_false()
	assert_bool(connection.is_connected_to_server()).is_true()
	assert_int(socket.sent.size()).is_equal(2)
	socket.send_error = OK
	assert_bool(connection.send_market_refresh_command()).is_true()
	assert_int(socket.sent.size()).is_equal(3)
	connection.cancel_connection()
	assert_bool(connection.send_move_command(Vector3.ONE)).is_false()


func test_failed_hello_retries_without_extending_the_deadline() -> void:
	var connection: Node = auto_free(Connection.new())
	connection.start_connection("ws://127.0.0.1:7878", "")
	connection._process(80.0)
	var socket: RefCounted = connection.sockets[0]
	socket.send_error = ERR_BUSY
	connection.open_socket()
	assert_bool(connection.lifecycle().can_receive()).is_false()
	assert_bool(connection.is_connected_to_server()).is_false()
	assert_int(socket.sent.size()).is_equal(0)
	connection._process(2.0)
	assert_int(connection.sockets.size()).is_equal(2)
	connection.open_socket()
	assert_int(connection.sockets[1].sent.size()).is_equal(1)
	connection._process(8.0)
	assert_bool(connection.lifecycle().can_edit()).is_true()


func test_receive_loop_gates_world_messages_until_welcome() -> void:
	var connection: Node = auto_free(Connection.new())
	var state := _state()
	var target := _direct_target(state)
	connection.bind_client_state(state[0], state[1], target)
	var decoder := ServerMessageDecoder.new()
	connection.start_connection("ws://127.0.0.1:7878", "")
	var socket: RefCounted = connection.sockets[0]
	socket.received.append(decoder.test_packet("PlayerLoadoutSwitch"))
	socket.received.append(decoder.test_packet("MarketSnapshot"))
	connection.open_socket()
	assert_int(target.fitting_tick).is_equal(-1)
	assert_object(target.market_snapshot).is_null()
	assert_bool(connection.is_connected_to_server()).is_false()

	socket.received.append(decoder.test_packet("Welcome"))
	socket.received.append(decoder.test_packet("InitialState"))
	socket.received.append(decoder.test_packet("MarketSnapshot"))
	connection._process(0.0)
	assert_bool(connection.is_connected_to_server()).is_true()
	assert_bool(target.initial_state_seen).is_true()
	assert_object(target.market_snapshot).is_not_null()


func test_redirect_stops_old_socket_delivery_and_new_socket_requires_welcome() -> void:
	var connection: Node = auto_free(Connection.new())
	var state := _state()
	var target := _direct_target(state)
	connection.bind_client_state(state[0], state[1], target)
	var decoder := ServerMessageDecoder.new()
	connection.start_connection("ws://127.0.0.1:7878", "")
	var old_socket: RefCounted = connection.sockets[0]
	old_socket.received.append(decoder.test_packet("Welcome"))
	old_socket.received.append(decoder.test_packet("Redirect"))
	old_socket.received.append(decoder.test_packet("PlayerLoadoutSwitch"))
	connection.open_socket()
	assert_bool(connection.is_connected_to_server()).is_false()
	assert_int(old_socket.received.size()).is_equal(1)
	assert_int(target.fitting_tick).is_equal(-1)

	connection._process(0.0)
	var new_socket: RefCounted = connection.sockets[1]
	new_socket.received.append(decoder.test_packet("InitialState"))
	connection.open_socket()
	assert_bool(target.initial_state_seen).is_false()
	new_socket.received.append(decoder.test_packet("Welcome"))
	new_socket.received.append(decoder.test_packet("InitialState"))
	connection._process(0.0)
	assert_bool(target.initial_state_seen).is_true()


func test_cancel_clears_credentials_identity_and_stops_retries() -> void:
	var connection: Node = auto_free(Connection.new())
	connection.start_connection("wss://dawn.example", "a".repeat(64))
	connection.open_socket()
	connection._accept_welcome(1, 2, PackedByteArray([1, 2]))
	connection.cancel_connection()
	assert_bool(connection.lifecycle().can_edit()).is_true()
	assert_bool(connection.is_connected_to_server()).is_false()
	assert_str(connection._invite_token).is_empty()
	assert_int(connection._resume_ticket.size()).is_equal(0)
	assert_int(connection.player_id).is_equal(-1)
	connection._process(100.0)
	assert_int(connection.sockets.size()).is_equal(1)


func test_connection_timeout_stops_retries_and_clears_token() -> void:
	var connection: Node = auto_free(Connection.new())
	connection.start_connection("wss://dawn.example", "a".repeat(64))
	connection._process(90.0)
	assert_bool(connection.lifecycle().can_edit()).is_true()
	assert_str(connection._invite_token).is_empty()


func test_playtest_configuration_keeps_default_and_sends_invite_only_to_pinned_endpoint() -> void:
	var connection: Node = auto_free(Connection.new())
	assert_bool(connection.configure_endpoint("", "")).is_true()
	assert_str(connection._server_url).is_equal(Connection.SERVER_URL)
	var token := "a".repeat(64)
	assert_bool(connection.configure_endpoint("wss://dawn.example", token)).is_true()
	assert_array(connection._invite_headers()).contains_exactly(["Authorization: Bearer " + token])
	connection._server_url = "wss://different.example"
	assert_int(connection._invite_headers().size()).is_equal(0)
	connection._server_url = "wss://dawn.example"
	assert_int(connection._invite_headers().size()).is_equal(1)


func test_playtest_configuration_rejects_cleartext_remote_tokens_and_header_injection() -> void:
	var connection: Node = auto_free(Connection.new())
	var token := "a".repeat(64)
	assert_bool(connection.configure_endpoint("ws://remote.example", token)).is_false()
	assert_bool(connection.configure_endpoint("ws://127.0.0.1:7878", token)).is_true()
	assert_bool(connection.configure_endpoint("ws://127.0.0.1:7878@remote.example", token)).is_false()
	assert_bool(connection.configure_endpoint("wss://dawn.example?token=secret", token)).is_false()
	assert_bool(connection.configure_endpoint("wss://dawn.example", "short")).is_false()
	assert_bool(connection.configure_endpoint("wss://dawn.example", "a".repeat(63) + "\n")).is_false()


func test_normalize_ws_url_adds_only_a_missing_scheme() -> void:
	var connection: Node = Connection.new()
	assert_str(connection._normalize_ws_url("127.0.0.1:7880")).is_equal("ws://127.0.0.1:7880")
	assert_str(connection._normalize_ws_url("ws://127.0.0.1:7880")).is_equal("ws://127.0.0.1:7880")
	assert_str(connection._normalize_ws_url("wss://example.test/ws")).is_equal("wss://example.test/ws")
	connection.free()


func test_welcome_outcome_updates_identity_resume_ticket_and_welcome_state() -> void:
	var decoder := ServerMessageDecoder.new()
	var outcome: ServerMessageOutcome = decoder.test_outcome("Welcome")
	var state := _state()
	var connection: Node = Connection.new()
	connection.start_connection("ws://127.0.0.1:7878", "")
	connection.open_socket()

	assert_bool(outcome.dispatch(connection, connection, state[0], state[1], -1)).is_true()
	assert_int(connection.player_id).is_equal(5)
	assert_int(connection.ship_id).is_equal(11)
	assert_int(connection._resume_ticket.size()).is_equal(32)
	assert_bool(connection.is_connected_to_server()).is_true()
	connection.free()


func test_reconnect_retains_credentials_until_its_own_timeout() -> void:
	var connection: Node = auto_free(Connection.new())
	var ticket := "a".repeat(32).to_utf8_buffer()
	connection.start_connection("wss://dawn.example", "a".repeat(64))
	connection.open_socket()
	connection._accept_welcome(1, 2, ticket)
	connection._process(1000.0)
	connection.close_socket()
	connection._process(2.0)
	assert_int(connection.sockets.size()).is_equal(2)
	assert_int(connection.sockets[1].handshake_headers.size()).is_equal(1)
	assert_array(connection._resume_ticket).contains_exactly(ticket)
	connection.open_socket()
	assert_int(connection.sockets[1].sent.size()).is_equal(1)
	connection._process(88.0)
	assert_bool(connection.lifecycle().can_edit()).is_true()
	assert_str(connection._invite_token).is_empty()
	assert_int(connection._resume_ticket.size()).is_equal(0)


func test_redirect_pins_invites_and_gets_a_fresh_welcome_deadline() -> void:
	var connection: Node = auto_free(Connection.new())
	var ticket := "b".repeat(32).to_utf8_buffer()
	connection.start_connection("wss://dawn.example", "a".repeat(64))
	connection._process(80.0)
	connection.open_socket()
	connection._accept_redirect("wss://different.example", ticket)
	connection._process(0.0)
	assert_int(connection.sockets.size()).is_equal(2)
	assert_int(connection.sockets[1].handshake_headers.size()).is_equal(0)
	assert_array(connection._resume_ticket).contains_exactly(ticket)
	connection.open_socket()
	connection._process(89.0)
	assert_bool(connection.lifecycle().is_running()).is_true()
	connection._process(1.0)
	assert_bool(connection.lifecycle().can_edit()).is_true()
	assert_int(connection._resume_ticket.size()).is_equal(0)


func test_cancel_ignores_a_late_welcome() -> void:
	var connection: Node = auto_free(Connection.new())
	connection.start_connection("wss://dawn.example", "a".repeat(64))
	connection.open_socket()
	connection.cancel_connection()
	connection._accept_welcome(1, 2, PackedByteArray([1, 2]))
	assert_bool(connection.is_connected_to_server()).is_false()
	assert_int(connection.player_id).is_equal(-1)
	assert_int(connection._resume_ticket.size()).is_equal(0)


class DirectPresentationTarget:
	extends RefCounted
	var session: WorldSession
	var loadout: PlayerLoadout
	var initial_state_seen: bool = false
	var initial_system: String = ""
	var initial_ship_count: int = 0
	var fitting_tick: int = -1
	var module_active: bool = false
	var module_reason: String = ""
	var market_snapshot: MarketSnapshot

	func _on_initial_state(state: InitialStatePresentation) -> void:
		initial_state_seen = true
		initial_system = session.current_system_name()
		initial_ship_count = state.ships.size()

	func _on_player_fitting() -> void:
		fitting_tick = loadout.tick()

	func _on_module_activated(_ship_id: int, _module_id: int, _slot: String) -> void:
		module_active = (loadout.modules()[0] as ModuleRow).is_active

	func _on_module_deactivated(
		_ship_id: int, _module_id: int, _slot: String, reason: String
	) -> void:
		module_active = (loadout.modules()[0] as ModuleRow).is_active
		module_reason = reason

	func _on_market_snapshot(snapshot: MarketSnapshot) -> void:
		market_snapshot = snapshot


func _direct_target(state: Array) -> DirectPresentationTarget:
	var target := DirectPresentationTarget.new()
	target.session = state[0]
	target.loadout = state[1]
	return target


func _dispatch(kind: String, target: DirectPresentationTarget, state: Array) -> bool:
	var outcome: ServerMessageOutcome = ServerMessageDecoder.new().test_outcome(kind)
	assert_object(outcome).is_not_null()
	return outcome.dispatch(RefCounted.new(), target, state[0], state[1], 11)


func test_initial_state_commits_before_calling_the_final_world_handler() -> void:
	var state := _state()
	var target := _direct_target(state)

	assert_bool(_dispatch("InitialState", target, state)).is_true()
	assert_bool(target.initial_state_seen).is_true()
	assert_int(target.initial_ship_count).is_equal(2)
	assert_str(target.initial_system).is_equal("Alpha")
	assert_str((state[0] as WorldSession).current_system_name()).is_equal("Alpha")
	assert_int((state[0] as WorldSession).player_ship_id()).is_equal(11)


func test_player_loadout_commits_before_calling_the_final_world_handler() -> void:
	var state := _state()
	var target := _direct_target(state)

	assert_bool(_dispatch("PlayerLoadoutSwitch", target, state)).is_true()
	assert_int(target.fitting_tick).is_equal(12)
	assert_int((state[1] as PlayerLoadout).active_ship_id()).is_equal(22)


func test_module_activation_commits_before_calling_the_final_world_handler() -> void:
	var state := _state()
	var module := ModuleRow.test_fixture("Mid", 0, 7, "", "Propulsion", false, true, 0.0, 10)
	assert_bool((state[1] as PlayerLoadout).test_fixture(
		0, [module], -1, "", 11, []
	)).is_true()
	var target := _direct_target(state)

	assert_bool(_dispatch("ModuleActivated", target, state)).is_true()
	assert_bool(target.module_active).is_true()


func test_module_deactivation_commits_before_calling_the_final_world_handler() -> void:
	var state := _state()
	var module := ModuleRow.test_fixture("Mid", 0, 7, "", "Propulsion", true, true, 0.0, 10)
	assert_bool((state[1] as PlayerLoadout).test_fixture(
		0, [module], -1, "", 11, []
	)).is_true()
	var target := _direct_target(state)

	assert_bool(_dispatch("ModuleDeactivated", target, state)).is_true()
	assert_bool(target.module_active).is_false()
	assert_str(target.module_reason).is_equal("cap")


func test_market_snapshot_reaches_the_final_world_handler_without_a_connection_relay() -> void:
	var state := _state()
	var target := _direct_target(state)

	assert_bool(_dispatch("MarketSnapshot", target, state)).is_true()
	assert_object(target.market_snapshot).is_not_null()
	assert_int(target.market_snapshot.balance).is_equal(250)
	assert_str(target.market_snapshot.notice).is_equal("Ready")
	assert_int(target.market_snapshot.orders.size()).is_equal(3)
	var scrap: ItemIdentity = (target.market_snapshot.orders[0] as MarketOrder).item_id
	var module: ItemIdentity = (target.market_snapshot.orders[1] as MarketOrder).item_id
	var ship: ItemIdentity = (target.market_snapshot.orders[2] as MarketOrder).item_id
	assert_bool(scrap.is_scrap_metal()).is_true()
	assert_bool(module.is_module()).is_true()
	assert_int(module.module_id() as int).is_equal(3)
	assert_bool(ship.is_packaged_ship()).is_true()
	assert_int(ship.ship_type_id() as int).is_equal(7)


class EventDispatchTarget:
	extends RefCounted
	var left_ship_id: int = -1
	var removed: bool = true

	func _handle_aoi_leave(ship_id: int, was_removed: bool) -> void:
		left_ship_id = ship_id
		removed = was_removed


func test_existing_world_fact_still_dispatches_directly_to_its_final_handler() -> void:
	var decoder := ServerMessageDecoder.new()
	var outcome: ServerMessageOutcome = decoder.test_outcome("AoiLeave")
	var state := _state()
	var target := EventDispatchTarget.new()

	assert_bool(outcome.dispatch(RefCounted.new(), target, state[0], state[1], -1)).is_true()
	assert_int(target.left_ship_id).is_equal(19)
	assert_bool(target.removed).is_false()


func test_state_commits_even_when_the_final_handler_is_missing() -> void:
	var decoder := ServerMessageDecoder.new()
	var outcome: ServerMessageOutcome = decoder.test_outcome("InitialState")
	var target := RefCounted.new()
	var state := _state()

	assert_bool(outcome.dispatch(target, target, state[0], state[1], 11)).is_false()
	assert_str((state[0] as WorldSession).current_system_name()).is_equal("Alpha")
	assert_int((state[0] as WorldSession).player_ship_id()).is_equal(11)


func test_world_fact_commits_even_when_the_final_handler_is_missing() -> void:
	var decoder := ServerMessageDecoder.new()
	var initial: ServerMessageOutcome = decoder.test_outcome("InitialState")
	var docked: ServerMessageOutcome = decoder.test_outcome("ShipDocked")
	var target := RefCounted.new()
	var state := _state()

	assert_bool(initial.dispatch(target, target, state[0], state[1], 11)).is_false()
	assert_bool(docked.dispatch(target, target, state[0], state[1], 11)).is_false()
	assert_bool((state[0] as WorldSession).is_docked()).is_true()
	assert_int((state[0] as WorldSession).docked_station_id()).is_equal(5)


class DockEventTarget:
	extends RefCounted
	var session: WorldSession
	var accepted: bool = false
	var station_name_at_callback: String = ""

	func _on_initial_state(_state: InitialStatePresentation) -> void:
		pass

	func _handle_ship_docked(
		_ship_id: int, _station_id: int, _tick: int, session_accepted: bool
	) -> void:
		accepted = session_accepted
		station_name_at_callback = session.docked_station_name()


func test_ship_docked_commits_station_state_before_the_final_handler() -> void:
	var decoder := ServerMessageDecoder.new()
	var initial: ServerMessageOutcome = decoder.test_outcome("InitialState")
	var docked: ServerMessageOutcome = decoder.test_outcome("ShipDocked")
	var state := _state()
	var target := DockEventTarget.new()
	target.session = state[0]

	assert_bool(initial.dispatch(RefCounted.new(), target, state[0], state[1], 11)).is_true()
	assert_bool(docked.dispatch(RefCounted.new(), target, state[0], state[1], 11)).is_true()
	assert_bool(target.accepted).is_true()
	assert_str(target.station_name_at_callback).is_equal("Forge Station")
	assert_int((state[0] as WorldSession).docked_station_id()).is_equal(5)


class MotionPathShip:
	extends Node3D
	var reconcile_calls: Array[Dictionary] = []

	func reconcile_motion(
		position: PackedFloat64Array, velocity: Vector3, tick: int
	) -> void:
		reconcile_calls.append({
			"position": position,
			"velocity": velocity,
			"tick": tick,
		})


func test_motion_correction_calls_main_handler_directly() -> void:
	var decoder := ServerMessageDecoder.new()
	var outcome: ServerMessageOutcome = decoder.test_outcome("MotionCorrection")
	var main: Node = Main.new()
	var ship := MotionPathShip.new()
	main._ships = {11: ship}
	main._player_ship_id = 11
	main.add_child(ship)

	assert_bool(outcome.dispatch(RefCounted.new(), main, main._session, main._loadout, 11)).is_true()
	assert_int(ship.reconcile_calls.size()).is_equal(1)
	var call: Dictionary = ship.reconcile_calls[0]
	assert_array(call["position"]).contains_exactly([
		5.0 * 1.495978707e11 + 10.0, 20.0, 30.0,
	])
	assert_vector(call["velocity"]).is_equal(Vector3(4.0, 5.0, -6.0))
	assert_int(call["tick"]).is_equal(42)
	main._presentation.free()
	main.free()
