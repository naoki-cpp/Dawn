//! Storage-independent Sector transition boundary (ADR-0049 / issue #272).
//!
//! The pure part of a command must decide its outcome without mutating live
//! state or knowing which journal will persist it. Runtime adapters persist
//! the returned transition and only then ask the authoritative state owner to
//! apply the same recovery delta.

use dawn_core::{
    ApproachTarget, ClientRequest, CreditItemCommand, DomainEvent, JumpGateId, LockOnCommand,
    PlayerId, RemoveItemCommand, ReturnItemCommand, SectorId, ShipId, StationId, Tick, Velocity,
    WarpTarget,
};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use thiserror::Error;

use crate::persistence::ShipSnapshot;

/// One composition-adapter mutation admitted into a Tick's prepare/durable/
/// apply pipeline alongside lock commands (issue #315). Each variant mirrors
/// one of the item-mutation commands `SimulationNode` already exposes
/// (`ship_cargo.rs`); Market settlement delivery constructs these instead of
/// calling those methods directly outside the pipeline.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MarketSettlementInput {
    RemoveItem(RemoveItemCommand),
    ReturnItem(ReturnItemCommand),
    CreditItem(CreditItemCommand),
}

impl MarketSettlementInput {
    pub fn settlement_id(&self) -> u64 {
        match self {
            Self::RemoveItem(cmd) => cmd.settlement_id,
            Self::ReturnItem(cmd) => cmd.settlement_id,
            Self::CreditItem(cmd) => cmd.settlement_id,
        }
    }

    /// The `(owner, destination ship)` this settlement mutates.
    pub fn identity(&self) -> (PlayerId, ShipId) {
        match self {
            Self::RemoveItem(cmd) => (cmd.player_id, cmd.ship_id),
            Self::ReturnItem(cmd) => (cmd.player_id, cmd.ship_id),
            Self::CreditItem(cmd) => (cmd.player_id, cmd.ship_id),
        }
    }
}

/// How a Sector disposed of one `MarketSettlementInput` admitted into a
/// Tick's write set (issue #315).
///
/// The three states are deliberately distinct: only `Rejected` is a verdict
/// on the settlement's merits and may be reported back to the Market ledger
/// as permanently refused. `Unavailable` means this Sector simply could not
/// act on it right now, so the caller must leave the outbox row pending for
/// a later tick -- possibly in a different Sector -- rather than triggering
/// compensation. Collapsing these two into one "not applied" boolean caused
/// a ship that merely changed Sector mid-frame to have its legitimate order
/// permanently reversed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MarketSettlementStatus {
    /// The mutation is in this tick's write set, or a previously committed
    /// tick already applied it (the idempotency guard short-circuited).
    Applied,
    /// The destination ship is not this Sector's to mutate right now (it is
    /// in transit, was handed off, or is not materialized here). Transient:
    /// leave the settlement pending.
    Unavailable,
    /// The Sector refused the mutation on its merits (malformed identity,
    /// insufficient cargo, quantity overflow). Terminal: the Market ledger
    /// should compensate.
    Rejected,
}

impl MarketSettlementStatus {
    pub fn is_applied(self) -> bool {
        matches!(self, Self::Applied)
    }
}

/// Result of admitting one `MarketSettlementInput` into a Tick's write set
/// (issue #315).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MarketSettlementOutcome {
    pub settlement_id: u64,
    pub status: MarketSettlementStatus,
}

/// Frame-scoped input to one Tick's prepare/durable/apply pipeline (issue
/// #315). Bundles the existing lock-command input with Market settlement
/// mutations so both are captured in the same durable `TickRecoveryDelta`
/// rather than Market settlement mutating live state outside any tick
/// boundary.
#[derive(Debug, Clone, Copy)]
pub struct FrameInput<'a> {
    pub lock_commands: &'a [LockOnCommand],
    /// Requests read from authenticated sessions for this frame. They are
    /// admitted during speculative preparation and become visible only after
    /// the enclosing transition is durable and applied.
    pub authenticated_requests: &'a [AuthenticatedClientRequest],
    pub market_settlements: &'a [MarketSettlementInput],
    /// Settlement identities the Market ledger has durably acknowledged (or
    /// rejected) since the last frame. Retiring them from the Sector's
    /// idempotency guard is itself authoritative state, so it enters through
    /// the same prepare/durable/apply boundary as everything else rather
    /// than being applied to live state directly.
    ///
    /// A decided settlement is never redelivered, so its guard entry is dead
    /// weight; without this the guard -- which is serialized in full into
    /// every `TickRecoveryDelta` and checkpoint -- grows without bound for
    /// the life of the Sector.
    pub acknowledged_settlements: &'a [u64],
}

