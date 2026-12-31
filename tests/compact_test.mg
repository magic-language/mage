import ../src/compact

priv fn ct_msg(role: str, content: str) -> str {
    return f"{{\"role\":{json_escape(role)},\"content\":{json_escape(content)}}}"
}

priv fn ct_pad(tag: str, reps: i64) -> str {
    let mut out = tag
    let mut i = 0
    while i < reps {
        out = out + " " + tag + " lorem ipsum dolor sit amet"
        i += 1
    }
    return out
}

priv fn ct_cfg(limit: i64, pct: i64, keep: i64, max_chars: i64) -> CompactConfig {
    requires limit > 0 and pct >= 10 and pct <= 95 and keep >= 1 and max_chars >= 256
    return CompactConfig(
        context_limit_tokens: limit,
        trigger_pct: pct,
        keep_recent_messages: keep,
        max_summary_chars: max_chars
    )
}

test "compact scaffold compiles" {
    let cfg = default_compact_config(10000)
    assert estimate_tokens("abcd") == 1
    assert not needs_compaction([], cfg)
    let res = compact_messages([], cfg)
    assert not res.compacted
}

test "compact token estimation" {
    assert estimate_tokens_from_chars(0) == 0
    assert estimate_tokens_from_chars(1) == 1
    assert estimate_tokens_from_chars(4) == 1
    assert estimate_tokens_from_chars(5) == 2
    assert estimate_tokens_from_chars(400) == 100
    assert estimate_tokens("") == 0
    assert estimate_tokens("abcd") == 1
    assert estimate_tokens("abcde") == 2
    let msgs = [ct_msg("user", "abcd"), ct_msg("assistant", "efgh")]
    assert estimate_messages_tokens(msgs) == estimate_tokens(msgs[0]) + 4 + estimate_tokens(msgs[1]) + 4
    assert estimate_tokens("large filler") > 0
}

test "compact threshold calculation" {
    let c1 = default_compact_config(10000)
    assert c1.context_limit_tokens == 10000
    assert c1.trigger_pct == 75
    assert c1.keep_recent_messages == 6
    assert c1.max_summary_chars == 4096
    assert compaction_threshold_tokens(c1) == 7500
    let c2 = default_compact_config(0)
    assert c2.context_limit_tokens == 128000
    let c3 = ct_cfg(1000, 60, 2, 512)
    assert compaction_threshold_tokens(c3) == 600
    assert compaction_threshold_tokens(c3) <= c3.context_limit_tokens
    assert compaction_threshold_tokens(ct_cfg(100, 10, 1, 256)) == 10
    assert compaction_threshold_tokens(ct_cfg(100, 95, 1, 256)) == 95
}

test "compact no-op below threshold and too few messages" {
    let big = default_compact_config(100000)
    let small = [ct_msg("user", "hello"), ct_msg("assistant", "hi"), ct_msg("user", "again")]
    assert not needs_compaction(small, big)
    let r1 = compact_messages(small, big)
    assert not r1.compacted
    assert r1.original_count == 3
    assert r1.compacted_count == 3
    assert r1.dropped_count == 0
    assert r1.messages_json.len() == 3
    assert r1.messages_json[0] == small[0]
    assert r1.messages_json[2] == small[2]
    assert r1.tokens_before == r1.tokens_after
    assert r1.tokens_before == estimate_messages_tokens(small)
    assert r1.summary_text == ""
    let tiny = ct_cfg(100, 50, 6, 256)
    let few = [ct_msg("user", ct_pad("x", 200)), ct_msg("assistant", ct_pad("y", 200))]
    assert few.len() <= tiny.keep_recent_messages + 1
    assert needs_compaction(few, tiny)
    let r2 = compact_messages(few, tiny)
    assert r2.compacted
    assert r2.tokens_after < r2.tokens_before
    assert r2.messages_json.len() == 2
}

