struct ProviderTelemetry {
    provider_name: str
    attempts: i64
    malformed_count: i64
    error_count: i64
    slow_count: i64
    total_ttft_ms: i64
    total_decode_tps: i64
    ema_tps: i64
    ema_ttft_ms: i64
    sample_count: i64
    excluded: bool
    excluded_at_ms: i64
    exclude_reason: str
}

struct WorkerHeartbeat {
    worker_id: str
    task_id: str
    phase: str
    turns: i64
    mutations: i64
    last_activity_ms: i64
    cost_micro_usd: i64
    consecutive_same_err: i64
    last_err_sig: str
    stall_alerted: bool
    loop_alerted: bool
}

struct WatchdogAlert {
    alert_type: str
    worker_id: str
    task_id: str
    detail: str
}

struct WatchdogTickSnapshot {
    elapsed_s: i64
    active_workers: i64
    merged_tasks: i64
    failed_tasks: i64
    total_tasks: i64
    cost_micro_usd: i64
    excluded_providers: [str]
    total_alerts: i64
    new_alerts: [WatchdogAlert]
    done: bool
}

struct WatchdogState {
    providers: [ProviderTelemetry]
    recipe_ignore: [str]
    workers: [WorkerHeartbeat]
    tasks_total: i64
    tasks_merged: i64
    tasks_failed: i64
    total_alerts: i64
    start_ms: i64
    done: bool
    max_excluded: i64
    cooldown_ms: i64
    stall_threshold_ms: i64
    ema_tps: Map<str, i64>
    ema_ttft_ms: Map<str, i64>
    ema_samples: Map<str, i64>
}

struct Watchdog {
    state: Mutex<WatchdogState>
}

fn ewma_step_4k(old_ema: i64, sample: i64, sample_count: i64) -> i64 {
    requires sample >= 0
    requires sample_count >= 0
    ensures result >= 0
    let safe_sample = max(sample, 0)
    if sample_count <= 0 {
        return safe_sample
    }
    let safe_old = max(old_ema, 0)
    if safe_old > 1000000000 {
        return safe_old
    }
    if safe_sample > 1000000000 {
        return safe_sample
    }
    return (safe_old * 3 + safe_sample) / 4
}

fn watchdog_fast_healthy_threshold(min_tps: i64) -> i64 {
    let safe_min = max(min_tps, 0)
    return (safe_min * 3) / 2
}

fn watchdog_should_deprioritize_provider(
    ema_tps: i64,
    sample_count: i64,
    min_samples: i64,
    min_tps: i64,
    has_faster_healthy: bool
) -> bool {
    requires sample_count >= 0
    requires min_samples >= 0
    requires ema_tps >= 0
    requires min_tps >= 0
    ensures has_faster_healthy => result == (sample_count >= min_samples and ema_tps < min_tps)
    ensures (not has_faster_healthy) => result == false
    if not has_faster_healthy {
        return false
    }
    return sample_count >= min_samples and ema_tps < min_tps
}

fn is_slow_provider_turn(output_tokens: i64, decode_tps: i64) -> bool {
    requires output_tokens >= 0
    requires decode_tps >= 0
    ensures result == (output_tokens >= 100 and decode_tps > 0 and decode_tps < 180)
    return output_tokens >= 100 and decode_tps > 0 and decode_tps < 180
}

fn provider_tps_sample_valid(decode_tps: i64, output_tokens: i64) -> bool {
    requires decode_tps >= 0
    requires output_tokens >= 0
    ensures result == (decode_tps > 0 or output_tokens == 0)
    return decode_tps > 0 or output_tokens == 0
}
fn is_severe_slow_provider_turn(ttft_ms: i64, output_tokens: i64, decode_tps: i64) -> bool {
    requires ttft_ms >= 0
    requires output_tokens >= 0
    requires decode_tps >= 0
    ensures result == (ttft_ms > 15000 or (output_tokens >= 100 and decode_tps > 0 and decode_tps < 50))
    return ttft_ms > 15000 or (output_tokens >= 100 and decode_tps > 0 and decode_tps < 50)
}