impl<'a> FrameInput<'a> {
    /// A frame with no Market settlement input, e.g. tests and non-Market
    /// runtime call sites that only ever carried lock commands.
    pub fn lock_only(lock_commands: &'a [LockOnCommand]) -> Self {
        Self {
            lock_commands,
            authenticated_requests: &[],
            market_settlements: &[],
            acknowledged_settlements: &[],
        }
    }
}

/// One client request paired with the server-authenticated identity and the
/// serving adapter's session index. The index is output routing metadata, not
/// authoritative state.
#[derive(Debug, Clone, PartialEq)]
pub struct AuthenticatedClientRequest {
    pub session_index: usize,
    pub player_id: PlayerId,
    pub request: ClientRequest,
}

/// Version of the recovery-delta payload produced by this module.
///
/// Bumped 3 -> 4: `TickRecoveryDelta` now carries ordered Station projection
/// mutations. The aggregate remains in the caught-up SQLite read model rather
/// than being copied into `NodeState`. Pre-release; no upcaster is required.
pub const RECOVERY_DELTA_VERSION: u16 = 4;

/// Node-level scalar/collection authoritative state that both a tick's
/// recovery delta and a checkpoint must reproduce exactly (ADR-0049, issue
/// #312) -- captured and restored through one function pair
/// (`SimulationNode::capture_node_state`/`restore_node_state`) instead of
/// `TickRecoveryDelta` and `StateSnapshot` construction/restoration each
/// hand-duplicating the same field list. Ship-level state is `ShipState`,
/// captured separately.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct NodeState {
    pub id_counter: u64,
    pub player_id_counter: u64,
    pub transit_attempt_counter: u64,
    pub active_ships: BTreeMap<PlayerId, ShipId>,
    pub owners: BTreeMap<ShipId, PlayerId>,
    pub docked_ships: BTreeMap<ShipId, StationId>,
    pub docked_players: BTreeMap<PlayerId, StationId>,
    pub pending_bot_lock_commands: Vec<LockOnCommand>,
    pub pending_auto_jumps: Vec<(ShipId, JumpGateId)>,
    pub applied_market_settlements: Vec<u64>,
    pub transit_saga: crate::persistence::TransitSagaSnapshot,
}

/// One committed change to the Station inventory projection.
///
/// The mutation is part of the same RecoveryDelta as the Sector state. The
/// SQLite adapter applies the ordered list atomically after the delta becomes
/// durable and the live Sector state is applied.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct StationProjectionMutation {
    /// Player whose Station inventory changes.
    pub player_id: PlayerId,
    /// Station containing the projected stack.
    pub station_id: StationId,
    /// Typed item stack changed by this mutation.
    pub item_id: dawn_core::ItemId,
    /// Signed stack delta. Zero and underflowing debits are rejected by the
    /// projection transaction.
    pub delta: i64,
}

/// Opaque identity for one logical Sector transition.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SectorTransitionId(pub u128);

/// Durability context bound to a prepared transition.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TransitionContext {
    pub sector_id: SectorId,
    pub owner_epoch: u64,
}

/// Read-only facts required to prepare a Stop command.
///
/// This is deliberately smaller than `SimulationNode`: command policy can be
/// tested without constructing an ECS world or a persistence adapter.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StopCommandState {
    pub ship_id: ShipId,
    pub exists: bool,
    pub is_docked: bool,
    pub is_in_transit: bool,
    pub is_warping: bool,
}

/// Read-only facts required to prepare the logical Tick transition.
///
/// The first Tick vertical slice owns the counter boundary. System write sets
/// are migrated independently so this contract does not pretend that the
/// legacy ECS Tick is already storage-independent.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TickCommandState {
    pub current_tick: Tick,
}

