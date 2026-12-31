import budget
import billing

struct PermitPool {
    max_workers: i64
    active_workers: i64
    max_provider_inflight: i64
    provider_inflight: i64
    max_build_permits: i64
    build_inflight: i64
    refinery_busy: bool
    invariant max_workers > 0 and active_workers >= 0 and active_workers <= max_workers and max_provider_inflight > 0 and provider_inflight >= 0 and provider_inflight <= max_provider_inflight and max_build_permits > 0 and build_inflight >= 0 and build_inflight <= max_build_permits
}

fn permit_pool_new(max_workers: i64, max_provider_inflight: i64, max_build_permits: i64) -> Result<PermitPool, str> {
    if max_workers <= 0 or max_provider_inflight <= 0 or max_build_permits <= 0 {
        return Err("coordinator: permit limits must be > 0")
    }
    return Ok(PermitPool(
        max_workers: max_workers,
        active_workers: 0,
        max_provider_inflight: max_provider_inflight,
        provider_inflight: 0,
        max_build_permits: max_build_permits,
        build_inflight: 0,
        refinery_busy: false
    ))
}

fn try_acquire_worker(mut p: PermitPool) -> bool {
    ensures result => p.active_workers == old(p.active_workers) + 1
    ensures not result => p.active_workers == old(p.active_workers)
    if p.active_workers >= p.max_workers {
        return false
    }
    p.active_workers = p.active_workers + 1
    return true
}

fn release_worker(mut p: PermitPool) {
    requires p.active_workers > 0
    ensures p.active_workers == old(p.active_workers) - 1
    p.active_workers = p.active_workers - 1
}

fn try_acquire_provider(mut p: PermitPool) -> bool {
    ensures result => p.provider_inflight == old(p.provider_inflight) + 1
    ensures not result => p.provider_inflight == old(p.provider_inflight)
    if p.provider_inflight >= p.max_provider_inflight {
        return false
    }
    p.provider_inflight = p.provider_inflight + 1
    return true
}

fn release_provider(mut p: PermitPool) {
    requires p.provider_inflight > 0
    ensures p.provider_inflight == old(p.provider_inflight) - 1
    p.provider_inflight = p.provider_inflight - 1
}

fn try_acquire_build(mut p: PermitPool) -> bool {
    ensures result => p.build_inflight == old(p.build_inflight) + 1
    ensures not result => p.build_inflight == old(p.build_inflight)
    if p.build_inflight >= p.max_build_permits {
        return false
    }
    p.build_inflight = p.build_inflight + 1
    return true
}

fn release_build(mut p: PermitPool) {
    requires p.build_inflight > 0
    ensures p.build_inflight == old(p.build_inflight) - 1
    p.build_inflight = p.build_inflight - 1
}

fn try_acquire_refinery(mut p: PermitPool) -> bool {
    ensures result => p.refinery_busy and not old(p.refinery_busy)
    ensures not result => p.refinery_busy == old(p.refinery_busy)
    if p.refinery_busy {
        return false
    }
    p.refinery_busy = true
    return true
}

fn release_refinery(mut p: PermitPool) {
    ensures not p.refinery_busy
    p.refinery_busy = false
}

struct FifoWaitQueue {
    items: [chan<bool>]
    ids: [i64]
    active: Map<i64, bool>
    cancelled: Map<i64, bool>
    next_id: i64
    head: i64
}

priv fn fifo_new() -> FifoWaitQueue {
    let empty_active: Map<i64, bool> = {}
    let empty_cancel: Map<i64, bool> = {}
    return FifoWaitQueue(items: [], ids: [], active: empty_active, cancelled: empty_cancel, next_id: 1, head: 0)
}

priv fn fifo_push_id(mut q: FifoWaitQueue, ch: chan<bool>) -> i64 {
    let wid = q.next_id
    q.next_id = q.next_id + 1
    q.items.push(ch)
    q.ids.push(wid)
    q.active.set(wid, true)
    return wid
}

priv fn fifo_push(mut q: FifoWaitQueue, ch: chan<bool>) {
    let _ = fifo_push_id(mut q, ch)
}

