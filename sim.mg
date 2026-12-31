import src/budget

struct MageSimWorld {
    actors: i64
    cap_cents: [i64]
    spent_cents: [i64]
    reserved_cents: [i64]
    overrun_cents: [i64]
    max_turns: [i64]
    turns_used: [i64]
    active_lease: [bool]
    lease_hold: [i64]
    observed_rev: [i64]
    doom_streak: [i64]
    workspace_rev: i64
    total_cas_edits: i64
    total_settlements: i64
    total_refunds: i64
    wal_entries: i64
    dropped_packets: i64
}

fn sim_try_reserve(cap: i64, spent: i64, res: i64, over: i64, max_t: i64, used_t: i64, want_hold: i64) -> (i64, i64, i64, i64, bool, i64) {
    if cap < 0 or cap > 4000000000000000000 or spent < 0 or res < 0 or over < 0 or over > 4000000000000000000 or spent + res > cap or max_t <= 0 or used_t < 0 or used_t > max_t or want_hold <= 0 {
        return (spent, res, over, used_t, false, 0)
    }
    let mut b = Budget(
        cap_cents: cap,
        spent_cents: spent,
        reserved_cents: res,
        overrun_cents: over,
        max_turns: max_t,
        turns_used: used_t
    )
    let hold = match compute_turn_hold(b, want_hold) {
        Ok(h) => h
        Err(_) => return (spent, res, over, used_t, false, 0)
    }
    match reserve_turn(mut b, hold) {
        Ok(_) => return (b.spent_cents, b.reserved_cents, b.overrun_cents, b.turns_used, true, hold)
        Err(_) => return (b.spent_cents, b.reserved_cents, b.overrun_cents, b.turns_used, false, 0)
    }
}

fn sim_settle_or_refund(cap: i64, spent: i64, res: i64, over: i64, max_t: i64, used_t: i64, session_id: i64, hold: i64, raw_actual: i64, do_refund: bool) -> (i64, i64, i64, i64) {
    if cap < 0 or cap > 4000000000000000000 or spent < 0 or res < 0 or over < 0 or over > 4000000000000000000 or spent + res > cap or max_t <= 0 or used_t < 0 or used_t > max_t or hold <= 0 {
        return (spent, res, over, used_t)
    }
    let mut b = Budget(
        cap_cents: cap,
        spent_cents: spent,
        reserved_cents: res,
        overrun_cents: over,
        max_turns: max_t,
        turns_used: used_t
    )
    let lease = open_turn_lease(session_id, hold)
    if do_refund {
        let _ = refund_turn_lease_pre_gen(move lease, mut b)
        return (b.spent_cents, b.reserved_cents, b.overrun_cents, b.turns_used)
    }
    let actual = if raw_actual < 0 { 0 } else { raw_actual }
    let _ = settle_turn_lease(move lease, mut b, actual)
    return (b.spent_cents, b.reserved_cents, b.overrun_cents, b.turns_used)
}

fn sim_actions() -> i64 {
    return 5
}

fn sim_init(actors: i64) -> MageSimWorld {
    let mut cap: [i64] = []
    let mut spent: [i64] = []
    let mut res: [i64] = []
    let mut over: [i64] = []
    let mut max_t: [i64] = []
    let mut used_t: [i64] = []
    let mut active: [bool] = []
    let mut hold: [i64] = []
    let mut rev: [i64] = []
    let mut streak: [i64] = []

    for i in range(actors) {
        cap.push(100)
        spent.push(0)
        res.push(0)
        over.push(0)
        max_t.push(25)
        used_t.push(0)
        active.push(false)
        hold.push(0)
        rev.push(1)
        streak.push(0)
    }

    return MageSimWorld(
        actors: actors,
        cap_cents: cap,
        spent_cents: spent,
        reserved_cents: res,
        overrun_cents: over,
        max_turns: max_t,
        turns_used: used_t,
        active_lease: active,
        lease_hold: hold,
        observed_rev: rev,
        doom_streak: streak,
        workspace_rev: 1,
        total_cas_edits: 0,
        total_settlements: 0,
        total_refunds: 0,
        wal_entries: 0,
        dropped_packets: 0
    )
}