fn slow_turn_strike_weight(ttft_ms: i64, output_tokens: i64, decode_tps: i64) -> i64 {
    requires ttft_ms >= 0
    requires output_tokens >= 0
    requires decode_tps >= 0
    ensures result >= 0 and result <= 2
    ensures (ttft_ms > 15000 or (output_tokens >= 100 and decode_tps > 0 and decode_tps < 50)) => result == 2
    if is_severe_slow_provider_turn(ttft_ms, output_tokens, decode_tps) {
        return 2
    }
    if is_slow_provider_turn(output_tokens, decode_tps) {
        return 1
    }
    return 0
}

fn should_trip_circuit_breaker(attempts: i64, malformed_count: i64, error_count: i64, slow_count: i64) -> bool {
    requires attempts >= 0
    requires malformed_count >= 0
    requires error_count >= 0
    requires slow_count >= 0
    ensures result == (malformed_count >= 2 or error_count >= 3 or (slow_count >= 3 and attempts >= 3))
    return malformed_count >= 2 or error_count >= 3 or (slow_count >= 3 and attempts >= 3)
}

fn should_trip_circuit_breaker_ex(attempts: i64, malformed_count: i64, error_count: i64, slow_count: i64, severe_slow: bool) -> bool {
    requires attempts >= 0
    requires malformed_count >= 0
    requires error_count >= 0
    requires slow_count >= 0
    ensures (severe_slow and attempts >= 1) => result
    ensures result == (malformed_count >= 2 or error_count >= 3 or slow_count >= 3 or (severe_slow and attempts >= 1))
    return should_trip_circuit_breaker(attempts, malformed_count, error_count, slow_count) or slow_count >= 3 or (severe_slow and attempts >= 1)
}

fn target_excluded_limit(known_providers: i64, max_excluded: i64) -> i64 {
    requires known_providers >= 0
    requires max_excluded >= 1
    ensures result >= 1
    ensures result <= max_excluded
    ensures known_providers >= 2 => result < known_providers
    if known_providers >= 2 and known_providers - 1 < max_excluded {
        return known_providers - 1
    }
    return max_excluded
}

fn is_worker_stalled(last_activity_ms: i64, now_ts_ms: i64, threshold_ms: i64) -> bool {
    requires last_activity_ms >= 0
    requires now_ts_ms >= 0
    requires threshold_ms > 0
    ensures result == (now_ts_ms > last_activity_ms and now_ts_ms - last_activity_ms >= threshold_ms)
    if now_ts_ms <= last_activity_ms {
        return false
    }
    return now_ts_ms - last_activity_ms >= threshold_ms
}

fn is_malformed_provider_error(err_msg: str) -> bool {
    let low = err_msg.to_lower()
    return low.contains("sse_incomplete") or low.contains("sse_malformed_json") or low.contains("malformed tool_call") or low.contains("malformed tool_use") or low.contains("invalid openai json") or low.contains("invalid json response") or low.contains("empty stream")
}

fn format_micro_usd_dollars(micro_usd: i64) -> str {
    let safe = if micro_usd < 0 { 0 } else { micro_usd }
    let total_cents = (safe + 5000) / 10000
    let dollars = total_cents / 100
    let cents = total_cents % 100
    if cents < 10 {
        return f"${dollars}.0{cents}"
    }
    return f"${dollars}.{cents}"
}

fn format_watchdog_ticker(snap: WatchdogTickSnapshot) -> str {
    let cost_s = format_micro_usd_dollars(snap.cost_micro_usd)
    let excl_s = str_join(snap.excluded_providers, ", ")
    return f"[watchdog] t={snap.elapsed_s}s active={snap.active_workers} merged={snap.merged_tasks}/{snap.total_tasks} cost={cost_s} excluded=[{excl_s}] alerts={snap.total_alerts}"
}

priv fn str_vec_has(xs: [str], target: str) -> bool {
    for item in xs {
        if item == target {
            return true
        }
    }
    return false
}

priv fn find_provider_idx(providers: [ProviderTelemetry], name: str) -> i64 {
    let mut i: i64 = 0
    while i < providers.len() {
        if providers[i].provider_name == name {
            return i
        }
        i += 1
    }
    return -1
}

priv fn find_worker_idx(workers: [WorkerHeartbeat], worker_id: str) -> i64 {
    let mut i: i64 = 0
    while i < workers.len() {
        if workers[i].worker_id == worker_id {
            return i
        }
        i += 1
    }
    return -1
}