test "compact compresses middle and preserves first and tail" {
    let cfg = ct_cfg(500, 60, 3, 512)
    let mut msgs: [str] = []
    msgs.push(ct_msg("user", "TASK: keep this first message verbatim \"quoted\" \\ end"))
    let mut i = 1
    while i < 19 {
        let role = if i % 2 == 1 { "assistant" } else { "user" }
        msgs.push(ct_msg(role, ct_pad(f"turn-{i}", 12)))
        i += 1
    }
    msgs.push(ct_msg("assistant", "final summary of work"))
    assert msgs.len() == 20
    assert needs_compaction(msgs, cfg)
    let tb = estimate_messages_tokens(msgs)
    let res = compact_messages(msgs, cfg)
    assert res.compacted
    assert res.original_count == 20
    assert res.compacted_count == res.messages_json.len()
    assert res.compacted_count == 5
    assert res.dropped_count == 16
    assert res.tokens_before == tb
    assert res.tokens_after == estimate_messages_tokens(res.messages_json)
    assert res.tokens_after < res.tokens_before
    assert res.messages_json[0] == msgs[0]
    assert res.messages_json[2] == msgs[17]
    assert res.messages_json[3] == msgs[18]
    assert res.messages_json[4] == msgs[19]
    assert res.messages_json.len() == 1 + 1 + cfg.keep_recent_messages
    assert res.summary_text.starts_with("[compacted_history]")
    assert res.summary_text.len() <= cfg.max_summary_chars
    assert res.summary_text.contains("Compacted 16")
    assert res.messages_json[1].contains("[compacted_history]")
    assert res.messages_json[1].contains("\"role\":\"assistant\"")
    assert not res.messages_json[0].contains("\"role\":\"user\"") or not res.messages_json[1].contains("\"role\":\"user\"")
    let mut k = 0
    while k < res.messages_json.len() {
        assert json_valid(res.messages_json[k])
        k += 1
    }
    let summary_obj = res.messages_json[1]
    match json_get_str(summary_obj, "content") {
        Ok(c) => assert c == res.summary_text
        Err(_) => assert false
    }
}

test "compact summary strictly bounded by max_summary_chars" {
    let cfg = ct_cfg(600, 50, 2, 256)
    let mut msgs: [str] = []
    msgs.push(ct_msg("user", "start"))
    let mut i = 1
    while i < 14 {
        msgs.push(ct_msg("assistant", ct_pad(f"verbose-{i}", 20)))
        i += 1
    }
    msgs.push(ct_msg("user", "latest question"))
    msgs.push(ct_msg("assistant", "latest answer"))
    assert msgs.len() == 16
    assert needs_compaction(msgs, cfg)
    let res = compact_messages(msgs, cfg)
    assert res.compacted
    assert res.summary_text.len() <= 256
    assert res.messages_json[1].len() <= 256 + 64
    assert json_valid(res.messages_json[1])
    let mut k = 0
    while k < res.messages_json.len() {
        assert json_valid(res.messages_json[k])
        k += 1
    }
    assert res.messages_json[0] == msgs[0]
    assert res.messages_json[res.messages_json.len() - 1] == msgs[15]
}

