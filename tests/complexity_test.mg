import "../src/trace"
import "../src/provider"
import "../src/watchdog"

priv fn run_trace_batch_check() -> Result<void, str> needs { fs, rand, clock } {
    let path = f"/tmp/mage_complexity_trace_{rand_u64()}.jsonl"
    let h = trace_new_with_run_id(path, "r_batch", 1000)?
    let mut i: i64 = 0
    while i < 320 {
        trace_emit_watchdog_alert(h, "t1", "w1", "heartbeat", f"tick_{i}")
        i += 1
    }
    let flushes_before = trace_flush_count(h)
    let _ = trace_flush(h)
    let flushes_after = trace_flush_count(h)
    assert flushes_before == 20
    assert flushes_after == 20
    assert trace_pending_count(h) == 0
    assert trace_write_errors(h) == 0
    let body = fs_read_text(path)?
    let lines = body.trim().split("\n")
    assert lines.len() == 320
    let _ = fs_remove(path)
    return Ok()
}

test "complexity: trace writer batches fsyncs at <= 1 flush per 16 events" with fs, rand, fake_clock(1000) {
    run_trace_batch_check()?
}

test "complexity: openai_stream_acc stores O(n) fragments without quadratic concat" {
    let mut acc_small = openai_stream_acc_new()
    let mut acc_large = openai_stream_acc_new()
    let head = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c0\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"v\\\":\\\"\"}}]}}]}"
    let _ = openai_stream_acc_feed(mut acc_small, head)
    let _ = openai_stream_acc_feed(mut acc_large, head)
    let frag = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"abcd\"}}]}}]}"
    let mut i: i64 = 0
    while i < 100 {
        let _ = openai_stream_acc_feed(mut acc_small, frag)
        i += 1
    }
    let mut j: i64 = 0
    while j < 2000 {
        let _ = openai_stream_acc_feed(mut acc_large, frag)
        j += 1
    }
    let tail = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}"
    let _ = openai_stream_acc_feed(mut acc_small, tail)
    let _ = openai_stream_acc_feed(mut acc_large, tail)
    let _ = openai_stream_acc_feed(mut acc_small, "[DONE]")
    let _ = openai_stream_acc_feed(mut acc_large, "[DONE]")
    let small_parts = match acc_small.calls.get(0) { Some(c) => c.argument_parts.len(), None => 0 }
    let large_parts = match acc_large.calls.get(0) { Some(c) => c.argument_parts.len(), None => 0 }
    assert small_parts == 102
    assert large_parts == 2002
    let r_small = openai_stream_acc_finish(acc_small, 1, 2, 3)?
    let r_large = openai_stream_acc_finish(acc_large, 1, 2, 3)?
    assert r_small.tool_calls[0].input_json.len() == 8 + 400
    assert r_large.tool_calls[0].input_json.len() == 8 + 8000
}

test "complexity: watchdog route circuit breaker scales across 200 distinct routes" {
    let mut empty_ign: [str] = []
    let wd = watchdog_new(1000, 10, empty_ign, 90000, 180000)
    let mut i: i64 = 0
    while i < 200 {
        let _ = watchdog_record_route_ok(wd, "openai_chat", f"route_{i}", "model_x", 200, 300, 50, 2000 + i)
        i += 1
    }
    assert not watchdog_is_route_excluded(wd, "openai_chat", "route_199", "model_x", 3000)
    let _ = watchdog_record_route_err(wd, "openai_chat", "route_199", "model_x", "malformed", 3001)
    let _ = watchdog_record_route_err(wd, "openai_chat", "route_199", "model_x", "malformed", 3002)
    let _ = watchdog_record_route_err(wd, "openai_chat", "route_199", "model_x", "malformed", 3003)
    assert watchdog_is_route_excluded(wd, "openai_chat", "route_199", "model_x", 3004)
    assert not watchdog_is_route_excluded(wd, "openai_chat", "route_0", "model_x", 3004)
}