priv fn fifo_cancel(mut q: FifoWaitQueue, wid: i64) -> bool {
    match q.active.get(wid) {
        Some(_) {
            q.active.remove(wid)
            q.cancelled.set(wid, true)
            return true
        }
        None {
            return false
        }
    }
}

priv fn fifo_compact(mut q: FifoWaitQueue) {
    if q.head >= q.items.len() {
        if q.items.len() > 0 {
            q.items = []
            q.ids = []
            q.head = 0
        }
    } else if q.head >= 64 and q.head * 2 >= q.items.len() {
        let mut rest: [chan<bool>] = []
        let mut rest_ids: [i64] = []
        let mut i = q.head
        while i < q.items.len() {
            let wid = q.ids[i]
            match q.cancelled.get(wid) {
                Some(_) {
                    q.cancelled.remove(wid)
                }
                None {
                    rest.push(q.items[i])
                    rest_ids.push(wid)
                }
            }
            i += 1
        }
        q.items = rest
        q.ids = rest_ids
        q.head = 0
    }
}

priv fn fifo_pop(mut q: FifoWaitQueue) -> Option<chan<bool>> {
    while q.head < q.items.len() {
        let ch = q.items[q.head]
        let wid = q.ids[q.head]
        q.head = q.head + 1
        match q.cancelled.get(wid) {
            Some(_) {
                q.cancelled.remove(wid)
                continue
            }
            None {
                q.active.remove(wid)
                fifo_compact(mut q)
                return Some(ch)
            }
        }
    }
    fifo_compact(mut q)
    return None
}

priv fn fifo_wake(wake: Option<chan<bool>>) needs { async } {
    match wake {
        Some(wch) { send(wch, true) }
        None {}
    }
}

struct Coordinator {
    budget: Budget
    permits: PermitPool
    next_session_id: i64
    total_merges_ok: i64
    total_merges_failed: i64
    total_ambiguous_forfeits: i64
    total_forfeited_units: i64
    total_refunds: i64
    refinery_poisoned: bool
    poison_reason: str
    active_os_io: i64
    max_os_io: i64
    worker_waiters: FifoWaitQueue
    provider_waiters: FifoWaitQueue
    build_waiters: FifoWaitQueue
    refinery_waiters: FifoWaitQueue
    os_io_waiters: FifoWaitQueue
}

struct CoordinatorSnapshot {
    cap_units: i64
    spent_units: i64
    overrun_units: i64
    total_spent_units: i64
    reserved_units: i64
    remaining_units: i64
    turns_used: i64
    active_workers: i64
    provider_inflight: i64
    build_inflight: i64
    total_merges_ok: i64
    total_merges_failed: i64
    total_ambiguous_forfeits: i64
    total_forfeited_units: i64
    total_refunds: i64
    refinery_poisoned: bool
    poison_reason: str
}

struct TeamTask {
    id: str
    @json("role", default: "default")
    role: str
    prompt: str
    @json("owned_files", default: [])
    owned_files: [str]
    @json("allow_noop", default: false)
    allow_noop: bool
    @json("resume_worktree", default: "")
    resume_worktree: str
    @json("extra_turns", default: 0)
    extra_turns: i64
}

struct TeamRecipe {
    @json("repo_dir", default: ".")
    repo_dir: str
    @json("max_workers", default: 4)
    max_workers: i64
    @json("max_provider_inflight", default: 0)
    max_provider_inflight: i64
    @json("max_build_permits", default: 2)
    max_build_permits: i64
    @json("budget_micro_usd", default: 50000)
    budget_micro_usd: i64
    @json("max_turns_per_worker", default: 0)
    max_turns_per_worker: i64
    @json("max_tokens", default: 16384)
    max_tokens: i64
    @json("verify_cmd", default: "")
    verify_cmd: str
    @json("roles", default: {})
    roles: Map<str, str>
    @json("provider_ignore", default: [])
    provider_ignore: [str]
    @json("peer_review", default: false)
    peer_review: bool
    @json("budget_wait_timeout_ms", default: 30000)
    budget_wait_timeout_ms: i64
    @json("watchdog_ms", default: 15000)
    watchdog_ms: i64
    @json("resume_worktree", default: "")
    resume_worktree: str
    @json("extra_turns", default: 0)
    extra_turns: i64
    tasks: [TeamTask]
}