test "compact keeps openai role tool attached to assistant tool_calls" {
    let cfg = ct_cfg(200, 50, 4, 512)
    let mut msgs: [str] = []
    msgs.push(ct_msg("user", "TASK: read files"))
    msgs.push(f"{{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{{\"id\":\"call_1\",\"type\":\"function\",\"function\":{{\"name\":\"read_file\",\"arguments\":{json_escape(ct_pad(\"args\", 10))}}}}}]}}")
    msgs.push(f"{{\"role\":\"tool\",\"tool_call_id\":\"call_1\",\"content\":{json_escape(ct_pad(\"tool1\", 12))}}}")
    msgs.push(ct_msg("assistant", ct_pad("mid-a", 10)))
    msgs.push(ct_msg("user", ct_pad("mid-u", 10)))
    msgs.push(f"{{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{{\"id\":\"call_2\",\"type\":\"function\",\"function\":{{\"name\":\"grep\",\"arguments\":{json_escape(ct_pad(\"args2\", 8))}}}}}]}}")
    msgs.push(f"{{\"role\":\"tool\",\"tool_call_id\":\"call_2\",\"content\":{json_escape(ct_pad(\"tool2\", 12))}}}")
    msgs.push(ct_msg("assistant", ct_pad("tail-a", 10)))
    msgs.push(ct_msg("user", ct_pad("tail-u", 10)))
    msgs.push(ct_msg("assistant", "done"))
    assert msgs.len() == 10
    assert needs_compaction(msgs, cfg)
    let res = compact_messages(msgs, cfg)
    assert res.compacted
    assert res.dropped_count == 4
    assert res.messages_json[0] == msgs[0]
    assert res.messages_json[2] == msgs[5]
    assert res.messages_json[2].contains("\"tool_calls\"")
    assert res.messages_json[3].contains("\"tool_call_id\":\"call_2\"")
    assert res.messages_json[3].contains("\"role\":\"tool\"")
    let mut k = 0
    while k < res.messages_json.len() {
        assert json_valid(res.messages_json[k])
        if res.messages_json[k].contains("\"role\":\"tool\"") {
            assert k > 0
            assert res.messages_json[k - 1].contains("\"tool_calls\"")
        }
        k += 1
    }
    assert res.summary_text.contains("compacted_history")
    assert res.summary_text.contains("read_file")
    assert res.tokens_after < res.tokens_before
}

test "compact keeps anthropic tool_result attached to assistant tool_use" {
    let cfg = ct_cfg(200, 50, 3, 512)
    let mut msgs: [str] = []
    msgs.push(ct_msg("user", "TASK: inspect repo"))
    msgs.push(f"{{\"role\":\"assistant\",\"content\":[{{\"type\":\"text\",\"text\":\"reading\"}},{{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"read_file\",\"input\":{{\"path\":\"src/a.mg\"}}}}]}}")
    msgs.push(f"{{\"role\":\"user\",\"content\":[{{\"type\":\"tool_result\",\"tool_use_id\":\"tu_1\",\"content\":{json_escape(ct_pad(\"res1\", 15))}}}]}}")
    msgs.push(f"{{\"role\":\"assistant\",\"content\":[{{\"type\":\"tool_use\",\"id\":\"tu_2\",\"name\":\"grep\",\"input\":{{\"path\":\"src/b.mg\"}}}}]}}")
    msgs.push(f"{{\"role\":\"user\",\"content\":[{{\"type\":\"tool_result\",\"tool_use_id\":\"tu_2\",\"content\":{json_escape(ct_pad(\"res2\", 15))}}}]}}")
    msgs.push(ct_msg("assistant", "analysis done"))
    msgs.push(ct_msg("user", "thanks"))
    assert msgs.len() == 7
    assert needs_compaction(msgs, cfg)
    let res = compact_messages(msgs, cfg)
    assert res.compacted
    assert res.messages_json[0] == msgs[0]
    let tail_first = res.messages_json[2]
    assert not tail_first.contains("\"type\":\"tool_result\"")
    assert tail_first.contains("\"type\":\"tool_use\"")
    assert tail_first == msgs[3]
    assert res.messages_json[3].contains("\"tool_use_id\":\"tu_2\"")
    assert res.messages_json[3].contains("\"type\":\"tool_result\"")
    assert res.dropped_count == 2
    let mut k = 0
    while k < res.messages_json.len() {
        assert json_valid(res.messages_json[k])
        if res.messages_json[k].contains("\"type\":\"tool_result\"") {
            assert k > 0
            assert res.messages_json[k - 1].contains("\"type\":\"tool_use\"")
        }
        k += 1
    }
    assert res.tokens_after < res.tokens_before
}

