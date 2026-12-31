import std/http as http

import ../src/budget
import ../src/billing
import ../src/coordinator
import ../src/adapters
import ../src/config
import ../src/provider

priv fn scale_turn_in_tokens(sel: i64) -> i64 {
    return 100 + sel * 40
}

priv fn scale_turn_out_tokens(sel: i64) -> i64 {
    return 20 + sel * 10
}

priv fn scale_charge(sel: i64) -> i64 {
    let rec = compute_turn_charge(
        BillingMode.ApiMetered,
        "openai",
        "gpt-4o-mini",
        scale_turn_in_tokens(sel),
        scale_turn_out_tokens(sel),
        0,
        0
    )
    return rec.cost_micro_usd
}

priv fn scale_worker_sustained(coord: Mutex<Coordinator>, wid: i64, report: chan<i64>) needs { clock, async } {
    let _ = coord_acquire_worker(coord)
    let mut settled: i64 = 0
    let mut turn: i64 = 0
    while turn < 3 {
        let sel = (wid + turn) % 4
        let hold = 2000 + sel * 2000
        let charge = scale_charge(sel)
        match coord_acquire_provider_turn_for_mode(coord, BillingMode.ApiMetered, hold, 20000) {
            Ok(tup) {
                let (lease, _, _) = tup
                match coord_settle_provider_turn_ex(coord, move lease, charge, false) {
                    Ok(triple) {
                        let (_, over, _) = triple
                        if over == 0 {
                            settled = settled + charge
                        }
                    }
                    Err(_) {}
                }
            }
            Err(_) {}
        }
        turn = turn + 1
    }
    coord_release_worker(coord)
    send(report, settled)
}

test "scale 100 sustained metered workers reconcile exact independent spend" with fake_clock(1000), async {
    let coord = coordinator_new(500000, 500, 100, 25, 8)?
    let report: chan<i64> = chan(200)
    let t0 = clock_us()
    scope {
        for i in range(100) {
            spawn scale_worker_sustained(coord, i, report)
        }
    }
    let mut total: i64 = 0
    let mut w: i64 = 0
    while w < 100 {
        total = total + recv(report)
        w = w + 1
    }
    let elapsed_ms = (clock_us() - t0) / 1000
    let snap = coord_snapshot(coord)
    assert total == snap.spent_units
    assert snap.reserved_units == 0
    assert snap.overrun_units == 0
    assert snap.spent_units <= snap.cap_units
    assert snap.spent_units > 0
    assert snap.turns_used == 300
    assert snap.active_workers == 0
    assert snap.provider_inflight == 0
    assert snap.build_inflight == 0
    assert snap.total_ambiguous_forfeits == 0
    assert snap.total_forfeited_units == 0
    assert elapsed_ms < 5000
}

priv fn scale_hold_for(wid: i64) -> i64 {
    let sel = wid % 3
    if sel == 0 {
        return 2500
    }
    if sel == 1 {
        return 5000
    }
    return 10000
}

priv fn scale_exhaust_charge(hold: i64) -> i64 {
    if hold == 2500 {
        return compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-4o-mini", 10000, 1500, 0, 0).cost_micro_usd
    }
    if hold == 5000 {
        return compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-4o-mini", 20000, 3000, 0, 0).cost_micro_usd
    }
    return compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-4o-mini", 40000, 6000, 0, 0).cost_micro_usd
}

priv fn scale_worker_exhaust(
    coord: Mutex<Coordinator>,
    wid: i64,
    report: chan<(str, i64)>
) needs { clock, async } {
    let hold = scale_hold_for(wid)
    let charge = scale_exhaust_charge(hold)
    let mut settled: i64 = 0
    let mut status = "completed"
    let mut turn: i64 = 0
    while turn < 3 {
        match coord_acquire_provider_turn_for_mode(coord, BillingMode.ApiMetered, hold, 25) {
            Ok(tup) {
                let (lease, _, _) = tup
                match coord_settle_provider_turn_ex(coord, move lease, charge, false) {
                    Ok(triple) {
                        let (_, over, _) = triple
                        if over > 0 {
                            status = "overrun"
                            break
                        }
                        settled = settled + charge
                    }
                    Err(_) {
                        status = "settle_error"
                        break
                    }
                }
            }
            Err(e) {
                if e == "budget_exhausted" {
                    status = "budget_exhausted"
                } else if e == "max_turns_reached" {
                    status = "max_turns_reached"
                } else {
                    status = "other_error"
                }
                break
            }
        }
        turn = turn + 1
    }
    send(report, (status, settled))
}

