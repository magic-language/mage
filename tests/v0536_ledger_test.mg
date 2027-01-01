import ../src/main

priv fn denied(coord: Mutex<Coordinator>, amount: i64) -> bool needs { async, clock } {
    match coord_acquire_provider_turn_ex(coord, amount, 100) {
        Ok(t) {
            let (lease, _, _) = t
            let _ = coord_refund_provider_turn(coord, move lease)
            return false
        }
        Err(e) => return e.contains("budget") or e.contains("max_turns")
    }
}

test "settlement order changes neither the final bill nor the spendable cap" with async, fake_clock(536010) {
    for first in [true, false] {
        let coord = coordinator_new(1000, 8, 2, 2, 1)?
        let (a, _) = coord_acquire_provider_turn(coord, 500)?
        match coord_acquire_provider_turn(coord, 500) {
            Err(_) {
                let _ = coord_refund_provider_turn(coord, move a)
                assert false
            }
            Ok(pair) {
                let (b, _) = pair
                let start = coord_snapshot(coord)
                assert start.reserved_units == 1000 and start.provider_inflight == 2
                let one = if first { 800 } else { 100 }
                let two = if first { 100 } else { 800 }
                let result_a = coord_settle_provider_turn(coord, move a, one, false)
                let middle = coord_snapshot(coord)
                assert middle.reserved_units == 500 and middle.total_spent_units == one
                assert middle.provider_inflight == 1
                let result_b = coord_settle_provider_turn(coord, move b, two, false)
                assert result_a.is_ok() and result_b.is_ok()
            }
        }
        let done = coord_snapshot(coord)
        assert done.total_spent_units == 900
        assert done.overrun_units == 0 and done.remaining_units == 100
        assert done.reserved_units == 0 and done.provider_inflight == 0
        assert denied(coord, 101)
        let (last, _) = coord_acquire_provider_turn(coord, 100)?
        let _ = coord_settle_provider_turn(coord, move last, 100, false)?
        assert denied(coord, 1)
    }
}

test "an outstanding reservation cannot mask a true overrun or leave phantom funds" with async, fake_clock(536011) {
    let coord = coordinator_new(1000, 8, 2, 2, 1)?
    let (a, _) = coord_acquire_provider_turn(coord, 600)?
    match coord_acquire_provider_turn(coord, 400) {
        Err(_) {
            let _ = coord_refund_provider_turn(coord, move a)
            assert false
        }
        Ok(pair) {
            let (b, _) = pair
            let result_a = coord_settle_provider_turn(coord, move a, 1100, false)
            let result_b = coord_settle_provider_turn(coord, move b, 150, false)
            assert result_a.is_ok() and result_b.is_ok()
        }
    }
    let snap = coord_snapshot(coord)
    assert snap.spent_units == 1000 and snap.overrun_units == 250
    assert snap.total_spent_units == 1250 and snap.remaining_units == 0
    assert snap.provider_inflight == 0 and snap.reserved_units == 0
    assert denied(coord, 1)
}

test "a pre generation refund releases a sibling reservation without erasing actual charges" with async, fake_clock(536012) {
    let coord = coordinator_new(1000, 3, 2, 2, 1)?
    let (a, _) = coord_acquire_provider_turn(coord, 600)?
    match coord_acquire_provider_turn(coord, 400) {
        Err(_) {
            let _ = coord_refund_provider_turn(coord, move a)
            assert false
        }
        Ok(pair) {
            let (b, _) = pair
            let result_a = coord_settle_provider_turn(coord, move a, 800, false)
            let result_b = coord_refund_provider_turn(coord, move b)
            assert result_a.is_ok() and result_b.is_ok()
        }
    }
    let snap = coord_snapshot(coord)
    assert snap.total_spent_units == 800 and snap.remaining_units == 200
    assert snap.overrun_units == 0 and snap.total_refunds == 1
    assert snap.turns_used == 1 and snap.provider_inflight == 0 and snap.reserved_units == 0
    let (c, _) = coord_acquire_provider_turn(coord, 200)?
    let _ = coord_settle_provider_turn(coord, move c, 200, false)?
    assert denied(coord, 1)
}

test "ambiguous send plus charged retry plus pre send cancellation conserves all units" with async, fake_clock(536013) {
    let coord = coordinator_new(1000, 2, 1, 1, 1)?
    let (a, _) = coord_acquire_provider_turn(coord, 250)?
    let _ = coord_forfeit_provider_retry_ex(coord, move a)?
    let (b, _) = coord_acquire_provider_turn(coord, 300)?
    let _ = coord_refund_provider_turn(coord, move b)?
    let (c, _) = coord_acquire_provider_turn(coord, 300)?
    let _ = coord_settle_provider_turn(coord, move c, 120, false)?
    let (d, _) = coord_acquire_provider_turn(coord, 200)?
    let _ = coord_settle_provider_turn(coord, move d, 0, true)?
    let s = coord_snapshot(coord)
    assert s.total_spent_units == 570 and s.remaining_units == 430
    assert s.total_ambiguous_forfeits == 2 and s.total_forfeited_units == 450
    assert s.total_refunds == 1 and s.turns_used == 2
    assert s.reserved_units == 0 and s.provider_inflight == 0 and denied(coord, 1)
}