test "compact backstep keeps tool chain intact and respects index one floor" {
    let cfg = ct_cfg(100, 50, 3, 256)
    let mut msgs: [str] = []
    msgs.push(ct_msg("user", ct_pad("task", 6)))
    msgs.push(ct_msg("assistant", ct_pad("plan", 8)))
    msgs.push(f"{{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{{\"id\":\"c1\",\"type\":\"function\",\"function\":{{\"name\":\"run\",\"arguments\":\"{{}}\"}}}}]}}")
    msgs.push(f"{{\"role\":\"tool\",\"tool_call_id\":\"c1\",\"content\":{json_escape(ct_pad(\"o1\", 20))}}}")
    msgs.push(f"{{\"role\":\"tool\",\"tool_call_id\":\"c2\",\"content\":{json_escape(ct_pad(\"o2\", 20))}}}")
    msgs.push(f"{{\"role\":\"tool\",\"tool_call_id\":\"c3\",\"content\":{json_escape(ct_pad(\"o3\", 20))}}}")
    assert msgs.len() == 6
    assert needs_compaction(msgs, cfg)
    let res = compact_messages(msgs, cfg)
    assert res.compacted
    assert res.dropped_count == 1
    assert res.messages_json[0] == msgs[0]
    assert res.messages_json[2] == msgs[2]
    assert res.messages_json[2].contains("\"tool_calls\"")
    assert res.messages_json[3].contains("\"tool_call_id\":\"c1\"")
    assert res.messages_json[4].contains("\"tool_call_id\":\"c2\"")
    assert res.messages_json[5].contains("\"tool_call_id\":\"c3\"")
    assert res.messages_json.len() == 6
    assert res.compacted_count == 6
    let mut k = 0
    while k < res.messages_json.len() {
        assert json_valid(res.messages_json[k])
        k += 1
    }
    let cfg2 = ct_cfg(100, 50, 4, 256)
    let mut tail_only: [str] = []
    tail_only.push(ct_msg("user", ct_pad("task", 6)))
    tail_only.push(f"{{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{{\"id\":\"c1\",\"type\":\"function\",\"function\":{{\"name\":\"run\",\"arguments\":\"{{}}\"}}}}]}}")
    tail_only.push(f"{{\"role\":\"tool\",\"tool_call_id\":\"c1\",\"content\":{json_escape(ct_pad(\"o1\", 20))}}}")
    tail_only.push(f"{{\"role\":\"tool\",\"tool_call_id\":\"c2\",\"content\":{json_escape(ct_pad(\"o2\", 20))}}}")
    tail_only.push(f"{{\"role\":\"tool\",\"tool_call_id\":\"c3\",\"content\":{json_escape(ct_pad(\"o3\", 20))}}}")
    tail_only.push(f"{{\"role\":\"tool\",\"tool_call_id\":\"c4\",\"content\":{json_escape(ct_pad(\"o4\", 20))}}}")
    assert tail_only.len() == 6
    assert needs_compaction(tail_only, cfg2)
    let res2 = compact_messages(tail_only, cfg2)
    assert res2.compacted
    assert res2.dropped_count == 0
    assert res2.tokens_after < res2.tokens_before
    assert res2.messages_json.len() == 6
    assert res2.messages_json[0] == tail_only[0]
    assert res2.messages_json[1].contains("\"tool_calls\"")
}

test "compact flags exceeds_limit and strict wrapper rejects irreducible over-limit context" {
    let tiny = ct_cfg(12, 50, 2, 256)
    let huge_first = [ct_msg("user", ct_pad("huge_prompt", 40))]
    let res1 = compact_messages(huge_first, tiny)
    assert res1.exceeds_limit
    assert res1.tokens_after > tiny.context_limit_tokens
    match compact_messages_strict(huge_first, tiny) {
        Ok(_) => assert false
        Err(e) => assert e.starts_with("context_limit_exceeded:")
    }

    let multi_huge = [ct_msg("user", ct_pad("huge_task", 35)), ct_msg("assistant", ct_pad("reply", 35))]
    let res2 = compact_messages(multi_huge, tiny)
    assert res2.exceeds_limit
    assert res2.tokens_after > tiny.context_limit_tokens
    match compact_messages_strict(multi_huge, tiny) {
        Ok(_) => assert false
        Err(e) => assert e.starts_with("context_limit_exceeded:")
    }

    let ok_cfg = ct_cfg(5000, 75, 2, 256)
    let ok_res = compact_messages_strict([ct_msg("user", "short")], ok_cfg)?
    assert not ok_res.exceeds_limit
}