/// Exact authoritative change made by a successful Stop command.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct StopRecoveryDelta {
    pub ship_id: ShipId,
    pub clear_warp: bool,
    pub clear_steering: bool,
    pub thrust: StopThrustState,
}

/// Final thrust write made by the Stop reducer.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct StopThrustState {
    pub direction: Velocity,
    pub is_braking: bool,
}

/// Exact authoritative logical-time change made by a successful Tick.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TickRecoveryDelta {
    pub from: Tick,
    pub to: Tick,
    pub mode: TickRecoveryMode,
    /// Complete surviving ship image in Full mode; empty in Logical mode.
    /// Full recovery also covers changes made before Tick preparation.
    pub ship_states: Vec<ShipState>,
    /// Ships whose entities are removed by the committed tick.
    pub removed_ships: Vec<ShipId>,
    /// Presentation corrections are carried with the transition output so a
    /// runtime can publish them after the durable commit.
    pub completed_warps: Vec<ShipId>,
    /// Ordered Station projection mutations prepared with this transition.
    /// Empty means this transition advances the projection cursor as a no-op.
    pub station_projection: Vec<StationProjectionMutation>,
    /// Node-level authority captured after the tick. This includes command
    /// mutations that happened before the tick runner prepared its write set,
    /// so a successful tick is a complete recovery boundary rather than only
    /// a movement diff.
    pub node_state: NodeState,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum TickRecoveryMode {
    Logical,
    Full,
}

impl TickRecoveryDelta {
    pub fn logical(from: Tick, to: Tick) -> Self {
        Self {
            from,
            to,
            mode: TickRecoveryMode::Logical,
            ship_states: Vec::new(),
            removed_ships: Vec::new(),
            completed_warps: Vec::new(),
            station_projection: Vec::new(),
            node_state: NodeState::default(),
        }
    }
}