test "poisoned promotion stops new admission and preserves the first recovery reason" with async, fake_clock(536014) {
    let coord = coordinator_new(1000, 3, 2, 2, 1)?
    let _ = coord_acquire_refinery_bounded(coord, 100)?
    coord_mark_refinery_poisoned(coord, "uncertain checkout")
    coord_mark_refinery_poisoned(coord, "later failure")
    coord_release_refinery(coord, false)
    let snap = coord_snapshot(coord)
    assert snap.refinery_poisoned and snap.poison_reason == "uncertain checkout"
    assert snap.total_merges_failed == 1 and snap.total_merges_ok == 0
    assert coord_acquire_refinery_bounded(coord, 100).is_err()
}

test "missing usage never implies free metered or unknown work" {
    for mode in [BillingMode.ApiMetered, BillingMode.Unknown] {
        let charge = compute_turn_charge(mode, "openai", "gpt-4.1", 0, 0, 0, 0)
        assert not charge.pricing_known and charge.cost_micro_usd > 0
        assert apply_reported_usage_cost(charge, -1).cost_micro_usd == charge.cost_micro_usd
        let zero = apply_reported_usage_cost(charge, 0)
        assert zero.pricing_known and zero.cost_micro_usd == 0
    }
}

test "cache reads count once under inclusive OpenAI and exclusive Anthropic token semantics" {
    let a = compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-4.1", 1000, 10, 600, 0)
    assert a.pricing_known and a.cost_micro_usd == 1180
    let b = compute_turn_charge(BillingMode.ApiMetered, "anthropic", "claude-sonnet-4", 400, 10, 600, 20)
    assert b.pricing_known and b.cost_micro_usd == 1605
}

test "cash values round up once without losing a reported zero" {
    for value in ["1e-100", "0.0000001", "0.000001", "1.0E-6"] {
        assert parse_reported_cost_micro_usd(f"{{\"cost\":{value}}}") == 1
    }
    assert parse_reported_cost_micro_usd(r#"{"cost":"0.5000000000000000001"}"#) == 500001
    assert parse_reported_cost_micro_usd(r#"{"cost":0.0}"#) == 0
    for invalid in ["-1", "true", "null", "\"NaN\"", "\"Infinity\"", "\"1e+\""] {
        assert parse_reported_cost_micro_usd(f"{{\"cost\":{invalid}}}") == -1
    }
}

test "a metered route may not silently turn a nonfinite or overflowing budget into money" {
    for raw in ["NaN", "inf", "1e999", "9223372036855", "-1"] {
        assert parse_cli_intent(["change", "--budget", raw]).is_err()
    }
    assert parse_cli_intent(["change", "--budget", "0.000001"])?.budget_micro_usd == 1
}

priv fn usage_turn(h: TraceHandle, i: i64, settled: i64, forfeited: i64) needs { fs, clock } {
    let ok = forfeited == 0
    trace_emit_llm_turn(h, "task", "worker", i, 1, "gpt-4.1", "mock", if ok { 200 } else { 0 }, "stop", 0, 32, 30, 10, 0, 2, 0, 100, 110, 2, 8, 10, 250, settled, 500, settled, forfeited, 0, 0, false, if ok { "ok" } else { "error" }, "")
}

priv fn clear_trace(root: str) needs { exec } {
    let _ = exec_run("rm", ["-rf", "--", root], "/tmp", 5000)
}

test "trace append failure retains the exact ordered batch and a retry cannot double count it" with fs, exec, rand, fake_clock(536015) {
    let root = f"/tmp/v536_trace_{rand_u64()}"
    fs_mkdir_all(root)?
    defer clear_trace(root)
    let path = f"{root}/trace"
    let h = trace_new_with_run_id(path, "one", now_ms())?
    let _ = fs_remove(path)
    fs_mkdir_all(path)?
    usage_turn(h, 1, 100, 0)
    usage_turn(h, 2, 500, 500)
    assert trace_flush(h) < 0
    assert trace_pending_count(h) == 2 and trace_write_errors(h) > 0
    let (rc, _, _) = exec_run_ex("rmdir", [path], root, {}, "", 3000)?
    assert rc == 0
    assert trace_flush(h) == 2
    assert trace_flush(h) == 0
    let sum = trace_emit_summary_outcome(h, 1, "failed")
    assert sum.total_cost_micro_usd == 600 and sum.total_forfeited_micro_usd == 500
    let lines = fs_read_text(path)?.trim().lines()
    assert lines.len() == 3
    assert json_get_i64(lines[0], "turn")? == 1 and json_get_i64(lines[1], "turn")? == 2
    assert json_get_str(lines[2], "event")? == "run_summary"
    assert trace_pending_count(h) == 0
}

test "a trace analyzer cannot replace actual settlement with an earlier cost estimate" {
    let data = r#"{"event":"llm_turn","run_id":"r","cost_micro_usd":50000,"settled_micro_usd":125000,"outcome":"ok"}"#
    assert analyze_trace_jsonl(data).contains("cost=$0.1250")
}