fn resolve_task_model(roles: Map<str, str>, role: str, cli_model: str) -> str {
    if role != "" {
        match roles.get(role) {
            Some(m) {
                if m.trim() != "" {
                    return m.trim()
                }
            }
            None {}
        }
    }
    match roles.get("default") {
        Some(m) {
            if m.trim() != "" {
                return m.trim()
            }
        }
        None {}
    }
    return cli_model
}

fn parse_team_recipe(raw_json: str) -> Result<TeamRecipe, str> {
    let recipe = json_decode<TeamRecipe>(raw_json)?
    if recipe.tasks.len() == 0 {
        return Err("recipe: tasks list cannot be empty")
    }
    if recipe.max_workers <= 0 or recipe.max_build_permits <= 0 {
        return Err("recipe: worker and build limits must be > 0")
    }
    if recipe.max_provider_inflight < 0 {
        return Err("recipe: max_provider_inflight must be >= 0")
    }
    if recipe.budget_micro_usd < 0 {
        return Err("recipe: budget_micro_usd must be >= 0")
    }
    if recipe.max_tokens < 0 {
        return Err("recipe: max_tokens must be >= 0")
    }
    return Ok(recipe)
}

fn default_max_os_io() -> i64 {
    ensures result >= 1
    ensures result == 16
    return 16
}

fn clamp_max_os_io(limit: i64) -> i64 {
    ensures result >= 1
    if limit < 1 {
        return 1
    }
    return limit
}

fn coordinator_new_with_os_io(
    budget_cap_units: i64,
    max_total_turns: i64,
    max_workers: i64,
    max_provider_inflight: i64,
    max_build_permits: i64,
    max_os_io_permits: i64
) -> Result<Mutex<Coordinator>, str> {
    let eff_max_turns = if max_total_turns <= 0 { 1000000 } else { max_total_turns }
    let b = match budget_new(budget_cap_units, eff_max_turns) {
        Ok(v) => v
        Err(code) => return Err(budget_err_msg(code))
    }
    let p = permit_pool_new(max_workers, max_provider_inflight, max_build_permits)?
    return Ok(Mutex.new(Coordinator(
        budget: b,
        permits: p,
        next_session_id: 0,
        total_merges_ok: 0,
        total_merges_failed: 0,
        total_ambiguous_forfeits: 0,
        total_forfeited_units: 0,
        total_refunds: 0,
        refinery_poisoned: false,
        poison_reason: "",
        active_os_io: 0,
        max_os_io: clamp_max_os_io(max_os_io_permits),
        worker_waiters: fifo_new(),
        provider_waiters: fifo_new(),
        build_waiters: fifo_new(),
        refinery_waiters: fifo_new(),
        os_io_waiters: fifo_new()
    )))
}

fn coordinator_new(
    budget_cap_units: i64,
    max_total_turns: i64,
    max_workers: i64,
    max_provider_inflight: i64,
    max_build_permits: i64
) -> Result<Mutex<Coordinator>, str> {
    return coordinator_new_with_os_io(
        budget_cap_units,
        max_total_turns,
        max_workers,
        max_provider_inflight,
        max_build_permits,
        default_max_os_io()
    )
}

fn coord_acquire_worker(coord: Mutex<Coordinator>) -> i64 needs { clock, async } {
    let t0 = now_ms()
    while true {
        let mut got = false
        let mut wait_ch: Option<chan<bool>> = None
        lock coord as mut c {
            got = try_acquire_worker(mut c.permits)
            if not got {
                let ch: chan<bool> = chan(1)
                fifo_push(mut c.worker_waiters, ch)
                wait_ch = Some(ch)
            }
        }
        if got {
            return max(now_ms() - t0, 0)
        }
        match wait_ch {
            Some(ch) { let _ = recv(ch) }
            None {}
        }
    }
    return 0
}

fn coord_release_worker(coord: Mutex<Coordinator>) needs { async } {
    let mut wake: Option<chan<bool>> = None
    lock coord as mut c {
        if c.permits.active_workers > 0 {
            release_worker(mut c.permits)
        }
        wake = fifo_pop(mut c.worker_waiters)
    }
    fifo_wake(wake)
}