test "truncation preserves anthropic tool_result protocol metadata" {
    let cfg = ct_cfg(80, 50, 3, 256)
    let big = ct_pad("toolres", 60)
    let tr_msg = f"{{\"role\":\"user\",\"content\":[{{\"type\":\"tool_result\",\"tool_use_id\":\"tu_9\",\"is_error\":true,\"content\":{json_escape(big)}}}]}}"
    let assistant = f"{{\"role\":\"assistant\",\"content\":[{{\"type\":\"text\",\"text\":{json_escape(ct_pad(\"thought\", 40))},\"cache_control\":{{\"type\":\"ephemeral\"}}}},{{\"type\":\"tool_use\",\"id\":\"tu_9\",\"name\":\"read_file\",\"input\":{{\"path\":\"src/a.mg\"}}}}]}}"
    let msgs = [ct_msg("user", "task"), assistant, tr_msg]
    let res = compact_messages(msgs, cfg)
    assert res.compacted
    assert res.messages_json.len() == 3
    let last = res.messages_json[2]
    assert json_valid(last)
    assert last.contains("\"tool_use_id\":\"tu_9\"")
    assert last.contains("\"is_error\":true")
    assert last.contains("\"type\":\"tool_result\"")
    assert last.contains("[truncated_for_context_limit]")
    assert last.contains("\"role\":\"user\"")
    let prev = res.messages_json[1]
    assert json_valid(prev)
    assert prev.contains("\"type\":\"tool_use\"")
    assert prev.contains("\"id\":\"tu_9\"")
    assert prev.contains("\"cache_control\":{\"type\":\"ephemeral\"}")
    assert prev.contains("[truncated_for_context_limit]")
    assert not prev.contains("\"tool_use_id\"")
}

test "truncation preserves openai tool message and assistant block metadata" {
    let cfg = ct_cfg(80, 50, 3, 256)
    let big_tool = ct_pad("toolout", 60)
    let tool_msg = f"{{\"role\":\"tool\",\"tool_call_id\":\"call_7\",\"name\":\"read_file\",\"content\":{json_escape(big_tool)}}}"
    let asst = f"{{\"role\":\"assistant\",\"content\":{json_escape(ct_pad(\"longanswer\", 60))},\"reasoning\":{{\"summary\":\"kept\"}},\"refusal\":null}}"
    let msgs = [ct_msg("user", "task"), tool_msg, asst]
    let res = compact_messages(msgs, cfg)
    assert res.compacted
    assert res.messages_json.len() == 3
    let out_tool = res.messages_json[1]
    assert json_valid(out_tool)
    assert out_tool.contains("\"tool_call_id\":\"call_7\"")
    assert out_tool.contains("\"name\":\"read_file\"")
    assert out_tool.contains("\"role\":\"tool\"")
    assert out_tool.contains("[truncated_for_context_limit]")
    assert json_get_str(out_tool, "tool_call_id")? == "call_7"
    let out_asst = res.messages_json[2]
    assert json_valid(out_asst)
    assert out_asst.contains("\"reasoning\":{\"summary\":\"kept\"}")
    assert out_asst.contains("\"refusal\":null")
    assert out_asst.contains("[truncated_for_context_limit]")
}

