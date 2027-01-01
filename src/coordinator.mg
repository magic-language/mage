import budget
import billing
import planner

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
    requires p.refinery_busy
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

priv fn fifo_pop_all(mut q: FifoWaitQueue) -> [chan<bool>] {
    let mut out: [chan<bool>] = []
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
                out.push(ch)
            }
        }
    }
    fifo_compact(mut q)
    return out
}

priv fn fifo_live_count(q: FifoWaitQueue) -> i64 {
    let mut i = q.head
    let mut n: i64 = 0
    while i < q.items.len() {
        match q.cancelled.get(q.ids[i]) {
            Some(_) {}
            None { n = n + 1 }
        }
        i += 1
    }
    return n
}

priv fn fifo_wake(wake: Option<chan<bool>>) needs { async } {
    match wake {
        Some(wch) { send(wch, true) }
        None {}
    }
}

priv fn fifo_wake_all(wakes: [chan<bool>]) needs { async } {
    let mut i = 0
    while i < wakes.len() {
        send(wakes[i], true)
        i += 1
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
    refinery_heartbeat_ms: i64
    worker_nested: i64
    active_os_io: i64
    max_os_io: i64
    worker_waiters: FifoWaitQueue
    provider_waiters: FifoWaitQueue
    budget_waiters: FifoWaitQueue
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
    @json("allow_unverified", default: false)
    allow_unverified: bool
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
    if not budget_cap_is_valid(recipe.budget_micro_usd) {
        return Err("recipe: budget_micro_usd is outside the supported range")
    }
    if recipe.max_tokens < 0 {
        return Err("recipe: max_tokens must be >= 0")
    }
    let parallel = recipe.tasks.len() > 1 and recipe.max_workers > 1
    let mut scopes: [DelegateSpec] = []
    for task in recipe.tasks {
        scopes.push(DelegateSpec(task_id: task.id, role: task.role, prompt: task.prompt, owned_files: task.owned_files, depends_on: []))
    }
    validate_task_assignments(scopes, parallel)?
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
        refinery_heartbeat_ms: 0,
        worker_nested: 0,
        active_os_io: 0,
        max_os_io: clamp_max_os_io(max_os_io_permits),
        worker_waiters: fifo_new(),
        provider_waiters: fifo_new(),
        budget_waiters: fifo_new(),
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
    let t0 = now_ms()
    let deadline = t0 + max(budget_wait_timeout_ms, 1)
    let mut wait_id: i64 = 0
    let mut wait_in_budget_q = false
    while true {
        let mut acquired = false
        let mut err_msg = ""
        let mut sid: i64 = 0
        let mut hold: i64 = 0
        let mut wait_ch: Option<chan<bool>> = None
        let mut provider_wake: Option<chan<bool>> = None
        let mut err_wakes: [chan<bool>] = []
        lock coord as mut c {
            if wait_id > 0 {
                if wait_in_budget_q {
                    let _ = fifo_cancel(mut c.budget_waiters, wait_id)
                } else {
                    let _ = fifo_cancel(mut c.provider_waiters, wait_id)
                }
                if now_ms() >= deadline {
                    err_msg = if wait_in_budget_q { "budget_exhausted" } else { "provider_permit_timeout" }
                }
            }
            if err_msg == "" {
                if c.budget.turns_used >= c.budget.max_turns {
                    err_msg = "max_turns_reached"
                } else {
                    match compute_turn_hold(c.budget, want_hold) {
                        Err(code) {
                            if code == 6 {
                                if wait_id > 0 and not wait_in_budget_q and c.permits.provider_inflight < c.permits.max_provider_inflight {
                                    provider_wake = fifo_pop(mut c.provider_waiters)
                                }
                                wait_in_budget_q = true
                                let ch: chan<bool> = chan(1)
                                wait_id = fifo_push_id(mut c.budget_waiters, ch)
                                wait_ch = Some(ch)
                            } else {
                                err_msg = budget_err_msg(code)
                            }
                        }
                        Ok(h) {
                            if try_acquire_provider(mut c.permits) {
                                match reserve_turn(mut c.budget, h) {
                                    Ok(_) {
                                        c.next_session_id = c.next_session_id + 1
                                        sid = c.next_session_id
                                        hold = h
                                        acquired = true
                                    }
                                    Err(code) {
                                        release_provider(mut c.permits)
                                        err_msg = budget_err_msg(code)
                                    }
                                }
                            } else {
                                wait_in_budget_q = false
                                let ch: chan<bool> = chan(1)
                                wait_id = fifo_push_id(mut c.provider_waiters, ch)
                                wait_ch = Some(ch)
                            }
                        }
                    }
                }
            }
            if err_msg != "" {
                if c.budget.turns_used >= c.budget.max_turns {
                    err_wakes = fifo_pop_all(mut c.provider_waiters)
                    let bw = fifo_pop_all(mut c.budget_waiters)
                    let mut bi = 0
                    while bi < bw.len() {
                        err_wakes.push(bw[bi])
                        bi += 1
                    }
                } else if c.permits.provider_inflight < c.permits.max_provider_inflight {
                    provider_wake = fifo_pop(mut c.provider_waiters)
                    match fifo_pop(mut c.budget_waiters) {
                        Some(wch) { err_wakes.push(wch) }
                        None {}
                    }
                }
            }
        }
        fifo_wake(provider_wake)
        if err_wakes.len() > 0 {
            fifo_wake_all(err_wakes)
        }
        if err_msg != "" {
            return Err(err_msg)
        }
        if acquired {
            let wait_ms = max(now_ms() - t0, 0)
            if hold <= 0 {
                let mut wakes: [chan<bool>] = []
                lock coord as mut c {
                    if c.permits.provider_inflight > 0 {
                        release_provider(mut c.permits)
                    }
                    wakes = fifo_pop_all(mut c.provider_waiters)
                }
                fifo_wake_all(wakes)
                return Err("invalid_lease_hold")
            }
            return Ok((open_turn_lease(sid, hold), wait_ms, hold))
        }
        match wait_ch {
            Some(ch) {
                let now = now_ms()
                if now < deadline {
                    let rem = max(deadline - now, 1)
                    let _ = recv_timeout(ch, rem)
                }
            }
            None {}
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
    let deadline = t0 + max(budget_wait_timeout_ms, 1)
    let mut wait_id: i64 = 0
    while true {
        let mut acquired = false
        let mut err_msg = ""
        let mut sid: i64 = 0
        let mut wait_ch: Option<chan<bool>> = None
        let mut err_wakes: [chan<bool>] = []
        lock coord as mut c {
            if wait_id > 0 {
                let _ = fifo_cancel(mut c.provider_waiters, wait_id)
            }
            if wait_id > 0 and now_ms() >= deadline {
                err_msg = "provider_permit_timeout"
            } else if c.budget.turns_used >= c.budget.max_turns {
                err_msg = "max_turns_reached"
            } else if try_acquire_provider(mut c.permits) {
                match reserve_turn_free(mut c.budget) {
                    Ok(_) {
                        c.next_session_id = c.next_session_id + 1
                        sid = c.next_session_id
                        acquired = true
                    }
                    Err(code) {
                        release_provider(mut c.permits)
                        err_msg = budget_err_msg(code)
                    }
                }
            } else {
                let ch: chan<bool> = chan(1)
                wait_id = fifo_push_id(mut c.provider_waiters, ch)
                wait_ch = Some(ch)
            }
            if err_msg != "" {
                if c.budget.turns_used >= c.budget.max_turns {
                    err_wakes = fifo_pop_all(mut c.provider_waiters)
                    let bw = fifo_pop_all(mut c.budget_waiters)
                    let mut bi = 0
                    while bi < bw.len() {
                        err_wakes.push(bw[bi])
                        bi += 1
                    }
                } else if c.permits.provider_inflight < c.permits.max_provider_inflight {
                    match fifo_pop(mut c.provider_waiters) {
                        Some(wch) { err_wakes.push(wch) }
                        None {}
                    }
                }
            }
        }
        if err_wakes.len() > 0 {
            fifo_wake_all(err_wakes)
        }
        if err_msg != "" {
            return Err(err_msg)
        }
        if acquired {
            let wait_ms = max(now_ms() - t0, 0)
            return Ok((open_zero_turn_lease(sid), wait_ms, 0))
        }
        match wait_ch {
            Some(ch) {
                let now = now_ms()
                if now < deadline {
                    let rem = max(deadline - now, 1)
                    let _ = recv_timeout(ch, rem)
                }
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
    let mut wakes: [chan<bool>] = []
    lock coord as mut c {
        if c.permits.provider_inflight > 0 {
            release_provider(mut c.permits)
        }
        let prior_overrun = c.budget.overrun_cents
        if ambiguous_failed_after_send {
            match forfeit_turn_lease(move lease, mut c.budget) {
                Ok(rem) {
                    rem_out = rem
                    overrun_out = c.budget.overrun_cents - prior_overrun
                    c.total_ambiguous_forfeits = c.total_ambiguous_forfeits + 1
                    c.total_forfeited_units = add_cost_units(c.total_forfeited_units, hold)
                    forfeited_out = hold
                }
                Err(code) {
                    err_code = code
                    if hold > 0 and hold <= c.budget.reserved_cents {
                        refund_turn(mut c.budget, hold)
                    }
                }
            }
        } else {
            match settle_turn_lease(move lease, mut c.budget, actual_units) {
                Ok(pair) {
                    let (rem, over) = pair
                    rem_out = rem
                    overrun_out = over
                }
                Err(code) {
                    err_code = code
                    let nonneg_actual = if actual_units < 0 { 0 } else { actual_units }
                    let settled = if nonneg_actual > hold {
                        settle_turn(mut c.budget, hold, hold)
                    } else {
                        settle_turn(mut c.budget, hold, nonneg_actual)
                    }
                    match settled {
                        Ok(rem) { rem_out = rem }
                        Err(_) {
                            if hold > 0 and hold <= c.budget.reserved_cents {
                                refund_turn(mut c.budget, hold)
                            }
                        }
                    }
                }
            }
        }
        if c.budget.turns_used >= c.budget.max_turns {
            wakes = fifo_pop_all(mut c.provider_waiters)
        } else {
            match fifo_pop(mut c.provider_waiters) {
                Some(wch) { wakes.push(wch) }
                None {}
            }
        }
        let budget_wakes = fifo_pop_all(mut c.budget_waiters)
        let mut bi = 0
        while bi < budget_wakes.len() {
            wakes.push(budget_wakes[bi])
            bi += 1
        }
    }
    fifo_wake_all(wakes)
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
    let mut overrun_out: i64 = 0
    let mut err_code: i64 = 0
    let mut forfeited_out: i64 = 0
    let mut wakes: [chan<bool>] = []
    lock coord as mut c {
        if c.permits.provider_inflight > 0 {
            release_provider(mut c.permits)
        }
        let prior_overrun = c.budget.overrun_cents
        match forfeit_turn_lease_retry(move lease, mut c.budget) {
            Ok(rem) {
                rem_out = rem
                overrun_out = c.budget.overrun_cents - prior_overrun
                c.total_ambiguous_forfeits = c.total_ambiguous_forfeits + 1
                c.total_forfeited_units = add_cost_units(c.total_forfeited_units, hold)
                forfeited_out = hold
            }
            Err(code) {
                err_code = code
                if hold > 0 and hold <= c.budget.reserved_cents {
                    refund_turn(mut c.budget, hold)
                }
            }
        }
        if c.budget.turns_used >= c.budget.max_turns {
            wakes = fifo_pop_all(mut c.provider_waiters)
        } else {
            match fifo_pop(mut c.provider_waiters) {
                Some(wch) { wakes.push(wch) }
                None {}
            }
        }
        let budget_wakes = fifo_pop_all(mut c.budget_waiters)
        let mut bi = 0
        while bi < budget_wakes.len() {
            wakes.push(budget_wakes[bi])
            bi += 1
        }
    }
    fifo_wake_all(wakes)
    if err_code != 0 {
        return Err(budget_err_msg(err_code))
    }
    return Ok((rem_out, overrun_out, forfeited_out))
}

fn coord_refund_provider_turn(
    coord: Mutex<Coordinator>,
    move lease: TurnLease
) -> Result<i64, str> needs { async } {
    let mut res: Result<i64, i64> = Ok(0)
    let mut wakes: [chan<bool>] = []
    lock coord as mut c {
        if c.permits.provider_inflight > 0 {
            release_provider(mut c.permits)
        }
        res = refund_turn_lease_pre_gen(move lease, mut c.budget)
        if res.is_ok() {
            c.total_refunds = c.total_refunds + 1
        }
        if c.budget.turns_used >= c.budget.max_turns {
            wakes = fifo_pop_all(mut c.provider_waiters)
        } else {
            match fifo_pop(mut c.provider_waiters) {
                Some(wch) { wakes.push(wch) }
                None {}
            }
        }
        let budget_wakes = fifo_pop_all(mut c.budget_waiters)
        let mut bi = 0
        while bi < budget_wakes.len() {
            wakes.push(budget_wakes[bi])
            bi += 1
        }
    }
    fifo_wake_all(wakes)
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
        n = fifo_live_count(c.build_waiters)
    }
    return n
}

fn coord_provider_waiters_count(coord: Mutex<Coordinator>) -> i64 {
    let mut n: i64 = 0
    lock coord as c {
        n = fifo_live_count(c.provider_waiters) + fifo_live_count(c.budget_waiters)
    }
    return n
}

fn coord_budget_waiters_count(coord: Mutex<Coordinator>) -> i64 {
    let mut n: i64 = 0
    lock coord as c {
        n = fifo_live_count(c.budget_waiters)
    }
    return n
}

fn coord_free_worker_permits(coord: Mutex<Coordinator>) -> i64 {
    let mut n: i64 = 0
    lock coord as c {
        n = c.permits.max_workers - c.permits.active_workers
        if n < 0 {
            n = 0
        }
    }
    return n
}

fn coord_worker_permits_in_use(coord: Mutex<Coordinator>) -> i64 {
    let mut n: i64 = 0
    lock coord as c {
        n = c.permits.active_workers
    }
    return n
}

fn coord_acquire_worker_delegated(coord: Mutex<Coordinator>, timeout_ms: i64) -> Result<i64, str> needs { clock, async } {
    let eff_timeout = if timeout_ms <= 0 { 30000 } else { timeout_ms }
    let t0 = now_ms()
    while true {
        let mut got = false
        let mut wait_ch: Option<chan<bool>> = None
        let mut wait_id: i64 = 0
        let mut nested = false
        lock coord as mut c {
            if try_acquire_worker(mut c.permits) {
                got = true
            } else if c.permits.active_workers > 0 {
                c.worker_nested = c.worker_nested + 1
                got = true
                nested = true
            } else {
                let ch: chan<bool> = chan(1)
                wait_id = fifo_push_id(mut c.worker_waiters, ch)
                wait_ch = Some(ch)
            }
        }
        if got {
            if nested {
                return Ok(0)
            }
            return Ok(1)
        }
        let elapsed = now_ms() - t0
        if elapsed >= eff_timeout {
            if wait_id > 0 {
                lock coord as mut c {
                    let _ = fifo_cancel(mut c.worker_waiters, wait_id)
                }
            }
            return Err("worker_permit_timeout")
        }
        let rem = max(eff_timeout - elapsed, 1)
        match wait_ch {
            Some(ch) {
                let _ = recv_timeout(ch, rem)
            }
            None {}
        }
    }
    return Err("worker_permit_timeout")
}

fn coord_release_worker_delegated(coord: Mutex<Coordinator>, held_permit: bool) needs { async } {
    let mut wake: Option<chan<bool>> = None
    lock coord as mut c {
        if held_permit {
            if c.permits.active_workers > 0 {
                release_worker(mut c.permits)
            }
        } else if c.worker_nested > 0 {
            c.worker_nested = c.worker_nested - 1
        }
        wake = fifo_pop(mut c.worker_waiters)
    }
    fifo_wake(wake)
}

fn coord_worker_nested_count(coord: Mutex<Coordinator>) -> i64 {
    let mut n: i64 = 0
    lock coord as c {
        n = c.worker_nested
    }
    return n
}

fn coord_refinery_heartbeat(coord: Mutex<Coordinator>) needs { clock } {
    let now = now_ms()
    lock coord as mut c {
        if c.permits.refinery_busy {
            c.refinery_heartbeat_ms = now
        }
    }
}

fn coord_acquire_refinery_ex(coord: Mutex<Coordinator>, timeout_ms: i64) -> Result<i64, str> needs { clock, async } {
    let t0 = now_ms()
    let deadline = t0 + max(timeout_ms, 1)
    let mut wait_id: i64 = 0
    while true {
        let mut got = false
        let mut expired = false
        let mut poisoned = false
        let mut poison_reason = ""
        let mut wait_ch: Option<chan<bool>> = None
        lock coord as mut c {
            if wait_id > 0 {
                let _ = fifo_cancel(mut c.refinery_waiters, wait_id)
                expired = now_ms() >= deadline
            }
            poisoned = c.refinery_poisoned
            poison_reason = c.poison_reason
            if not expired and not poisoned {
                got = try_acquire_refinery(mut c.permits)
                if got {
                    c.refinery_heartbeat_ms = now_ms()
                } else {
                    let ch: chan<bool> = chan(1)
                    wait_id = fifo_push_id(mut c.refinery_waiters, ch)
                    wait_ch = Some(ch)
                }
            }
        }
        if poisoned {
            return Err(f"refinery_poisoned: {poison_reason}")
        }
        if got {
            return Ok(max(now_ms() - t0, 0))
        }
        if expired {
            return Err("refinery_permit_timeout")
        }
        match wait_ch {
            Some(ch) {
                let now = now_ms()
                if now < deadline {
                    let rem = max(deadline - now, 1)
                    let _ = recv_timeout(ch, rem)
                }
            }
            None {}
        }
    }
    return Err("refinery_permit_timeout")
}

fn coord_acquire_refinery_bounded(coord: Mutex<Coordinator>, timeout_ms: i64) -> Result<i64, str> needs { clock, async } {
    return coord_acquire_refinery_ex(coord, max(timeout_ms, 1))
}

fn coord_acquire_refinery(coord: Mutex<Coordinator>) -> i64 needs { clock, async } {
    match coord_acquire_refinery_ex(coord, 300000) {
        Ok(w) => return w
        Err(_) => return -1
    }
}

fn coord_release_refinery(coord: Mutex<Coordinator>, merge_ok: bool) needs { async } {
    let mut wakes: [chan<bool>] = []
    lock coord as mut c {
        if c.permits.refinery_busy {
            release_refinery(mut c.permits)
            c.refinery_heartbeat_ms = 0
            if merge_ok {
                c.total_merges_ok = c.total_merges_ok + 1
            } else {
                c.total_merges_failed = c.total_merges_failed + 1
            }
        }
        wakes = fifo_pop_all(mut c.refinery_waiters)
    }
    fifo_wake_all(wakes)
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