priv fn expire_cooled_providers(mut st: WatchdogState, now_ts_ms: i64) {
    if st.cooldown_ms <= 0 {
        return
    }
    let mut i: i64 = 0
    while i < st.providers.len() {
        let p = st.providers[i]
        if p.excluded and now_ts_ms > p.excluded_at_ms and now_ts_ms - p.excluded_at_ms >= st.cooldown_ms {
            st.providers[i] = ProviderTelemetry(
                provider_name: p.provider_name,
                attempts: 0,
                malformed_count: 0,
                error_count: 0,
                slow_count: 0,
                total_ttft_ms: p.total_ttft_ms,
                total_decode_tps: p.total_decode_tps,
                ema_tps: p.ema_tps,
                ema_ttft_ms: p.ema_ttft_ms,
                sample_count: p.sample_count,
                excluded: false,
                excluded_at_ms: 0,
                exclude_reason: ""
            )
        }
        i += 1
    }
}

priv fn enforce_excluded_cap_state(mut st: WatchdogState) {
    let known = st.providers.len()
    let max_ex = if st.max_excluded < 1 { 1 } else { st.max_excluded }
    let limit = target_excluded_limit(known, max_ex)
    while true {
        let mut ex_count: i64 = 0
        let mut oldest_idx: i64 = -1
        let mut oldest_ts: i64 = 0
        let mut i: i64 = 0
        while i < st.providers.len() {
            let p = st.providers[i]
            if p.excluded {
                ex_count += 1
                if oldest_idx < 0 or p.excluded_at_ms < oldest_ts {
                    oldest_idx = i
                    oldest_ts = p.excluded_at_ms
                }
            }
            i += 1
        }
        if ex_count <= limit or oldest_idx < 0 {
            break
        }
        let op = st.providers[oldest_idx]
        st.providers[oldest_idx] = ProviderTelemetry(
            provider_name: op.provider_name,
            attempts: 0,
            malformed_count: 0,
            error_count: 0,
            slow_count: 0,
            total_ttft_ms: op.total_ttft_ms,
            total_decode_tps: op.total_decode_tps,
            ema_tps: op.ema_tps,
            ema_ttft_ms: op.ema_ttft_ms,
            sample_count: op.sample_count,
            excluded: false,
            excluded_at_ms: 0,
            exclude_reason: ""
        )
    }
}

priv fn collect_excluded_list(st: WatchdogState) -> [str] {
    let mut out: [str] = []
    for r in st.recipe_ignore {
        let tr = r.trim()
        if tr != "" and not str_vec_has(out, tr) {
            out.push(tr)
        }
    }
    for p in st.providers {
        if p.excluded and p.provider_name != "" and not str_vec_has(out, p.provider_name) {
            out.push(p.provider_name)
        }
    }
    return out
}

fn watchdog_new(
    start_ms: i64,
    tasks_total: i64,
    recipe_ignore: [str],
    stall_threshold_ms: i64,
    cooldown_ms: i64
) -> Mutex<WatchdogState> {
    let eff_stall = if stall_threshold_ms <= 0 { 90000 } else { stall_threshold_ms }
    let eff_cool = if cooldown_ms <= 0 { 180000 } else { cooldown_ms }
    let mut clean_ignore: [str] = []
    for item in recipe_ignore {
        let tr = item.trim()
        if tr != "" and not str_vec_has(clean_ignore, tr) {
            clean_ignore.push(tr)
        }
    }
    return Mutex.new(WatchdogState(
        providers: [],
        recipe_ignore: clean_ignore,
        workers: [],
        tasks_total: max(tasks_total, 0),
        tasks_merged: 0,
        tasks_failed: 0,
        total_alerts: 0,
        start_ms: start_ms,
        done: false,
        max_excluded: 4,
        cooldown_ms: eff_cool,
        stall_threshold_ms: eff_stall,
        ema_tps: {},
        ema_ttft_ms: {},
        ema_samples: {}
    ))
}

fn watchdog_get_ignored_providers(wd: Mutex<WatchdogState>, now_ts_ms: i64) -> [str] {
    let mut out: [str] = []
    lock wd as mut st {
        expire_cooled_providers(mut st, now_ts_ms)
        out = collect_excluded_list(st)
    }
    return out
}

