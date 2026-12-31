import ../src/wal

priv fn entry_line(step: i64, event: str) -> str {
    let sb = StrBuf.new(128)
    sb.push("{\"step\":")
    sb.push_i64(step)
    sb.push(",\"event\":")
    sb.push(json_escape(event))
    sb.push(",\"cache_read_tokens\":0,\"cache_write_tokens\":0,\"input_tokens\":0,\"output_tokens\":0,\"cost_cents\":0,\"latency_ms\":0}")
    return sb.to_str()
}

priv fn tet_entry(step: i64, event: str) -> TrajectoryEntry {
    return TrajectoryEntry(
        step: step,
        event: event,
        cache_read_tokens: 0,
        cache_write_tokens: 0,
        input_tokens: 0,
        output_tokens: 0,
        cost_cents: 0,
        latency_ms: 0
    )
}

test "wal recovers truncated tail and appends on a clean newline boundary" with fs, rand {
    let dir = f"/tmp/wal_test_trunc_{rand_u64()}"
    let wal_path = f"{dir}/trajectory.jsonl"
    let _ = wal_append(wal_path, tet_entry(1, "tool_call:read"))?
    let _ = wal_append(wal_path, tet_entry(2, "tool_call:edit"))?

    let partial = "{\"step\":3,\"event\":\"tool_call:ver"
    let _ = fs_append_text(wal_path, partial)?

    let loaded = wal_read_all(wal_path)?
    assert loaded.len() == 2
    assert loaded[0].step == 1
    assert loaded[1].step == 2
    assert loaded[1].event == "tool_call:edit"

    let repaired = fs_read_text(wal_path)?
    assert not repaired.contains("tool_call:ver")
    assert repaired.ends_with("\n")
    let quarantined = fs_read_text(wal_path + ".quarantine")?
    assert quarantined.contains("\"step\":3")

    let _ = wal_append(wal_path, tet_entry(4, "tool_call:verify"))?
    let after = wal_read_all(wal_path)?
    assert after.len() == 3
    assert after[2].step == 4
    assert after[2].event == "tool_call:verify"

    let raw = fs_read_text(wal_path)?
    assert raw.contains("{\"step\":1,")
    assert raw.contains("{\"step\":4,")
    let mut good_lines: i64 = 0
    for line in raw.lines() {
        let t = line.trim()
        if t != "" {
            assert json_valid(t)
            good_lines += 1
        }
    }
    assert good_lines == 3
}

test "wal read keeps valid prefix when tail is truncated mid-line" with fs, rand {
    let dir = f"/tmp/wal_test_prefix_{rand_u64()}"
    let wal_path = f"{dir}/trajectory.jsonl"
    fs_mkdir_all(dir)?
    let body = entry_line(1, "run_started") + "\n" + entry_line(2, "tool_call:read") + "\n" + "{\"step\":3,\"event\":\"tool_ca"
    let _ = fs_write_text(wal_path, body)?

    let loaded = wal_read_all(wal_path)?
    assert loaded.len() == 2
    assert loaded[0].event == "run_started"
    assert loaded[1].event == "tool_call:read"

    let valid_bytes = wal_recover_valid_prefix(wal_path)?
    let repaired = fs_read_text(wal_path)?
    assert valid_bytes == repaired.len()
    assert repaired.ends_with("\n")
    let again = wal_read_all(wal_path)?
    assert again.len() == 2
}

test "wal appends newline before next entry when last valid line lacks one" with fs, rand {
    let dir = f"/tmp/wal_test_noeol_{rand_u64()}"
    let wal_path = f"{dir}/trajectory.jsonl"
    fs_mkdir_all(dir)?
    let _ = fs_write_text(wal_path, entry_line(1, "run_started"))?

    let loaded = wal_read_all(wal_path)?
    assert loaded.len() == 1

    let _ = wal_append(wal_path, tet_entry(2, "tool_call:edit"))?
    let after = wal_read_all(wal_path)?
    assert after.len() == 2
    assert after[0].event == "run_started"
    assert after[1].step == 2
}

test "wal still errors on interior corruption" with fs, rand {
    let dir = f"/tmp/wal_test_corrupt_{rand_u64()}"
    let wal_path = f"{dir}/trajectory.jsonl"
    fs_mkdir_all(dir)?
    let body = entry_line(1, "run_started") + "\n" + "{\"step\":2,\"event\":\"trunc" + "\n" + entry_line(3, "run_submitted") + "\n"
    let _ = fs_write_text(wal_path, body)?

    match wal_read_all(wal_path) {
        Ok(_) => assert false,
        Err(e) => assert e.contains("corrupt wal line")
    }

    let unchanged = fs_read_text(wal_path)?
    assert unchanged.len() == body.len()
    assert unchanged.contains("{\"step\":2,\"event\":\"trunc")

    match wal_recover_valid_prefix(wal_path) {
        Ok(_) => assert false,
        Err(e) => assert e.contains("corrupt wal line")
    }

    match wal_append(wal_path, tet_entry(4, "tool_call:verify")) {
        Ok(_) => assert false,
        Err(e) => assert e.contains("corrupt wal line")
    }
}

test "wal tool started and completed events replay for interrupted batches" with fs, rand {
    let dir = f"/tmp/wal_test_events_{rand_u64()}"
    let wal_path = f"{dir}/trajectory.jsonl"

    let _ = wal_append_tool_started(wal_path, "run-1", "call-a", "edit", "aaaa1111", 1)?
    let _ = wal_append_tool_started(wal_path, "run-1", "call-b", "verify", "bbbb2222", 2)?
    let _ = wal_append_tool_completed(wal_path, "run-1", "call-b", "verify", "bbbb2222", "ok", 2)?
    let _ = fs_append_text(wal_path, "{\"step\":3,\"event\":\"tool_compl")?

    let events = wal_read_events(wal_path)?
    assert events.len() == 3
    assert events[0].run_id == "run-1"
    assert events[0].tool_call_id == "call-a"
    assert events[0].phase == "started"
    assert events[0].rev_hash == "aaaa1111"
    assert events[0].status == "pending"
    assert events[1].tool == "verify"
    assert events[2].phase == "completed"
    assert events[2].status == "ok"
    assert events[2].rev_hash == "bbbb2222"

    let completed = wal_completed_tool_calls(events)
    assert completed.len() == 1
    assert completed[0] == "call-b"
    let pending = wal_pending_tool_calls(events)
    assert pending.len() == 1
    assert pending[0] == "call-a"

    let entries = wal_read_all(wal_path)?
    assert entries.len() == 3
    assert entries[0].event == "tool_started"
    assert entries[2].event == "tool_completed"

    let _ = wal_append_tool_completed(wal_path, "run-1", "call-a", "edit", "aaaa1111", "ok", 3)?
    let replay = wal_read_events(wal_path)?
    assert replay.len() == 4
    assert wal_long_pending_len(replay) == 0
}

priv fn wal_long_pending_len(events: [WalEvent]) -> i64 {
    return wal_pending_tool_calls(events).len()
}
