import "../src/adapters"
import "../src/config"
import "../src/coordinator"
import "../src/loop_guard"

priv fn make_test_route(proto: str, prov: str, model: str, url: str) -> ModelRoute {
    return ModelRoute(
        name: "r",
        protocol: proto,
        provider: prov,
        model: model,
        base_url: url,
        api_key_env: "TEST_KEY",
        billing_mode: "metered",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 30000
    )
}

test "v038 adapters omit tools and tool_choice when req.tools is empty across all protocols" {
    let empty_tools: [CanonicalToolSpec] = []
    let empty_req = TurnRequest(
        system_prompt: "Return JSON verdict only.",
        messages: [CanonicalMessage(role: "user", content: "diff", tool_call_id: "", tool_calls: [], continuation: [])],
        tools: empty_tools,
        max_tokens: 2048,
        timeout_ms: 30000,
        stream: false,
        provider_ignore: [],
        workdir: "."
    )
    let r_or = make_test_route("openrouter", "openrouter", "deepseek/deepseek-v4.1-flash-1214", "https://openrouter.ai/api/v1/chat/completions")
    let b_or = build_adapter_request_body(r_or, empty_req)?
    assert not b_or.contains("\"tools\"")
    assert not b_or.contains("\"tool_choice\"")

    let r_oa = make_test_route("openai_chat", "openai", "gpt-5", "https://api.openai.com/v1/chat/completions")
    let b_oa = build_adapter_request_body(r_oa, empty_req)?
    assert not b_oa.contains("\"tools\"")
    assert not b_oa.contains("\"tool_choice\"")

    let r_resp = make_test_route("openai_responses", "openai", "gpt-5", "https://api.openai.com/v1/responses")
    let b_resp = build_adapter_request_body(r_resp, empty_req)?
    assert not b_resp.contains("\"tools\"")

    let r_an = make_test_route("anthropic_messages", "anthropic", "claude-sonnet-4-5", "https://api.anthropic.com/v1/messages")
    let b_an = build_adapter_request_body(r_an, empty_req)?
    assert not b_an.contains("\"tools\"")

    let r_gm = make_test_route("gemini", "google", "gemini-2.5-pro", "https://generativelanguage.googleapis.com/v1beta")
    let b_gm = build_adapter_request_body(r_gm, empty_req)?
    assert not b_gm.contains("\"tools\"")

    let full_req = TurnRequest(
        system_prompt: "Code.",
        messages: [CanonicalMessage(role: "user", content: "hi", tool_call_id: "", tool_calls: [], continuation: [])],
        tools: canonical_tool_specs(),
        max_tokens: 2048,
        timeout_ms: 30000,
        stream: false,
        provider_ignore: [],
        workdir: "."
    )
    let b_full = build_adapter_request_body(r_or, full_req)?
    assert b_full.contains("\"tools\"")
    assert b_full.contains("\"tool_choice\":\"auto\"")
}

priv fn build_waiter_worker(coord: Mutex<Coordinator>, id: i64, started: chan<i64>, order: chan<i64>) needs { clock, async } {
    send(started, id)
    let _ = coord_acquire_build(coord)
    send(order, id)
    coord_release_build(coord)
}

test "v038 coordinator FIFO channel queues wake build waiters and isolate os_io lane" with fake_clock(1000), async {
    let coord = coordinator_new_with_os_io(100000, 100, 4, 4, 1, 2)?
    let _ = coord_acquire_build(coord)
    let _ = coord_acquire_os_io(coord)
    let _ = coord_acquire_os_io(coord)
    assert coord_os_io_inflight(coord) == 2
    coord_release_os_io(coord)
    coord_release_os_io(coord)
    assert coord_os_io_inflight(coord) == 0

    let started: chan<i64> = chan(4)
    let order: chan<i64> = chan(4)
    scope {
        spawn build_waiter_worker(coord, 1, started, order)
        let _ = recv(started)
        while coord_build_waiters_count(coord) < 1 {
            sleep_ms(1)
        }
        spawn build_waiter_worker(coord, 2, started, order)
        let _ = recv(started)
        while coord_build_waiters_count(coord) < 2 {
            sleep_ms(1)
        }
        coord_release_build(coord)
    }
    let first = recv(order)
    let second = recv(order)
    assert first == 1
    assert second == 2
}