test "overhead aware compaction accounts for system prompt tools and reserved output" {
    assert estimate_request_overhead_tokens("", [], 0) == 0
    let sys = ct_pad("system prompt", 20)
    let tools = [f"{{\"name\":\"read_file\",\"schema\":{json_escape(ct_pad(\"params\", 25))}}}"]
    let ov = estimate_request_overhead_tokens(sys, tools, 400)
    assert ov == estimate_tokens(sys) + estimate_messages_tokens(tools) + 400
    assert estimate_request_overhead_tokens(sys, tools, -5) == estimate_tokens(sys) + estimate_messages_tokens(tools)
    let cfg = ct_cfg(1000, 75, 3, 512)
    assert effective_message_budget(cfg, ov) == 1000 - ov
    assert effective_message_budget(cfg, 5000) == 1
    let mut msgs: [str] = []
    msgs.push(ct_msg("user", "TASK: keep"))
    let mut i = 1
    while i < 12 {
        msgs.push(ct_msg("assistant", ct_pad(f"turn-{i}", 8)))
        i += 1
    }
    msgs.push(ct_msg("user", "final question"))
    let plain = compact_messages(msgs, cfg)
    let aware = compact_messages_with_overhead(msgs, cfg, sys, tools, 400)
    assert plain.tokens_before == aware.tokens_before
    assert aware.compacted or aware.tokens_after + ov <= 1000
    let strict_plain = compact_messages_strict(msgs, cfg)
    assert strict_plain.is_ok()
    let strict_aware = compact_messages_strict_with_overhead(msgs, cfg, sys, tools, 400)
    assert strict_aware.is_ok()
    let tight = ct_cfg(ov + 20, 75, 2, 256)
    let over = compact_messages_with_overhead(msgs, tight, sys, tools, 400)
    assert over.exceeds_limit
    match compact_messages_strict_with_overhead(msgs, tight, sys, tools, 400) {
        Ok(_) => assert false
        Err(e) => assert e.starts_with("context_limit_exceeded:")
    }
    let no_ov_tight = compact_messages(msgs, tight)
    assert no_ov_tight.tokens_after >= over.tokens_after
    assert compact_threshold_min_pct() == 20
    assert compact_threshold_max_pct() == 95
    assert clamp_compact_trigger_pct_runtime(0) == 20
    assert clamp_compact_trigger_pct_runtime(19) == 20
    assert clamp_compact_trigger_pct_runtime(20) == 20
    assert clamp_compact_trigger_pct_runtime(95) == 95
    assert clamp_compact_trigger_pct_runtime(100) == 95
}

priv fn ct_role_of(msg_json: str) -> str {
    match json_get_str(msg_json, "role") {
        Ok(r) => return r
        Err(_) => return ""
    }
}

priv fn ct_assert_no_double_user(msgs: [str]) -> bool {
    let mut i = 1
    while i < msgs.len() {
        if ct_role_of(msgs[i - 1]) == "user" and ct_role_of(msgs[i]) == "user" {
            return false
        }
        i += 1
    }
    return true
}

test "p0 one compaction never emits two consecutive user turns" {
    let cfg = ct_cfg(400, 50, 3, 512)
    let mut msgs: [str] = []
    msgs.push(ct_msg("user", "TASK head"))
    msgs.push(ct_msg("assistant", ct_pad("a1", 10)))
    msgs.push(ct_msg("assistant", ct_pad("a2", 10)))
    msgs.push(ct_msg("user", ct_pad("u1", 10)))
    msgs.push(ct_msg("assistant", ct_pad("a3", 10)))
    msgs.push(ct_msg("user", ct_pad("tail", 10)))
    msgs.push(ct_msg("assistant", ct_pad("tail2", 10)))
    assert needs_compaction(msgs, cfg)
    let res = compact_messages(msgs, cfg)
    assert res.compacted
    assert ct_assert_no_double_user(res.messages_json)
    let mut k = 0
    while k < res.messages_json.len() {
        assert json_valid(res.messages_json[k])
        k += 1
    }
    assert res.messages_json[1].contains("[compacted_history]")
    assert ct_role_of(res.messages_json[1]) == "assistant"

    let cfg2 = ct_cfg(400, 50, 3, 512)
    let mut two_user: [str] = []
    two_user.push(ct_msg("user", "TASK head"))
    two_user.push(ct_msg("user", ct_pad("u-second", 10)))
    two_user.push(ct_msg("assistant", ct_pad("a1", 10)))
    two_user.push(ct_msg("assistant", ct_pad("a2", 10)))
    two_user.push(ct_msg("assistant", ct_pad("a3", 10)))
    two_user.push(ct_msg("user", ct_pad("tail-u", 10)))
    assert needs_compaction(two_user, cfg2)
    let res2 = compact_messages(two_user, cfg2)
    assert res2.compacted
    assert ct_assert_no_double_user(res2.messages_json)
    assert res2.messages_json[0] == two_user[0]
    assert ct_role_of(res2.messages_json[1]) == "assistant"
}