fn coord_acquire_provider_turn_ex(
    coord: Mutex<Coordinator>,
    want_hold: i64,
    budget_wait_timeout_ms: i64
) -> Result<(TurnLease, i64, i64), str> needs { clock, async } {
    if want_hold <= 0 {
        return Err("invalid_lease_hold")
    }
    let eff_wait_limit = if budget_wait_timeout_ms <= 0 { 30000 } else { budget_wait_timeout_ms }
    let t0 = now_ms()
    let mut budget_wait_start: i64 = -1
    let mut was_woken = false
    while true {
        let mut acquired = false
        let mut waiting_inflight_budget = false
        let mut err_msg = ""
        let mut sid: i64 = 0
        let mut hold: i64 = 0
        let mut wait_ch: Option<chan<bool>> = None
        let mut wait_id: i64 = 0
        let mut err_relay: Option<chan<bool>> = None
        lock coord as mut c {
            if c.budget.turns_used >= c.budget.max_turns {
                err_msg = "max_turns_reached"
                if was_woken {
                    err_relay = fifo_pop(mut c.provider_waiters)
                }
            } else {
                match compute_turn_hold(c.budget, want_hold) {
                    Err(code) {
                        if code == 6 {
                            let now_chk = now_ms()
                            if budget_wait_start >= 0 and now_chk - budget_wait_start >= eff_wait_limit {
                                err_msg = "budget_exhausted"
                                if was_woken {
                                    err_relay = fifo_pop(mut c.provider_waiters)
                                }
                            } else {
                                waiting_inflight_budget = true
                                let ch: chan<bool> = chan(1)
                                wait_id = fifo_push_id(mut c.provider_waiters, ch)
                                wait_ch = Some(ch)
                                if was_woken {
                                    err_relay = fifo_pop(mut c.provider_waiters)
                                }
                            }
                        } else {
                            err_msg = budget_err_msg(code)
                            if was_woken {
                                err_relay = fifo_pop(mut c.provider_waiters)
                            }
                        }
                    }
                    Ok(h) {
                        if c.permits.provider_inflight < c.permits.max_provider_inflight {
                            match reserve_turn(mut c.budget, h) {
                                Ok(_) {
                                    let _ = try_acquire_provider(mut c.permits)
                                    c.next_session_id = c.next_session_id + 1
                                    sid = c.next_session_id
                                    hold = h
                                    acquired = true
                                }
                                Err(code) {
                                    err_msg = budget_err_msg(code)
                                    if was_woken {
                                        err_relay = fifo_pop(mut c.provider_waiters)
                                    }
                                }
                            }
                        } else {
                            let ch: chan<bool> = chan(1)
                            wait_id = fifo_push_id(mut c.provider_waiters, ch)
                            wait_ch = Some(ch)
                        }
                    }
                }
            }
        }
        fifo_wake(err_relay)
        if err_msg != "" {
            return Err(err_msg)
        }
        if acquired {
            let wait_ms = max(now_ms() - t0, 0)
            if hold <= 0 {
                return Err("invalid_lease_hold")
            }
            return Ok((open_turn_lease(sid, hold), wait_ms, hold))
        }
        was_woken = false
        if waiting_inflight_budget {
            let now = now_ms()
            if budget_wait_start < 0 {
                budget_wait_start = now
            }
            let elapsed = now - budget_wait_start
            if elapsed >= eff_wait_limit {
                let mut relay: Option<chan<bool>> = None
                lock coord as mut c {
                    if wait_id > 0 and not fifo_cancel(mut c.provider_waiters, wait_id) {
                        relay = fifo_pop(mut c.provider_waiters)
                    }
                }
                fifo_wake(relay)
                return Err("budget_exhausted")
            }
            let rem = max(eff_wait_limit - elapsed, 1)
            match wait_ch {
                Some(ch) {
                    match recv_timeout(ch, rem) {
                        Some(_) {
                            was_woken = true
                        }
                        None {
                            let mut relay: Option<chan<bool>> = None
                            lock coord as mut c {
                                if wait_id > 0 and not fifo_cancel(mut c.provider_waiters, wait_id) {
                                    relay = fifo_pop(mut c.provider_waiters)
                                }
                            }
                            fifo_wake(relay)
                        }
                    }
                }
                None {}
            }
        } else {
            budget_wait_start = -1
            match wait_ch {
                Some(ch) {
                    let _ = recv(ch)
                    was_woken = true
                }
                None {}
            }
        }
    }
    return Err("coordinator: unreachable")
}