test "scale 100 concurrent workers hit hard budget exhaustion without hanging" with fake_clock(2000), async {
    let coord = coordinator_new(100000, 500, 100, 25, 8)?
    let report: chan<(str, i64)> = chan(200)
    let t0 = clock_us()
    scope {
        for i in range(100) {
            spawn scale_worker_exhaust(coord, i, report)
        }
    }
    let mut total: i64 = 0
    let mut exhausted: i64 = 0
    let mut completed: i64 = 0
    let mut bad: i64 = 0
    let mut w: i64 = 0
    while w < 100 {
        let (status, settled) = recv(report)
        total = total + settled
        if status == "budget_exhausted" {
            exhausted = exhausted + 1
        } else if status == "completed" {
            completed = completed + 1
        } else {
            bad = bad + 1
        }
        w = w + 1
    }
    let elapsed_ms = (clock_us() - t0) / 1000
    let snap = coord_snapshot(coord)
    assert exhausted + completed == 100
    assert bad == 0
    assert exhausted >= 1
    assert total == snap.spent_units
    assert snap.spent_units <= 100000
    assert snap.reserved_units == 0
    assert snap.overrun_units == 0
    assert snap.active_workers == 0
    assert snap.provider_inflight == 0
    assert elapsed_ms < 10000
}

priv fn scale_http_request() -> TurnRequest {
    return TurnRequest(
        system_prompt: "You are Mage.",
        messages: [CanonicalMessage(role: "user", content: "ping", tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: 512,
        timeout_ms: 20000,
        stream: false,
        provider_ignore: [],
        workdir: "."
    )
}

priv fn scale_http_route(base_url: str) -> ModelRoute {
    return ModelRoute(
        name: "scale",
        protocol: "openrouter",
        provider: "openrouter",
        model: "gpt-4o-mini",
        base_url: base_url,
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 20000
    )
}

priv fn scale_mock_openrouter_server(srv: i64, done: chan<i64>) needs { net, async } {
    let mut handled: i64 = 0
    while true {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        let _body = http_req_body(conn)
        handled = handled + 1
        let resp = "{\"provider\":\"MockProv\",\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"pong\"}}],\"usage\":{\"prompt_tokens\":120,\"completion_tokens\":30}}"
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(done, handled)
}

priv fn scale_worker_http(
    coord: Mutex<Coordinator>,
    route: ModelRoute,
    payload: str,
    report: chan<i64>
) needs { net, clock, async } {
    let mut out: i64 = -1
    match coord_acquire_provider_turn_for_mode(coord, BillingMode.ApiMetered, 2000, 30000) {
        Ok(tup) {
            let (lease, _, _) = tup
            let t0 = now_ms()
            match call_http_adapter(route, scale_http_request(), "test-key", payload, 20000, t0) {
                Ok(r) {
                    let charge = compute_turn_charge(
                        BillingMode.ApiMetered,
                        route.provider,
                        route.model,
                        r.usage.input_tokens,
                        r.usage.output_tokens,
                        r.usage.cache_read_tokens,
                        r.usage.cache_write_tokens
                    )
                    match coord_settle_provider_turn_ex(coord, move lease, charge.cost_micro_usd, false) {
                        Ok(triple) {
                            let (_, over, _) = triple
                            if over == 0 {
                                out = charge.cost_micro_usd
                            }
                        }
                        Err(_) {}
                    }
                }
                Err(_) {
                    let _ = coord_refund_provider_turn(coord, move lease)
                }
            }
        }
        Err(_) {}
    }
    send(report, out)
}

test "scale 100 concurrent http workers throttle through 20 provider permits" with net, fake_clock(3000), async {
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = f"http://127.0.0.1:{port}/v1/chat/completions"
    let route = scale_http_route(url)
    let payload = build_adapter_request_body(route, scale_http_request())?
    let coord = coordinator_new(500000, 500, 100, 20, 8)?
    let done: chan<i64> = chan(1)
    let report: chan<i64> = chan(200)
    let mut total: i64 = 0
    let mut ok_count: i64 = 0
    scope {
        spawn scale_mock_openrouter_server(srv, done)
        for i in range(100) {
            spawn scale_worker_http(coord, route, payload, report)
        }
        let mut w: i64 = 0
        while w < 100 {
            let v = recv(report)
            if v >= 0 {
                ok_count = ok_count + 1
                total = total + v
            }
            w = w + 1
        }
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let handled = recv(done)
    let expected_one = compute_turn_charge(BillingMode.ApiMetered, "openrouter", "gpt-4o-mini", 120, 30, 0, 0).cost_micro_usd
    let snap = coord_snapshot(coord)
    assert ok_count == 100
    assert handled == 100
    assert expected_one > 0
    assert total == expected_one * 100
    assert snap.spent_units == total
    assert snap.reserved_units == 0
    assert snap.overrun_units == 0
    assert snap.turns_used == 100
    assert snap.provider_inflight == 0
    assert snap.active_workers == 0
}