test "v038 progress_guard never blocks polyglot verification or verify scripts" {
    assert is_verification_run_cmd("node", ["--test", "test/a.test.mjs"])
    assert is_verification_run_cmd("/tmp/verify_stage2a.sh", [])
    assert is_verification_run_cmd("bash", ["/tmp/verify_mage.sh"])
    assert is_verification_run_cmd("cargo", ["test"])
    assert is_verification_run_cmd("pytest", [])
    assert is_verification_run_cmd("go", ["test", "./..."])
    assert not is_verification_run_cmd("cat", ["src/main.mg"])
}

priv fn provider_deadline_waiter(coord: Mutex<Coordinator>, mode: BillingMode, done: chan<(str, i64)>) needs { clock, async } {
    let t0 = now_ms()
    match coord_acquire_provider_turn_for_mode(coord, mode, 100, 10) {
        Ok(tup) {
            let (lease, _, _) = tup
            let _ = coord_refund_provider_turn(coord, move lease)
            send(done, ("acquired", now_ms() - t0))
        }
        Err(e) => send(done, (e, now_ms() - t0))
    }
}

test "provider permit waits honor a 10 ms deadline in both billing modes" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 10, 4, 1, 1)?
    for mode in [BillingMode.ApiMetered, BillingMode.Subscription] {
        let (holder, _, _) = coord_acquire_provider_turn_ex(coord, 100, 100)?
        let done: chan<(str, i64)> = chan(1)
        let mut result: Option<(str, i64)> = None
        let mut queued: i64 = -1
        scope {
            spawn provider_deadline_waiter(coord, mode, done)
            result = recv_timeout(done, 200)
            queued = coord_provider_waiters_count(coord)
            let _ = coord_refund_provider_turn(coord, move holder)
        }
        match result {
            Some(reply) {
                let (status, elapsed) = reply
                assert status == "provider_permit_timeout"
                assert elapsed >= 10 and elapsed < 40
            }
            None { assert false }
        }
        assert queued == 0
    }
    let (next, _, _) = coord_acquire_provider_turn_ex(coord, 100, 100)?
    let _ = coord_refund_provider_turn(coord, move next)
}

priv fn timed_out_budget_waiter(coord: Mutex<Coordinator>, done: chan<str>) needs { clock, async } {
    match coord_acquire_provider_turn_ex(coord, 600, 10) {
        Ok(tup) {
            let (lease, _, _) = tup
            let _ = coord_refund_provider_turn(coord, move lease)
            send(done, "ok")
        }
        Err(e) => send(done, e)
    }
}

priv fn live_budget_waiter(coord: Mutex<Coordinator>, done: chan<str>) needs { clock, async } {
    match coord_acquire_provider_turn_ex(coord, 600, 500) {
        Ok(tup) {
            let (lease, _, _) = tup
            let _ = coord_refund_provider_turn(coord, move lease)
            send(done, "ok")
        }
        Err(e) => send(done, e)
    }
}

test "v042 timed-out provider waiter cancels cleanly and never strands next live waiter" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 10, 4, 4, 1)?
    let (lease1, _, _) = coord_acquire_provider_turn_ex(coord, 600, 100)?
    let ch1: chan<str> = chan(1)
    let ch2: chan<str> = chan(1)
    scope {
        spawn timed_out_budget_waiter(coord, ch1)
        sleep_ms(30)
        let r1 = recv(ch1)
        assert r1 == "budget_exhausted"
        spawn live_budget_waiter(coord, ch2)
        sleep_ms(20)
        let _ = coord_refund_provider_turn(coord, move lease1)
    }
    let r2 = recv(ch2)
    assert r2 == "ok"
}

priv fn mixed_waiter_b(coord: Mutex<Coordinator>, ready: chan<i64>, done: chan<str>) needs { clock, async } {
    send(ready, 1)
    match coord_acquire_provider_turn_ex(coord, 600, 500) {
        Ok(tup) {
            let (lease, _, _) = tup
            let _ = coord_refund_provider_turn(coord, move lease)
            send(done, "ok")
        }
        Err(e) => send(done, e)
    }
}

priv fn mixed_waiter_c(coord: Mutex<Coordinator>, ready: chan<i64>, done: chan<(str, i64)>) needs { clock, async } {
    send(ready, 2)
    let t0 = now_ms()
    match coord_acquire_provider_turn_ex(coord, 100, 500) {
        Ok(tup) {
            let (lease, _, _) = tup
            let dt = now_ms() - t0
            let _ = coord_refund_provider_turn(coord, move lease)
            send(done, ("ok", dt))
        }
        Err(e) => send(done, (e, now_ms() - t0))
    }
}