fn coord_acquire_provider_turn(coord: Mutex<Coordinator>, want_hold: i64) -> Result<(TurnLease, i64), str> needs { clock, async } {
    let (lease, wait_ms, _) = coord_acquire_provider_turn_ex(coord, want_hold, 30000)?
    return Ok((lease, wait_ms))
}

fn coord_acquire_provider_turn_for_mode(
    coord: Mutex<Coordinator>,
    mode: BillingMode,
    want_hold: i64,
    budget_wait_timeout_ms: i64
) -> Result<(TurnLease, i64, i64), str> needs { clock, async } {
    if not allows_zero_hold(mode) {
        return coord_acquire_provider_turn_ex(coord, want_hold, budget_wait_timeout_ms)
    }
    let t0 = now_ms()
    let mut was_woken = false
    while true {
        let mut acquired = false
        let mut err_msg = ""
        let mut sid: i64 = 0
        let mut wait_ch: Option<chan<bool>> = None
        lock coord as mut c {
            if c.budget.turns_used >= c.budget.max_turns {
                err_msg = "max_turns_reached"
            } else if c.permits.provider_inflight < c.permits.max_provider_inflight {
                match reserve_turn_free(mut c.budget) {
                    Ok(_) {
                        let _ = try_acquire_provider(mut c.permits)
                        c.next_session_id = c.next_session_id + 1
                        sid = c.next_session_id
                        acquired = true
                    }
                    Err(code) {
                        err_msg = budget_err_msg(code)
                    }
                }
            } else {
                let ch: chan<bool> = chan(1)
                fifo_push(mut c.provider_waiters, ch)
                wait_ch = Some(ch)
            }
        }
        if err_msg != "" {
            let mut relay: Option<chan<bool>> = None
            if was_woken {
                lock coord as mut c {
                    relay = fifo_pop(mut c.provider_waiters)
                }
            }
            fifo_wake(relay)
            return Err(err_msg)
        }
        if acquired {
            let wait_ms = max(now_ms() - t0, 0)
            return Ok((open_zero_turn_lease(sid), wait_ms, 0))
        }
        was_woken = false
        match wait_ch {
            Some(ch) {
                let _ = recv(ch)
                was_woken = true
            }
            None {}
        }
    }
    return Err("coordinator: unreachable")
}

fn coord_settle_provider_turn_ex(
    coord: Mutex<Coordinator>,
    move lease: TurnLease,
    actual_units: i64,
    ambiguous_failed_after_send: bool
) -> Result<(i64, i64, i64), str> needs { async } {
    let hold = lease.hold_cents
    let mut rem_out: i64 = 0
    let mut overrun_out: i64 = 0
    let mut forfeited_out: i64 = 0
    let mut err_code: i64 = 0
    let mut wake: Option<chan<bool>> = None
    lock coord as mut c {
        if c.permits.provider_inflight > 0 {
            release_provider(mut c.permits)
        }
        if ambiguous_failed_after_send {
            c.total_ambiguous_forfeits = c.total_ambiguous_forfeits + 1
            c.total_forfeited_units = c.total_forfeited_units + hold
            forfeited_out = hold
            match forfeit_turn_lease(move lease, mut c.budget) {
                Ok(rem) { rem_out = rem }
                Err(code) { err_code = code }
            }
        } else {
            match settle_turn_lease(move lease, mut c.budget, actual_units) {
                Ok(pair) {
                    let (rem, over) = pair
                    rem_out = rem
                    overrun_out = over
                }
                Err(code) { err_code = code }
            }
        }
        wake = fifo_pop(mut c.provider_waiters)
    }
    fifo_wake(wake)
    if err_code != 0 {
        return Err(budget_err_msg(err_code))
    }
    return Ok((rem_out, overrun_out, forfeited_out))
}