/// Canonical authoritative state of one ship (ADR-0049, issue #312): the
/// single type used to capture and restore a ship for the tick-prepare
/// rollback, `TickRecoveryDelta`, and `StateSnapshot` alike, so all three
/// read the same optional-component list (`dawn_ecs::OptionalShipComponents`,
/// via `SimulationNode::capture_tick_ship_state`/`apply_tick_ship_state`)
/// instead of each maintaining its own.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ShipState {
    pub snapshot: ShipSnapshot,
    pub fitting_present: bool,
    pub inventory_present: bool,
    pub movement: TickMovementState,
    pub fitting: TickFittingState,
    pub locks: Option<TickLockState>,
    pub weapon_last_fired_tick: Option<Tick>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TickMovementState {
    pub thrust: Option<StopThrustState>,
    pub approach: Option<TickApproachState>,
    pub orbit: Option<TickOrbitState>,
    pub keep_at_range: Option<TickKeepAtRangeState>,
    pub warp: Option<TickWarpState>,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct TickApproachState {
    pub target: ApproachTarget,
    pub auto_jump_gate: Option<JumpGateId>,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct TickOrbitState {
    pub target: ApproachTarget,
    pub radius: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct TickKeepAtRangeState {
    pub target: ApproachTarget,
    pub range: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct TickWarpState {
    pub target: WarpTarget,
    pub phase: TickWarpPhase,
    pub auto_jump: bool,
    pub warp_start_abs: dawn_core::AbsolutePosition,
    pub warp_total: u32,
    pub warp_elapsed: u32,
    pub warp_arrival_abs: dawn_core::AbsolutePosition,
    pub warp_start_vel: Velocity,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum TickWarpPhase {
    Aligning,
    Warping,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TickFittingState {
    pub high: Vec<TickSlotState>,
    pub mid: Vec<TickSlotState>,
    pub low: Vec<TickSlotState>,
    pub rig: Vec<TickSlotState>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct TickSlotState {
    pub module_id: dawn_core::fitting::ModuleId,
    pub is_active: bool,
    pub cycle_remaining: u64,
    pub target_ship_id: Option<ShipId>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TickLockState {
    pub entries: Vec<TickLockEntry>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct TickLockEntry {
    pub target_id: ShipId,
    pub state: TickLockPhase,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum TickLockPhase {
    Locking { remaining_ticks: u64 },
    Locked,
}

/// Versioned authoritative state delta carried by a durable transition.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum SectorRecoveryDelta {
    Stop(StopRecoveryDelta),
    Tick(Box<TickRecoveryDelta>),
}

/// A complete transition prepared before any live authoritative mutation.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PreparedSectorTransition {
    pub transition_id: SectorTransitionId,
    pub context: TransitionContext,
    pub recovery_delta: SectorRecoveryDelta,
    pub public_events: Vec<DomainEvent>,
    pub reliable_effects: Vec<Vec<u8>>,
}

/// Rejection returned by the pure command policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Error)]
pub enum TransitionError {
    #[error("ship {0:?} does not exist")]
    UnknownShip(ShipId),
    #[error("ship {0:?} is docked")]
    Docked(ShipId),
    #[error("ship {0:?} is in transit")]
    InTransit(ShipId),
    #[error("ship {0:?} is in committed warp")]
    Warping(ShipId),
    #[error("logical Tick overflow at {current}")]
    TickOverflow { current: Tick },
}

/// Error returned when a recovery-delta payload cannot be encoded or decoded.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum TransitionCodecError {
    #[error("recovery delta encoding failed: {0}")]
    Encode(String),
    #[error("recovery delta decoding failed: {0}")]
    Decode(String),
    #[error("unsupported recovery delta version {actual}; expected {expected}")]
    UnsupportedVersion { actual: u16, expected: u16 },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct VersionedRecoveryDelta<D> {
    version: u16,
    delta: D,
}

/// Encode a versioned authoritative recovery delta for the journal adapter.
pub fn encode_recovery_delta(delta: &SectorRecoveryDelta) -> Result<Vec<u8>, TransitionCodecError> {
    postcard::to_stdvec(&VersionedRecoveryDelta {
        version: RECOVERY_DELTA_VERSION,
        delta,
    })
    .map_err(|error| TransitionCodecError::Encode(error.to_string()))
}

/// Decode a versioned recovery delta for restart or replica recovery.
pub fn decode_recovery_delta(payload: &[u8]) -> Result<SectorRecoveryDelta, TransitionCodecError> {
    let encoded: VersionedRecoveryDelta<SectorRecoveryDelta> = postcard::from_bytes(payload)
        .map_err(|error| TransitionCodecError::Decode(error.to_string()))?;
    if encoded.version != RECOVERY_DELTA_VERSION {
        return Err(TransitionCodecError::UnsupportedVersion {
            actual: encoded.version,
            expected: RECOVERY_DELTA_VERSION,
        });
    }
    Ok(encoded.delta)
}

/// Pure Sector command policy and transition constructor.
#[derive(Debug, Clone, Copy, Default)]
pub struct SectorEngine;

impl SectorEngine {
    /// Prepare Stop without changing the supplied state.
    pub fn prepare_stop(
        state: StopCommandState,
        transition_id: SectorTransitionId,
        context: TransitionContext,
    ) -> Result<PreparedSectorTransition, TransitionError> {
        if !state.exists {
            return Err(TransitionError::UnknownShip(state.ship_id));
        }
        if state.is_docked {
            return Err(TransitionError::Docked(state.ship_id));
        }
        if state.is_in_transit {
            return Err(TransitionError::InTransit(state.ship_id));
        }
        if state.is_warping {
            return Err(TransitionError::Warping(state.ship_id));
        }

        Ok(PreparedSectorTransition {
            transition_id,
            context,
            recovery_delta: SectorRecoveryDelta::Stop(StopRecoveryDelta {
                ship_id: state.ship_id,
                clear_warp: true,
                clear_steering: true,
                thrust: StopThrustState {
                    direction: Velocity::ZERO,
                    is_braking: true,
                },
            }),
            public_events: Vec::new(),
            reliable_effects: Vec::new(),
        })
    }

    /// Prepare the logical Tick counter transition without changing state.
    pub fn prepare_tick(
        state: TickCommandState,
        transition_id: SectorTransitionId,
        context: TransitionContext,
    ) -> Result<PreparedSectorTransition, TransitionError> {
        let Some(next_tick) = state.current_tick.0.checked_add(1).map(Tick) else {
            return Err(TransitionError::TickOverflow {
                current: state.current_tick,
            });
        };

        Ok(PreparedSectorTransition {
            transition_id,
            context,
            recovery_delta: SectorRecoveryDelta::Tick(Box::new(TickRecoveryDelta::logical(
                state.current_tick,
                next_tick,
            ))),
            public_events: Vec::new(),
            reliable_effects: Vec::new(),
        })
    }
}

/// Error raised while applying a prepared delta to the live Sector state.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum TransitionApplyError {
    #[error("prepared transition references unknown ship {0:?}")]
    UnknownShip(ShipId),
    #[error("prepared Tick transition contains invalid state for ship {0:?}")]
    InvalidTickShipState(ShipId),
    #[error("prepared Tick transition targets sector {actual:?}; expected {expected:?}")]
    SectorMismatch {
        expected: SectorId,
        actual: SectorId,
    },
    #[error("prepared Tick transition expected current {expected}, found {actual}")]
    TickMismatch { expected: Tick, actual: Tick },
    #[error("prepared Tick transition must advance exactly one step: {from} -> {to}")]
    InvalidTickStep { from: Tick, to: Tick },
    #[error("prepared Tick contains invalid Transit Saga state: {0}")]
    InvalidTransitSaga(String),
}

#[cfg(test)]
mod tests {
    use super::*;
    use dawn_core::NodeId;

    fn ship() -> ShipId {
        ShipId::new(NodeId(0), 1)
    }

    fn context() -> TransitionContext {
        TransitionContext {
            sector_id: SectorId(0),
            owner_epoch: 7,
        }
    }

    #[test]
    fn stop_preparation_is_pure_and_contains_the_authoritative_delta() {
        let state = StopCommandState {
            ship_id: ship(),
            exists: true,
            is_docked: false,
            is_in_transit: false,
            is_warping: false,
        };

        let prepared = SectorEngine::prepare_stop(state, SectorTransitionId(11), context())
            .expect("valid Stop command");

        assert!(!state.is_warping);
        assert_eq!(prepared.transition_id, SectorTransitionId(11));
        assert_eq!(prepared.context, context());
        assert_eq!(prepared.public_events, Vec::new());
        assert_eq!(
            prepared.recovery_delta,
            SectorRecoveryDelta::Stop(StopRecoveryDelta {
                ship_id: ship(),
                clear_warp: true,
                clear_steering: true,
                thrust: StopThrustState {
                    direction: Velocity::ZERO,
                    is_braking: true,
                },
            })
        );
    }

    #[test]
    fn tick_preparation_is_pure_and_contains_the_counter_delta() {
        let state = TickCommandState {
            current_tick: Tick(41),
        };

        let prepared = SectorEngine::prepare_tick(state, SectorTransitionId(12), context())
            .expect("valid Tick transition");

        assert_eq!(state.current_tick, Tick(41));
        assert_eq!(
            prepared.recovery_delta,
            SectorRecoveryDelta::Tick(Box::new(TickRecoveryDelta::logical(Tick(41), Tick(42))))
        );
    }

    #[test]
    fn tick_preparation_rejects_counter_overflow() {
        assert_eq!(
            SectorEngine::prepare_tick(
                TickCommandState {
                    current_tick: Tick(u64::MAX),
                },
                SectorTransitionId(13),
                context()
            ),
            Err(TransitionError::TickOverflow {
                current: Tick(u64::MAX),
            })
        );
    }

    // The old encoder serialized an owned clone of this exact envelope.
    // Serializing a reference must retain the same version-4 bytes.
    fn assert_owned_encoding_parity(delta: &SectorRecoveryDelta, payload: &[u8]) {
        let owned = postcard::to_stdvec(&VersionedRecoveryDelta {
            version: RECOVERY_DELTA_VERSION,
            delta: delta.clone(),
        })
        .unwrap();
        assert_eq!(payload, owned.as_slice());
    }

    #[test]
    fn recovery_delta_round_trips_through_the_version_gate() {
        let delta = SectorRecoveryDelta::Stop(StopRecoveryDelta {
            ship_id: ship(),
            clear_warp: true,
            clear_steering: true,
            thrust: StopThrustState {
                direction: Velocity::ZERO,
                is_braking: true,
            },
        });
        let payload = encode_recovery_delta(&delta).expect("delta should encode");

        assert_owned_encoding_parity(&delta, &payload);
        assert_eq!(decode_recovery_delta(&payload), Ok(delta));
    }

    #[test]
    fn tick_recovery_delta_round_trips_through_the_version_gate() {
        let delta =
            SectorRecoveryDelta::Tick(Box::new(TickRecoveryDelta::logical(Tick(41), Tick(42))));
        let payload = encode_recovery_delta(&delta).expect("delta should encode");

        assert_owned_encoding_parity(&delta, &payload);
        assert_eq!(decode_recovery_delta(&payload), Ok(delta));
    }

    #[test]
    fn full_tick_recovery_delta_round_trips_canonical_node_state() {
        let ship_id = ship();
        let player_id = PlayerId(9);
        let node_state = NodeState {
            id_counter: 17,
            player_id_counter: 11,
            transit_attempt_counter: 23,
            active_ships: std::collections::BTreeMap::from([(player_id, ship_id)]),
            owners: std::collections::BTreeMap::from([(ship_id, player_id)]),
            docked_ships: std::collections::BTreeMap::from([(ship_id, StationId(4))]),
            docked_players: std::collections::BTreeMap::from([(player_id, StationId(4))]),
            pending_bot_lock_commands: vec![LockOnCommand {
                ship_id,
                target_id: ShipId::new(NodeId(0), 2),
            }],
            pending_auto_jumps: vec![(ship_id, JumpGateId(7))],
            applied_market_settlements: vec![31, 47],
            transit_saga: crate::persistence::TransitSagaSnapshot::default(),
        };
        let delta = SectorRecoveryDelta::Tick(Box::new(TickRecoveryDelta {
            from: Tick(41),
            to: Tick(42),
            mode: TickRecoveryMode::Full,
            ship_states: Vec::new(),
            removed_ships: Vec::new(),
            completed_warps: vec![ship_id],
            station_projection: Vec::new(),
            node_state,
        }));

        let payload = encode_recovery_delta(&delta).expect("delta should encode");

        assert_owned_encoding_parity(&delta, &payload);
        assert_eq!(decode_recovery_delta(&payload), Ok(delta));
    }

    #[test]
    fn recovery_delta_rejects_an_unknown_version() {
        let payload = postcard::to_stdvec(&VersionedRecoveryDelta {
            version: RECOVERY_DELTA_VERSION + 1,
            delta: SectorRecoveryDelta::Stop(StopRecoveryDelta {
                ship_id: ship(),
                clear_warp: true,
                clear_steering: true,
                thrust: StopThrustState {
                    direction: Velocity::ZERO,
                    is_braking: true,
                },
            }),
        })
        .unwrap();

        assert_eq!(
            decode_recovery_delta(&payload),
            Err(TransitionCodecError::UnsupportedVersion {
                actual: RECOVERY_DELTA_VERSION + 1,
                expected: RECOVERY_DELTA_VERSION,
            })
        );
    }

    #[test]
    fn stop_rejects_every_state_that_cannot_be_steered() {
        let base = StopCommandState {
            ship_id: ship(),
            exists: true,
            is_docked: false,
            is_in_transit: false,
            is_warping: false,
        };

        assert_eq!(
            SectorEngine::prepare_stop(
                StopCommandState {
                    exists: false,
                    ..base
                },
                SectorTransitionId(1),
                context()
            ),
            Err(TransitionError::UnknownShip(ship()))
        );
        assert_eq!(
            SectorEngine::prepare_stop(
                StopCommandState {
                    is_docked: true,
                    ..base
                },
                SectorTransitionId(1),
                context()
            ),
            Err(TransitionError::Docked(ship()))
        );
        assert_eq!(
            SectorEngine::prepare_stop(
                StopCommandState {
                    is_in_transit: true,
                    ..base
                },
                SectorTransitionId(1),
                context()
            ),
            Err(TransitionError::InTransit(ship()))
        );
        assert_eq!(
            SectorEngine::prepare_stop(
                StopCommandState {
                    is_warping: true,
                    ..base
                },
                SectorTransitionId(1),
                context()
            ),
            Err(TransitionError::Warping(ship()))
        );
    }
}
