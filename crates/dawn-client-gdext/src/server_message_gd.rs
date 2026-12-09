use crate::connection_gd::ClientConnectionLifecycle;
use crate::inbound_delivery;
use crate::loadout_gd::PlayerLoadout;
use crate::server_message_validation::decode_server_message;
use crate::world_session_gd::WorldSession;
use dawn_client_core::ConnectionPhase;
use dawn_protocol::ServerMessage;
use godot::prelude::*;

#[derive(GodotClass)]
#[class(init, base=RefCounted)]
pub struct ServerMessageDecoder {}

#[godot_api]
impl ServerMessageDecoder {
    #[func]
    fn decode(&self, bytes: PackedByteArray) -> Option<Gd<ServerMessageOutcome>> {
        match decode_server_message(bytes.as_slice()) {
            Ok(message) => Some(Gd::from_object(ServerMessageOutcome { message })),
            Err(error) => {
                godot_error!("ServerMessageDecoder.decode: {error}");
                None
            }
        }
    }

    #[cfg(debug_assertions)]
    #[func]
    fn test_outcome(&self, kind: GString) -> Option<Gd<ServerMessageOutcome>> {
        let packet = self.test_packet(kind);
        if packet.is_empty() {
            return None;
        }
        self.decode(packet)
    }

    #[cfg(debug_assertions)]
    #[func]
    fn test_packet(&self, kind: GString) -> PackedByteArray {
        let Some(message) = crate::server_message_fixture::message(kind.to_string().as_str())
        else {
            return PackedByteArray::new();
        };
        PackedByteArray::from(
            message
                .encode()
                .expect("typed server message must encode")
                .as_slice(),
        )
    }
}

/// Validated server message and the receive path's sole Godot dispatch seam.
#[derive(GodotClass)]
#[class(no_init)]
pub struct ServerMessageOutcome {
    message: ServerMessage,
}

#[godot_api]
impl ServerMessageOutcome {
    /// Live transport must gate delivery before mutating any session state.
    #[func]
    fn dispatch_for_connection(
        &self,
        lifecycle: Gd<ClientConnectionLifecycle>,
        connection_target: Gd<Object>,
        world_target: Gd<Object>,
        session: Gd<WorldSession>,
        loadout: Gd<PlayerLoadout>,
        connection_ship_id: i64,
    ) -> bool {
        // Release the Godot borrow before calling back into the connection.
        let phase = lifecycle.bind().phase();
        let allowed = match &self.message {
            ServerMessage::Welcome { .. } => phase == ConnectionPhase::AwaitingWelcome,
            ServerMessage::Redirect { .. } | ServerMessage::ClientRequestRejected(_) => {
                matches!(
                    phase,
                    ConnectionPhase::AwaitingWelcome | ConnectionPhase::Connected
                )
            }
            ServerMessage::Fact(_)
            | ServerMessage::PlayerLoadout(_)
            | ServerMessage::InitialState(_)
            | ServerMessage::AoiEnter(_)
            | ServerMessage::AoiLeave { .. }
            | ServerMessage::PositionSnap { .. }
            | ServerMessage::MotionCorrection { .. }
            | ServerMessage::MarketSnapshot(_) => phase == ConnectionPhase::Connected,
        };
        if !allowed {
            return false;
        }
        inbound_delivery::dispatch(
            &self.message,
            connection_target,
            world_target,
            session,
            loadout,
            connection_ship_id,
        )
    }

    /// Debug-only seam for testing state delivery independently of transport.
    #[cfg(debug_assertions)]
    #[func]
    fn dispatch(
        &self,
        connection_target: Gd<Object>,
        world_target: Gd<Object>,
        session: Gd<WorldSession>,
        loadout: Gd<PlayerLoadout>,
        connection_ship_id: i64,
    ) -> bool {
        inbound_delivery::dispatch(
            &self.message,
            connection_target,
            world_target,
            session,
            loadout,
            connection_ship_id,
        )
    }
}