fn coord_settle_provider_turn(
    coord: Mutex<Coordinator>,
    move lease: TurnLease,
    actual_units: i64,
    ambiguous_failed_after_send: bool
) -> Result<i64, str> needs { async } {
    let (rem, _, _) = coord_settle_provider_turn_ex(coord, move lease, actual_units, ambiguous_failed_after_send)?
    return Ok(rem)
}

fn coord_forfeit_provider_retry_ex(
    coord: Mutex<Coordinator>,
    move lease: TurnLease
) -> Result<(i64, i64, i64), str> needs { async } {
    let hold = lease.hold_cents
    let mut rem_out: i64 = 0
    let mut err_code: i64 = 0
    let mut wake: Option<chan<bool>> = None
    lock coord as mut c {
        if c.permits.provider_inflight > 0 {
            release_provider(mut c.permits)
        }
        c.total_ambiguous_forfeits = c.total_ambiguous_forfeits + 1
        c.total_forfeited_units = c.total_forfeited_units + hold
        match forfeit_turn_lease_retry(move lease, mut c.budget) {
            Ok(rem) { rem_out = rem }
            Err(code) { err_code = code }
        }
        wake = fifo_pop(mut c.provider_waiters)
    }
    fifo_wake(wake)
    if err_code != 0 {
        return Err(budget_err_msg(err_code))
    }
    return Ok((rem_out, 0, hold))
}

fn coord_refund_provider_turn(
    coord: Mutex<Coordinator>,
    move lease: TurnLease
) -> Result<i64, str> needs { async } {
    let mut res: Result<i64, i64> = Ok(0)
    let mut wake: Option<chan<bool>> = None
    lock coord as mut c {
        if c.permits.provider_inflight > 0 {
            release_provider(mut c.permits)
        }
        c.total_refunds = c.total_refunds + 1
        res = refund_turn_lease_pre_gen(move lease, mut c.budget)
        wake = fifo_pop(mut c.provider_waiters)
    }
    fifo_wake(wake)
    return match res {
        Ok(rem) => Ok(rem)
        Err(code) => Err(budget_err_msg(code))
    }
}

fn coord_acquire_build(coord: Mutex<Coordinator>) -> i64 needs { clock, async } {
    let t0 = now_ms()
    while true {
        let mut got = false
        let mut wait_ch: Option<chan<bool>> = None
        lock coord as mut c {
            got = try_acquire_build(mut c.permits)
            if not got {
                let ch: chan<bool> = chan(1)
                fifo_push(mut c.build_waiters, ch)
                wait_ch = Some(ch)
            }
        }
        if got {
            return max(now_ms() - t0, 0)
        }
        match wait_ch {
            Some(ch) { let _ = recv(ch) }
            None {}
        }
    }
    return 0
}

fn coord_release_build(coord: Mutex<Coordinator>) needs { async } {
    let mut wake: Option<chan<bool>> = None
    lock coord as mut c {
        if c.permits.build_inflight > 0 {
            release_build(mut c.permits)
        }
        wake = fifo_pop(mut c.build_waiters)
    }
    fifo_wake(wake)
}

fn coord_acquire_os_io(coord: Mutex<Coordinator>) -> i64 needs { clock, async } {
    let t0 = now_ms()
    while true {
        let mut got = false
        let mut wait_ch: Option<chan<bool>> = None
        lock coord as mut c {
            if c.active_os_io < c.max_os_io {
                c.active_os_io = c.active_os_io + 1
                got = true
            } else {
                let ch: chan<bool> = chan(1)
                fifo_push(mut c.os_io_waiters, ch)
                wait_ch = Some(ch)
            }
        }
        if got {
            return max(now_ms() - t0, 0)
        }
        match wait_ch {
            Some(ch) { let _ = recv(ch) }
            None {}
        }
    }
    return 0
}

fn coord_release_os_io(coord: Mutex<Coordinator>) needs { async } {
    let mut wake: Option<chan<bool>> = None
    lock coord as mut c {
        if c.active_os_io > 0 {
            c.active_os_io = c.active_os_io - 1
        }
        wake = fifo_pop(mut c.os_io_waiters)
    }
    fifo_wake(wake)
}