fn watchdog_record_provider_ok(
    wd: Mutex<WatchdogState>,
    provider_name: str,
    ttft_ms: i64,
    decode_tps: i64,
    output_tokens: i64,
    now_ts_ms: i64
) -> Option<str> {
    let clean = provider_name.trim()
    if clean == "" {
        return None
    }
    let safe_out = max(output_tokens, 0)
    let safe_tps = max(decode_tps, 0)
    let safe_ttft = max(ttft_ms, 0)
    let tps_valid = provider_tps_sample_valid(safe_tps, safe_out)
    let eff_tps = if tps_valid { safe_tps } else { 0 }
    let severe_slow = is_severe_slow_provider_turn(safe_ttft, safe_out, eff_tps)
    let slow_delta = slow_turn_strike_weight(safe_ttft, safe_out, eff_tps)
    let mut tripped: Option<str> = None
    lock wd as mut st {
        expire_cooled_providers(mut st, now_ts_ms)
        let idx = find_provider_idx(st.providers, clean)
        if idx < 0 {
            let mut now_ex = false
            let mut ex_ts: i64 = 0
            let mut ex_why = ""
            if should_trip_circuit_breaker_ex(1, 0, 0, slow_delta, severe_slow) {
                now_ex = true
                ex_ts = now_ts_ms
                ex_why = f"severe_slow_provider: ttft_ms={safe_ttft} decode_tps={safe_tps} output_tokens={safe_out} slow_count={slow_delta} attempts=1"
                tripped = Some(ex_why)
            }
            st.providers.push(ProviderTelemetry(
                provider_name: clean,
                attempts: 1,
                malformed_count: 0,
                error_count: 0,
                slow_count: slow_delta,
                total_ttft_ms: safe_ttft,
                total_decode_tps: safe_tps,
                ema_tps: safe_tps,
                ema_ttft_ms: safe_ttft,
                sample_count: 1,
                excluded: now_ex,
                excluded_at_ms: ex_ts,
                exclude_reason: ex_why
            ))
            st.ema_tps.set(clean, safe_tps)
            st.ema_ttft_ms.set(clean, safe_ttft)
            st.ema_samples.set(clean, 1)
            if now_ex {
                enforce_excluded_cap_state(mut st)
            }
        } else {
            let p = st.providers[idx]
            let new_att = p.attempts + 1
            let new_slow = p.slow_count + slow_delta
            let healthy_ok = not severe_slow and slow_delta == 0
            let next_mal = if healthy_ok { 0 } else { p.malformed_count }
            let next_err = if healthy_ok { 0 } else { p.error_count }
            let mut now_ex = p.excluded
            let mut ex_ts = p.excluded_at_ms
            let mut ex_why = p.exclude_reason
            if not now_ex and should_trip_circuit_breaker_ex(new_att, next_mal, next_err, new_slow, severe_slow) {
                now_ex = true
                ex_ts = now_ts_ms
                if severe_slow {
                    ex_why = f"severe_slow_provider: ttft_ms={safe_ttft} decode_tps={safe_tps} output_tokens={safe_out} slow_count={new_slow} attempts={new_att}"
                } else {
                    ex_why = f"slow_provider: slow_count={new_slow} attempts={new_att}"
                }
                tripped = Some(ex_why)
            }
            let ema_tps_sample = if tps_valid { safe_tps } else { p.ema_tps }
            let next_ema_tps = ewma_step_4k(p.ema_tps, ema_tps_sample, p.sample_count)
            st.providers[idx] = ProviderTelemetry(
                provider_name: p.provider_name,
                attempts: new_att,
                malformed_count: next_mal,
                error_count: next_err,
                slow_count: new_slow,
                total_ttft_ms: p.total_ttft_ms + safe_ttft,
                total_decode_tps: p.total_decode_tps + safe_tps,
                ema_tps: next_ema_tps,
                ema_ttft_ms: ewma_step_4k(p.ema_ttft_ms, safe_ttft, p.sample_count),
                sample_count: p.sample_count + 1,
                excluded: now_ex,
                excluded_at_ms: ex_ts,
                exclude_reason: ex_why
            )
            st.ema_tps.set(clean, next_ema_tps)
            st.ema_ttft_ms.set(clean, ewma_step_4k(p.ema_ttft_ms, safe_ttft, p.sample_count))
            st.ema_samples.set(clean, p.sample_count + 1)
            if now_ex {
                enforce_excluded_cap_state(mut st)
            }
        }
    }
    return tripped
}