test "v043 terminal budget rejection relays wakeup to queued smaller-hold permit waiter" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 10, 4, 1, 1)?
    let (lease_a, _, _) = coord_acquire_provider_turn_ex(coord, 600, 100)?
    let ready: chan<i64> = chan(4)
    let done_b: chan<str> = chan(1)
    let done_c: chan<(str, i64)> = chan(1)
    scope {
        spawn mixed_waiter_b(coord, ready, done_b)
        let _ = recv(ready)
        sleep_ms(10)
        spawn mixed_waiter_c(coord, ready, done_c)
        let _ = recv(ready)
        sleep_ms(10)
        let _ = coord_settle_provider_turn(coord, move lease_a, 500, false)?
    }
    let rb = recv(done_b)
    let (rc, c_dt) = recv(done_c)
    assert rb == "budget_exhausted"
    assert rc == "ok"
    assert c_dt < 100
}

priv fn zero_hold_waiter(
    coord: Mutex<Coordinator>,
    id: i64,
    ready: chan<i64>,
    done: chan<(i64, str, i64)>
) needs { clock, async } {
    send(ready, id)
    let t0 = now_ms()
    match coord_acquire_provider_turn_for_mode(coord, BillingMode.Subscription, 600, 5000) {
        Ok(tup) {
            let (lease, _, _) = tup
            let dt = now_ms() - t0
            let _ = coord_settle_provider_turn(coord, move lease, 0, false)
            send(done, (id, "ok", dt))
        }
        Err(e) => send(done, (id, e, now_ms() - t0))
    }
}

test "v044 zero-hold terminal rejection relays wakeup to queued subscription waiter" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 2, 4, 1, 1)?
    let (lease_a, _, _) = coord_acquire_provider_turn_for_mode(coord, BillingMode.Subscription, 600, 5000)?
    let ready: chan<i64> = chan(8)
    let done: chan<(i64, str, i64)> = chan(8)
    scope {
        spawn zero_hold_waiter(coord, 1, ready, done)
        let _ = recv(ready)
        spawn zero_hold_waiter(coord, 2, ready, done)
        let _ = recv(ready)
        spawn zero_hold_waiter(coord, 3, ready, done)
        let _ = recv(ready)
        while coord_provider_waiters_count(coord) < 3 {
            sleep_ms(1)
        }
        let _ = coord_settle_provider_turn(coord, move lease_a, 0, false)?
    }
    let mut ok_count: i64 = 0
    let mut max_turns_count: i64 = 0
    let mut i = 0
    while i < 3 {
        let (_, res, dt) = recv(done)
        if res == "ok" {
            ok_count = ok_count + 1
        } else if res == "max_turns_reached" {
            max_turns_count = max_turns_count + 1
        }
        assert dt < 100
        i += 1
    }
    assert ok_count == 1
    assert max_turns_count == 2
    assert coord_provider_waiters_count(coord) == 0
}

priv fn max_turns_probe(coord: Mutex<Coordinator>, out: chan<str>, ready: chan<i64>) needs { clock, async } {
    send(ready, 1)
    match coord_acquire_provider_turn_ex(coord, 100, 50) {
        Ok(tup) {
            let (lease, _, _) = tup
            let _ = coord_refund_provider_turn(coord, move lease)
            send(out, "ok")
        }
        Err(e) => send(out, e)
    }
}

test "v055 errored provider waiter leaves no phantom entry that steals a later wake" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 1, 4, 4, 1)?
    let (lease1, _, _) = coord_acquire_provider_turn_ex(coord, 100, 50)?
    let ready: chan<i64> = chan(2)
    let out: chan<str> = chan(2)
    scope {
        spawn max_turns_probe(coord, out, ready)
        let _ = recv(ready)
        assert recv(out) == "max_turns_reached"
        assert coord_provider_waiters_count(coord) == 0
        let _ = coord_refund_provider_turn(coord, move lease1)
    }
    assert coord_provider_waiters_count(coord) == 0
    let live: chan<str> = chan(2)
    scope {
        spawn live_budget_waiter(coord, live)
    }
    assert recv(live) == "ok"
    assert coord_provider_waiters_count(coord) == 0
}

