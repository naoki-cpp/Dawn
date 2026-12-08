//! Bounded runtime ingress for client sessions, before authoritative preparation.

use dawn_core::{ClientRequest, PlayerId};
use dawn_sector::transition::AuthenticatedClientRequest;
use std::ops::ControlFlow;

const PER_SESSION: usize = 32;
const PER_FRAME: usize = 256;

/// A frame-local work budget with a rotating session cursor across frames.
///
/// Own one instance per input family and server loop. Limits are counts, not
/// wall-clock deadlines. Unread inputs remain in their original FIFO queues.
#[derive(Debug, Default)]
pub struct SessionInputBudget {
    next_session: usize,
}

impl SessionInputBudget {
    /// Drain at most 32 inputs per session and 256 per frame. A handler's
    /// `Break` ends only the current session's turn after consuming that input.
    /// The next call starts at the first session not visited when the global
    /// budget ran out, preserving fairness for a stable session list.
    pub fn drain<S, T>(
        &mut self,
        sessions: &mut [S],
        mut receive: impl FnMut(&mut S) -> Option<T>,
        mut handle: impl FnMut(usize, &mut S, T) -> ControlFlow<()>,
    ) {
        if sessions.is_empty() {
            self.next_session = 0;
            return;
        }

        let mut remaining = PER_FRAME;
        for _ in 0..sessions.len() {
            let index = self.next_session % sessions.len();
            self.next_session = (index + 1) % sessions.len();
            let session = &mut sessions[index];
            for _ in 0..PER_SESSION.min(remaining) {
                let Some(input) = receive(session) else {
                    break;
                };
                remaining -= 1;
                if handle(index, session, input).is_break() {
                    break;
                }
            }
            if remaining == 0 {
                break;
            }
        }
    }

    /// Collect authenticated gameplay requests without modifying Sector state.
    /// A Jump ends its session's turn; the remaining requests wait for another
    /// frame, just as they did before the input budget was introduced.
    pub fn collect_authenticated_requests<S>(
        &mut self,
        sessions: &mut [S],
        player: impl Fn(&S) -> PlayerId,
        request: impl FnMut(&mut S) -> Option<ClientRequest>,
    ) -> Vec<AuthenticatedClientRequest> {
        let mut requests = Vec::new();
        self.drain(sessions, request, |session_index, session, request| {
            let is_jump = matches!(request, ClientRequest::Jump { .. });
            requests.push(AuthenticatedClientRequest {
                session_index,
                player_id: player(session),
                request,
            });
            if is_jump {
                ControlFlow::Break(())
            } else {
                ControlFlow::Continue(())
            }
        });
        requests
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use dawn_core::JumpGateId;
    use std::collections::VecDeque;

    #[test]
    fn continuously_refilled_session_cannot_exceed_its_frame_budget() {
        let mut budget = SessionInputBudget::default();
        let mut sessions = [0, 0];
        budget.drain(
            &mut sessions,
            |_| Some(()),
            |_, count, ()| {
                *count += 1;
                ControlFlow::Continue(())
            },
        );
        assert_eq!(sessions, [PER_SESSION; 2]);
    }

    #[test]
    fn global_budget_rotates_to_unserved_sessions_next_frame() {
        let mut budget = SessionInputBudget::default();
        let mut sessions = [0; 10];
        let mut visited = Vec::new();
        budget.drain(
            &mut sessions,
            |_| Some(()),
            |index, count, ()| {
                *count += 1;
                visited.push(index);
                ControlFlow::Continue(())
            },
        );
        assert_eq!(visited.len(), PER_FRAME);
        assert_eq!(sessions, [32, 32, 32, 32, 32, 32, 32, 32, 0, 0]);

        visited.clear();
        budget.drain(
            &mut sessions,
            |_| Some(()),
            |index, count, ()| {
                *count += 1;
                visited.push(index);
                ControlFlow::Continue(())
            },
        );
        assert_eq!(visited.len(), PER_FRAME);
        assert_eq!(visited[0], 8);
        assert_eq!(sessions[8..], [PER_SESSION; 2]);
    }

    #[test]
    fn excess_inputs_remain_queued_in_fifo_order() {
        let mut budget = SessionInputBudget::default();
        let mut sessions = [VecDeque::from_iter(0..PER_SESSION + 2)];
        let mut handled = Vec::new();
        budget.drain(
            &mut sessions,
            VecDeque::pop_front,
            |_, _, input| {
                handled.push(input);
                ControlFlow::Continue(())
            },
        );
        assert_eq!(handled, (0..PER_SESSION).collect::<Vec<_>>());
        assert_eq!(sessions[0], VecDeque::from([PER_SESSION, PER_SESSION + 1]));
    }

    #[test]
    fn gameplay_jump_ends_only_its_session_turn_and_keeps_original_indices() {
        let mut budget = SessionInputBudget::default();
        let mut sessions = [
            (
                PlayerId(7),
                VecDeque::from([
                    ClientRequest::Jump {
                        gate: JumpGateId(0),
                    },
                    ClientRequest::Stop,
                ]),
            ),
            (PlayerId(8), VecDeque::from([ClientRequest::Stop])),
        ];
        let requests = budget.collect_authenticated_requests(
            &mut sessions,
            |session| session.0,
            |session| session.1.pop_front(),
        );
        assert!(matches!(
            requests.as_slice(),
            [
                AuthenticatedClientRequest {
                    session_index: 0,
                    player_id: PlayerId(7),
                    request: ClientRequest::Jump { .. },
                },
                AuthenticatedClientRequest {
                    session_index: 1,
                    player_id: PlayerId(8),
                    request: ClientRequest::Stop,
                }
            ]
        ));
        assert_eq!(sessions[0].1.len(), 1);
        let next = budget.collect_authenticated_requests(
            &mut sessions,
            |session| session.0,
            |session| session.1.pop_front(),
        );
        assert!(matches!(
            next.as_slice(),
            [AuthenticatedClientRequest {
                session_index: 0,
                player_id: PlayerId(7),
                request: ClientRequest::Stop,
            }]
        ));
    }

    #[test]
    fn cursor_tolerates_an_empty_or_shrinking_session_list() {
        let mut budget = SessionInputBudget::default();
        let mut sessions = [0; 10];
        budget.drain(
            &mut sessions,
            |_| Some(()),
            |_, _, ()| ControlFlow::Continue(()),
        );
        budget.drain(
            &mut sessions[..1],
            |_| Some(()),
            |_, count, ()| {
                *count += 1;
                ControlFlow::Continue(())
            },
        );
        assert_eq!(sessions[0], PER_SESSION);
        budget.drain(
            &mut sessions[..0],
            |_| Some(()),
            |_, _, ()| ControlFlow::Continue(()),
        );
    }
}