fn watchdog_record_provider_err(
    wd: Mutex<WatchdogState>,
    provider_name: str,
    err_msg: str,
    now_ts_ms: i64
) -> Option<str> {
    let clean = provider_name.trim()
    if clean == "" {
        return None
    }
    let is_mal = is_malformed_provider_error(err_msg)
    let mut tripped: Option<str> = None
    lock wd as mut st {
        expire_cooled_providers(mut st, now_ts_ms)
        let idx = find_provider_idx(st.providers, clean)
        if idx < 0 {
            let mc: i64 = if is_mal { 1 } else { 0 }
            let ec: i64 = if is_mal { 0 } else { 1 }
            st.providers.push(ProviderTelemetry(
                provider_name: clean,
                attempts: 1,
                malformed_count: mc,
                error_count: ec,
                slow_count: 0,
                total_ttft_ms: 0,
                total_decode_tps: 0,
                ema_tps: 0,
                ema_ttft_ms: 0,
                sample_count: 0,
                excluded: false,
                excluded_at_ms: 0,
                exclude_reason: ""
            ))
        } else {
            let p = st.providers[idx]
            let new_att = p.attempts + 1
            let new_mal = p.malformed_count + (if is_mal { 1 } else { 0 })
            let new_err = p.error_count + (if is_mal { 0 } else { 1 })
            let mut now_ex = p.excluded
            let mut ex_ts = p.excluded_at_ms
            let mut ex_why = p.exclude_reason
            if not now_ex and should_trip_circuit_breaker(new_att, new_mal, new_err, p.slow_count) {
                now_ex = true
                ex_ts = now_ts_ms
                if new_mal >= 2 {
                    ex_why = f"malformed_threshold: malformed_count={new_mal}"
                } else {
                    ex_why = f"error_threshold: error_count={new_err}"
                }
                tripped = Some(ex_why)
            }
            st.providers[idx] = ProviderTelemetry(
                provider_name: p.provider_name,
                attempts: new_att,
                malformed_count: new_mal,
                error_count: new_err,
                slow_count: p.slow_count,
                total_ttft_ms: p.total_ttft_ms,
                total_decode_tps: p.total_decode_tps,
                ema_tps: p.ema_tps,
                ema_ttft_ms: p.ema_ttft_ms,
                sample_count: p.sample_count,
                excluded: now_ex,
                excluded_at_ms: ex_ts,
                exclude_reason: ex_why
            )
            if now_ex {
                enforce_excluded_cap_state(mut st)
            }
        }
    }
    return tripped
}

fn watchdog_update_worker(
    wd: Mutex<WatchdogState>,
    worker_id: str,
    task_id: str,
    phase: str,
    turns: i64,
    mutations: i64,
    cost_micro_usd: i64,
    now_ts_ms: i64
) {
    lock wd as mut st {
        let idx = find_worker_idx(st.workers, worker_id)
        if idx < 0 {
            st.workers.push(WorkerHeartbeat(
                worker_id: worker_id,
                task_id: task_id,
                phase: phase,
                turns: turns,
                mutations: mutations,
                last_activity_ms: now_ts_ms,
                cost_micro_usd: cost_micro_usd,
                consecutive_same_err: 0,
                last_err_sig: "",
                stall_alerted: false,
                loop_alerted: false
            ))
        } else {
            let cur = st.workers[idx]
            let same_task = cur.task_id == task_id
            st.workers[idx] = WorkerHeartbeat(
                worker_id: worker_id,
                task_id: task_id,
                phase: phase,
                turns: turns,
                mutations: mutations,
                last_activity_ms: now_ts_ms,
                cost_micro_usd: cost_micro_usd,
                consecutive_same_err: if same_task { cur.consecutive_same_err } else { 0 },
                last_err_sig: if same_task { cur.last_err_sig } else { "" },
                stall_alerted: false,
                loop_alerted: if same_task { cur.loop_alerted } else { false }
            )
        }
    }
}

fn watchdog_record_worker_error(wd: Mutex<WatchdogState>, worker_id: str, err_sig: str, now_ts_ms: i64) {
    lock wd as mut st {
        let idx = find_worker_idx(st.workers, worker_id)
        if idx >= 0 {
            let cur = st.workers[idx]
            let next_cnt = if cur.last_err_sig == err_sig and err_sig != "" {
                cur.consecutive_same_err + 1
            } else {
                1
            }
            st.workers[idx] = WorkerHeartbeat(
                worker_id: cur.worker_id,
                task_id: cur.task_id,
                phase: cur.phase,
                turns: cur.turns,
                mutations: cur.mutations,
                last_activity_ms: now_ts_ms,
                cost_micro_usd: cur.cost_micro_usd,
                consecutive_same_err: next_cnt,
                last_err_sig: err_sig,
                stall_alerted: false,
                loop_alerted: if cur.last_err_sig == err_sig { cur.loop_alerted } else { false }
            )
        }
    }
}