priv fn big_hold_budget_waiter(coord: Mutex<Coordinator>, ready: chan<i64>, out: chan<str>) needs { clock, async } {
    send(ready, 1)
    match coord_acquire_provider_turn_ex(coord, 700, 400) {
        Ok(tup) {
            let (lease, _, _) = tup
            let _ = coord_refund_provider_turn(coord, move lease)
            send(out, "ok")
        }
        Err(e) => send(out, e)
    }
}

priv fn small_hold_permit_waiter(coord: Mutex<Coordinator>, ready: chan<i64>, out: chan<(str, i64)>) needs { clock, async } {
    send(ready, 2)
    let t0 = now_ms()
    match coord_acquire_provider_turn_for_mode(coord, BillingMode.Subscription, 50, 5000) {
        Ok(tup) {
            let (lease, _, _) = tup
            let dt = now_ms() - t0
            let _ = coord_settle_provider_turn(coord, move lease, 0, false)
            send(out, ("ok", dt))
        }
        Err(e) => send(out, (e, now_ms() - t0))
    }
}

test "v055 released permit wakes permit waiters while budget queue stays stalled" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 10, 4, 1, 1)?
    let (lease_a, _, _) = coord_acquire_provider_turn_ex(coord, 600, 100)?
    let ready: chan<i64> = chan(4)
    let out_b: chan<str> = chan(1)
    let out_p: chan<(str, i64)> = chan(1)
    scope {
        spawn big_hold_budget_waiter(coord, ready, out_b)
        let _ = recv(ready)
        while coord_provider_waiters_count(coord) < 1 {
            sleep_ms(1)
        }
        spawn small_hold_permit_waiter(coord, ready, out_p)
        let _ = recv(ready)
        while coord_provider_waiters_count(coord) < 2 {
            sleep_ms(1)
        }
        let _ = coord_refund_provider_turn(coord, move lease_a)
    }
    let (pres, pdt) = recv(out_p)
    assert pres == "ok"
    assert pdt < 200
    assert recv(out_b) == "ok"
}

priv fn mixed_budget_provider_worker(coord: Mutex<Coordinator>, hold: i64, done: chan<bool>) needs { clock, async } {
    match coord_acquire_provider_turn_ex(coord, hold, 5000) {
        Ok(tup) {
            let (lease, _, _) = tup
            let settled = coord_settle_provider_turn(coord, move lease, hold, false)
            send(done, settled.is_ok())
        }
        Err(_) => send(done, false)
    }
}

test "v059 mixed budget waiter relays the single provider wake to all smaller holds" with fake_clock(1000), async {
    let small_count = 20
    let coord = coordinator_new(130, 100, 100, 2, 1)?
    let (held, _, _) = coord_acquire_provider_turn_ex(coord, 60, 100)?
    let (released, _, _) = match coord_acquire_provider_turn_ex(coord, 10, 100) {
        Ok(tup) => tup
        Err(_) {
            let _ = coord_refund_provider_turn(coord, move held)
            assert false
            return
        }
    }
    let large_done: chan<bool> = chan(1)
    let small_done: chan<bool> = chan(small_count)
    let poll: chan<bool> = chan(1)
    scope {
        spawn mixed_budget_provider_worker(coord, 60, large_done)
        let large_queue_deadline = clock_us() + 200000
        while coord_provider_waiters_count(coord) < 1 and clock_us() < large_queue_deadline {
            let _ = recv_timeout(poll, 1)
        }
        assert coord_provider_waiters_count(coord) == 1
        for i in range(small_count) {
            spawn mixed_budget_provider_worker(coord, 1, small_done)
        }
        let small_queue_deadline = clock_us() + 200000
        while coord_provider_waiters_count(coord) < small_count + 1 and clock_us() < small_queue_deadline {
            let _ = recv_timeout(poll, 1)
        }
        assert coord_provider_waiters_count(coord) == small_count + 1
        assert coord_budget_waiters_count(coord) == 0
        let available = coord_settle_provider_turn(coord, move released, 40, false)
        match available {
            Ok(units) { assert units == 30 }
            Err(_) { assert false }
        }
        for i in range(small_count) {
            assert recv(small_done)
        }
        let snap = coord_snapshot(coord)
        assert snap.provider_inflight == 1
        assert snap.spent_units == 60
        assert snap.reserved_units == 60
        let repark_deadline = clock_us() + 200000
        while coord_budget_waiters_count(coord) == 0 and clock_us() < repark_deadline {
            let _ = recv_timeout(poll, 1)
        }
        assert coord_budget_waiters_count(coord) == 1
        assert coord_provider_waiters_count(coord) == 1
        let _ = coord_refund_provider_turn(coord, move held)?
    }
    assert recv(large_done)
    assert coord_provider_waiters_count(coord) == 0
}

