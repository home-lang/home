//! Shared atomic task transitions. Cancellation cannot be undone by an in-flight
//! poll. Terminal states are immutable. Storage must outlive the polling owner.
const std = @import("std");
pub const State = enum(u8) { Pending, Running, RunningNotified, Completed, Failed, Cancelled };
pub fn terminal(state: State) bool {
    return switch (state) {
        .Completed, .Failed, .Cancelled => true,
        else => false,
    };
}
pub fn cancel(state: *std.atomic.Value(State)) bool {
    var current = state.load(.acquire);
    while (!terminal(current)) {
        current = state.cmpxchgStrong(current, .Cancelled, .acq_rel, .acquire) orelse return true;
    }
    return false;
}
/// Notify a task that it can make progress.
/// Returns `true` if the task is currently `.Pending` and should be enqueued;
/// returns `false` if it is already terminal or if a concurrent poll is in flight
/// (in which case `.Running` is promoted to `.RunningNotified` so `finishPoll`
/// re-polls instead of losing the wakeup).
pub fn notify(state: *std.atomic.Value(State)) bool {
    var current = state.load(.acquire);
    while (true) {
        switch (current) {
            .Pending => return true,
            .Running => {
                current = state.cmpxchgStrong(.Running, .RunningNotified, .acq_rel, .acquire) orelse return false;
            },
            .RunningNotified, .Completed, .Failed, .Cancelled => return false,
        }
    }
}
pub const FinishOutcome = enum {
    terminal,
    parked,
    repoll,
};
/// Called only by the poll owner, after publishing any result payload.
pub fn finishPollOutcome(state: *std.atomic.Value(State), ready: bool) FinishOutcome {
    if (ready) {
        var current = state.load(.acquire);
        while (current == .Running or current == .RunningNotified) {
            current = state.cmpxchgStrong(current, .Completed, .release, .acquire) orelse return .terminal;
        }
        return if (terminal(current)) .terminal else .parked;
    }
    if (state.cmpxchgStrong(.Running, .Pending, .acq_rel, .acquire)) |actual| {
        if (actual == .RunningNotified) {
            if (state.cmpxchgStrong(.RunningNotified, .Running, .acq_rel, .acquire) == null) {
                return .repoll;
            }
            return if (terminal(state.load(.acquire))) .terminal else .parked;
        }
        return if (terminal(actual)) .terminal else .parked;
    }
    return .parked;
}
/// Called only by the poll owner, after publishing any result payload.
pub fn finishPoll(state: *std.atomic.Value(State), ready: bool) bool {
    return finishPollOutcome(state, ready) == .terminal;
}
test "cancel between poll reservation and completion cannot be overwritten" {
    for ([_]bool{ false, true }) |ready| {
        var state = std.atomic.Value(State).init(.Running);
        try std.testing.expect(cancel(&state));
        try std.testing.expect(finishPoll(&state, ready));
        try std.testing.expectEqual(State.Cancelled, state.load(.acquire));
    }
}
test "completion and failure are immutable and pending polls remain resumable" {
    for ([_]State{ .Completed, .Failed, .Cancelled }) |terminal_state| {
        var state = std.atomic.Value(State).init(terminal_state);
        try std.testing.expect(!cancel(&state));
        try std.testing.expectEqual(terminal_state, state.load(.acquire));
    }
    var state = std.atomic.Value(State).init(.Running);
    try std.testing.expect(!finishPoll(&state, false));
    try std.testing.expectEqual(State.Pending, state.load(.acquire));
    state.store(.Running, .release);
    try std.testing.expect(finishPoll(&state, true));
    try std.testing.expectEqual(State.Completed, state.load(.acquire));
}