fn watchdog_clear_worker_error(wd: Mutex<WatchdogState>, worker_id: str, now_ts_ms: i64) {
    lock wd as mut st {
        let idx = find_worker_idx(st.workers, worker_id)
        if idx >= 0 {
            let cur = st.workers[idx]
            st.workers[idx] = WorkerHeartbeat(
                worker_id: cur.worker_id,
                task_id: cur.task_id,
                phase: cur.phase,
                turns: cur.turns,
                mutations: cur.mutations,
                last_activity_ms: now_ts_ms,
                cost_micro_usd: cur.cost_micro_usd,
                consecutive_same_err: 0,
                last_err_sig: "",
                stall_alerted: false,
                loop_alerted: false
            )
        }
    }
}

fn watchdog_record_task_finish(wd: Mutex<WatchdogState>, worker_id: str, merged: bool, now_ts_ms: i64) {
    lock wd as mut st {
        if merged {
            st.tasks_merged = st.tasks_merged + 1
        } else {
            st.tasks_failed = st.tasks_failed + 1
        }
        let idx = find_worker_idx(st.workers, worker_id)
        if idx >= 0 {
            let cur = st.workers[idx]
            st.workers[idx] = WorkerHeartbeat(
                worker_id: cur.worker_id,
                task_id: cur.task_id,
                phase: "done",
                turns: cur.turns,
                mutations: cur.mutations,
                last_activity_ms: now_ts_ms,
                cost_micro_usd: cur.cost_micro_usd,
                consecutive_same_err: 0,
                last_err_sig: "",
                stall_alerted: false,
                loop_alerted: false
            )
        }
    }
}

fn watchdog_tick_scan(wd: Mutex<WatchdogState>, now_ts_ms: i64, total_cost_micro_usd: i64) -> WatchdogTickSnapshot {
    let mut snap = WatchdogTickSnapshot(
        elapsed_s: 0,
        active_workers: 0,
        merged_tasks: 0,
        failed_tasks: 0,
        total_tasks: 0,
        cost_micro_usd: total_cost_micro_usd,
        excluded_providers: [],
        total_alerts: 0,
        new_alerts: [],
        done: false
    )
    lock wd as mut st {
        expire_cooled_providers(mut st, now_ts_ms)
        let mut active: i64 = 0
        let mut alerts: [WatchdogAlert] = []
        let safe_now = max(now_ts_ms, 0)
        let safe_thresh = max(st.stall_threshold_ms, 1)
        let mut i: i64 = 0
        while i < st.workers.len() {
            let w = st.workers[i]
            let is_active = w.phase != "done" and w.phase != "idle"
            if is_active {
                active += 1
                let safe_act = max(w.last_activity_ms, 0)
                let mut stall_flag = w.stall_alerted
                let mut loop_flag = w.loop_alerted
                if not stall_flag and is_worker_stalled(safe_act, safe_now, safe_thresh) {
                    let idle_s = (safe_now - safe_act) / 1000
                    alerts.push(WatchdogAlert(
                        alert_type: "worker_stalled",
                        worker_id: w.worker_id,
                        task_id: w.task_id,
                        detail: f"no progress for {idle_s}s in phase={w.phase} turn={w.turns}"
                    ))
                    stall_flag = true
                    st.total_alerts = st.total_alerts + 1
                }
                if not loop_flag and w.consecutive_same_err >= 3 {
                    alerts.push(WatchdogAlert(
                        alert_type: "repeated_error_loop",
                        worker_id: w.worker_id,
                        task_id: w.task_id,
                        detail: f"repeated identical error x{w.consecutive_same_err}: {w.last_err_sig}"
                    ))
                    loop_flag = true
                    st.total_alerts = st.total_alerts + 1
                }
                if stall_flag != w.stall_alerted or loop_flag != w.loop_alerted {
                    st.workers[i] = WorkerHeartbeat(
                        worker_id: w.worker_id,
                        task_id: w.task_id,
                        phase: w.phase,
                        turns: w.turns,
                        mutations: w.mutations,
                        last_activity_ms: w.last_activity_ms,
                        cost_micro_usd: w.cost_micro_usd,
                        consecutive_same_err: w.consecutive_same_err,
                        last_err_sig: w.last_err_sig,
                        stall_alerted: stall_flag,
                        loop_alerted: loop_flag
                    )
                }
            }
            i += 1
        }
        let elapsed_s = max((now_ts_ms - st.start_ms) / 1000, 0)
        snap = WatchdogTickSnapshot(
            elapsed_s: elapsed_s,
            active_workers: active,
            merged_tasks: st.tasks_merged,
            failed_tasks: st.tasks_failed,
            total_tasks: st.tasks_total,
            cost_micro_usd: total_cost_micro_usd,
            excluded_providers: collect_excluded_list(st),
            total_alerts: st.total_alerts,
            new_alerts: alerts,
            done: st.done
        )
    }
    return snap
}