test "v055 failed lease settle restores the reserved budget instead of leaking it" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 10, 4, 4, 1)?
    let (lease_a, _, _) = coord_acquire_provider_turn_ex(coord, 400, 100)?
    let snap_full = coord_snapshot(coord)
    assert snap_full.reserved_units == 400
    match coord_settle_provider_turn_ex(coord, move lease_a, 0, false) {
        Ok(_) {}
        Err(e) {
            assert false
        }
    }
    let snap_mid = coord_snapshot(coord)
    assert snap_mid.reserved_units == 0
    assert snap_mid.provider_inflight == 0
    let (lease_c, _, _) = coord_acquire_provider_turn_ex(coord, 400, 100)?
    match coord_settle_provider_turn_ex(coord, move lease_c, 400, false) {
        Ok(_) {}
        Err(e) {
            assert false
        }
    }
    let snap = coord_snapshot(coord)
    assert snap.reserved_units == 0
    assert snap.provider_inflight == 0
    assert snap.spent_units == 400
    assert snap.remaining_units == 600
}

test "v055 forfeit accounting is not double counted when the lease cannot be forfeited" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 10, 4, 4, 1)?
    let (lease_a, _, _) = coord_acquire_provider_turn_ex(coord, 500, 100)?
    let snap_before = coord_snapshot(coord)
    assert snap_before.reserved_units == 500
    match coord_forfeit_provider_retry_ex(coord, move lease_a) {
        Ok(_) {}
        Err(e) {
            assert false
        }
    }
    let snap = coord_snapshot(coord)
    assert snap.reserved_units == 0
    assert snap.provider_inflight == 0
    assert snap.total_forfeited_units == 500
    assert snap.total_ambiguous_forfeits == 1
}

priv fn refinery_waiter(coord: Mutex<Coordinator>, out: chan<str>) needs { clock, async } {
    match coord_acquire_refinery_ex(coord, 60) {
        Ok(_) {
            coord_release_refinery(coord, true)
            send(out, "acquired")
        }
        Err(e) => send(out, e)
    }
}

test "v055 refinery acquire is bounded and double release is a no-op" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 10, 4, 4, 1)?
    let _ = coord_acquire_refinery(coord)
    let out: chan<str> = chan(1)
    scope {
        spawn refinery_waiter(coord, out)
    }
    assert recv(out) == "refinery_permit_timeout"
    coord_release_refinery(coord, false)
    coord_release_refinery(coord, false)
    let snap = coord_snapshot(coord)
    assert snap.total_merges_failed == 1
    assert snap.total_merges_ok == 0
    let mut acquired = false
    match coord_acquire_refinery_ex(coord, 50) {
        Ok(_) { acquired = true }
        Err(_) { assert false }
    }
    assert acquired
    coord_release_refinery(coord, true)
    let snap2 = coord_snapshot(coord)
    assert snap2.total_merges_ok == 1
    assert snap2.total_merges_failed == 1
}

priv fn delegate_child_permits(coord: Mutex<Coordinator>, out: chan<str>) needs { clock, async } {
    let mut i: i64 = 0
    while i < 4 {
        let got = match coord_acquire_worker_delegated(coord, 500) {
            Ok(v) => v
            Err(e) {
                send(out, e)
                return
            }
        }
        coord_release_worker_delegated(coord, got == 1)
        i += 1
    }
    send(out, "ok")
}

test "v055 delegated sub-agents do not deadlock on permits held by the parent" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 10, 1, 1, 1)?
    let _ = coord_acquire_worker(coord)
    assert coord_worker_permits_in_use(coord) == 1
    assert coord_free_worker_permits(coord) == 0
    let out: chan<str> = chan(1)
    scope {
        spawn delegate_child_permits(coord, out)
    }
    assert recv(out) == "ok"
    coord_release_worker(coord)
    assert coord_worker_permits_in_use(coord) == 0
    assert coord_worker_nested_count(coord) == 0
}