fn coord_os_io_inflight(coord: Mutex<Coordinator>) -> i64 {
    let mut n: i64 = 0
    lock coord as c {
        n = c.active_os_io
    }
    return n
}

fn coord_build_waiters_count(coord: Mutex<Coordinator>) -> i64 {
    let mut n: i64 = 0
    lock coord as c {
        n = c.build_waiters.items.len() - c.build_waiters.head
    }
    return n
}

fn coord_provider_waiters_count(coord: Mutex<Coordinator>) -> i64 {
    let mut n: i64 = 0
    lock coord as c {
        n = c.provider_waiters.items.len() - c.provider_waiters.head
    }
    return n
}

fn coord_acquire_refinery(coord: Mutex<Coordinator>) -> i64 needs { clock, async } {
    let t0 = now_ms()
    while true {
        let mut got = false
        let mut wait_ch: Option<chan<bool>> = None
        lock coord as mut c {
            got = try_acquire_refinery(mut c.permits)
            if not got {
                let ch: chan<bool> = chan(1)
                fifo_push(mut c.refinery_waiters, ch)
                wait_ch = Some(ch)
            }
        }
        if got {
            return max(now_ms() - t0, 0)
        }
        match wait_ch {
            Some(ch) { let _ = recv(ch) }
            None {}
        }
    }
    return 0
}

fn coord_release_refinery(coord: Mutex<Coordinator>, merge_ok: bool) needs { async } {
    let mut wake: Option<chan<bool>> = None
    lock coord as mut c {
        release_refinery(mut c.permits)
        if merge_ok {
            c.total_merges_ok = c.total_merges_ok + 1
        } else {
            c.total_merges_failed = c.total_merges_failed + 1
        }
        wake = fifo_pop(mut c.refinery_waiters)
    }
    fifo_wake(wake)
}

fn coord_mark_refinery_poisoned(coord: Mutex<Coordinator>, reason: str) {
    lock coord as mut c {
        c.refinery_poisoned = true
        if c.poison_reason == "" {
            c.poison_reason = reason
        }
    }
}

fn coord_is_refinery_poisoned(coord: Mutex<Coordinator>) -> (bool, str) {
    let mut poisoned = false
    let mut reason = ""
    lock coord as c {
        poisoned = c.refinery_poisoned
        reason = c.poison_reason
    }
    return (poisoned, reason)
}

fn coord_snapshot(coord: Mutex<Coordinator>) -> CoordinatorSnapshot {
    let mut snap = CoordinatorSnapshot(
        cap_units: 0,
        spent_units: 0,
        overrun_units: 0,
        total_spent_units: 0,
        reserved_units: 0,
        remaining_units: 0,
        turns_used: 0,
        active_workers: 0,
        provider_inflight: 0,
        build_inflight: 0,
        total_merges_ok: 0,
        total_merges_failed: 0,
        total_ambiguous_forfeits: 0,
        total_forfeited_units: 0,
        total_refunds: 0,
        refinery_poisoned: false,
        poison_reason: ""
    )
    lock coord as c {
        snap = CoordinatorSnapshot(
            cap_units: c.budget.cap_cents,
            spent_units: c.budget.spent_cents,
            overrun_units: c.budget.overrun_cents,
            total_spent_units: budget_total_spent_cents(c.budget),
            reserved_units: c.budget.reserved_cents,
            remaining_units: budget_remaining_cents(c.budget),
            turns_used: c.budget.turns_used,
            active_workers: c.permits.active_workers,
            provider_inflight: c.permits.provider_inflight,
            build_inflight: c.permits.build_inflight,
            total_merges_ok: c.total_merges_ok,
            total_merges_failed: c.total_merges_failed,
            total_ambiguous_forfeits: c.total_ambiguous_forfeits,
            total_forfeited_units: c.total_forfeited_units,
            total_refunds: c.total_refunds,
            refinery_poisoned: c.refinery_poisoned,
            poison_reason: c.poison_reason
        )
    }
    return snap
}