fn watchdog_mark_done(wd: Mutex<WatchdogState>) {
    lock wd as mut st {
        st.done = true
    }
}

fn watchdog_is_done(wd: Mutex<WatchdogState>) -> bool {
    let mut d = false
    lock wd as st {
        d = st.done
    }
    return d
}

fn watchdog_reset_wave(wd: Mutex<WatchdogState>, tasks_total: i64) {
    lock wd as mut st {
        st.workers = []
        st.tasks_total = max(tasks_total, 0)
        st.tasks_merged = 0
        st.tasks_failed = 0
        st.done = false
    }
}

fn watchdog_provider_telemetry_snapshot(wd: Mutex<WatchdogState>) -> [ProviderTelemetry] {
    let mut out: [ProviderTelemetry] = []
    lock wd as st {
        for p in st.providers {
            out.push(p)
        }
    }
    return out
}

priv fn route_part_clean(raw: str) -> str {
    let t = raw.trim().to_lower()
    return t
}

priv fn route_part_or_placeholder(raw: str) -> str {
    let clean = route_part_clean(raw)
    if clean == "" {
        return "_"
    }
    return clean
}

fn watchdog_route_key(protocol: str, provider_name: str, model: str) -> str {
    let p = route_part_clean(protocol)
    let prov = route_part_clean(provider_name)
    let m = route_part_clean(model)
    if p == "" and prov == "" and m == "" {
        return ""
    }
    return f"{route_part_or_placeholder(protocol)}|{route_part_or_placeholder(provider_name)}|{route_part_or_placeholder(model)}"
}

fn watchdog_record_route_ok(
    wd: Mutex<WatchdogState>,
    protocol: str,
    provider_name: str,
    model: str,
    ttft_ms: i64,
    decode_tps: i64,
    output_tokens: i64,
    now_ts_ms: i64
) -> Option<str> {
    let key = watchdog_route_key(protocol, provider_name, model)
    return watchdog_record_provider_ok(wd, key, ttft_ms, decode_tps, output_tokens, now_ts_ms)
}

fn watchdog_record_route_err(
    wd: Mutex<WatchdogState>,
    protocol: str,
    provider_name: str,
    model: str,
    err_msg: str,
    now_ts_ms: i64
) -> Option<str> {
    let key = watchdog_route_key(protocol, provider_name, model)
    return watchdog_record_provider_err(wd, key, err_msg, now_ts_ms)
}

fn watchdog_is_composite_route_key(name: str) -> bool {
    return name.contains("|") or name.contains("::")
}

fn watchdog_get_openrouter_ignored_providers(wd: Mutex<WatchdogState>, now_ts_ms: i64) -> [str] {
    let all = watchdog_get_ignored_providers(wd, now_ts_ms)
    let mut out: [str] = []
    for item in all {
        let tr = item.trim()
        if tr != "" and not watchdog_is_composite_route_key(tr) and not str_vec_has(out, tr) {
            out.push(tr)
        }
    }
    return out
}

priv fn route_key_vendor_prefix(protocol: str, model: str) -> str {
    let proto = route_part_clean(protocol)
    if not proto.contains("openrouter") {
        return ""
    }
    let clean = route_part_clean(model)
    let slash = clean.find("/")
    if slash <= 0 {
        return ""
    }
    let prefix = clean[..slash].trim()
    return prefix
}