test "p0 unnamed or duplicate tool call ids never collide on round trip" {
    let cfg = ct_cfg(100000, 75, 6, 4096)
    let asst1 = f"{{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{{\"id\":\"\",\"type\":\"function\",\"function\":{{\"name\":\"read\",\"arguments\":\"{{}}\"}}}}]}}"
    let tool1 = f"{{\"role\":\"tool\",\"tool_call_id\":\"\",\"content\":\"out-1\"}}"
    let asst2 = f"{{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{{\"id\":\"call_0\",\"type\":\"function\",\"function\":{{\"name\":\"read\",\"arguments\":\"{{}}\"}}}}]}}"
    let tool2 = f"{{\"role\":\"tool\",\"tool_call_id\":\"call_0\",\"content\":\"out-2\"}}"
    let asst3 = f"{{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{{\"id\":\"call_0\",\"type\":\"function\",\"function\":{{\"name\":\"grep\",\"arguments\":\"{{}}\"}}}}]}}"
    let tool3 = f"{{\"role\":\"tool\",\"tool_call_id\":\"call_0\",\"content\":\"out-3\"}}"
    let msgs = [ct_msg("user", "go"), asst1, tool1, asst2, tool2, asst3, tool3]
    let res = compact_messages(msgs, cfg)
    assert res.compacted
    assert res.messages_json.len() == msgs.len()
    let mut call_ids: [str] = []
    let mut result_ids: [str] = []
    let mut k = 0
    while k < res.messages_json.len() {
        assert json_valid(res.messages_json[k])
        let m = res.messages_json[k]
        if ct_role_of(m) == "tool" {
            let cid = json_get_str(m, "tool_call_id")?
            assert cid != ""
            let mut j = 0
            while j < result_ids.len() {
                assert result_ids[j] != cid
                j += 1
            }
            result_ids.push(cid)
        }
        if ct_role_of(m) == "assistant" {
            match json_get_raw(m, "tool_calls") {
                Ok(raw) {
                    let items = json_array_items(raw)?
                    assert items.len() == 1
                    let cid = json_get_str(items[0], "id")?
                    assert cid != ""
                    let mut j = 0
                    while j < call_ids.len() {
                        assert call_ids[j] != cid
                        j += 1
                    }
                    call_ids.push(cid)
                }
                Err(_) {}
            }
        }
        k += 1
    }
    assert call_ids.len() == 3
    assert result_ids.len() == 3
    let mut a = 0
    while a < result_ids.len() {
        let mut found = 0
        let mut b = 0
        while b < call_ids.len() {
            if call_ids[b] == result_ids[a] {
                found += 1
            }
            b += 1
        }
        assert found == 1
        a += 1
    }
    let mut c = 0
    while c < call_ids.len() {
        let mut found = 0
        let mut d = 0
        while d < result_ids.len() {
            if result_ids[d] == call_ids[c] {
                found += 1
            }
            d += 1
        }
        assert found <= 1
        c += 1
    }
}