fn sim_step(state: MageSimWorld, actor: i64, action: i64, clock_ms: i64, drop_net: bool) -> MageSimWorld {
    let mut w = state
    if actor < 0 or actor >= w.actors {
        return w
    }

    if action == 0 {
        if not w.active_lease[actor] and w.doom_streak[actor] < 3 {
            let (new_spent, new_res, new_over, new_used, ok, hold) = sim_try_reserve(
                w.cap_cents[actor],
                w.spent_cents[actor],
                w.reserved_cents[actor],
                w.overrun_cents[actor],
                w.max_turns[actor],
                w.turns_used[actor],
                15
            )
            if ok {
                w.spent_cents[actor] = new_spent
                w.reserved_cents[actor] = new_res
                w.overrun_cents[actor] = new_over
                w.turns_used[actor] = new_used
                w.active_lease[actor] = true
                w.lease_hold[actor] = hold
            }
        }
        return w
    }

    if action == 1 {
        if w.active_lease[actor] {
            let hold = w.lease_hold[actor]
            let raw_actual = (clock_ms % 18) + 1
            let (new_spent, new_res, new_over, new_used) = sim_settle_or_refund(
                w.cap_cents[actor],
                w.spent_cents[actor],
                w.reserved_cents[actor],
                w.overrun_cents[actor],
                w.max_turns[actor],
                w.turns_used[actor],
                actor + 1,
                hold,
                raw_actual,
                drop_net
            )
            w.spent_cents[actor] = new_spent
            w.reserved_cents[actor] = new_res
            w.overrun_cents[actor] = new_over
            w.turns_used[actor] = new_used
            w.active_lease[actor] = false
            w.lease_hold[actor] = 0
            if drop_net {
                w.dropped_packets += 1
                w.total_refunds += 1
            } else {
                w.total_settlements += 1
            }
            w.wal_entries += 1
        }
        return w
    }

    if action == 2 {
        w.observed_rev[actor] = w.workspace_rev
        w.doom_streak[actor] = 0
        return w
    }

    if action == 3 {
        if w.doom_streak[actor] < 3 {
            if w.observed_rev[actor] == w.workspace_rev {
                w.workspace_rev += 1
                w.total_cas_edits += 1
                w.observed_rev[actor] = w.workspace_rev
                w.doom_streak[actor] = 0
            } else {
                w.doom_streak[actor] += 1
            }
        }
        return w
    }

    if action == 4 {
        if w.active_lease[actor] {
            let hold = w.lease_hold[actor]
            let (new_spent, new_res, new_over, new_used) = sim_settle_or_refund(
                w.cap_cents[actor],
                w.spent_cents[actor],
                w.reserved_cents[actor],
                w.overrun_cents[actor],
                w.max_turns[actor],
                w.turns_used[actor],
                actor + 1,
                hold,
                0,
                true
            )
            w.spent_cents[actor] = new_spent
            w.reserved_cents[actor] = new_res
            w.overrun_cents[actor] = new_over
            w.turns_used[actor] = new_used
            w.active_lease[actor] = false
            w.lease_hold[actor] = 0
            w.total_refunds += 1
            w.wal_entries += 1
        }
        return w
    }

    return w
}

fn sim_invariant(w: MageSimWorld) -> bool {
    if w.workspace_rev != 1 + w.total_cas_edits {
        return false
    }
    if w.wal_entries < w.total_settlements + w.total_refunds {
        return false
    }
    for i in range(w.actors) {
        if w.cap_cents[i] < 0 or w.spent_cents[i] < 0 or w.reserved_cents[i] < 0 or w.overrun_cents[i] < 0 {
            return false
        }
        if w.spent_cents[i] + w.reserved_cents[i] > w.cap_cents[i] {
            return false
        }
        if w.overrun_cents[i] > 0 and w.active_lease[i] {
            return false
        }
        if w.turns_used[i] < 0 or w.turns_used[i] > w.max_turns[i] {
            return false
        }
        if w.active_lease[i] {
            if w.reserved_cents[i] != w.lease_hold[i] or w.lease_hold[i] <= 0 {
                return false
            }
        } else {
            if w.reserved_cents[i] != 0 or w.lease_hold[i] != 0 {
                return false
            }
        }
        if w.observed_rev[i] < 1 or w.observed_rev[i] > w.workspace_rev {
            return false
        }
        if w.doom_streak[i] < 0 or w.doom_streak[i] > 3 {
            return false
        }
    }
    return true
}