fn watchdog_route_exclusion_keys(protocol: str, provider_name: str, model: str) -> [str] {
    let key = watchdog_route_key(protocol, provider_name, model)
    let prov = route_part_clean(provider_name)
    let vendor = route_key_vendor_prefix(protocol, model)
    let mut keys: [str] = []
    if key != "" {
        keys.push(key)
    }
    if prov != "" and prov != "_" and not str_vec_has(keys, prov) {
        keys.push(prov)
    }
    if vendor != "" and vendor != "_" and not str_vec_has(keys, vendor) {
        keys.push(vendor)
    }
    return keys
}

fn watchdog_is_route_excluded(
    wd: Mutex<WatchdogState>,
    protocol: str,
    provider_name: str,
    model: str,
    now_ts_ms: i64
) -> bool {
    let keys = watchdog_route_exclusion_keys(protocol, provider_name, model)
    if keys.len() == 0 {
        return false
    }
    let ignored = watchdog_get_ignored_providers(wd, now_ts_ms)
    for item in keys {
        for ig in ignored {
            if route_part_clean(ig) == item {
                return true
            }
        }
    }
    return false
}

fn sort_provider_names_by_ema(st: WatchdogState) -> [str] {
    let mut names: [str] = []
    for name in st.ema_tps.keys() {
        let clean = name.trim()
        if clean == "" or watchdog_is_composite_route_key(clean) {
            continue
        }
        if not str_vec_has(names, clean) {
            names.push(clean)
        }
    }
    let mut i: i64 = 1
    while i < names.len() {
        let cur = names[i]
        let cur_tps = match st.ema_tps.get(cur) {
            Some(v) => v
            None => 0
        }
        let mut j = i - 1
        let mut moving = true
        while j >= 0 and moving {
            let other = names[j]
            let other_tps = match st.ema_tps.get(other) {
                Some(v) => v
                None => 0
            }
            let other_first = other_tps > cur_tps or (other_tps == cur_tps and other < cur)
            if other_first {
                moving = false
            } else {
                names[j + 1] = other
                j -= 1
            }
        }
        names[j + 1] = cur
        i += 1
    }
    return names
}

priv fn ema_has_faster_healthy_provider(st: WatchdogState, min_tps: i64) -> bool {
    let fast_floor = watchdog_fast_healthy_threshold(min_tps)
    for name in st.ema_tps.keys() {
        if watchdog_is_composite_route_key(name) {
            continue
        }
        let tps = match st.ema_tps.get(name) {
            Some(v) => v
            None => 0
        }
        let samples = match st.ema_samples.get(name) {
            Some(v) => v
            None => 0
        }
        if samples > 0 and tps >= fast_floor {
            return true
        }
    }
    return false
}

fn watchdog_compute_slow_providers(st: WatchdogState, min_samples: i64, min_tps: i64) -> [str] {
    let mut out: [str] = []
    let safe_min_samples = max(min_samples, 1)
    let safe_min_tps = max(min_tps, 0)
    let has_fast = ema_has_faster_healthy_provider(st, safe_min_tps)
    let ordered = sort_provider_names_by_ema(st)
    for name in ordered {
        let tps = match st.ema_tps.get(name) {
            Some(v) => v
            None => 0
        }
        let samples = match st.ema_samples.get(name) {
            Some(v) => v
            None => 0
        }
        if watchdog_should_deprioritize_provider(tps, samples, safe_min_samples, safe_min_tps, has_fast) {
            if not str_vec_has(out, name) {
                out.push(name)
            }
        }
    }
    if ordered.len() <= 1 {
        return []
    }
    if out.len() >= ordered.len() {
        let mut trimmed: [str] = []
        let mut k: i64 = 0
        while k < ordered.len() - 1 {
            trimmed.push(ordered[k])
            k += 1
        }
        return trimmed
    }
    return out
}

fn watchdog_get_slow_providers(
    wd: Mutex<WatchdogState>,
    now_ms: i64,
    min_samples: i64,
    min_tps: i64
) -> [str] {
    let mut out: [str] = []
    lock wd as mut st {
        expire_cooled_providers(mut st, now_ms)
        out = watchdog_compute_slow_providers(st, min_samples, min_tps)
    }
    return out
}

fn watchdog_get_preferred_provider_order(wd: Mutex<WatchdogState>) -> [str] {
    let mut out: [str] = []
    lock wd as st {
        out = sort_provider_names_by_ema(st)
    }
    return out
}
