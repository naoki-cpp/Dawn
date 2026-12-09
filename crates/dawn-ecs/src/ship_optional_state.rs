//! The single declaration of a ship's optional ECS components (ADR-0049,
//! issue #312).
//!
//! Borrowed capture, owned capture and restoration all read the one list
//! declared below. Adding a new optional per-ship component only requires
//! listing it here once, so these paths cannot drift from each other.

use crate::components::{
    ApproachComp, CapacitorComp, FittingComp, InventoryComp, KeepAtRangeComp, LockComp, OrbitComp,
    TackledComp, ThrustComp, WarpComp, WeaponComp,
};
use crate::world::SimWorld;
use hecs::{Entity, Ref};

macro_rules! ship_optional_components {
    ($($field:ident : $ty:ty),+ $(,)?) => {
        /// Every optional per-ship ECS component, captured together. `None`
        /// means the ship's entity does not carry that component.
        #[derive(Debug, Clone, Default, PartialEq)]
        pub struct OptionalShipComponents {
            $(pub $field: Option<$ty>,)+
        }

        /// Read-only guards for the same optional components. The guards keep
        /// their ECS borrows alive until this view (or its fields) is dropped.
        pub struct OptionalShipComponentRefs<'a> {
            $(pub $field: Option<Ref<'a, $ty>>,)+
        }

        impl std::fmt::Debug for OptionalShipComponentRefs<'_> {
            fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.debug_struct("OptionalShipComponentRefs")
                    $(.field(stringify!($field), &self.$field.as_deref()))+
                    .finish()
            }
        }

        impl SimWorld {
            /// Borrow all optional ship components without cloning their data.
            /// Missing components (including a missing entity) yield `None`.
            pub fn borrow_optional_components(&self, entity: Entity) -> OptionalShipComponentRefs<'_> {
                OptionalShipComponentRefs {
                    $($field: self.get::<$ty>(entity),)+
                }
            }

            /// Capture every optional per-ship component this Sector must be
            /// able to reproduce exactly after a tick rollback or a
            /// checkpoint restore (ADR-0049).
            pub fn capture_optional_components(&self, entity: Entity) -> OptionalShipComponents {
                let components = self.borrow_optional_components(entity);
                OptionalShipComponents {
                    $($field: components.$field.as_deref().cloned(),)+
                }
            }

            /// Restore every optional per-ship component to exactly the
            /// captured state, removing components the entity currently
            /// carries but `components` does not.
            pub fn restore_optional_components(
                &mut self,
                entity: Entity,
                components: &OptionalShipComponents,
            ) {
                self.restore_owned_optional_components(entity, components.clone());
            }

            /// Restore an owned image, moving its components into the world
            /// without cloning their buffers or module definitions.
            pub fn restore_owned_optional_components(
                &mut self,
                entity: Entity,
                components: OptionalShipComponents,
            ) {
                $(
                    match components.$field {
                        Some(component) => {
                            self.insert_one(entity, component);
                        }
                        None => {
                            self.remove_one::<$ty>(entity);
                        }
                    }
                )+
            }
        }
    };
}

ship_optional_components! {
    capacitor: CapacitorComp,
    weapon: WeaponComp,
    lock: LockComp,
    fitting: FittingComp,
    inventory: InventoryComp,
    approach: ApproachComp,
    orbit: OrbitComp,
    keep_at_range: KeepAtRangeComp,
    warp: WarpComp,
    tackled: TackledComp,
    thrust: ThrustComp,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::components::WarpPhase;
    use dawn_core::navigation::WarpTarget;
    use dawn_core::{AbsolutePosition, JumpGateId, NodeId, Position, SectorId, ShipId, Velocity};

    fn spawn(world: &mut SimWorld) -> Entity {
        world.spawn_ship(ShipId::new(NodeId(0), 1), Position::ORIGIN, Velocity::ZERO)
    }

    #[test]
    fn capture_of_a_freshly_spawned_ship_has_no_transient_steering_or_combat_state() {
        let mut world = SimWorld::new(SectorId(0));
        let entity = spawn(&mut world);

        let captured = world.capture_optional_components(entity);

        // spawn_ship inserts FittingComp/WeaponComp/LockComp/ThrustComp with
        // their empty/zero defaults; the rest genuinely start absent.
        assert!(captured.capacitor.is_none());
        assert!(captured.approach.is_none());
        assert!(captured.orbit.is_none());
        assert!(captured.keep_at_range.is_none());
        assert!(captured.warp.is_none());
        assert!(captured.tackled.is_none());
        assert!(captured.inventory.is_none());
        assert!(captured.fitting.is_some());
        assert!(captured.weapon.is_some());
        assert!(captured.lock.is_some());
        assert!(captured.thrust.is_some());
    }

    #[test]
    fn borrowed_components_preserve_presence_and_read_live_values() {
        let mut world = SimWorld::new(SectorId(0));
        let entity = spawn(&mut world);
        world.insert_one(entity, CapacitorComp { current: 42.0 });
        world.insert_one(entity, InventoryComp::empty());
        {
            let components = world.borrow_optional_components(entity);
            assert_eq!(
                components.capacitor.as_deref(),
                Some(&CapacitorComp { current: 42.0 })
            );
            assert!(components.fitting.is_some());
            assert!(components.inventory.is_some());
            assert!(components.warp.is_none());
        }
        world.remove_one::<CapacitorComp>(entity);
        world
            .get_mut::<InventoryComp>(entity)
            .unwrap()
            .add_item(dawn_core::ItemId::ScrapMetal, 7);
        let components = world.borrow_optional_components(entity);
        assert!(components.capacitor.is_none());
        assert_eq!(
            components
                .inventory
                .unwrap()
                .item_count(dawn_core::ItemId::ScrapMetal),
            7
        );
    }

    #[test]
    fn restore_reproduces_every_present_component() {
        let mut world = SimWorld::new(SectorId(0));
        let entity = spawn(&mut world);
        world.insert_one(entity, CapacitorComp { current: 42.0 });
        world.insert_one(
            entity,
            WarpComp {
                target: WarpTarget::Gate(JumpGateId(1)),
                phase: WarpPhase::Warping,
                auto_jump: false,
                warp_start_abs: AbsolutePosition([0.0, 0.0, 0.0]),
                warp_total: 10,
                warp_elapsed: 3,
                warp_arrival_abs: AbsolutePosition([100.0, 0.0, 0.0]),
                warp_start_vel: Velocity::ZERO,
            },
        );

        let captured = world.capture_optional_components(entity);
        world.remove_one::<CapacitorComp>(entity);
        world.remove_one::<WarpComp>(entity);
        assert!(world.get::<CapacitorComp>(entity).is_none());

        world.restore_optional_components(entity, &captured);

        assert_eq!(world.capture_optional_components(entity), captured);
    }

    #[test]
    fn restore_removes_a_component_absent_from_the_captured_state() {
        let mut world = SimWorld::new(SectorId(0));
        let entity = spawn(&mut world);
        let captured_without_capacitor = world.capture_optional_components(entity);
        world.insert_one(entity, CapacitorComp { current: 42.0 });
        assert!(world.get::<CapacitorComp>(entity).is_some());

        world.restore_owned_optional_components(entity, captured_without_capacitor.clone());

        assert!(world.get::<CapacitorComp>(entity).is_none());
        assert_eq!(
            world.capture_optional_components(entity),
            captured_without_capacitor
        );
    }
}