test "p0 prior compaction summary survives repeated compaction" {
    let cfg = ct_cfg(600, 50, 3, 2048)
    let mut msgs: [str] = []
    msgs.push(ct_msg("user", "original task statement"))
    msgs.push(ct_msg("assistant", "MARKER-KEEP-1 " + ct_pad("old-a", 10)))
    msgs.push(ct_msg("user", ct_pad("old-u", 10)))
    msgs.push(ct_msg("assistant", ct_pad("old-a2", 10)))
    msgs.push(ct_msg("user", ct_pad("old-u2", 10)))
    msgs.push(ct_msg("assistant", ct_pad("old-a3", 10)))
    assert needs_compaction(msgs, cfg)
    let first = compact_messages(msgs, cfg)
    assert first.compacted
    assert first.summary_text.starts_with("[compacted_history]")
    assert first.summary_text.contains("MARKER-KEEP-1")

    let mut round2: [str] = []
    for m in first.messages_json {
        round2.push(m)
    }
    let mut i = 0
    while i < 8 {
        round2.push(ct_msg("assistant", ct_pad(f"fresh-a{i}", 10)))
        round2.push(ct_msg("user", ct_pad(f"fresh-u{i}", 10)))
        i += 1
    }
    assert needs_compaction(round2, cfg)
    let second = compact_messages(round2, cfg)
    assert second.compacted
    assert second.summary_text.starts_with("[compacted_history]")
    assert second.summary_text.len() <= cfg.max_summary_chars
    assert second.summary_text.contains("Compacted")
    assert second.summary_text.contains("MARKER-KEEP-1")
    assert ct_assert_no_double_user(second.messages_json)
    let mut k = 0
    while k < second.messages_json.len() {
        assert json_valid(second.messages_json[k])
        k += 1
    }
    assert second.tokens_after < second.tokens_before
}

test "p0 oversized index zero message is bounded instead of fatal" {
    let tiny = ct_cfg(60, 50, 2, 256)
    let huge_first = [ct_msg("user", ct_pad("huge_prompt", 200))]
    let res = compact_messages(huge_first, tiny)
    assert res.compacted
    assert json_valid(res.messages_json[0])
    assert res.messages_json.len() == 1
    assert res.tokens_after < res.tokens_before
    assert res.messages_json[0].len() < huge_first[0].len() / 4
    let tight = ct_cfg(300, 50, 1, 256)
    let two = [ct_msg("user", ct_pad("head", 60)), ct_msg("assistant", ct_pad("body", 60))]
    let res3 = compact_messages(two, tight)
    assert res3.compacted
    assert not res3.exceeds_limit
    let mut q = 0
    while q < res3.messages_json.len() {
        assert json_valid(res3.messages_json[q])
        q += 1
    }
    let strict = compact_messages_strict(two, tight)
    assert strict.is_ok()
    let sys_first = [f"{{\"role\":\"system\",\"content\":{json_escape(ct_pad(\"sys\", 200))}}}"]
    let res2 = compact_messages(sys_first, tiny)
    assert res2.compacted
    assert res2.tokens_after < res2.tokens_before
    assert not res2.exceeds_limit
    assert json_get_str(res2.messages_json[0], "role")? == "system"
}

test "p1 truncation preserves responses continuation items" {
    let cfg = ct_cfg(60, 50, 3, 256)
    let reasoning = f"{{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":{json_escape(ct_pad(\"thinking\", 40))}}}"
    let asst = f"{{\"role\":\"assistant\",\"content\":{json_escape(ct_pad(\"answer\", 60))},\"continuation\":[{json_escape(reasoning)}]}}"
    let msgs = [ct_msg("user", "task"), asst]
    let res = compact_messages(msgs, cfg)
    assert res.compacted
    let out = res.messages_json[1]
    assert json_valid(out)
    assert out.contains("\"continuation\"")
    assert out.contains("rs_1")
    assert out.contains("[truncated_for_context_limit]")
    match json_get_raw(out, "continuation") {
        Ok(raw) {
            let items = json_array_items(raw)?
            assert items.len() == 1
            assert items[0].contains("rs_1")
        }
        Err(_) => assert false
    }
}
