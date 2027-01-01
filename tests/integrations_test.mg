import ../src/adapters
import ../src/budget
import ../src/compact
import ../src/config
import ../src/coordinator
import ../src/jobs
import ../src/loop_guard
import ../src/lsp
import ../src/main
import ../src/mcp
import ../src/oauth
import ../src/oracle
import ../src/planner
import ../src/plugins
import ../src/provider
import ../src/pty
import ../src/review
import ../src/session
import ../src/tools
import ../src/trace
import ../src/tui
import ../src/wal
import ../src/watchdog
import ./support/workflow
import std/http as http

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

test "jobs scaffold compiles" {
    let reg = job_registry_new("/tmp/mage_jobs_scaffold")
    assert reg.jobs.len() == 0
    assert job_status_str(JobStatus.Running) == "running"
    assert job_effective_timeout_ms(0) == 300000
}

test "jobs clamp helpers bound timeouts and tail lines" {
    assert job_effective_timeout_ms(1) == 1000
    assert job_effective_timeout_ms(1000) == 1000
    assert job_effective_timeout_ms(5000) == 5000
    assert job_effective_timeout_ms(99999999) == 3600000
    assert job_clamp_tail_lines(0) == 200
    assert job_clamp_tail_lines(-4) == 200
    assert job_clamp_tail_lines(1) == 1
    assert job_clamp_tail_lines(5000) == 2000
    assert job_status_str(JobStatus.Exited) == "exited"
    assert job_status_str(JobStatus.Killed) == "killed"
    assert job_status_str(JobStatus.TimedOut) == "timed_out"
    assert job_status_str(JobStatus.Failed) == "failed"
}

test "job_start runs a background command, polls to exited, and captures logs" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_start"
    let mut reg = job_registry_new(dir)
    let started = job_start(mut reg, "echo line1; echo line2", "/tmp", 60000)
    let job = match started {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    assert job.id.starts_with("job_")
    assert job.id.ends_with("_1")
    assert job.id.len() > 5
    assert job.cmd == "echo line1; echo line2"
    assert job.cwd == "/tmp"
    assert job.status == JobStatus.Running
    assert job.exit_code == -1
    assert job.timeout_ms == 60000
    assert job.log_path.starts_with(f"{dir}/")
    assert job.log_path.ends_with(".log")
    assert job.handle >= 0
    assert reg.jobs.len() == 1
    assert reg.next_id == 2
    assert reg.session.len() > 0
    assert fs_exists(job.log_path)?

    let mut seen_exited = false
    let mut polls: i64 = 0
    while polls < 100 {
        if not seen_exited {
            match job_status(mut reg, job.id) {
                Ok(s) => {
                    if s.status == JobStatus.Exited {
                        assert s.exit_code == 0
                        assert s.finished_at_ms >= s.started_at_ms
                        seen_exited = true
                    } else {
                        let _ = exec_run("/bin/sleep", ["0.01"], "", 1000)
                    }
                }
                Err(_) => {
                    assert false
                    return
                }
            }
        }
        polls = polls + 1
    }
    assert seen_exited

    let logs = match job_logs(reg, job.id, 10, 8192) {
        Ok(t) => t
        Err(_) => {
            assert false
            return
        }
    }
    assert logs == "line1\nline2"
    assert logs.contains("line1")
    assert logs.contains("line2")

    let listed = job_list(mut reg)
    assert listed.len() == 1
    assert listed[0].status == JobStatus.Exited
    assert listed[0].exit_code == 0

    let cleaned = job_cleanup_all(mut reg)
    assert cleaned == 0
}

test "job_logs tails lines and bounds bytes" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_logs"
    let mut reg = job_registry_new(dir)
    let started = job_start(mut reg, "echo a; echo b; echo c; echo d", "/tmp", 60000)
    let jid = match started {
        Ok(j) => j.id
        Err(_) => {
            assert false
            return
        }
    }
    let mut done = false
    let mut polls: i64 = 0
    while polls < 100 {
        if not done {
            match job_status(mut reg, jid) {
                Ok(s) => {
                    if s.status == JobStatus.Exited {
                        done = true
                    } else {
                        let _ = exec_run("/bin/sleep", ["0.01"], "", 1000)
                    }
                }
                Err(_) => {
                    break
                }
            }
        }
        polls = polls + 1
    }
    assert done

    let full = match job_logs(reg, jid, 0, 0) {
        Ok(t) => t
        Err(_) => {
            assert false
            return
        }
    }
    assert full == "a\nb\nc\nd"

    let last_two = match job_logs(reg, jid, 2, 8192) {
        Ok(t) => t
        Err(_) => ""
    }
    assert last_two == "c\nd"

    let last_one = match job_logs(reg, jid, 1, 8192) {
        Ok(t) => t
        Err(_) => ""
    }
    assert last_one == "d"

    let bounded_three = match job_logs(reg, jid, 200, 3) {
        Ok(t) => t
        Err(_) => ""
    }
    assert bounded_three == "c\nd"
    assert bounded_three.len() == 3

    let bounded_one = match job_logs(reg, jid, 200, 1) {
        Ok(t) => t
        Err(_) => ""
    }
    assert bounded_one == "d"

    let missing = job_logs(reg, "job_999", 10, 100)
    assert missing.is_err()
}

test "job_kill terminates a running job and is idempotent" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_kill"
    let mut reg = job_registry_new(dir)
    let started = job_start(mut reg, "sleep 30", "/tmp", 60000)
    let jid = match started {
        Ok(j) => j.id
        Err(_) => {
            assert false
            return
        }
    }
    match job_status(mut reg, jid) {
        Ok(s) => {
            assert s.status == JobStatus.Running
        }
        Err(_) => {
            assert false
        }
    }
    let killed = match job_kill(mut reg, jid) {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    assert killed.status == JobStatus.Killed
    assert killed.exit_code == -9
    assert job_status_str(killed.status) == "killed"
    assert killed.finished_at_ms >= killed.started_at_ms

    let again = match job_kill(mut reg, jid) {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    assert again.status == JobStatus.Killed
    assert again.exit_code == -9
    assert again.finished_at_ms == killed.finished_at_ms

    let post = match job_status(mut reg, jid) {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    assert post.status == JobStatus.Killed
    assert post.exit_code == -9

    let unknown = job_kill(mut reg, "job_missing")
    assert unknown.is_err()
}

test "job_cleanup_all kills every running job and counts them" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_cleanup"
    let mut reg = job_registry_new(dir)
    let _ = match job_start(mut reg, "sleep 30", "/tmp", 60000) {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    let _ = match job_start(mut reg, "sleep 30", "/tmp", 60000) {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    let quick = match job_start(mut reg, "echo quick", "/tmp", 60000) {
        Ok(j) => j.id
        Err(_) => {
            assert false
            return
        }
    }
    let mut done = false
    let mut polls: i64 = 0
    while polls < 100 {
        if not done {
            match job_status(mut reg, quick) {
                Ok(s) => {
                    if s.status == JobStatus.Exited {
                        done = true
                    } else {
                        let _ = exec_run("/bin/sleep", ["0.01"], "", 1000)
                    }
                }
                Err(_) => {
                    break
                }
            }
        }
        polls = polls + 1
    }
    assert done

    let killed = job_cleanup_all(mut reg)
    assert killed == 2

    let all = job_list(mut reg)
    assert all.len() == 3
    assert all[0].status == JobStatus.Killed
    assert all[0].exit_code == -9
    assert all[1].status == JobStatus.Killed
    assert all[1].exit_code == -9
    assert all[2].status == JobStatus.Exited
    assert all[2].exit_code == 0

    assert job_cleanup_all(mut reg) == 0
}

test "job_status transitions a running job to timed_out after its timeout elapses" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_timeout"
    let mut reg = job_registry_new(dir)
    let started = job_start(mut reg, "sleep 30", "/tmp", 1000)
    let job = match started {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    assert job.timeout_ms == 1000
    match job_status(mut reg, job.id) {
        Ok(s) => {
            assert s.status == JobStatus.Running
        }
        Err(_) => {
            assert false
        }
    }
    let mut timed_out = false
    let mut polls: i64 = 0
    while polls < 300 {
        if not timed_out {
            advance_clock(100)
            let _ = exec_run("/bin/sleep", ["0.01"], "", 1000)
            match job_status(mut reg, job.id) {
                Ok(s) => {
                    if s.status == JobStatus.TimedOut {
                        timed_out = true
                    }
                }
                Err(_) => {
                    break
                }
            }
        }
        polls = polls + 1
    }
    assert timed_out
    let timed = match job_status(mut reg, job.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert timed.status == JobStatus.TimedOut
    assert timed.exit_code == -9
    assert job_status_str(timed.status) == "timed_out"
    assert timed.finished_at_ms >= timed.started_at_ms
    assert job_cleanup_all(mut reg) == 0
}

test "job_start rejects empty commands, missing cwd, and unknown job ids" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_errors/nested/deep"
    let mut reg = job_registry_new(dir)
    let empty_cmd = job_start(mut reg, "", "/tmp", 1000)
    assert empty_cmd.is_err()
    let empty_cwd = job_start(mut reg, "echo hi", "", 1000)
    assert empty_cwd.is_err()
    let bad_cwd = job_start(mut reg, "echo hi", "/tmp/mage_jobs_missing_dir_xyz_9876", 1000)
    assert bad_cwd.is_err()
    assert reg.jobs.len() == 0

    match job_status(mut reg, "job_nope") {
        Ok(_) => {
            assert false
        }
        Err(msg) => {
            assert msg.contains("unknown job_id")
        }
    }
    assert job_kill(mut reg, "job_nope").is_err()
    assert job_logs(reg, "job_nope", 5, 64).is_err()

    let started = job_start(mut reg, "echo deep", "/tmp", 1000)
    let jid = match started {
        Ok(j) => j.id
        Err(_) => {
            assert false
            return
        }
    }
    assert fs_exists(dir)?
    let mut done = false
    let mut polls: i64 = 0
    while polls < 100 {
        if not done {
            match job_status(mut reg, jid) {
                Ok(s) => {
                    if s.status == JobStatus.Exited {
                        done = true
                    } else {
                        let _ = exec_run("/bin/sleep", ["0.01"], "", 1000)
                    }
                }
                Err(_) => {
                    break
                }
            }
        }
        polls = polls + 1
    }
    assert done
    match job_logs(reg, jid, 5, 64) {
        Ok(t) => {
            assert t == "deep"
        }
        Err(_) => {
            assert false
        }
    }
}

test "regression 1: run_command_soft reports pending state instead of success" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_soft_pending"
    let mut reg = job_registry_new(dir)
    let res = run_command_soft(mut reg, "/tmp", "echo start; sleep 5", 40, 60000)
    let (still_running, out, code, jid) = match res {
        Ok(t) => t
        Err(_) => {
            assert false
            return
        }
    }
    assert still_running
    assert code == -1
    assert code != 0
    assert out.contains("status=still_running")
    assert out.contains("still_running=true")
    assert jid.starts_with("job_")
    let _ = job_kill(mut reg, jid)
    let _ = job_cleanup_all(mut reg)

    let mut q_done = false
    let mut q_code: i64 = -1
    let mut q_out = ""
    let mut q_tries: i64 = 0
    while q_tries < 30 and not q_done {
        let quick = run_command_soft(mut reg, "/tmp", "exit 0", 600000, 600000)
        match quick {
            Ok(t) => {
                let (q_run, q_t, q_c, q_jid) = t
                if not q_run {
                    q_done = true
                    q_code = q_c
                    q_out = q_t
                } else {
                    let _ = job_kill(mut reg, q_jid)
                    let _ = job_cleanup_all(mut reg)
                }
            }
            Err(_) => {
                assert false
                return
            }
        }
        q_tries = q_tries + 1
    }
    assert q_done
    assert q_code == 0
    assert not q_out.contains("status=still_running")
    let _ = job_cleanup_all(mut reg)
}

test "regression 2: deadline enforced independently of polling schedule" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_deadline"
    let mut reg = job_registry_new(dir)
    let started = job_start(mut reg, "sleep 1.2; exit 0", "/tmp", 1000)
    let job = match started {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    let _ = exec_run("/bin/sleep", ["1.5"], "", 5000)
    advance_clock(1500)
    let st = match job_status(mut reg, job.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert st.status == JobStatus.TimedOut
    assert st.exit_code == -9
    assert job_status_str(st.status) == "timed_out"
    assert job_status_str(st.status) != "exited"
    let _ = job_cleanup_all(mut reg)

    let mut reg2 = job_registry_new("/tmp/mage_jobs_t_deadline_fast")
    let started2 = job_start(mut reg2, "echo fast; exit 0", "/tmp", 5000)
    let job2 = match started2 {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    let _ = exec_run("/bin/sleep", ["0.8"], "", 5000)
    let st2 = match job_status(mut reg2, job2.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert st2.status == JobStatus.Exited
    assert st2.exit_code == 0
    let _ = job_cleanup_all(mut reg2)
}

test "regression 3: registries sharing a directory never collide" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_nonce"
    let mut reg_a = job_registry_new(dir)
    let mut reg_b = job_registry_new(dir)
    let a = match job_start(mut reg_a, "sleep 0.4; exit 3", "/tmp", 60000) {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    let b = match job_start(mut reg_b, "exit 7", "/tmp", 60000) {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    assert a.id != b.id
    assert a.log_path != b.log_path
    assert reg_a.session != reg_b.session
    assert fs_exists(a.log_path)?
    assert fs_exists(b.log_path)?
    let _ = exec_run("/bin/sleep", ["0.8"], "", 5000)
    let a_st = match job_status(mut reg_a, a.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    let b_st = match job_status(mut reg_b, b.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert a_st.status == JobStatus.Exited
    assert a_st.exit_code == 3
    assert b_st.status == JobStatus.Exited
    assert b_st.exit_code == 7
    let _ = job_cleanup_all(mut reg_a)
    let _ = job_cleanup_all(mut reg_b)
}

test "regression 4: log and marker paths are absolute before spawning" with fs, exec, fake_clock(1000) {
    let mut reg = job_registry_new("mage_jobs_absrel")
    let started = job_start(mut reg, "echo absolute; exit 0", "/tmp", 60000)
    let job = match started {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    assert job.log_path.starts_with("/")
    assert job.log_path.starts_with("/tmp/")
    let rc_path = f"{job.log_path}.rc"
    let mut done = false
    let mut polls: i64 = 0
    while polls < 200 {
        if not done {
            match job_status(mut reg, job.id) {
                Ok(s) => {
                    if not (s.status == JobStatus.Running) {
                        done = true
                    } else {
                        let _ = exec_run("/bin/sleep", ["0.02"], "", 2000)
                    }
                }
                Err(_) => {
                    break
                }
            }
        }
        polls = polls + 1
    }
    assert done
    let fin = match job_status(mut reg, job.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert fin.status == JobStatus.Exited
    assert fin.exit_code == 0
    assert fs_exists(rc_path)?
    let logs = match job_logs(reg, job.id, 5, 4096) {
        Ok(t) => t
        Err(_) => ""
    }
    assert logs == "absolute"
    let _ = job_cleanup_all(mut reg)
}

test "regression 5: malformed or empty exit markers report Failed" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_marker"
    let mut reg = job_registry_new(dir)
    let started = job_start(mut reg, "sleep 3", "/tmp", 60000)
    let job = match started {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    let rc_path = f"{job.log_path}.rc"
    fs_write_text(rc_path, "")?
    let empty_st = match job_status(mut reg, job.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert empty_st.status == JobStatus.Failed
    assert empty_st.exit_code == -1
    assert job_status_str(empty_st.status) == "failed"

    let mut reg2 = job_registry_new("/tmp/mage_jobs_t_marker_garbage")
    let started2 = job_start(mut reg2, "sleep 3", "/tmp", 60000)
    let job2 = match started2 {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    let rc_path2 = f"{job2.log_path}.rc"
    fs_write_text(rc_path2, "0abc")?
    let garbage_st = match job_status(mut reg2, job2.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert garbage_st.status == JobStatus.Failed
    assert garbage_st.exit_code == -1

    let mut reg3 = job_registry_new("/tmp/mage_jobs_t_marker_partial")
    let started3 = job_start(mut reg3, "sleep 3", "/tmp", 60000)
    let job3 = match started3 {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    let rc_path3 = f"{job3.log_path}.rc"
    fs_write_text(rc_path3, "3\n7")?
    let partial_st = match job_status(mut reg3, job3.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert partial_st.status == JobStatus.Failed
    assert partial_st.exit_code == -1

    let mut reg4 = job_registry_new("/tmp/mage_jobs_t_marker_ok")
    let started4 = job_start(mut reg4, "sleep 3", "/tmp", 60000)
    let job4 = match started4 {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    let rc_path4 = f"{job4.log_path}.rc"
    fs_write_text(rc_path4, "-7\n")?
    let signed_st = match job_status(mut reg4, job4.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert signed_st.status == JobStatus.Exited
    assert signed_st.exit_code == -7
    let _ = job_cleanup_all(mut reg)
    let _ = job_cleanup_all(mut reg2)
    let _ = job_cleanup_all(mut reg3)
    let _ = job_cleanup_all(mut reg4)
}

test "lsp scaffold compiles" {
    let framed = lsp_encode_frame("{}")
    assert framed.contains("Content-Length:")
}

test "lsp uri encoding round trips spaces and percent" {
    let uri = lsp_path_to_uri("/repo/src/a b.mg")
    assert uri == "file:///repo/src/a%20b.mg"
    assert lsp_uri_to_path(uri) == "/repo/src/a b.mg"
    let pct = lsp_path_to_uri("/repo/50%done.mg")
    assert pct == "file:///repo/50%25done.mg"
    assert lsp_uri_to_path(pct) == "/repo/50%done.mg"
    assert lsp_uri_to_path("file:///tmp/plain.mg") == "/tmp/plain.mg"
    assert lsp_path_to_uri("/tmp/plain.mg") == "file:///tmp/plain.mg"
}

test "lsp detect server maps extensions and rejects unknown" {
    let mg = lsp_detect_server("/repo", "/repo/src/main.mg")?
    assert mg.lang == "magic"
    assert mg.bin == "magic"
    assert mg.args.len() == 2
    assert mg.args[0] == "check"
    assert mg.args[1] == "--json"
    assert mg.root_markers.len() == 1
    assert mg.root_markers[0] == "magic.toml"
    let rs = lsp_detect_server("/repo", "src/lib.rs")?
    assert rs.lang == "rust"
    assert rs.bin == "rust-analyzer"
    assert rs.args.len() == 0
    assert rs.root_markers[0] == "Cargo.toml"
    let go = lsp_detect_server("/repo", "cmd/main.go")?
    assert go.lang == "go"
    assert go.bin == "gopls"
    assert go.root_markers[0] == "go.mod"
    let ts = lsp_detect_server("/repo", "web/app.TSX")?
    assert ts.lang == "typescript"
    assert ts.bin == "typescript-language-server"
    assert ts.args[0] == "--stdio"
    assert ts.root_markers.len() == 2
    let js = lsp_detect_server("/repo", "web/a.js")?
    assert js.lang == "typescript"
    let py = lsp_detect_server("/repo", "pkg/mod.py")?
    assert py.lang == "python"
    assert py.bin == "pyright-langserver"
    assert py.root_markers[0] == "pyproject.toml"
    assert lsp_detect_server("/repo", "Makefile").is_err()
    assert lsp_detect_server("/repo", "").is_err()
    assert lsp_detect_server("/repo", "notes.txt").is_err()
}

test "lsp frame encode and decode single message" {
    let body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}"
    let frame = lsp_encode_frame(body)
    assert frame.starts_with("Content-Length: ")
    assert frame.contains("\r\n\r\n")
    let (frames, tail) = lsp_decode_frames(frame)?
    assert frames.len() == 1
    assert frames[0] == body
    assert tail == ""
}

test "lsp decode multiple frames plus leftover tail" {
    let b1 = "{\"id\":1}"
    let b2 = "{\"id\":22}"
    let good = f"{lsp_encode_frame(b1)}{lsp_encode_frame(b2)}"
    let partial_body = "{\"id\":333}"
    let partial = f"Content-Length: {partial_body.len()}\r\n\r\n{partial_body.slice(0, 4)}"
    let raw = f"{good}{partial}"
    let (frames, tail) = lsp_decode_frames(raw)?
    assert frames.len() == 2
    assert frames[0] == b1
    assert frames[1] == b2
    assert tail == partial
    let empty = lsp_decode_frames("")?
    assert empty.0.len() == 0
    assert empty.1 == ""
    let only_garbage = lsp_decode_frames("Content-Length: 12\r\n")?
    assert only_garbage.0.len() == 0
    assert only_garbage.1 == "Content-Length: 12\r\n"
}

test "lsp decode accepts case-insensitive and extra headers" {
    let body = "{\"ok\":true}"
    let raw = f"content-length: {body.len()}\r\nContent-Type: application/vscode-jsonrpc; charset=utf-8\r\nX-Extra: 1\r\n\r\n{body}"
    let (frames, tail) = lsp_decode_frames(raw)?
    assert frames.len() == 1
    assert frames[0] == body
    assert tail == ""
    let upper = f"CONTENT-LENGTH: {body.len()}\r\n\r\n{body}"
    let (f2, t2) = lsp_decode_frames(upper)?
    assert f2.len() == 1
    assert f2[0] == body
    assert t2 == ""
    let zero = lsp_decode_frames("Content-Length: 0\r\n\r\n")?
    assert zero.0.len() == 1
    assert zero.0[0] == ""
}

test "lsp decode rejects malformed content length headers" {
    assert lsp_decode_frames("Content-Length: -5\r\n\r\n{}").is_err()
    assert lsp_decode_frames("Content-Length: abc\r\n\r\n{}").is_err()
    assert lsp_decode_frames("Content-Length: \r\n\r\n{}").is_err()
    assert lsp_decode_frames("Content-Length: 16777217\r\n\r\n{}").is_err()
    assert lsp_decode_frames("Content-Length: 99999999999\r\n\r\n{}").is_err()
    assert lsp_decode_frames("Content-Type: x\r\n\r\n{}").is_err()
}

test "lsp json-rpc request builders emit valid json" {
    let init = lsp_build_initialize_req(7, "file:///repo")
    assert json_valid(init)
    assert json_get_i64(init, "id")? == 7
    assert json_get_str(init, "method")? == "initialize"
    assert json_get_str(init, "jsonrpc")? == "2.0"
    assert init.contains("file:///repo")
    let src_text = r#"fn "main"() {}"#
    let open = lsp_build_did_open_notif("file:///repo/a b.mg", "magic", src_text)
    assert json_valid(open)
    assert json_get_str(open, "method")? == "textDocument/didOpen"
    assert open.contains("\"languageId\":\"magic\"")
    assert open.contains("file:///repo/a b.mg")
    assert open.contains("textDocument")
    let hover = lsp_build_hover_req(2, "file:///repo/a.mg", 10, 4)
    assert json_valid(hover)
    assert json_get_str(hover, "method")? == "textDocument/hover"
    assert hover.contains("\"line\":10")
    assert hover.contains("\"character\":4")
    let defn = lsp_build_definition_req(3, "file:///repo/a.mg", 1, 0)
    assert json_valid(defn)
    assert json_get_str(defn, "method")? == "textDocument/definition"
    let refs = lsp_build_references_req(4, "file:///repo/a.mg", 1, 0)
    assert json_valid(refs)
    assert json_get_str(refs, "method")? == "textDocument/references"
}

test "lsp parses publish diagnostics notification" {
    let msg = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///repo/src/a.mg\",\"diagnostics\":[{\"range\":{\"start\":{\"line\":2,\"character\":5},\"end\":{\"line\":2,\"character\":9}},\"severity\":1,\"code\":\"E0101\",\"message\":\"bad type\"},{\"range\":{\"start\":{\"line\":9,\"character\":0},\"end\":{\"line\":9,\"character\":1}},\"severity\":2,\"message\":\"unused\"}]}}"
    let diags = lsp_parse_diagnostics_notif(msg)?
    assert diags.len() == 2
    assert diags[0].file == "/repo/src/a.mg"
    assert diags[0].line == 2
    assert diags[0].col == 5
    assert diags[0].severity == 1
    assert diags[0].code == "E0101"
    assert diags[0].message == "bad type"
    assert diags[1].line == 9
    assert diags[1].severity == 2
    assert diags[1].message == "unused"
    let empty = lsp_parse_diagnostics_notif("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///r/a.mg\",\"diagnostics\":[]}}")?
    assert empty.len() == 0
    assert lsp_parse_diagnostics_notif("not json").is_err()
    assert lsp_parse_diagnostics_notif("{\"jsonrpc\":\"2.0\",\"method\":\"x\"}").is_err()
    assert lsp_parse_diagnostics_notif("{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32600,\"message\":\"invalid request\"}}").is_err()
}

test "lsp parses location response shapes and rpc errors" {
    let single = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"uri\":\"file:///repo/src/a.mg\",\"range\":{\"start\":{\"line\":1,\"character\":3},\"end\":{\"line\":1,\"character\":8}}}}"
    let locs = lsp_parse_locations_resp(single)?
    assert locs.len() == 1
    assert locs[0].file == "/repo/src/a.mg"
    assert locs[0].line == 1
    assert locs[0].col == 3
    assert locs[0].end_line == 1
    assert locs[0].end_col == 8
    let arr = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":[{\"uri\":\"file:///r/a.mg\",\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}}},{\"uri\":\"file:///r/b.mg\",\"range\":{\"start\":{\"line\":4,\"character\":2},\"end\":{\"line\":5,\"character\":0}}}]}"
    let many = lsp_parse_locations_resp(arr)?
    assert many.len() == 2
    assert many[1].file == "/r/b.mg"
    assert many[1].line == 4
    assert many[1].end_line == 5
    let link = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":[{\"originSelectionRange\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}},\"targetUri\":\"file:///r/target.mg\",\"targetRange\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":10,\"character\":0}},\"targetSelectionRange\":{\"start\":{\"line\":6,\"character\":1},\"end\":{\"line\":6,\"character\":4}}}]}"
    let links = lsp_parse_locations_resp(link)?
    assert links.len() == 1
    assert links[0].file == "/r/target.mg"
    assert links[0].line == 6
    assert links[0].col == 1
    let null_res = lsp_parse_locations_resp("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":null}")?
    assert null_res.len() == 0
    let err_resp = lsp_parse_locations_resp("{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32602,\"message\":\"bad position\"}}")
    assert err_resp.is_err()
    assert lsp_parse_locations_resp("garbage").is_err()
}

test "lsp parses hover response shapes and rpc errors" {
    let str_res = lsp_parse_hover_resp("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":\"fn add(a: i64) -> i64\"}")?
    assert str_res.found
    assert str_res.contents == "fn add(a: i64) -> i64"
    let obj_res = lsp_parse_hover_resp("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"contents\":{\"kind\":\"markdown\",\"value\":\"**fn** add\"}}}")?
    assert obj_res.found
    assert obj_res.contents == "**fn** add"
    let arr_res = lsp_parse_hover_resp("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"contents\":[\"line one\",{\"language\":\"magic\",\"value\":\"fn add\"}]}}")?
    assert arr_res.found
    assert arr_res.contents == "line one\n\nfn add"
    let null_res = lsp_parse_hover_resp("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":null}")?
    assert not null_res.found
    assert null_res.contents == ""
    let err_res = lsp_parse_hover_resp("{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32601,\"message\":\"no hover\"}}")
    assert err_res.is_err()
    assert lsp_parse_hover_resp("this is not json").is_err()
}

test "lsp live stdio mock server completes initialize hover and definition exchange" with exec {
    let root_uri = lsp_path_to_uri("/repo")
    let doc_uri = lsp_path_to_uri("/repo/src/a b.mg")
    let f_init = lsp_encode_frame(lsp_build_initialize_req(1, root_uri))
    let f_open = lsp_encode_frame(lsp_build_did_open_notif(doc_uri, "magic", "fn add(a: i64) -> i64 { return a }"))
    let f_hover = lsp_encode_frame(lsp_build_hover_req(2, doc_uri, 0, 3))
    let f_def = lsp_encode_frame(lsp_build_definition_req(3, doc_uri, 0, 3))
    let frames_stdin = f"{f_init}{f_open}{f_hover}{f_def}"
    let init_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{\"hoverProvider\":true,\"definitionProvider\":true,\"referencesProvider\":true}}}"
    let hover_body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"contents\":{\"kind\":\"markdown\",\"value\":\"fn add(a: i64) -> i64\"}}}"
    let def_body = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":[{\"uri\":\"file:///repo/src/a%20b.mg\",\"range\":{\"start\":{\"line\":4,\"character\":0},\"end\":{\"line\":4,\"character\":6}}}]}"
    let resp = f"{lsp_encode_frame(init_body)}{lsp_encode_frame(hover_body)}{lsp_encode_frame(def_body)}"
    let script = f"data=$(cat); if [ -z \"$data\" ]; then echo 'no stdin' >&2; exit 9; fi; printf '%s' '{resp}'"
    let out = lsp_run_stdio_exchange("/bin/sh", ["-c", script], "/tmp", frames_stdin, 5000)?
    assert out.len() == 3
    assert out[0] == init_body
    assert out[1] == hover_body
    assert out[2] == def_body
    let hover = lsp_parse_hover_resp(out[1])?
    assert hover.found
    assert hover.contents == "fn add(a: i64) -> i64"
    let locs = lsp_parse_locations_resp(out[2])?
    assert locs.len() == 1
    assert locs[0].file == "/repo/src/a b.mg"
    assert locs[0].line == 4
    assert locs[0].end_col == 6
}

test "lsp live stdio exchange rejects partial trailing frames" with exec {
    let good_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}"
    let partial = "Content-Length: 40\r\n\r\n{\"jsonrpc\":\"2.0\""
    let script = f"cat >/dev/null; printf '%s' '{lsp_encode_frame(good_body)}{partial}'"
    match lsp_run_stdio_exchange("/bin/sh", ["-c", script], "/tmp", lsp_encode_frame("{}"), 5000) {
        Ok(_v) {
            assert false
        }
        Err(e) {
            assert e.contains("trailing bytes")
        }
    }
}

test "lsp live stdio exchange rejects malformed header and nonzero exit" with exec {
    let bad_header = "cat >/dev/null; printf 'Content-Length: notanumber\\r\\n\\r\\n{}'"
    match lsp_run_stdio_exchange("/bin/sh", ["-c", bad_header], "/tmp", lsp_encode_frame("{}"), 5000) {
        Ok(_v) {
            assert false
        }
        Err(e) {
            assert e.contains("Content-Length")
        }
    }
    let neg_header = "cat >/dev/null; printf 'Content-Length: -12\\r\\n\\r\\n{}'"
    assert lsp_run_stdio_exchange("/bin/sh", ["-c", neg_header], "/tmp", lsp_encode_frame("{}"), 5000).is_err()
    let failing = "cat >/dev/null; echo 'lsp server exploded' >&2; exit 3"
    match lsp_run_stdio_exchange("/bin/sh", ["-c", failing], "/tmp", lsp_encode_frame("{}"), 5000) {
        Ok(_v) {
            assert false
        }
        Err(e) {
            assert e.contains("exited with code 3")
            assert e.contains("lsp server exploded")
        }
    }
}

test "lsp live stdio exchange rejects empty binary and clamps timeout" with exec {
    assert lsp_run_stdio_exchange("", [], "/tmp", "", 5000).is_err()
    assert lsp_run_stdio_exchange("   ", [], "/tmp", "", 5000).is_err()
    let ok_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"contents\":\"ok\"}}"
    let script = f"cat >/dev/null; printf '%s' '{lsp_encode_frame(ok_body)}'"
    let out = lsp_run_stdio_exchange("/bin/sh", ["-c", script], "", lsp_encode_frame("{}"), 1)?
    assert out.len() == 1
    assert out[0] == ok_body
    let hover = lsp_parse_hover_resp(out[0])?
    assert hover.found
    assert hover.contents == "ok"
    let big = lsp_run_stdio_exchange("/bin/sh", ["-c", script], "/tmp", "", 9999999)?
    assert big.len() == 1
}

test "lsp live stdio exchange rejects json-rpc error payloads from server" with exec {
    let err_body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32602,\"message\":\"invalid position\"}}"
    let null_body = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":null}"
    let script = f"cat >/dev/null; printf '%s' '{lsp_encode_frame(err_body)}{lsp_encode_frame(null_body)}'"
    let out = lsp_run_stdio_exchange("/bin/sh", ["-c", script], "/tmp", lsp_encode_frame("{}"), 5000)?
    assert out.len() == 2
    match lsp_parse_hover_resp(out[0]) {
        Ok(_v) {
            assert false
        }
        Err(e) {
            assert e.contains("invalid position")
        }
    }
    assert lsp_parse_locations_resp(out[0]).is_err()
    let hover_null = lsp_parse_hover_resp(out[1])?
    assert not hover_null.found
    let locs_null = lsp_parse_locations_resp(out[1])?
    assert locs_null.len() == 0
}

test "lsp correlate never parses initialize capabilities as a location" {
    let init_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{\"positionEncoding\":\"utf-16\",\"textDocumentSync\":2}}}"
    let hover_body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"contents\":{\"kind\":\"markdown\",\"value\":\"ok\"}}}"
    let init_only = lsp_correlate([init_body], 1)?
    assert init_only == init_body
    let hover = lsp_correlate([init_body, hover_body], 2)?
    assert hover == hover_body
    assert lsp_correlate([init_body], 2).is_err()
    let init_req = lsp_build_initialize_req(1, lsp_path_to_uri("/repo"))
    let init_valid = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{}}}"
    let validated = lsp_validate_initialize([init_valid], 1)?
    assert validated == init_valid
    assert json_get_i64(validated, "id")? == json_get_i64(init_req, "id")?
    assert json_get_str(validated, "method").is_err()
    assert lsp_validate_initialize([hover_body], 1).is_err()
    let bad_init = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}"
    assert lsp_validate_initialize([bad_init], 1).is_err()
    assert lsp_validate_initialize([], 1).is_err()
}

test "lsp correlate skips mismatched response ids" {
    let init_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{}}}"
    let stale = "{\"jsonrpc\":\"2.0\",\"id\":99,\"result\":[{\"uri\":\"file:///stale/a.mg\",\"range\":{\"start\":{\"line\":9,\"character\":9},\"end\":{\"line\":9,\"character\":9}}}]}"
    let want = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":[{\"uri\":\"file:///repo/src/a.mg\",\"range\":{\"start\":{\"line\":1,\"character\":2},\"end\":{\"line\":1,\"character\":5}}}]}"
    let notif = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///repo/src/a.mg\",\"diagnostics\":[]}}"
    let picked = lsp_correlate([init_body, stale, notif, want], 2)?
    assert picked == want
    let locs = lsp_parse_locations_resp(picked)?
    assert locs.len() == 1
    assert locs[0].file == "/repo/src/a.mg"
    assert locs[0].line == 1
    assert locs[0].col == 2
    let missing = lsp_correlate([init_body, stale, notif], 2)
    assert missing.is_err()
    match missing {
        Ok(_v) {
            assert false
        }
        Err(e) {
            assert e.contains("no response matching id 2")
            assert e.contains("3 skipped frames")
        }
    }
}

test "lsp rpc errors propagate instead of empty results" {
    let init_err = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32600,\"message\":\"invalid initialize\"}}"
    match lsp_correlate([init_err], 1) {
        Ok(_v) {
            assert false
        }
        Err(e) {
            assert e.contains("rpc error")
            assert e.contains("invalid initialize")
        }
    }
    assert lsp_validate_initialize([init_err], 1).is_err()
    let hover_err = "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32602,\"message\":\"bad position\"}}"
    let init_ok = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{}}}"
    match lsp_correlate([init_ok, hover_err], 2) {
        Ok(_v) {
            assert false
        }
        Err(e) {
            assert e.contains("bad position")
        }
    }
    let locs_err = lsp_correlate([init_ok, hover_err], 2)
    assert locs_err.is_err()
}

test "lsp correlate diagnostics matches target document uri" {
    let doc_uri = lsp_path_to_uri("/repo/src/a.mg")
    assert doc_uri == "file:///repo/src/a.mg"
    let other = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///repo/src/other.mg\",\"diagnostics\":[{\"range\":{\"start\":{\"line\":7,\"character\":0},\"end\":{\"line\":7,\"character\":1}},\"severity\":1,\"message\":\"not my file\"}]}}"
    let mine = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///repo/src/a.mg\",\"diagnostics\":[{\"range\":{\"start\":{\"line\":3,\"character\":4},\"end\":{\"line\":3,\"character\":8}},\"severity\":1,\"code\":\"E0200\",\"message\":\"mine\"}]}}"
    let init_ok = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{}}}"
    let diags = lsp_correlate_diagnostics([init_ok, other, mine], doc_uri)?
    assert diags.len() == 1
    assert diags[0].file == "/repo/src/a.mg"
    assert diags[0].line == 3
    assert diags[0].col == 4
    assert diags[0].message == "mine"
    assert lsp_correlate_diagnostics([init_ok, other], doc_uri).is_err()
    let empty_mine = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///repo/src/a.mg\",\"diagnostics\":[]}}"
    let cleared = lsp_correlate_diagnostics([other, empty_mine], doc_uri)?
    assert cleared.len() == 0
}

test "lsp initialized notification validates json" {
    let notif = lsp_send_initialized_notif()
    assert json_valid(notif)
    assert json_get_str(notif, "method")? == "initialized"
    assert json_get_str(notif, "jsonrpc")? == "2.0"
    assert json_get_raw(notif, "id").is_err()
}

test "lsp live stdio exchange validates handshake order and failures" with exec {
    let root_uri = lsp_path_to_uri("/repo")
    let doc_uri = lsp_path_to_uri("/repo/src/a.mg")
    let stdin_text = f"{lsp_encode_frame(lsp_build_initialize_req(1, root_uri))}{lsp_encode_frame(lsp_send_initialized_notif())}{lsp_encode_frame(lsp_build_hover_req(2, doc_uri, 0, 1))}"
    let init_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{\"hoverProvider\":true}}}"
    let hover_body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"contents\":\"fn add\"}}"
    let ok_script = f"cat >/dev/null; printf '%s' '{lsp_encode_frame(init_body)}{lsp_encode_frame(hover_body)}'"
    let frames = lsp_run_protocol_exchange("/bin/sh", ["-c", ok_script], "/tmp", stdin_text, 5000, "ir")?
    assert frames.len() == 2
    let init_valid = lsp_validate_initialize(frames, 1)?
    assert init_valid == init_body
    let hover = lsp_parse_hover_resp(lsp_correlate(frames, 2)?)?
    assert hover.found
    assert hover.contents == "fn add"
    let err_init = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32600,\"message\":\"initialize rejected\"}}"
    let err_script = f"cat >/dev/null; printf '%s' '{lsp_encode_frame(err_init)}{lsp_encode_frame(hover_body)}'"
    match lsp_run_protocol_exchange("/bin/sh", ["-c", err_script], "/tmp", stdin_text, 5000, "ir") {
        Ok(_v) {
            assert false
        }
        Err(e) {
            assert e.contains("initialize rejected")
        }
    }
    let one_script = f"cat >/dev/null; printf '%s' '{lsp_encode_frame(init_body)}'"
    let one_ver = lsp_run_protocol_exchange("/bin/sh", ["-c", one_script], "/tmp", stdin_text, 5000, "ir")?
    assert one_ver.len() == 1
    let other_body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"capabilities\":{}}}"
    let other_script = f"cat >/dev/null; printf '%s' '{lsp_encode_frame(other_body)}'"
    let id_only = lsp_run_protocol_exchange("/bin/sh", ["-c", other_script], "/tmp", stdin_text, 5000, "r")?
    assert id_only.len() == 1
    assert lsp_run_protocol_exchange("/bin/sh", ["-c", other_script], "/tmp", stdin_text, 5000, "i").is_err()
    let null_init = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}"
    let null_script = f"cat >/dev/null; printf '%s' '{lsp_encode_frame(null_init)}'"
    assert lsp_run_protocol_exchange("/bin/sh", ["-c", null_script], "/tmp", stdin_text, 5000, "ir").is_err()
}

test "background job tools dispatch cleanly through execute_tool_batch_with_jobs and cleanup on exit" with fs, exec, env, fake_clock(1000), async, rand {
    let dir = f"/tmp/mage_test_bg_dispatch_{rand_u64()}"
    let spill = f"{dir}/.mage/spill"
    fs_mkdir_all(spill)?
    let coord = coordinator_new(1000, 10, 1, 1, 1)?
    let mut known: Map<str, str> = {}
    let mut job_reg = job_registry_new(f"{dir}/.mage/jobs")

    let start_calls = [ToolCall(id: "j1", name: "job_start", input_json: "{\"cmd\":\"echo bg_hello; sleep 30\",\"timeout_ms\":60000}")]
    let out1 = execute_tool_batch_with_jobs(dir, spill, 1, start_calls, [], true, coord, mut known, mut job_reg, false, true, 0, 0)
    assert out1.len() == 1
    assert out1[0].ok
    assert out1[0].output.contains("job_id=job_")
    assert out1[0].output.contains("status=running")
    let spawned_id = job_reg.jobs[0].id

    let _ = exec_run("/bin/sleep", ["0.05"], "", 1000)

    let inspect_calls = [
        ToolCall(id: "j2", name: "job_logs", input_json: "{\"job_id\":\"" + spawned_id + "\",\"tail_lines\":10}"),
        ToolCall(id: "j3", name: "job_list", input_json: "{}"),
        ToolCall(id: "j4", name: "job_kill", input_json: "{\"job_id\":\"" + spawned_id + "\"}")
    ]
    let out2 = execute_tool_batch_with_jobs(dir, spill, 2, inspect_calls, [], true, coord, mut known, mut job_reg, false, true, 0, 0)
    assert out2.len() == 3
    assert out2[0].ok
    assert out2[0].output.contains("bg_hello")
    assert out2[1].ok
    assert out2[1].output.contains(spawned_id)
    assert out2[2].ok
    assert out2[2].output.contains("status=killed")

    assert job_cleanup_all(mut job_reg) == 0
}

fn mcp_test_http_server(srv: i64) needs { net, async } {
    let mut i = 0
    while i < 10 {
        let conn = http_accept(srv).unwrap_or(0)
        if conn > 0 {
            let path = http_req_path(conn)
            let body = http_req_body(conn)
            if path == "/shutdown" {
                let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
                break
            }
            let mut resp = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2024-11-05\"}}"
            if body.contains("tools/list") {
                resp = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"add\",\"description\":\"Add numbers\",\"inputSchema\":{\"type\":\"object\"}},{\"name\":\"ping\",\"description\":\"Ping\"}]}}"
            }
            if body.contains("tools/call") {
                resp = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"sum=7\"}]}}"
            }
            let _ = http_respond(conn, 200, "application/json", resp)
        }
        i = i + 1
    }
}

fn mcp_test_http_404(srv: i64) needs { net, async } {
    let mut i = 0
    while i < 10 {
        let conn = http_accept(srv).unwrap_or(0)
        if conn > 0 {
            let path = http_req_path(conn)
            let _ = http_req_body(conn)
            if path == "/shutdown" {
                let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
                break
            }
            let _ = http_respond(conn, 404, "application/json", "{\"error\":\"nope\"}")
        }
        i = i + 1
    }
}

fn mcp_test_stdio_script() -> str {
    return "while IFS= read -r l; do case \"$l\" in *\\\"id\\\":1,*) echo '{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2024-11-05\"}}';; *\\\"id\\\":2,*) echo '{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"echo\",\"description\":\"Echo text\",\"inputSchema\":{\"type\":\"object\"}}]}}';; *\\\"id\\\":3,*) echo '{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"hi from stdio\"}]}}';; esac; done"
}

fn mcp_test_client_info() -> (str, str) {
    let pair = mcp_parse_qualified_name("mcp__fs__read_file").unwrap_or(("", ""))
    return pair
}

test "qualified name parsing" {
    let ok = mcp_test_client_info()
    assert ok.0 == "fs"
    assert ok.1 == "read_file"
    let nested = mcp_parse_qualified_name("mcp__srv__a__b").unwrap_or(("", ""))
    assert nested.0 == "srv"
    assert nested.1 == "a__b"
    assert mcp_parse_qualified_name("bad").is_err()
    assert mcp_parse_qualified_name("mcp__").is_err()
    assert mcp_parse_qualified_name("mcp__srv").is_err()
    assert mcp_parse_qualified_name("mcp__only__").is_err()
    assert mcp_parse_qualified_name("other__srv__tool").is_err()
}

test "build initialize request" {
    let req = mcp_build_initialize_req(7)
    assert json_valid(req)
    assert json_get_i64(req, "id").unwrap_or(-1) == 7
    assert json_get_str(req, "method").unwrap_or("") == "initialize"
    assert json_get_str(req, "jsonrpc").unwrap_or("") == "2.0"
    assert req.contains("protocolVersion")
}

test "build list tools request" {
    let req = mcp_build_list_tools_req(9)
    assert json_valid(req)
    assert json_get_i64(req, "id").unwrap_or(-1) == 9
    assert json_get_str(req, "method").unwrap_or("") == "tools/list"
}

test "build call tool request" {
    let req = mcp_build_call_tool_req(11, "read_file", "{\"path\":\"/tmp/x\"}")
    assert json_valid(req)
    assert json_get_i64(req, "id").unwrap_or(-1) == 11
    assert json_get_str(req, "method").unwrap_or("") == "tools/call"
    assert req.contains("read_file")
    assert req.contains("/tmp/x")
    let empty = mcp_build_call_tool_req(12, "noop", "")
    assert json_valid(empty)
    assert empty.contains("\"arguments\":{}")
    let weird = mcp_build_call_tool_req(13, "a\"b", "not json")
    assert json_valid(weird)
}

test "parse servers toml stdio and http" {
    let toml = "[mcp.fs]\ntransport = \"stdio\"\ncmd = \"npx\"\nargs = [\"-y\", \"@modelcontextprotocol/server-filesystem\", \"/tmp\"]\ntimeout_ms = 5000\n\n[mcp.fs.env]\nNODE_ENV = \"production\"\n\n[mcp.remote]\nurl = \"http://127.0.0.1:9000/mcp\"\n"
    let servers = mcp_parse_servers_toml(toml).unwrap_or([])
    assert servers.len() == 2
    assert servers[0].name == "fs"
    assert servers[0].transport == "stdio"
    assert servers[0].cmd == "npx"
    assert servers[0].args.len() == 3
    assert servers[0].args[0] == "-y"
    assert servers[0].args[2] == "/tmp"
    assert servers[0].timeout_ms == 5000
    assert servers[0].env.get("NODE_ENV").unwrap_or("") == "production"
    assert servers[1].name == "remote"
    assert servers[1].transport == "http"
    assert servers[1].url == "http://127.0.0.1:9000/mcp"
    assert servers[1].timeout_ms == 30000
}

test "infer transport when omitted" {
    let toml = "[mcp.a]\ncmd = \"/bin/sh\"\n\n[mcp.b]\nurl = \"http://127.0.0.1:1/x\"\n"
    let servers = mcp_parse_servers_toml(toml).unwrap_or([])
    assert servers.len() == 2
    assert servers[0].transport == "stdio"
    assert servers[1].transport == "http"
}

test "reject invalid server configs" {
    assert mcp_parse_servers_toml("[mcp.bad]\ntransport = \"grpc\"\ncmd = \"x\"\n").is_err()
    assert mcp_parse_servers_toml("[mcp.notransport]\n").is_err()
    assert mcp_parse_servers_toml("[mcp.stdio]\ntransport = \"stdio\"\n").is_err()
    assert mcp_parse_servers_toml("[mcp.http]\ntransport = \"http\"\n").is_err()
    assert mcp_parse_servers_toml("[mcp.]\ncmd = \"x\"\n").is_err()
    assert mcp_parse_servers_toml("[mcp..env]\nA = \"b\"\n").is_err()
    let empty: [McpServerConfig] = mcp_parse_servers_toml("").unwrap_or([])
    assert empty.len() == 0
}

test "parse tools list response" {
    let resp = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"read_file\",\"description\":\"Read a file\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}},{\"name\":\"ping\",\"description\":\"Ping server\"}]}}"
    let tools: [McpToolSpec] = mcp_parse_tools_list("fs", resp).unwrap_or([])
    assert tools.len() == 2
    assert tools[0].server_name == "fs"
    assert tools[0].name == "read_file"
    assert tools[0].qualified_name == "mcp__fs__read_file"
    assert tools[0].description == "Read a file"
    assert tools[0].input_schema_json.contains("properties")
    assert tools[1].qualified_name == "mcp__fs__ping"
    assert tools[1].input_schema_json == "{}"
    assert mcp_parse_tools_list("fs", "{not json").is_err()
    let err_resp = "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}"
    assert mcp_parse_tools_list("fs", err_resp).is_err()
}

test "parse call result success and error" {
    let ok_resp = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"line one\"},{\"type\":\"image\",\"data\":\"zzz\"},{\"type\":\"text\",\"text\":\"line two\"}]}}"
    let fallback = McpCallResult(ok: false, is_error: true, text: "", raw_json: "", elapsed_ms: 0)
    let r = mcp_parse_call_result(ok_resp, 12).unwrap_or(fallback)
    assert r.ok
    assert not r.is_error
    assert r.text == "line one\nline two"
    assert r.elapsed_ms == 12
    assert r.raw_json == ok_resp
    let err_resp = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"boom\"}],\"isError\":true}}"
    let e = mcp_parse_call_result(err_resp, 4).unwrap_or(fallback)
    assert e.is_error
    assert not e.ok
    assert e.text == "boom"
    let rpc_err = "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32000,\"message\":\"fail\"}}"
    assert mcp_parse_call_result(rpc_err, 1).is_err()
    assert mcp_parse_call_result("nope", 1).is_err()
}

test "live stdio mcp server via sh" with exec, net, async, fake_clock(1000) {
    let env: Map<str, str> = {}
    let script = mcp_test_stdio_script()
    let mut args: [str] = []
    args.push("-c")
    args.push(script)
    let cfg = McpServerConfig(name: "shsrv", transport: "stdio", cmd: "/bin/sh", args: args, url: "", env: env, timeout_ms: 8000)
    let tools: [McpToolSpec] = mcp_discover_tools(cfg).unwrap_or([])
    assert tools.len() == 1
    assert tools[0].name == "echo"
    assert tools[0].qualified_name == "mcp__shsrv__echo"
    assert tools[0].description == "Echo text"
    assert tools[0].input_schema_json.contains("object")
    let fallback = McpCallResult(ok: false, is_error: true, text: "", raw_json: "", elapsed_ms: 0)
    let res = mcp_call_tool(cfg, "echo", "{\"text\":\"hey\"}").unwrap_or(fallback)
    assert res.ok
    assert res.text == "hi from stdio"
    assert res.elapsed_ms >= 0
}

test "live stdio server failing exit code" with exec, net, async, fake_clock(1000) {
    let env: Map<str, str> = {}
    let mut args: [str] = []
    args.push("-c")
    args.push("echo bad >&2; exit 3")
    let cfg = McpServerConfig(name: "failsrv", transport: "stdio", cmd: "/bin/sh", args: args, url: "", env: env, timeout_ms: 4000)
    assert mcp_discover_tools(cfg).is_err()
    assert mcp_call_tool(cfg, "any", "{}").is_err()
}

test "live stdio server missing response id" with exec, net, async, fake_clock(1000) {
    let env: Map<str, str> = {}
    let mut args: [str] = []
    args.push("-c")
    args.push("cat > /dev/null; echo '{\"jsonrpc\":\"2.0\",\"id\":99,\"result\":{}}'")
    let cfg = McpServerConfig(name: "wrongid", transport: "stdio", cmd: "/bin/sh", args: args, url: "", env: env, timeout_ms: 4000)
    assert mcp_discover_tools(cfg).is_err()
}

test "live http mcp server" with exec, net, async, fake_clock(1000) {
    let srv = http_listen("127.0.0.1:0").unwrap_or(0)
    defer http_close(srv)
    let port = http_local_port(srv).unwrap_or(0)
    assert port > 0
    scope {
        spawn mcp_test_http_server(srv)
        let env: Map<str, str> = {}
        let cfg = McpServerConfig(name: "livehttp", transport: "http", cmd: "", args: [], url: f"http://127.0.0.1:{port}/mcp", env: env, timeout_ms: 8000)
        let tools: [McpToolSpec] = mcp_discover_tools(cfg).unwrap_or([])
        assert tools.len() == 2
        assert tools[0].name == "add"
        assert tools[0].qualified_name == "mcp__livehttp__add"
        assert tools[0].description == "Add numbers"
        assert tools[0].input_schema_json.contains("object")
        assert tools[1].name == "ping"
        assert tools[1].input_schema_json == "{}"
        let fallback = McpCallResult(ok: false, is_error: true, text: "", raw_json: "", elapsed_ms: 0)
        let res = mcp_call_tool(cfg, "add", "{\"a\":3,\"b\":4}").unwrap_or(fallback)
        assert res.ok
        assert res.text == "sum=7"
        assert res.elapsed_ms >= 0
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
}

test "http transport reports bad status" with exec, net, async, fake_clock(1000) {
    let srv = http_listen("127.0.0.1:0").unwrap_or(0)
    defer http_close(srv)
    let port = http_local_port(srv).unwrap_or(0)
    assert port > 0
    scope {
        spawn mcp_test_http_404(srv)
        let env: Map<str, str> = {}
        let cfg = McpServerConfig(name: "badhttp", transport: "http", cmd: "", args: [], url: f"http://127.0.0.1:{port}/mcp", env: env, timeout_ms: 5000)
        assert mcp_discover_tools(cfg).is_err()
        assert mcp_call_tool(cfg, "x", "{}").is_err()
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
}

test "unsupported transport is rejected" with exec, net, async, fake_clock(1000) {
    let env: Map<str, str> = {}
    let cfg = McpServerConfig(name: "x", transport: "stdio2", cmd: "", args: [], url: "", env: env, timeout_ms: 1000)
    assert mcp_discover_tools(cfg).is_err()
    assert mcp_call_tool(cfg, "tool", "{}").is_err()
}

fn mcp_test_http_session_server(srv: i64) needs { net, async } {
    let mut i = 0
    let mut saw_initialized = false
    while i < 12 {
        let conn = http_accept(srv).unwrap_or(0)
        if conn > 0 {
            let path = http_req_path(conn)
            let body = http_req_body(conn)
            if path == "/shutdown" {
                let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
                break
            }
            if body.contains("notifications/initialized") {
                saw_initialized = true
                let _ = http_respond(conn, 202, "application/json", "{}")
            } else if body.contains("initialize") {
                let mut hdrs: Map<str, str> = {}
                hdrs.set("Content-Type", "application/json")
                hdrs.set("Mcp-Session-Id", "sess-42")
                let payload = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{\"tools\":{}}}}"
                let _ = http_respond_full(conn, 200, hdrs, str_to_bytes(payload))
            } else if body.contains("tools/list") {
                let sid = http_req_header(conn, "mcp-session-id")
                if saw_initialized and sid == "sess-42" {
                    let _ = http_respond(conn, 200, "application/json", "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"add\",\"description\":\"Add numbers\",\"inputSchema\":{\"type\":\"object\"}}]}}")
                } else {
                    let _ = http_respond(conn, 400, "application/json", "{\"error\":\"missing handshake or session\"}")
                }
            } else if body.contains("tools/call") {
                let sid = http_req_header(conn, "mcp-session-id")
                if saw_initialized and sid == "sess-42" {
                    let _ = http_respond(conn, 200, "application/json", "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"sum=7\"}]}}")
                } else {
                    let _ = http_respond(conn, 400, "application/json", "{\"error\":\"missing handshake or session\"}")
                }
            } else {
                let _ = http_respond(conn, 400, "application/json", "{\"error\":\"unexpected request\"}")
            }
        }
        i = i + 1
    }
}

fn mcp_test_http_init_error_server(srv: i64) needs { net, async } {
    let mut i = 0
    while i < 12 {
        let conn = http_accept(srv).unwrap_or(0)
        if conn > 0 {
            let path = http_req_path(conn)
            let body = http_req_body(conn)
            if path == "/shutdown" {
                let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
                break
            }
            if body.contains("initialize") {
                let _ = http_respond(conn, 200, "application/json", "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32600,\"message\":\"initialize rejected\"}}")
            } else {
                let _ = http_respond(conn, 200, "application/json", "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"add\"}]}}")
            }
        }
        i = i + 1
    }
}

fn mcp_test_stdio_init_error_script() -> str {
    return "while IFS= read -r l; do case \"$l\" in *\\\"id\\\":1,*) echo '{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32600,\"message\":\"init rejected\"}}';; *\\\"id\\\":3,*) echo '{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"should never be used\"}]}}';; *\\\"id\\\":2,*) echo '{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"echo\"}]}}';; esac; done"
}

test "validate initialize response rejects rpc errors and gaps" {
    let ok = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{}}}"
    let validated = mcp_validate_initialize_json("srv", ok)?
    assert validated == ok
    let rpc_err = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32600,\"message\":\"nope\"}}"
    assert mcp_validate_initialize_json("srv", rpc_err).is_err()
    let missing = "{\"jsonrpc\":\"2.0\",\"id\":1}"
    assert mcp_validate_initialize_json("srv", missing).is_err()
    let scalar = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}"
    assert mcp_validate_initialize_json("srv", scalar).is_err()
    assert mcp_validate_initialize_json("srv", "not json").is_err()
    assert mcp_validate_initialize_json("srv", "").is_err()
    let notif = mcp_build_initialized_notif()
    assert json_valid(notif)
    assert json_get_str(notif, "method")? == "notifications/initialized"
    assert json_get_str(notif, "jsonrpc")? == "2.0"
    assert json_get_raw(notif, "id").is_err()
}

test "stdio initialize rpc error fails closed despite later tool result" with exec, net, async, fake_clock(1000) {
    let env: Map<str, str> = {}
    let mut args: [str] = []
    args.push("-c")
    args.push(mcp_test_stdio_init_error_script())
    let cfg = McpServerConfig(name: "badinit", transport: "stdio", cmd: "/bin/sh", args: args, url: "", env: env, timeout_ms: 8000)
    let discover = mcp_discover_tools(cfg)
    assert discover.is_err()
    match discover {
        Ok(_v) {
            assert false
        }
        Err(e) {
            assert e.contains("init rejected")
        }
    }
    let call = mcp_call_tool(cfg, "echo", "{}")
    assert call.is_err()
    match call {
        Ok(_v) {
            assert false
        }
        Err(e) {
            assert e.contains("init rejected")
        }
    }
}

test "http mcp preserves session id and sends notifications initialized" with exec, net, async, fake_clock(1000) {
    let srv = http_listen("127.0.0.1:0").unwrap_or(0)
    defer http_close(srv)
    let port = http_local_port(srv).unwrap_or(0)
    assert port > 0
    scope {
        spawn mcp_test_http_session_server(srv)
        let env: Map<str, str> = {}
        let cfg = McpServerConfig(name: "sesshttp", transport: "http", cmd: "", args: [], url: f"http://127.0.0.1:{port}/mcp", env: env, timeout_ms: 8000)
        let tools: [McpToolSpec] = mcp_discover_tools(cfg).unwrap_or([])
        assert tools.len() == 1
        assert tools[0].name == "add"
        assert tools[0].qualified_name == "mcp__sesshttp__add"
        let fallback = McpCallResult(ok: false, is_error: true, text: "", raw_json: "", elapsed_ms: 0)
        let res = mcp_call_tool(cfg, "add", "{\"a\":3,\"b\":4}").unwrap_or(fallback)
        assert res.ok
        assert res.text == "sum=7"
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
}

test "http initialize rpc error fails closed" with exec, net, async, fake_clock(1000) {
    let srv = http_listen("127.0.0.1:0").unwrap_or(0)
    defer http_close(srv)
    let port = http_local_port(srv).unwrap_or(0)
    assert port > 0
    scope {
        spawn mcp_test_http_init_error_server(srv)
        let env: Map<str, str> = {}
        let cfg = McpServerConfig(name: "badhttpinit", transport: "http", cmd: "", args: [], url: f"http://127.0.0.1:{port}/mcp", env: env, timeout_ms: 8000)
        let discover = mcp_discover_tools(cfg)
        assert discover.is_err()
        match discover {
            Ok(_v) {
                assert false
            }
            Err(e) {
                assert e.contains("initialize rejected")
            }
        }
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
}

test "oauth discovers claude credentials, codex auth, pi auth, and detects expiry" with fs, env, fake_clock(1000), exec, rand {
    let tag = f"{rand_u64()}"
    let root = f"/tmp/mage_oauth_test_{tag}"
    fs_mkdir_all(f"{root}/.claude")?
    fs_mkdir_all(f"{root}/.codex")?
    fs_mkdir_all(f"{root}/.pi/agent")?

    fs_write_text(
        f"{root}/.claude/.credentials.json",
        r#"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-mock-token","expiresAt":9999999999000}}"#
    )?
    let anth = discover_anthropic_oauth_in(root, 1700000000000, false)
    assert anth.token == "sk-ant-oat01-mock-token"
    assert anth.source == "file:~/.claude/.credentials.json"
    assert anth.is_oauth
    assert not anth.expired

    let anth_exp = discover_anthropic_oauth_in(root, 9999999999500, false)
    assert anth_exp.token == ""
    assert anth_exp.expired
    assert anth_exp.source == "file:~/.claude/.credentials.json"

    fs_write_text(
        f"{root}/.codex/auth.json",
        r#"{"tokens":{"access_token":"codex-jwt-mock","account_id":"acct_12345"}}"#
    )?
    let codex = discover_codex_oauth_in(root, 1700000000000, false)
    assert codex.token == "codex-jwt-mock"
    assert codex.account_id == "acct_12345"
    assert codex.source == "file:~/.codex/auth.json"
    assert not codex.expired

    assert discover_default_subscription_in(root, 1700000000000, false) == "openai_codex"

    let pi_root = f"/tmp/mage_oauth_pi_test_{tag}"
    fs_mkdir_all(f"{pi_root}/.pi/agent")?
    fs_write_text(
        f"{pi_root}/.pi/agent/auth.json",
        r#"{"openai-codex":{"type":"oauth","access":"pi-codex-tok","accountId":"acct_pi","expires":9999999999000},"anthropic":{"type":"oauth","access":"sk-ant-oat01-pi","expires":9999999999000},"github-copilot":{"type":"oauth","access":"ghu_mock_copilot","expires":9999999999000}}"#
    )?
    let pc = discover_codex_oauth_in(pi_root, 1700000000000, false)
    assert pc.token == "pi-codex-tok"
    assert pc.account_id == "acct_pi"
    let pa = discover_anthropic_oauth_in(pi_root, 1700000000000, false)
    assert pa.token == "sk-ant-oat01-pi"
    let pg = discover_copilot_oauth_in(pi_root, 1700000000000, false)
    assert pg.token == "ghu_mock_copilot"
    let pg_exp = discover_copilot_oauth_in(pi_root, 9999999999500, false)
    assert pg_exp.token == ""
    assert pg_exp.expired

    let _ = exec_run("rm", ["-rf", root, pi_root], "/tmp", 5000)
}

test "CLAUDE_CODE_OAUTH_TOKEN discovery rejects metered Anthropic keys" with fs {
    let metered = discover_anthropic_oauth_with_env_token("", 1000, "sk-ant-api03-metered-mock")
    assert metered.token == ""
    assert metered.source == ""
    assert not metered.is_oauth

    let oauth = discover_anthropic_oauth_with_env_token("", 1000, " sk-ant-oat01-oauth-mock ")
    assert oauth.token == "sk-ant-oat01-oauth-mock"
    assert oauth.source == "env:CLAUDE_CODE_OAUTH_TOKEN"
    assert oauth.is_oauth
}

test "Claude and Pi OAuth discovery skip metered and invalid Anthropic credentials" with fs, env, exec, rand {
    let root = f"/tmp/mage_oauth_invalid_{rand_u64()}"
    fs_mkdir_all(f"{root}/.claude")?
    fs_mkdir_all(f"{root}/.pi/agent")?
    let claude = f"{root}/.claude/.credentials.json"
    let pi = f"{root}/.pi/agent/auth.json"
    for token in ["sk-ant-api03-metered-mock", "invalid-oauth-mock"] {
        fs_write_text(claude, "{\"claudeAiOauth\":{\"accessToken\":\"" + token + "\",\"expiresAt\":500}}")?
        fs_write_text(pi, "{\"anthropic\":{\"type\":\"oauth\",\"access\":\"" + token + "\",\"expires\":500}}")?
        for now in [100, 1000] {
            let cred = discover_anthropic_oauth_in(root, now, false)
            assert cred.token == ""
            assert cred.source == ""
            assert not cred.is_oauth
            assert not cred.expired
            assert discover_default_subscription_in(root, now, false) == ""
        }
    }
    fs_write_text(pi, r#"{"anthropic":{"type":"oauth","access":"sk-ant-oat01-pi-fallback","expires":500}}"#)?
    let fallback = discover_anthropic_oauth_with_env_token(root, 100, "sk-ant-api03-env-mock")
    assert fallback.token == "sk-ant-oat01-pi-fallback"
    assert fallback.source == "file:~/.pi/agent/auth.json"
    let _ = exec_run("rm", ["-rf", root], "/tmp", 5000)
}

test "openai_codex and github_copilot config routes, endpoints, and codex responses payload" {
    let cfg = parse_config_toml("[routes.codex]\nprotocol = \"openai_codex\"\nmodel = \"gpt-5.4\"\n\n[routes.copilot]\nprotocol = \"github_copilot\"\nmodel = \"gpt-4.1\"\n")?
    let cr = resolve_role_route(cfg, "worker", "codex")
    assert cr.protocol == "openai_codex"
    assert cr.provider == "openai-codex"
    assert cr.billing_mode == "subscription"
    assert cr.base_url == "https://chatgpt.com/backend-api/codex/responses"
    assert adapter_endpoint("openai_codex", cr.base_url, cr.model) == "https://chatgpt.com/backend-api/codex/responses"

    let cpr = resolve_role_route(cfg, "worker", "copilot")
    assert cpr.protocol == "github_copilot"
    assert cpr.provider == "github-copilot"
    assert cpr.billing_mode == "subscription"
    assert cpr.base_url == "https://api.githubcopilot.com/chat/completions"

    let req = TurnRequest(
        system_prompt: "be concise",
        messages: [CanonicalMessage(role: "user", content: "say ok", tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: 1024,
        timeout_ms: 5000,
        stream: false,
        provider_ignore: [],
        workdir: "."
    )
    let body = build_adapter_request_body(cr, req)?
    assert body.contains("\"store\":false")
    assert body.contains("\"stream\":true")
    assert not body.contains("\"max_output_tokens\"")
    assert body.contains("\"instructions\":\"be concise\"")

    let sse = "event: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"hello codex\"}]}}\n\nevent: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"hello codex\"}]}],\"usage\":{\"input_tokens\":10,\"output_tokens\":4}}}\n\n"
    let parsed = parse_adapter_response_body("openai_codex", "openai-codex", "gpt-5.4", sse, 50)?
    assert parsed.protocol == "openai_codex"
    assert parsed.assistant_text == "hello codex"
    assert parsed.was_streamed
    assert parsed.usage.output_tokens == 4
}

priv fn mock_codex_sse_server(srv: i64, report_ch: chan<str>) needs { net, async, clock } {
    let conn = match http_accept(srv) {
        Ok(c) => c
        Err(_) => return
    }
    let auth_hdr = http_req_header(conn, "authorization")
    let acct_hdr = http_req_header(conn, "chatgpt-account-id")
    let body = http_req_body(conn)
    let _ = http_stream_start(conn, 200, "text/event-stream")
    sleep_ms(50)
    let _ = http_stream_write(conn, "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"pong\"}\n\n")
    sleep_ms(30)
    let _ = http_stream_write(conn, "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"pong\"}]}],\"usage\":{\"input_tokens\":12,\"output_tokens\":3}}}\n\n")
    http_stream_end(conn)
    let has_store_false = body.contains("\"store\":false")
    send(report_ch, f"auth={auth_hdr}|acct={acct_hdr}|store_false={has_store_false}")
}

priv fn mock_anthropic_oauth_server(srv: i64, report_ch: chan<str>) needs { net, async, clock } {
    let conn = match http_accept(srv) {
        Ok(c) => c
        Err(_) => return
    }
    let auth_hdr = http_req_header(conn, "authorization")
    let beta_hdr = http_req_header(conn, "anthropic-beta")
    let xkey_hdr = http_req_header(conn, "x-api-key")
    let _ = http_stream_start(conn, 200, "text/event-stream")
    sleep_ms(40)
    let _ = http_stream_write(conn, "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":15}}}\n\n")
    let _ = http_stream_write(conn, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n")
    let _ = http_stream_write(conn, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"claude ok\"}}\n\n")
    let _ = http_stream_write(conn, "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n")
    let _ = http_stream_write(conn, "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n")
    let _ = http_stream_write(conn, "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
    http_stream_end(conn)
    send(report_ch, f"auth={auth_hdr}|beta={beta_hdr}|xkey={xkey_hdr}")
}

priv fn oauth_uninit_res() -> Result<TurnResult, ProviderError> {
    return Err(ProviderError(
        kind: "uninit",
        http_status: 0,
        retry_after_ms: 0,
        confirmed_pre_gen: false,
        request_bytes: 0,
        start_ms: 0,
        end_ms: 0,
        provider_name: "",
        message: "uninit"
    ))
}

test "openai_codex streams live Responses SSE with Bearer and ChatGPT-Account-ID headers" with net, fake_clock(1000), async {
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = ModelRoute(
        name: "codex_live",
        protocol: "openai_codex",
        provider: "openai-codex",
        model: "gpt-5.4",
        base_url: f"http://127.0.0.1:{port}/backend-api/codex/responses",
        api_key_env: "OPENAI_CODEX_ACCESS_TOKEN",
        billing_mode: "subscription",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 5000
    )
    let req = TurnRequest(
        system_prompt: "ping test",
        messages: [CanonicalMessage(role: "user", content: "ping", tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: 1024,
        timeout_ms: 5000,
        stream: true,
        provider_ignore: [],
        workdir: "."
    )
    let payload = build_adapter_request_body(route, req)?
    let mut res = oauth_uninit_res()
    scope {
        spawn mock_codex_sse_server(srv, ch)
        res = call_http_adapter_with_account(route, req, "tok_codex_live", "acct_sub_99", payload, 5000, now_ms())
    }
    let rep = recv(ch)
    let r = res?
    assert r.protocol == "openai_codex"
    assert r.assistant_text == "pong"
    assert r.was_streamed
    assert r.usage.input_tokens == 12
    assert r.usage.output_tokens == 3
    assert rep.contains("auth=Bearer tok_codex_live")
    assert rep.contains("acct=acct_sub_99")
    assert rep.contains("store_false=true")
}

test "anthropic_messages OAuth token sends Bearer and oauth beta header without x-api-key" with net, fake_clock(2000), async {
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = ModelRoute(
        name: "claude_oauth_live",
        protocol: "anthropic_messages",
        provider: "anthropic",
        model: "claude-sonnet-4-6",
        base_url: f"http://127.0.0.1:{port}/v1/messages",
        api_key_env: "ANTHROPIC_API_KEY",
        billing_mode: "subscription",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 5000
    )
    let req = TurnRequest(
        system_prompt: "ping test",
        messages: [CanonicalMessage(role: "user", content: "ping", tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: 1024,
        timeout_ms: 5000,
        stream: true,
        provider_ignore: [],
        workdir: "."
    )
    let payload = build_adapter_request_body(route, req)?
    let mut res = oauth_uninit_res()
    scope {
        spawn mock_anthropic_oauth_server(srv, ch)
        res = call_http_adapter_with_account(route, req, "sk-ant-oat01-live-mock", "", payload, 5000, now_ms())
    }
    let rep = recv(ch)
    let r = res?
    assert r.protocol == "anthropic_messages"
    assert r.assistant_text == "claude ok"
    assert r.was_streamed
    assert rep.contains("auth=Bearer sk-ant-oat01-live-mock")
    assert rep.contains("beta=oauth-2025-04-20")
    assert rep.contains("xkey=|") or rep.ends_with("xkey=")
}

test "plugins scaffold compiles" {
    let reg = plugin_registry_empty()
    assert reg.tools.len() == 0
    assert reg.hooks.len() == 0
}

fn mk_repo(tag: str) -> str needs { fs } {
    let base = "/tmp/mage_plugins_test_" + tag
    let _ = fs_mkdir_all(base + "/.mage/tools")
    let _ = fs_mkdir_all(base + "/.mage/hooks")
    return base
}

fn write_file(path: str, text: str) needs { fs } {
    match fs_write_text(path, text) {
        Ok(x) => {
            let _ = x
        }
        Err(e) => {
            assert false
            let _ = e
        }
    }
}

test "load valid tool json and defaults" with fs {
    let repo = mk_repo("t1")
    write_file(repo + "/.mage/tools/b_tool.json", "{\"name\":\"echo_tool\",\"command\":\"/bin/echo\"}")
    write_file(repo + "/.mage/tools/a_tool.json", "{\"name\":\"alpha-tool\",\"description\":\"first\",\"command\":\"/bin/echo\",\"args\":[\"hi\"],\"timeout_ms\":50000,\"allow_mutation\":true}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert reg.tools.len() == 2
    assert reg.tools[0].name == "alpha-tool"
    assert reg.tools[1].name == "echo_tool"
    assert reg.tools[0].description == "first"
    assert reg.tools[0].args.len() == 1
    assert reg.tools[0].args[0] == "hi"
    assert reg.tools[0].timeout_ms == 50000
    assert reg.tools[0].allow_mutation
    assert reg.tools[1].timeout_ms == 15000
    assert not reg.tools[1].allow_mutation
    assert reg.tools[1].schema_json == "{\"type\":\"object\",\"properties\":{}}"
    assert reg.tools[1].source_path.ends_with("b_tool.json")
}

test "timeout clamped both ways" with fs {
    let repo = mk_repo("t2")
    write_file(repo + "/.mage/tools/low.json", "{\"name\":\"low\",\"command\":\"/bin/true\",\"timeout_ms\":5}")
    write_file(repo + "/.mage/tools/high.json", "{\"name\":\"high\",\"command\":\"/bin/true\",\"timeout_ms\":999999}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert reg.tools[0].name == "high"
    assert reg.tools[0].timeout_ms == 120000
    assert reg.tools[1].name == "low"
    assert reg.tools[1].timeout_ms == 100
}

test "missing dirs load empty cleanly" with fs {
    let repo = "/tmp/mage_plugins_missing_t3"
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert reg.tools.len() == 0
    assert reg.hooks.len() == 0
}

test "reserved tool name rejected" with fs {
    let repo = mk_repo("t4")
    write_file(repo + "/.mage/tools/read.json", "{\"name\":\"read\",\"command\":\"/bin/true\"}")
    let res = plugins_load_dir(repo)
    assert res.is_err()
}

test "invalid tool name rejected" with fs {
    let repo = mk_repo("t5")
    write_file(repo + "/.mage/tools/bad.json", "{\"name\":\"bad name!\",\"command\":\"/bin/true\"}")
    let res = plugins_load_dir(repo)
    assert res.is_err()
}

test "malformed json rejected" with fs {
    let repo = mk_repo("t6")
    write_file(repo + "/.mage/tools/broken.json", "{\"name\":\"x\",")
    let res = plugins_load_dir(repo)
    assert res.is_err()
}

test "duplicate tool name rejected" with fs {
    let repo = mk_repo("t7")
    write_file(repo + "/.mage/tools/a.json", "{\"name\":\"dup\",\"command\":\"/bin/true\"}")
    write_file(repo + "/.mage/tools/b.json", "{\"name\":\"dup\",\"command\":\"/bin/true\"}")
    let res = plugins_load_dir(repo)
    assert res.is_err()
}

test "empty command rejected" with fs {
    let repo = mk_repo("t8")
    write_file(repo + "/.mage/tools/a.json", "{\"name\":\"nocmd\",\"command\":\"   \"}")
    let res = plugins_load_dir(repo)
    assert res.is_err()
}

test "valid hook load and invalid event rejected" with fs {
    let repo = mk_repo("t9")
    write_file(repo + "/.mage/hooks/h.json", "{\"event\":\"pre_tool\",\"name\":\"guard\",\"command\":\"/bin/true\",\"fail_closed\":true}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert reg.hooks.len() == 1
    assert reg.hooks[0].name == "guard"
    assert reg.hooks[0].fail_closed
    let repo2 = mk_repo("t10")
    write_file(repo2 + "/.mage/hooks/bad.json", "{\"event\":\"unknown\",\"name\":\"x\",\"command\":\"/bin/true\"}")
    assert plugins_load_dir(repo2).is_err()
}

test "find tool and schema json" with fs {
    let repo = mk_repo("t11")
    write_file(repo + "/.mage/tools/a.json", "{\"name\":\"alpha\",\"description\":\"desc\",\"command\":\"/bin/echo\",\"schema\":{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}}}}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let t = match plugins_find_tool(reg, "alpha") {
        Ok(x) => {
            x
        }
        Err(e) => {
            let _ = e
            assert false
            reg.tools[0]
        }
    }
    assert t.name == "alpha"
    assert plugins_find_tool(reg, "nope").is_err()
    let schema = plugins_tool_to_schema_json(t)
    assert json_valid(schema)
    assert schema.contains("\"type\":\"function\"")
    assert schema.contains("\"name\":\"alpha\"")
    assert schema.contains("\"description\":\"desc\"")
    assert schema.contains("\"parameters\":{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}}}}")
}

test "exec tool passes stdin and env" with fs, exec {
    let repo = mk_repo("t12")
    write_file(repo + "/.mage/tools/cat.json", "{\"name\":\"cat_tool\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"cat; echo; echo $MAGE_TOOL_NAME; echo $MAGE_REPO_DIR\"]}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let t = match plugins_find_tool(reg, "cat_tool") {
        Ok(x) => {
            x
        }
        Err(e) => {
            let _ = e
            assert false
            reg.tools[0]
        }
    }
    let res = match plugins_exec_tool(t, "{\"x\":1}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            (false, e)
        }
    }
    assert res.0
    assert res.1.contains("{\"x\":1}")
    assert res.1.contains("cat_tool")
    assert res.1.contains(repo)
}

test "exec tool failure returns false" with fs, exec {
    let repo = mk_repo("t13")
    write_file(repo + "/.mage/tools/fail.json", "{\"name\":\"fail_tool\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"echo oops >&2; exit 3\"]}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let t = reg.tools[0]
    let res = match plugins_exec_tool(t, "{}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            (true, e)
        }
    }
    assert not res.0
    assert res.1.contains("oops")
}

test "exec tool truncates large output" with fs, exec {
    let repo = mk_repo("t14")
    write_file(repo + "/.mage/tools/noisy.json", "{\"name\":\"noisy\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"i=0; while [ $i -lt 4000 ]; do printf 'abcdefghij'; i=$((i+1)); done\"]}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let t = reg.tools[0]
    let res = match plugins_exec_tool(t, "{}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            (false, e)
        }
    }
    assert res.0
    assert res.1.ends_with("... (truncated)")
    assert res.1.len() <= 16400
    assert res.1.len() > 16300
}

test "hooks filter by event and report output" with fs, exec {
    let repo = mk_repo("t15")
    write_file(repo + "/.mage/hooks/a.json", "{\"event\":\"pre_tool\",\"name\":\"h1\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"cat; echo; echo $MAGE_HOOK_EVENT; echo $MAGE_HOOK_NAME\"]}")
    write_file(repo + "/.mage/hooks/b.json", "{\"event\":\"on_done\",\"name\":\"other\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"echo done\"]}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let out = match plugins_run_hooks(reg, "pre_tool", "{\"a\":2}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            []
        }
    }
    assert out.len() == 1
    assert out[0].hook_name == "h1"
    assert out[0].ok
    assert not out[0].blocked
    assert out[0].exit_code == 0
    assert out[0].stdout.contains("{\"a\":2}")
    assert out[0].stdout.contains("pre_tool")
    assert out[0].stdout.contains("h1")
    assert plugins_run_hooks(reg, "bogus", "{}", repo).is_err()
}

test "fail_closed hook blocks and stops remaining hooks" with fs, exec {
    let repo = mk_repo("t16")
    write_file(repo + "/.mage/hooks/a.json", "{\"event\":\"pre_tool\",\"name\":\"blocker\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"echo nope >&2; exit 7\"],\"fail_closed\":true}")
    write_file(repo + "/.mage/hooks/b.json", "{\"event\":\"pre_tool\",\"name\":\"after\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"echo after\"]}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let out = match plugins_run_hooks(reg, "pre_tool", "{}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            []
        }
    }
    assert out.len() == 1
    assert out[0].hook_name == "blocker"
    assert not out[0].ok
    assert out[0].blocked
    assert out[0].exit_code == 7
    assert out[0].stderr.contains("nope")
}

test "non fail_closed hook does not block" with fs, exec {
    let repo = mk_repo("t17")
    write_file(repo + "/.mage/hooks/a.json", "{\"event\":\"post_edit\",\"name\":\"warn\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"exit 2\"]}")
    write_file(repo + "/.mage/hooks/b.json", "{\"event\":\"post_edit\",\"name\":\"second\",\"command\":\"/bin/true\"}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let out = match plugins_run_hooks(reg, "post_edit", "{}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            []
        }
    }
    assert out.len() == 2
    assert not out[0].ok
    assert not out[0].blocked
    assert out[1].ok
    assert out[1].hook_name == "second"
}

test "malformed tool does not drop valid tools or hooks" with fs, exec {
    let repo = mk_repo("t18")
    write_file(repo + "/.mage/tools/a_good.json", "{\"name\":\"good_tool\",\"command\":\"/bin/true\"}")
    write_file(repo + "/.mage/tools/b_broken.json", "{ not json at all")
    write_file(repo + "/.mage/tools/c_badname.json", "{\"name\":\"bad name!\",\"command\":\"/bin/true\"}")
    write_file(repo + "/.mage/tools/d_good.json", "{\"name\":\"second_tool\",\"command\":\"/bin/true\"}")
    write_file(repo + "/.mage/hooks/a_guard.json", "{\"event\":\"pre_tool\",\"name\":\"guard\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"echo no >&2; exit 5\"],\"fail_closed\":true}")
    write_file(repo + "/.mage/hooks/b_broken.json", "{\"event\":\"nope\",\"name\":\"x\",\"command\":\"/bin/true\"}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert reg.tools.len() == 2
    assert reg.tools[0].name == "good_tool"
    assert reg.tools[1].name == "second_tool"
    assert reg.hooks.len() == 1
    assert reg.hooks[0].name == "guard"
    assert reg.hooks[0].fail_closed
    let errs = plugins_registry_errors(reg)
    assert errs.len() == 3
    let joined = plugins_join_errors(errs)
    assert joined.contains("tools/b_broken.json")
    assert joined.contains("tools/c_badname.json")
    assert joined.contains("hooks/b_broken.json")
    let out = match plugins_run_hooks(reg, "pre_tool", "{}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            []
        }
    }
    assert out.len() == 1
    assert out[0].blocked
    assert out[0].exit_code == 5
    assert plugins_load_dir_strict(repo).is_err()
}

test "strict loader accepts clean repo and rejects dirty repo" with fs {
    let repo = mk_repo("t19")
    write_file(repo + "/.mage/tools/a.json", "{\"name\":\"clean_tool\",\"command\":\"/bin/true\"}")
    let reg = match plugins_load_dir_strict(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert reg.tools.len() == 1
    assert reg.errors.len() == 0
    let repo2 = mk_repo("t20")
    write_file(repo2 + "/.mage/tools/a.json", "{\"name\":\"clean_tool\",\"command\":\"/bin/true\"}")
    write_file(repo2 + "/.mage/tools/b.json", "{\"name\":\"clean_tool\",\"command\":\"/bin/true\"}")
    assert plugins_load_dir(repo2).is_err()
    write_file(repo2 + "/.mage/tools/b.json", "{\"name\":\"broken\",")
    assert plugins_load_dir_strict(repo2).is_err()
    let loose = match plugins_load_dir(repo2) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert loose.tools.len() == 1
    assert loose.errors.len() == 1
}

test "fail_closed hook blocks when the command cannot be executed" with fs, exec {
    let repo = mk_repo("t21")
    write_file(repo + "/.mage/hooks/a.json", "{\"event\":\"pre_tool\",\"name\":\"missing_bin\",\"command\":\"/nonexistent/mage_hook_binary_xyz\",\"fail_closed\":true}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert reg.hooks.len() == 1
    let out = match plugins_run_hooks(reg, "pre_tool", "{}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            []
        }
    }
    assert out.len() == 1
    assert out[0].hook_name == "missing_bin"
    assert out[0].blocked
    assert not out[0].ok
    assert not out[0].ran
    assert out[0].err_msg.len() > 0
    assert out[0].stderr.len() > 0
    assert plugins_hook_block_reason(out[0]).contains("exec failed")
    assert plugins_hooks_have_fail_closed(reg, "pre_tool")
}

test "fail_closed hook blocks on timeout and reports it" with fs, exec {
    let repo = mk_repo("t22")
    write_file(repo + "/.mage/hooks/a.json", "{\"event\":\"pre_tool\",\"name\":\"slow_gate\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"sleep 3\"],\"timeout_ms\":100,\"fail_closed\":true}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let out = match plugins_run_hooks(reg, "pre_tool", "{}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            []
        }
    }
    assert out.len() == 1
    assert out[0].blocked
    assert not out[0].ok
    assert out[0].timed_out
    assert out[0].err_msg.contains("timed out")
    assert plugins_hook_block_reason(out[0]).contains("timed out")
}

test "exec failure without fail_closed never reports passed" with fs, exec {
    let repo = mk_repo("t23")
    write_file(repo + "/.mage/hooks/a.json", "{\"event\":\"post_edit\",\"name\":\"ghost\",\"command\":\"/nonexistent/mage_hook_binary_xyz\"}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let out = match plugins_run_hooks(reg, "post_edit", "{}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            []
        }
    }
    assert out.len() == 1
    assert not out[0].ok
    assert not out[0].ran
    assert not out[0].blocked
    assert out[0].err_msg.len() > 0
}

test "malformed hook file never disables the remaining hook set" with fs, exec {
    let repo = mk_repo("t24")
    write_file(repo + "/.mage/hooks/a_broken.json", "{\"event\":\"pre_tool\",")
    write_file(repo + "/.mage/hooks/b_badtimeout.json", "{\"event\":\"pre_tool\",\"name\":\"badto\",\"command\":\"/bin/true\",\"timeout_ms\":\"soon\"}")
    write_file(repo + "/.mage/hooks/c_guard.json", "{\"event\":\"pre_tool\",\"name\":\"guard\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"exit 9\"],\"fail_closed\":true}")
    write_file(repo + "/.mage/hooks/d_badevent.json", "{\"event\":\"nope\",\"name\":\"x\",\"command\":\"/bin/true\"}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert reg.hooks.len() == 1
    assert reg.hooks[0].name == "guard"
    assert reg.errors.len() >= 3
    let out = match plugins_run_hooks(reg, "pre_tool", "{}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            []
        }
    }
    assert out.len() == 1
    assert out[0].hook_name == "guard"
    assert out[0].blocked
    assert out[0].ran
    assert out[0].exit_code == 9
}

test "gate error reason blocks only when a fail_closed hook exists" with fs {
    let repo = mk_repo("t25")
    write_file(repo + "/.mage/hooks/a.json", "{\"event\":\"pre_tool\",\"name\":\"open_gate\",\"command\":\"/bin/true\"}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert not plugins_hooks_have_fail_closed(reg, "pre_tool")
    assert plugins_gate_error_reason(reg, "pre_tool", "boom") == ""
    let repo2 = mk_repo("t26")
    write_file(repo2 + "/.mage/hooks/a.json", "{\"event\":\"pre_tool\",\"name\":\"closed_gate\",\"command\":\"/bin/true\",\"fail_closed\":true}")
    let reg2 = match plugins_load_dir(repo2) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let reason = plugins_gate_error_reason(reg2, "pre_tool", "boom")
    assert reason.contains("hook_gate_error")
    assert reason.contains("boom")
}

test "plugin tool names colliding with builtins are rejected individually" with fs {
    let names = ["find_files", "outline", "lsp_info", "artifact", "list_dir", "job_start", "job_status", "job_logs", "job_kill", "job_list", "magic_check", "shell_open", "mcp__srv__tool"]
    let mut i = 0
    while i < names.len() {
        let n = names[i]
        assert plugins_is_reserved(n)
        assert plugins_name_collides_with_builtin(n)
        i = i + 1
    }
    assert not plugins_is_reserved("my_custom_tool")
    assert not plugins_name_collides_with_builtin("my_custom_tool")
    let repo = mk_repo("t27")
    let mut k = 0
    while k < names.len() {
        write_file(repo + "/.mage/tools/collide_" + f"{k}" + ".json", "{\"name\":\"" + names[k] + "\",\"command\":\"/bin/true\"}")
        k = k + 1
    }
    write_file(repo + "/.mage/tools/ok_tool.json", "{\"name\":\"ok_tool\",\"command\":\"/bin/true\"}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert reg.tools.len() == 1
    assert reg.tools[0].name == "ok_tool"
    assert reg.errors.len() == names.len()
    let mut m = 0
    while m < reg.errors.len() {
        assert reg.errors[m].contains("is reserved")
        m = m + 1
    }
    assert plugins_find_tool(reg, "outline").is_err()
    assert plugins_find_tool(reg, "job_start").is_err()
    assert plugins_load_dir_strict(repo).is_err()
}

test "pty scaffold exposes registry and ready marker" {
    let reg = shell_registry_new("/tmp/mage_pty_scaffold")
    assert reg.root_dir == "/tmp/mage_pty_scaffold"
    assert reg.next_id == 1
    assert reg.sessions.len() == 0
    assert shell_ready_marker() == "__MAGE_SHELL_READY__"
}

test "pty timeout clamp bounds shell_exec deadlines" {
    assert shell_effective_timeout_ms(0) == 30000
    assert shell_effective_timeout_ms(-5) == 30000
    assert shell_effective_timeout_ms(1) == 100
    assert shell_effective_time_ms_safe(100) == 100
    assert shell_effective_timeout_ms(5000) == 5000
    assert shell_effective_timeout_ms(99999999) == 600000
}

fn shell_effective_time_ms_safe(v: i64) -> i64 {
    return shell_effective_timeout_ms(v)
}

test "pty session persists exported env vars and cwd across shell_exec calls" with fs, exec, fake_clock(1000) {
    let root = "/tmp/mage_pty_t_persist"
    let mut reg = shell_registry_new(root)
    let opened = shell_open(mut reg, "/")
    let session = match opened {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert session.id == "sess_1"
    assert session.alive
    assert session.handle >= 0
    assert session.cwd == "/"
    assert session.in_fifo == f"{root}/sess_1/in.fifo"
    assert session.out_log == f"{root}/sess_1/out.log"
    assert session.read_offset >= 0
    assert fs_exists(session.in_fifo)?
    assert reg.sessions.len() == 1
    assert reg.next_id == 2

    let sid = session.id
    let setup = shell_exec(mut reg, sid, "export FOO=bar; cd /tmp; echo setup-ok", 15000)
    let setup_pair = match setup {
        Ok(p) => p
        Err(_) => {
            assert false
            let _ = shell_cleanup_all(mut reg)
            return
        }
    }
    assert setup_pair.0 == 0
    assert setup_pair.1.contains("setup-ok")

    let probe = shell_exec(mut reg, sid, "echo \"$FOO:$(pwd)\"", 15000)
    let probe_pair = match probe {
        Ok(p) => p
        Err(_) => {
            assert false
            let _ = shell_cleanup_all(mut reg)
            return
        }
    }
    assert probe_pair.0 == 0
    assert probe_pair.1.contains("bar:/tmp")
    assert not probe_pair.1.contains("$FOO")

    let plain_var = shell_exec(mut reg, sid, "PLAIN=kept; echo assigned", 15000)
    match plain_var {
        Ok(p) => {
            assert p.0 == 0
            assert p.1.contains("assigned")
        }
        Err(_) => {
            assert false
        }
    }
    let plain_probe = shell_exec(mut reg, sid, "echo \"plain=${PLAIN}\"", 15000)
    match plain_probe {
        Ok(p) => {
            assert p.0 == 0
            assert p.1.contains("plain=kept")
        }
        Err(_) => {
            assert false
        }
    }

    let closed = shell_close(mut reg, sid)
    match closed {
        Ok(was_alive) => {
            assert was_alive
        }
        Err(_) => {
            assert false
        }
    }
    assert reg.sessions[0].alive == false
    assert not fs_exists(session.in_fifo)?
    assert shell_cleanup_all(mut reg) == 0
}

test "pty shell_exec propagates non-zero exit codes and merges stderr" with fs, exec, fake_clock(1000) {
    let root = "/tmp/mage_pty_t_exit"
    let mut reg = shell_registry_new(root)
    let opened = shell_open(mut reg, "/tmp")
    let sid = match opened {
        Ok(s) => s.id
        Err(_) => {
            assert false
            return
        }
    }

    let failed = shell_exec(mut reg, sid, "false", 15000)
    let failed_pair = match failed {
        Ok(p) => p
        Err(_) => {
            assert false
            let _ = shell_cleanup_all(mut reg)
            return
        }
    }
    assert failed_pair.0 == 1
    assert failed_pair.1.trim() == ""

    let nonzero = shell_exec(mut reg, sid, "sh -c 'exit 7'", 15000)
    match nonzero {
        Ok(p) => {
            assert p.0 == 7
        }
        Err(_) => {
            assert false
        }
    }

    let stderr_probe = shell_exec(mut reg, sid, "echo oops >&2; echo ok", 15000)
    match stderr_probe {
        Ok(p) => {
            assert p.0 == 0
            assert p.1.contains("oops")
            assert p.1.contains("ok")
        }
        Err(_) => {
            assert false
        }
    }

    let offset_after = reg.sessions[0].read_offset
    assert offset_after > 0
    let log_size = fs_stat_size(reg.sessions[0].out_log)?
    assert offset_after <= log_size

    let offset_before = reg.sessions[0].read_offset
    let bounded = shell_exec(mut reg, sid, "echo incremental", 15000)
    match bounded {
        Ok(p) => {
            assert p.0 == 0
            assert p.1.contains("incremental")
            assert not p.1.contains("oops")
            assert p.1.len() < 64
        }
        Err(_) => {
            assert false
        }
    }
    assert reg.sessions[0].read_offset > offset_before
    assert shell_cleanup_all(mut reg) == 1
}

test "pty shell_close and shell_cleanup_all stop every session with zero leaks" with fs, exec, fake_clock(1000) {
    let root = "/tmp/mage_pty_t_cleanup"
    let mut reg = shell_registry_new(root)
    let mut ids: [str] = []
    let mut i: i64 = 0
    while i < 2 {
        match shell_open(mut reg, "/tmp") {
            Ok(s) => {
                ids.push(s.id)
            }
            Err(_) => {
                assert false
                let _ = shell_cleanup_all(mut reg)
                return
            }
        }
        i = i + 1
    }
    assert reg.sessions.len() == 2
    assert ids.len() == 2
    assert ids[0] == "sess_1"
    assert ids[1] == "sess_2"

    let first = ids[0]
    match shell_exec(mut reg, first, "echo alive", 15000) {
        Ok(p) => {
            assert p.0 == 0
            assert p.1.contains("alive")
        }
        Err(_) => {
            assert false
        }
    }

    let closed = shell_close(mut reg, first)
    match closed {
        Ok(was_alive) => {
            assert was_alive
        }
        Err(_) => {
            assert false
        }
    }
    assert reg.sessions[0].alive == false
    assert reg.sessions[1].alive == true
    assert not fs_exists(reg.sessions[0].in_fifo)?
    match shell_close(mut reg, first) {
        Ok(was_alive) => {
            assert was_alive == false
        }
        Err(_) => {
            assert false
        }
    }

    let killed = shell_cleanup_all(mut reg)
    assert killed == 1
    assert reg.sessions[0].alive == false
    assert reg.sessions[1].alive == false
    assert not fs_exists(reg.sessions[1].in_fifo)?
    assert shell_cleanup_all(mut reg) == 0

    let dead = shell_exec(mut reg, first, "echo nope", 1000)
    assert dead.is_err()
    let dead_second = shell_exec(mut reg, ids[1], "echo nope", 1000)
    assert dead_second.is_err()
}

test "pty shell_open and shell_exec reject bad inputs" with fs, exec, fake_clock(1000) {
    let root = "/tmp/mage_pty_t_errors"
    let mut reg = shell_registry_new(root)
    assert shell_open(mut reg, "").is_err()
    assert shell_open(mut reg, "/tmp/mage_pty_missing_cwd_xyz_9876").is_err()
    assert reg.sessions.len() == 0

    let mut bad_reg = shell_registry_new("")
    assert shell_open(mut bad_reg, "/tmp").is_err()

    let opened = shell_open(mut reg, "/tmp")
    let sid = match opened {
        Ok(s) => s.id
        Err(_) => {
            assert false
            return
        }
    }
    assert shell_exec(mut reg, sid, "", 1000).is_err()
    assert shell_exec(mut reg, "sess_999", "echo hi", 1000).is_err()
    assert shell_close(mut reg, "sess_999").is_err()
    assert shell_cleanup_all(mut reg) == 1
}

test "session scaffold compiles" {
    assert session_mode_str(SessionMode.Direct) == "direct"
    assert session_exit_code(SessionOutcome.Completed) == 0
    assert session_exit_code(SessionOutcome.Interrupted) == 130
    let s = SessionSummary(
        session_id: "s1",
        mode: SessionMode.Direct,
        outcome: SessionOutcome.Completed,
        turns_used: 1,
        tasks_total: 1,
        tasks_merged: 1,
        cost_micro_usd: 0,
        pricing_known: true,
        unknown_cost_turns: 0,
        verify_status: "passed",
        summary: "ok"
    )
    assert format_session_status(s).contains("session=s1")
}

test "session_mode_str covers all modes" {
    assert session_mode_str(SessionMode.Direct) == "direct"
    assert session_mode_str(SessionMode.PlanFirst) == "plan_first"
    assert session_mode_str(SessionMode.Swarm) == "swarm"
    assert session_mode_str(SessionMode.Repair) == "repair"
}

test "session_outcome_str and exit codes cover all outcomes" {
    assert session_outcome_str(SessionOutcome.Completed) == "completed"
    assert session_outcome_str(SessionOutcome.Failed) == "failed"
    assert session_outcome_str(SessionOutcome.Blocked) == "blocked"
    assert session_outcome_str(SessionOutcome.BudgetExhausted) == "budget_exhausted"
    assert session_outcome_str(SessionOutcome.Interrupted) == "interrupted"
    assert session_outcome_str(SessionOutcome.UsageError) == "usage_error"
    assert session_exit_code(SessionOutcome.Completed) == 0
    assert session_exit_code(SessionOutcome.Failed) == 1
    assert session_exit_code(SessionOutcome.UsageError) == 2
    assert session_exit_code(SessionOutcome.Blocked) == 3
    assert session_exit_code(SessionOutcome.BudgetExhausted) == 4
    assert session_exit_code(SessionOutcome.Interrupted) == 130
}

test "decide_execution_mode respects explicit overrides first" {
    let files = ["src/a.mg", "src/b.mg", "src/c.mg", "src/d.mg"]
    assert decide_execution_mode("fix the bug", files, 4, "direct", true) == SessionMode.Direct
    assert decide_execution_mode("fix the bug", files, 4, "plan", true) == SessionMode.PlanFirst
    assert decide_execution_mode("fix the bug", files, 4, "plan_first", true) == SessionMode.PlanFirst
    assert decide_execution_mode("fix the bug", files, 4, "swarm", false) == SessionMode.Swarm
    assert decide_execution_mode("fix the bug", files, 4, "team", false) == SessionMode.Swarm
    assert decide_execution_mode("fix the bug", files, 1, "repair", false) == SessionMode.Repair
    assert decide_execution_mode("fix the bug", files, 4, "  SWARM ", false) == SessionMode.Swarm
}

test "decide_execution_mode oracle forces repair" {
    let files = ["src/a.mg", "src/b.mg", "src/c.mg", "src/d.mg"]
    assert decide_execution_mode("refactor all modules", files, 8, "", true) == SessionMode.Repair
    assert decide_execution_mode("anything", [], 1, "", true) == SessionMode.Repair
}

test "decide_execution_mode worker and file thresholds" {
    let two = ["src/a.mg", "src/b.mg"]
    let three = ["src/a.mg", "src/b.mg", "src/c.mg"]
    let four = ["src/a.mg", "src/b.mg", "src/c.mg", "src/d.mg"]
    assert decide_execution_mode("add tests", two, 3, "", false) == SessionMode.Swarm
    assert decide_execution_mode("add tests", two, 1, "", false) == SessionMode.PlanFirst
    assert decide_execution_mode("add tests", four, 1, "", false) == SessionMode.Swarm
    assert decide_execution_mode("refactor across modules", three, 1, "", false) == SessionMode.Swarm
    assert decide_execution_mode("parallel cleanup", three, 1, "", false) == SessionMode.Swarm
    assert decide_execution_mode("all modules cleanup", three, 1, "", false) == SessionMode.Swarm
    assert decide_execution_mode("refactor this", two, 1, "", false) == SessionMode.PlanFirst
    assert decide_execution_mode("design the new cache", [], 1, "", false) == SessionMode.PlanFirst
    assert decide_execution_mode("plan the migration", [], 1, "", false) == SessionMode.PlanFirst
    assert decide_execution_mode("migrate storage", [], 1, "", false) == SessionMode.PlanFirst
    assert decide_execution_mode("fix the typo", [], 1, "", false) == SessionMode.Direct
    assert decide_execution_mode("fix the typo", ["src/a.mg"], 1, "", false) == SessionMode.Direct
}

test "build_execution_plan direct and plan_first shapes" {
    let direct = build_execution_plan("fix the typo", ["src/a.mg"], 1, "", false)
    assert direct.mode == SessionMode.Direct
    assert direct.estimated_workers == 1
    assert direct.steps.len() == 1
    assert direct.delegates.len() == 0
    assert direct.reason != ""
    assert direct.goal == "fix the typo"
    assert direct.steps[0].owned_files.len() == 1
    assert direct.steps[0].parallelizable == false

    let plan = build_execution_plan("add tests", ["src/a.mg", "src/b.mg"], 1, "", false)
    assert plan.mode == SessionMode.PlanFirst
    assert plan.estimated_workers == 1
    assert plan.steps.len() == 2
    assert plan.delegates.len() == 0
    assert plan.reason.contains("plan_first")
}

test "build_execution_plan repair mode has single delegate" {
    let rep = build_execution_plan("fix failing oracle", ["src/a.mg"], 4, "", true)
    assert rep.mode == SessionMode.Repair
    assert rep.estimated_workers == 1
    assert rep.delegates.len() == 1
    assert rep.delegates[0].task_id == "repair_1"
    assert rep.delegates[0].role == "repair"
    assert rep.steps.len() == 1
    assert rep.steps[0].parallelizable == false
    assert validate_disjoint_delegates(rep.delegates).is_ok()
}

test "build_execution_plan swarm partitions files into disjoint delegates" {
    let files = ["src/a.mg", "src/b.mg", "src/c.mg", "src/d.mg"]
    let plan = build_execution_plan("refactor all modules", files, 2, "", false)
    assert plan.mode == SessionMode.Swarm
    assert plan.delegates.len() == 2
    assert plan.estimated_workers == 2
    assert plan.steps.len() == 2
    assert plan.steps[0].parallelizable == true
    assert plan.steps[1].parallelizable == true
    assert plan.reason.contains("swarm")
    assert validate_disjoint_delegates(plan.delegates).is_ok()
    let mut total_owned: i64 = 0
    for d in plan.delegates {
        assert d.owned_files.len() == 2
        assert d.task_id != ""
        assert d.role == "worker"
        total_owned += d.owned_files.len()
    }
    assert total_owned == 4

    let wide = build_execution_plan("refactor all modules", files, 4, "", false)
    assert wide.mode == SessionMode.Swarm
    assert wide.delegates.len() == 4
    assert wide.estimated_workers == 4
    assert validate_disjoint_delegates(wide.delegates).is_ok()

    let capped = build_execution_plan("refactor all modules", files, 9, "", false)
    assert capped.delegates.len() == 4
    assert capped.estimated_workers == 4
    assert validate_disjoint_delegates(capped.delegates).is_ok()
}

test "build_execution_plan swarm dedupes repeated candidate files" {
    let files = ["src/a.mg", "./src/a.mg", "src/b.mg"]
    let plan = build_execution_plan("refactor across modules", files, 2, "", false)
    assert plan.mode == SessionMode.Swarm
    assert validate_disjoint_delegates(plan.delegates).is_ok()
    let mut total_owned: i64 = 0
    for d in plan.delegates {
        total_owned += d.owned_files.len()
    }
    assert total_owned == 2
}

test "validate_disjoint_delegates accepts clean delegates" {
    let ok = [
        DelegateSpec(task_id: "t1", role: "worker", prompt: "a", owned_files: ["src/a.mg"], depends_on: []),
        DelegateSpec(task_id: "t2", role: "worker", prompt: "b", owned_files: ["src/b.mg"], depends_on: ["t1"])
    ]
    assert validate_disjoint_delegates(ok).is_ok()
    let empty: [DelegateSpec] = []
    assert validate_disjoint_delegates(empty).is_ok()
}

test "validate_disjoint_delegates rejects empty task_id and empty owned_files" {
    let no_id = [
        DelegateSpec(task_id: "", role: "worker", prompt: "a", owned_files: ["src/a.mg"], depends_on: [])
    ]
    assert validate_disjoint_delegates(no_id).is_err()
    let no_files = [
        DelegateSpec(task_id: "t1", role: "worker", prompt: "a", owned_files: [], depends_on: [])
    ]
    assert validate_disjoint_delegates(no_files).is_err()
}

test "validate_disjoint_delegates rejects duplicate task ids" {
    let dup = [
        DelegateSpec(task_id: "t1", role: "worker", prompt: "a", owned_files: ["src/a.mg"], depends_on: []),
        DelegateSpec(task_id: "t1", role: "worker", prompt: "b", owned_files: ["src/b.mg"], depends_on: [])
    ]
    assert validate_disjoint_delegates(dup).is_err()
}

test "validate_disjoint_delegates rejects duplicate and overlapping paths" {
    let same = [
        DelegateSpec(task_id: "t1", role: "worker", prompt: "a", owned_files: ["src/a.mg"], depends_on: []),
        DelegateSpec(task_id: "t2", role: "worker", prompt: "b", owned_files: ["./src/a.mg"], depends_on: [])
    ]
    assert validate_disjoint_delegates(same).is_err()

    let prefix = [
        DelegateSpec(task_id: "t1", role: "worker", prompt: "a", owned_files: ["src/"], depends_on: []),
        DelegateSpec(task_id: "t2", role: "worker", prompt: "b", owned_files: ["src/a.mg"], depends_on: [])
    ]
    assert validate_disjoint_delegates(prefix).is_err()

    let sibling = [
        DelegateSpec(task_id: "t1", role: "worker", prompt: "a", owned_files: ["src/a.mg"], depends_on: []),
        DelegateSpec(task_id: "t2", role: "worker", prompt: "b", owned_files: ["src/ab.mg"], depends_on: [])
    ]
    assert validate_disjoint_delegates(sibling).is_ok()
}

test "parse_cli_intent prompt-first defaults" {
    let it = match parse_cli_intent(["fix the bug"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert it.subcommand == "session"
    assert it.prompt == "fix the bug"
    assert it.repo_dir == "."
    assert it.mode_hint == ""
    assert it.route_override == ""
    assert it.recipe_path == ""
    assert it.oracle_cmd == ""
    assert it.verify_cmd == ""
    assert it.max_workers == 1
    assert it.workers_explicit == false
    assert it.max_turns == 0
    assert it.max_turns_explicit == false
    assert it.budget_micro_usd == 500000
    assert it.budget_explicit == false
    assert it.json_output == false
    assert it.help_requested == false
}

test "parse_cli_intent joins multi word prompt and flags" {
    let it = match parse_cli_intent(["--repo", "/tmp/r", "add", "tests", "--json"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert it.subcommand == "session"
    assert it.prompt == "add tests"
    assert it.repo_dir == "/tmp/r"
    assert it.json_output == true
    assert it.help_requested == false
}

test "parse_cli_intent recognizes subcommands" {
    let team = match parse_cli_intent(["team", "--recipe", "r.json"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert team.subcommand == "team"
    assert team.recipe_path == "r.json"
    assert team.prompt == ""
    assert team.help_requested == false

    let rep = match parse_cli_intent(["repair", "--oracle", "./check.sh"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert rep.subcommand == "repair"
    assert rep.oracle_cmd == "./check.sh"
    assert rep.help_requested == false

    let run_it = match parse_cli_intent(["run", "do the thing"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert run_it.subcommand == "run"
    assert run_it.prompt == "do the thing"

    let chk = match parse_cli_intent(["check"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert chk.subcommand == "check"
    assert chk.help_requested == false

    let cfg = match parse_cli_intent(["config", "--mode", "swarm"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert cfg.subcommand == "config"
    assert cfg.mode_hint == "swarm"

    let st = match parse_cli_intent(["status"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert st.subcommand == "status"
}

test "parse_cli_intent handles every flag" {
    let it = match parse_cli_intent([
        "team",
        "--repo", "/tmp/repo",
        "--mode", "swarm",
        "--model", "gpt-5",
        "--recipe", "r.json",
        "--oracle", "./oracle.sh",
        "--verify", "magic test",
        "--workers", "4",
        "--max-turns", "7",
        "--budget", "0.25",
        "--json"
    ]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert it.subcommand == "team"
    assert it.repo_dir == "/tmp/repo"
    assert it.mode_hint == "swarm"
    assert it.route_override == "gpt-5"
    assert it.recipe_path == "r.json"
    assert it.oracle_cmd == "./oracle.sh"
    assert it.verify_cmd == "magic test"
    assert it.max_workers == 4
    assert it.max_turns == 7
    assert it.budget_micro_usd == 250000
    assert it.json_output == true

    let route = match parse_cli_intent(["--route", "deepseek", "--budget", "2"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert route.route_override == "deepseek"
    assert route.budget_micro_usd == 2000000

    let inline = match parse_cli_intent(["--workers=3", "--repo=/tmp/x", "ship it"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert inline.max_workers == 3
    assert inline.repo_dir == "/tmp/x"
    assert inline.prompt == "ship it"
}

test "parse_cli_intent help paths" {
    let h1 = match parse_cli_intent(["--help"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert h1.help_requested == true
    assert h1.subcommand == "session"

    let h2 = match parse_cli_intent(["-h"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert h2.help_requested == true

    let h3 = match parse_cli_intent(["help"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert h3.subcommand == "help"
    assert h3.help_requested == true

    let h4 = match parse_cli_intent([]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert h4.help_requested == true
    assert h4.subcommand == "session"
}

test "parse_cli_intent rejects bad input" {
    assert parse_cli_intent(["--bogus"]).is_err()
    assert parse_cli_intent(["--repo"]).is_err()
    assert parse_cli_intent(["--mode"]).is_err()
    assert parse_cli_intent(["--workers"]).is_err()
    assert parse_cli_intent(["--workers", "abc"]).is_err()
    assert parse_cli_intent(["--workers", "0"]).is_err()
    assert parse_cli_intent(["--max-turns", "-3"]).is_err()
    assert parse_cli_intent(["--budget", "xyz"]).is_err()
    assert parse_cli_intent(["--budget", "-1"]).is_err()
    assert parse_cli_intent(["--recipe"]).is_err()
    assert parse_cli_intent(["--oracle"]).is_err()
    assert parse_cli_intent(["--verify"]).is_err()
}

test "format_session_status includes every field" {
    let s = SessionSummary(
        session_id: "sess-42",
        mode: SessionMode.Swarm,
        outcome: SessionOutcome.Completed,
        turns_used: 5,
        tasks_total: 4,
        tasks_merged: 3,
        cost_micro_usd: 1250000,
        pricing_known: true,
        unknown_cost_turns: 0,
        verify_status: "passed",
        summary: "merged three of four worker tasks"
    )
    let line = format_session_status(s)
    assert line.contains("session=sess-42")
    assert line.contains("mode=swarm")
    assert line.contains("outcome=completed")
    assert line.contains("turns=5")
    assert line.contains("merged=3/4")
    assert line.contains("cost=$1.2500")
    assert line.contains("verify=passed")
    assert line.contains("summary=merged three of four worker tasks")
    assert not line.contains("\n")
}

test "format_session_status truncates long summaries and formats small cost" {
    let s = SessionSummary(
        session_id: "s2",
        mode: SessionMode.Repair,
        outcome: SessionOutcome.BudgetExhausted,
        turns_used: 12,
        tasks_total: 2,
        tasks_merged: 1,
        cost_micro_usd: 50000,
        pricing_known: true,
        unknown_cost_turns: 0,
        verify_status: "",
        summary: "this is a very long summary string that definitely exceeds the sixty character limit imposed by the status formatter"
    )
    let line = format_session_status(s)
    assert line.contains("cost=$0.0500")
    assert line.contains("verify=unknown")
    assert line.contains("...")
    assert not line.contains("sixty character limit imposed")
    assert line.contains("mode=repair")
    assert line.contains("outcome=budget_exhausted")
}

test "tps routing: ewma tracks provider speed and sorts descending" {
    let empty: [str] = []
    let wd = watchdog_new(1000, 1, empty, 90000, 180000)
    let _ = watchdog_record_provider_ok(wd, "Doubleword", 1200, 180, 500, 2000)
    let _ = watchdog_record_provider_ok(wd, "Doubleword", 1100, 190, 500, 3000)
    let _ = watchdog_record_provider_ok(wd, "Doubleword", 1000, 200, 500, 4000)
    let _ = watchdog_record_provider_ok(wd, "Reka", 300, 720, 500, 5000)
    let _ = watchdog_record_provider_ok(wd, "Reka", 280, 740, 500, 6000)
    let _ = watchdog_record_provider_ok(wd, "Together", 500, 380, 500, 7000)
    let order = watchdog_get_preferred_provider_order(wd)
    assert order.len() == 3
    assert order[0] == "Reka"
    assert order[1] == "Together"
    assert order[2] == "Doubleword"
    let slow = watchdog_get_slow_providers(wd, 8000, 3, 250)
    assert slow.len() == 1
    assert slow[0] == "Doubleword"
}

test "tps routing: never excludes slow provider when no faster healthy alternative exists" {
    let empty: [str] = []
    let wd = watchdog_new(1000, 1, empty, 90000, 180000)
    let _ = watchdog_record_provider_ok(wd, "Doubleword", 1200, 180, 500, 2000)
    let _ = watchdog_record_provider_ok(wd, "Doubleword", 1100, 190, 500, 3000)
    let _ = watchdog_record_provider_ok(wd, "Doubleword", 1000, 185, 500, 4000)
    let slow = watchdog_get_slow_providers(wd, 5000, 3, 250)
    assert slow.len() == 0
}

fn test_status() -> TuiStatus {
    return TuiStatus(
        route_name: "default",
        model: "deepseek",
        turns: 1,
        input_tokens: 100,
        output_tokens: 20,
        cache_hit_pct: 50,
        cost_micro_usd: 420,
        active_workers: 1,
        phase: "idle",
        elapsed_ms: 120,
        width: 0
    )
}

test "tui scaffold compiles" {
    let st = test_status()
    assert tui_render_status_bar(st, false).len() > 0
}

test "visible_len counts plain bytes" {
    assert tui_visible_len("hello") == 5
    assert tui_visible_len("") == 0
}

test "visible_len ignores ansi csi sequences" {
    let cyan = "[36mhi[0m"
    assert tui_visible_len(cyan) == 2
    assert tui_visible_len("[1;31mabcd[0m tail") == 9
    assert tui_visible_len("plain[0m") == 5
}

test "visible_len handles truncated escapes safely" {
    assert tui_visible_len("abc[") == 3
    assert tui_visible_len("abc") == 3
    assert tui_visible_len("abc[38;5") == 3
    assert tui_visible_len("") == 0
}

test "format_cost clamps and formats four decimals" {
    assert tui_format_cost(420) == "$0.0004"
    assert tui_format_cost(12500) == "$0.0125"
    assert tui_format_cost(1500000) == "$1.5000"
    assert tui_format_cost(0) == "$0.0000"
    assert tui_format_cost(-999) == "$0.0000"
    assert tui_format_cost(100000000) == "$100.0000"
}

test "format_tokens scales and clamps" {
    assert tui_format_tokens(-5) == "0"
    assert tui_format_tokens(0) == "0"
    assert tui_format_tokens(512) == "512"
    assert tui_format_tokens(999) == "999"
    assert tui_format_tokens(12400) == "12.4k"
    assert tui_format_tokens(1000) == "1.0k"
    assert tui_format_tokens(999999) == "999.9k"
    assert tui_format_tokens(1200000) == "1.2M"
    assert tui_format_tokens(3000000) == "3.0M"
}

test "spinner_frame wraps negative ticks and colors" {
    assert tui_spinner_frame(0, false) == tui_spinner_frame(10, false)
    assert tui_spinner_frame(0, false) == tui_spinner_frame(-10, false)
    assert tui_spinner_frame(-1, false) == tui_spinner_frame(9, false)
    assert tui_spinner_frame(-1, false) == tui_spinner_frame(-11, false)
    let plain = tui_spinner_frame(3, false)
    assert plain.len() == 1
    assert plain.find("") == -1
    let colored = tui_spinner_frame(3, true)
    assert colored.contains("[36m")
    assert colored.ends_with("[0m")
    assert tui_visible_len(colored) == 1
    let mut i = 0
    while i < 10 {
        assert tui_visible_len(tui_spinner_frame(i, true)) == 1
        i = i + 1
    }
}

test "status bar plain has no escapes and shows all segments" {
    let st = test_status()
    let bar = tui_render_status_bar(st, false)
    assert bar.find("") == -1
    assert bar.contains("[idle]")
    assert bar.contains("default/deepseek")
    assert bar.contains("1t")
    assert bar.contains("100/20 (50%)")
    assert bar.contains("$0.0004")
    assert bar.contains("1w")
    assert bar.contains("120ms")
    assert bar.split("\n").len() == 1
    assert tui_visible_len(bar) == bar.len()
}

test "status bar colored resets cleanly" {
    let st = test_status()
    let bar = tui_render_status_bar(st, true)
    assert bar.contains("[36m[idle][0m")
    assert tui_visible_len(bar) == tui_visible_len(tui_render_status_bar(st, false))
}

test "status bar clamps visible width keeping reset" {
    let st = TuiStatus(
        route_name: "longroute",
        model: "very-long-model-name",
        turns: 42,
        input_tokens: 12500,
        output_tokens: 3400,
        cache_hit_pct: 77,
        cost_micro_usd: 1500000,
        active_workers: 3,
        phase: "running",
        elapsed_ms: 91000,
        width: 24
    )
    let plain = tui_render_status_bar(st, false)
    assert tui_visible_len(plain) <= 24
    assert plain.find("") == -1
    let colored = tui_render_status_bar(st, true)
    assert tui_visible_len(colored) <= 24
    assert colored.ends_with("[0m")
    let wide = TuiStatus(
        route_name: "r",
        model: "m",
        turns: 0,
        input_tokens: 0,
        output_tokens: 0,
        cache_hit_pct: 150,
        cost_micro_usd: -5,
        active_workers: 0,
        phase: "idle",
        elapsed_ms: 0,
        width: 200
    )
    let bar = tui_render_status_bar(wide, false)
    assert bar.contains("(100%)")
    assert bar.contains("$0.0000")
    assert tui_visible_len(bar) <= 200
}

test "diff identical produces headers only" {
    let d = tui_render_diff("a.mg", "x\ny", "x\ny", 0, false)
    assert d.starts_with("--- a/a.mg\n+++ b/a.mg")
    assert d.find("@@") == -1
    assert d.find("") == -1
}

test "diff shows hunk, removals, additions, context" {
    let d = tui_render_diff("src/x.mg", "a\nb\nc\nd\ne", "a\nb\nc\nB\ne", 0, false)
    assert d.contains("--- a/src/x.mg")
    assert d.contains("+++ b/src/x.mg")
    assert d.contains("@@ -")
    assert d.contains("\n-d")
    assert d.contains("\n+B")
    assert d.contains("\n c")
    assert d.find("") == -1
}

test "diff colorizes and stays valid" {
    let d = tui_render_diff("f.mg", "old", "new", 0, true)
    assert d.contains("[36m--- a/f.mg[0m")
    assert d.contains("[31m-old[0m")
    assert d.contains("[32m+new[0m")
    assert d.ends_with("[0m")
}

test "diff truncates with footer" {
    let mut old_sb = StrBuf.new(256)
    let mut new_sb = StrBuf.new(256)
    let mut i = 0
    while i < 40 {
        if i > 0 {
            old_sb.push("\n")
            new_sb.push("\n")
        }
        old_sb.push(f"line{i} old")
        new_sb.push(f"line{i} new")
        i = i + 1
    }
    let d = tui_render_diff("big.mg", old_sb.to_str(), new_sb.to_str(), 8, false)
    let parts = d.split("\n")
    assert parts.len() == 8
    assert parts[7] == "... (truncated)"
    assert d.find("") == -1
    let full = tui_render_diff("big.mg", old_sb.to_str(), new_sb.to_str(), 0, false)
    assert full.split("\n").len() > 8
    assert full.find("... (truncated)") == -1
}

test "diff marks missing trailing newline when old lacks one" {
    let d = tui_render_diff("n.mg", "x\ny", "x\ny\n", 0, false)
    assert d.contains("@@ -")
    assert d.contains("\\ No newline at end of file")
    let lines = d.split("\n")
    let mut hits = 0
    let mut after_minus = false
    let mut after_plus = false
    let mut i = 0
    while i < lines.len() {
        if lines[i] == "\\ No newline at end of file" {
            hits = hits + 1
            if i > 0 and lines[i - 1] == "-y" {
                after_minus = true
            }
            if i > 0 and lines[i - 1] == "+y" {
                after_plus = true
            }
        }
        i = i + 1
    }
    assert hits == 1
    assert after_minus
    assert not after_plus
    assert d.ends_with("+y")
}

test "diff marks missing trailing newline when new lacks one" {
    let d = tui_render_diff("n.mg", "x\ny\n", "x\ny", 0, false)
    assert d.contains("@@ -")
    assert d.ends_with("\\ No newline at end of file")
    let lines = d.split("\n")
    let mut hits = 0
    let mut after_minus = false
    let mut after_plus = false
    let mut i = 0
    while i < lines.len() {
        if lines[i] == "\\ No newline at end of file" {
            hits = hits + 1
            if i > 0 and lines[i - 1] == "-y" {
                after_minus = true
            }
            if i > 0 and lines[i - 1] == "+y" {
                after_plus = true
            }
        }
        i = i + 1
    }
    assert hits == 1
    assert after_plus
    assert not after_minus
    assert d.contains("\n-y")
    assert d.contains("\n+y")
}

test "diff identical content with matching newline state stays empty" {
    let same = tui_render_diff("e.mg", "x\n", "x\n", 0, false)
    assert same.find("@@") == -1
    assert same.find("\\ No newline at end of file") == -1
    let same2 = tui_render_diff("e.mg", "x", "x", 0, false)
    assert same2.find("@@") == -1
    assert same2.find("\\ No newline at end of file") == -1
    let newline_only = tui_render_diff("e.mg", "a\nb\n", "a\nb", 0, false)
    assert newline_only.contains("@@ -")
    assert newline_only.contains("\\ No newline at end of file")
    assert newline_only.find("\n-b") != -1
    assert newline_only.find("\n+b") != -1
    let reversed = tui_render_diff("e.mg", "a\nb", "a\nb\n", 0, false)
    assert reversed.contains("@@ -")
    assert reversed.contains("\\ No newline at end of file")
    assert reversed.find("\n-b") != -1
    assert reversed.find("\n+b") != -1
}

test "complete_slash filters, sorts, dedups case-insensitively" {
    let cmds: [str] = ["/model", "/help", "/Model", "/clear", "/compact", "/help"]
    let all = tui_complete_slash("", cmds)
    assert all.len() == 5
    assert all[0] == "/Model"
    assert all[1] == "/clear"
    assert all[2] == "/compact"
    assert all[3] == "/help"
    assert all[4] == "/model"
    let mo = tui_complete_slash("/MO", cmds)
    assert mo.len() == 2
    assert mo[0] == "/Model"
    assert mo[1] == "/model"
    let h = tui_complete_slash("/h", cmds)
    assert h.len() == 1
    assert h[0] == "/help"
    assert tui_complete_slash("/zzz", cmds).len() == 0
    assert tui_complete_slash("/c", cmds).len() == 2
}

test "history_push trims, dedups, evicts" {
    let mut hist: [str] = []
    tui_history_push(hist, "  hello  ", 3)
    assert hist.len() == 1
    assert hist[0] == "hello"
    tui_history_push(hist, "hello", 3)
    assert hist.len() == 1
    tui_history_push(hist, "   ", 3)
    assert hist.len() == 1
    tui_history_push(hist, "", 3)
    assert hist.len() == 1
    tui_history_push(hist, "two", 3)
    tui_history_push(hist, "three", 3)
    assert hist.len() == 3
    tui_history_push(hist, "four", 3)
    assert hist.len() == 3
    assert hist[0] == "two"
    assert hist[1] == "three"
    assert hist[2] == "four"
    tui_history_push(hist, "four", 3)
    assert hist.len() == 3
    tui_history_push(hist, "zero", 0)
    assert hist.len() == 0
    tui_history_push(hist, "after", -4)
    assert hist.len() == 0
}

test "history_push evicts oldest when exceeding a single slot" {
    let mut hist: [str] = []
    tui_history_push(hist, "a", 1)
    tui_history_push(hist, "b", 1)
    assert hist.len() == 1
    assert hist[0] == "b"
    tui_history_push(hist, "b", 1)
    assert hist.len() == 1
    assert hist[0] == "b"
}

test "e2e interactive repl reads stdin line by line and handles slash commands" with fs, exec, env, rand {
    let dir = f"/tmp/mage_e2e_repl_{rand_u64()}"
    fs_mkdir_all(dir)?
    let (root_rc, root, _) = exec_run("pwd", ["-P"], ".", 5000)?
    assert root_rc == 0
    assert fs_exists(f"{root.trim()}/magic.toml")?
    let env_map: Map<str, str> = {}
    let (rc, out, err) = exec_run_ex(resolve_magic_bin(), ["run", "src/main.mg", "--", "repl", "--dir", dir], root.trim(), env_map, "/help\n/status\n/clear\n/exit\n", 20000)?
    assert rc == 0
    assert err == "" or not err.contains("panic")
    assert out.contains("interactive session")
    assert out.contains("Commands: /status, /clear, /exit, /quit")
    assert out.contains("turns=0 history_msgs=0")
    assert out.contains("cleared conversation history")
}

test "unlimited turns defaults and supervisor decision parser" {
    let it = parse_cli_intent(["implement feature"])?
    assert it.max_turns == 0
    assert not it.max_turns_explicit

    let it_zero = parse_cli_intent(["--max-turns", "0", "implement feature"])?
    assert it_zero.max_turns == 0
    assert it_zero.max_turns_explicit

    let rec = parse_team_recipe(r#"{"tasks":[{"id":"t1","prompt":"work"}]}"#)?
    assert rec.max_turns_per_worker == 0

    let coord = coordinator_new(100000, 0, 2, 2, 2)?
    let snap = coord_snapshot(coord)
    assert snap.cap_units == 100000

    assert not should_run_supervisor_checkin(10, 20, 20)
    assert not should_run_supervisor_checkin(0, 0, 20)
    assert not should_run_supervisor_checkin(0, 19, 20)
    assert should_run_supervisor_checkin(0, 20, 20)
    assert should_run_supervisor_checkin(0, 40, 20)

    let (a1, g1) = parse_supervisor_decision(r#"{"action":"continue","guidance":"keep editing"}"#)
    assert a1 == "continue" and g1 == "keep editing"

    let (a2, g2) = parse_supervisor_decision(r#"```json
{"action":"handover","guidance":"summarize and finish"}
```"#)
    assert a2 == "handover" and g2 == "summarize and finish"

    let (a3, g3) = parse_supervisor_decision(r#"{"action":"stop","guidance":"stuck loop"}"#)
    assert a3 == "stop" and g3 == "stuck loop"

    let (a4, g4) = parse_supervisor_decision("not valid json at all")
    assert a4 == "continue" and g4 == ""

    let (a5, g5) = parse_supervisor_decision(r#"{"action":"bogus","guidance":"ignored"}"#)
    assert a5 == "continue" and g5 == ""
}

priv fn mock_supervisor_handover_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_sup_checkin = false
    let mut saw_sup_reasoning_low = false
    let mut saw_handover_msg = false
    let mut req_no: i64 = 1
    while req_no <= 25 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        let body = http_req_body(conn)
        if body.contains("Periodic supervisor check-in at turn 20") {
            saw_sup_checkin = true
            if body.contains("\"reasoning\":{\"effort\":\"low\"}") {
                saw_sup_reasoning_low = true
            }
            let sup_resp = r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"{\"action\":\"handover\",\"guidance\":\"Compact and submit now.\"}"}}],"usage":{"prompt_tokens":80,"completion_tokens":20}}"#
            let _ = http_respond(conn, 200, "application/json", sup_resp)
        } else if req_no <= 19 {
            let r_rd = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{{\"id\":\"c_{req_no}\",\"type\":\"function\",\"function\":{{\"name\":\"read\",\"arguments\":\"{{\\\"path\\\":\\\"note.txt\\\"}}\"}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
            let _ = http_respond(conn, 200, "application/json", r_rd)
        } else if req_no == 20 {
            let r_wr = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","content":"","tool_calls":[{"id":"c_20","type":"function","function":{"name":"write","arguments":"{\"path\":\"note.txt\",\"content\":\"updated_workflow\\n\"}"}}]}}],"usage":{"prompt_tokens":120,"completion_tokens":25}}"#
            let _ = http_respond(conn, 200, "application/json", r_wr)
        } else {
            if body.contains("[supervisor handover]") and body.contains("Compact and submit now.") {
                saw_handover_msg = true
            }
            let r_sub = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","content":"","tool_calls":[{"id":"c_21","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"finished after handover\"}"}}]}}],"usage":{"prompt_tokens":90,"completion_tokens":20}}"#
            let _ = http_respond(conn, 200, "application/json", r_sub)
            break
        }
        req_no += 1
    }
    send(report_ch, f"checkin={saw_sup_checkin} reasoning_low={saw_sup_reasoning_low} handover={saw_handover_msg}")
}

test "live e2e unlimited turns with mock supervisor handover compacts history and finishes cleanly" with fs, net, exec, env, fake_clock(50000), async, rand {
    let dir = f"/tmp/mage_workflow_sup_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/note.txt", "initial\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = ModelRoute(
        name: "sup-mock",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "local_free",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let trace_path = f"{dir}/.mage/trace.jsonl"
    let trace_handle = trace_new_with_run_id(trace_path, "run_sup", 50000)?
    let coord = coordinator_new(500000, 0, 1, 1, 1)?
    let wd = watchdog_new(50000, 1, [], 90000, 180000)
    let mut job_reg = job_registry_new(f"{dir}/.mage/jobs")
    let mut res: Result<(RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_supervisor_handover_server(srv, ch)
        res = run_agent_worker_route_with_jobs(
            "t_sup",
            "w1",
            route,
            false,
            route,
            "k",
            dir,
            "",
            [],
            true,
            false,
            false,
            "",
            1,
            "Read and update note.txt then submit.",
            [],
            0,
            75,
            coord,
            wd,
            trace_handle,
            mut job_reg,
            true
        )
        match res {
            Ok(tup) {
                if tup.0.turns < 21 {
                    let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
                }
            }
            Err(_) {
                let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
            }
        }
    }
    let rep = recv(ch)
    let (rr, _) = res?
    assert rr.status == "submitted"
    assert rr.turns == 21
    assert rr.submission == "finished after handover"
    assert rep.contains("checkin=true")
    assert rep.contains("reasoning_low=true")
    assert rep.contains("handover=true")
    assert fs_read_text(f"{dir}/note.txt")?.contains("updated_workflow")
    let tr = fs_read_text(trace_path)?
    assert tr.contains("supervisor_checkin")
    assert tr.contains("action=handover")
}

test "unlimited max_turns zero accepted by repair validator and coordinator turn limit helper" {
    let ok_zero = repair_effective_max_turns(3, 2, 0)?
    assert ok_zero == 0
    let ok_neg = repair_effective_max_turns(3, 2, -5)?
    assert ok_neg == 0
    let ok_pos = repair_effective_max_turns(3, 2, 7)?
    assert ok_pos == 7
    assert repair_effective_max_turns(0, 2, 5).is_err()
    assert repair_effective_max_turns(3, 0, 5).is_err()

    assert repair_coord_turn_limit(3, 4, 0) == 1000000
    assert repair_coord_turn_limit(3, 4, 2) == max(3 * 4 * (2 + 6) * 2, 1)

    assert coord_turn_limit_for_max_turns(0, 2) == 1000000
    assert coord_turn_limit_for_max_turns(-3, 2) == 1000000
    assert coord_turn_limit_for_max_turns(5, 2) == 10
    assert coord_turn_limit_for_max_turns(1, 2) == 2
    assert coord_turn_limit_for_max_turns(1, 0) == 1

    let c_unlimited = coordinator_new(100000, coord_turn_limit_for_max_turns(0, 2), 1, 1, 1)?
    let snap = coord_snapshot(c_unlimited)
    assert snap.turns_used == 0
}

test "live fail_closed pre_tool hook, plugin tool execution, lsp_info, and REPL slash commands plus TUI status bar" with fs, exec, env, fake_clock(80000), async, rand {
    let dir = f"/tmp/mage_workflow_ext_{rand_u64()}"
    let spill = f"{dir}/.mage/spill"
    fs_mkdir_all(f"{dir}/.mage/tools")?
    fs_mkdir_all(f"{dir}/.mage/hooks")?
    fs_mkdir_all(spill)?
    fs_write_text(f"{dir}/demo.mg", "fn demo() -> i64 {\n    return 1\n}\n")?

    let blocker_sh = f"{dir}/block_run.sh"
    fs_write_text(blocker_sh, "#!/bin/sh\nBODY=$(cat)\ncase \"$BODY\" in\n  *'\"tool\":\"run\"'*) echo 'policy_denied_run' >&2; exit 2 ;;\nesac\nexit 0\n")?
    fs_chmod(blocker_sh, 493)?

    fs_write_text(
        f"{dir}/.mage/hooks/01_guard.json",
        f"{{\"event\":\"pre_tool\",\"name\":\"deny_run\",\"command\":\"{blocker_sh}\",\"args\":[],\"timeout_ms\":5000,\"fail_closed\":true}}"
    )?

    let echo_tool_sh = f"{dir}/plug_echo.sh"
    fs_write_text(echo_tool_sh, "#!/bin/sh\nBODY=$(cat)\nprintf 'plugin_ok:%s:%s' \"$MAGE_TOOL_NAME\" \"$BODY\"\n")?
    fs_chmod(echo_tool_sh, 493)?

    fs_write_text(
        f"{dir}/.mage/tools/01_echo.json",
        f"{{\"name\":\"custom_echo\",\"description\":\"Echo plugin tool\",\"command\":\"{echo_tool_sh}\",\"args\":[],\"schema\":{{\"type\":\"object\",\"properties\":{{\"msg\":{{\"type\":\"string\"}}}}}},\"timeout_ms\":5000,\"allow_mutation\":false}}"
    )?

    fs_write_text(
        f"{dir}/.mage/config.toml",
        "[mcp.local_srv]\ntransport = \"stdio\"\ncmd = \"/bin/cat\"\ntimeout_ms = 5000\n"
    )?

    let coord = coordinator_new(100000, 20, 2, 2, 2)?
    let calls = [
        ToolCall(id: "c_blk", name: "run", input_json: r#"{"cmd":"echo should_not_run"}"#),
        ToolCall(id: "c_plg", name: "custom_echo", input_json: r#"{"msg":"hello_workflow"}"#),
        ToolCall(id: "c_lsp", name: "lsp_info", input_json: r#"{"path":"demo.mg","action":"detect"}"#),
        ToolCall(id: "c_out", name: "outline", input_json: r#"{"path":"demo.mg"}"#)
    ]
    let outs = execute_tool_batch(dir, spill, 1, calls, coord)
    assert outs.len() == 4
    assert not outs[0].ok
    assert outs[0].output.contains("hook_blocked(deny_run)")
    assert outs[0].output.contains("policy_denied_run")

    assert outs[1].ok
    assert outs[1].output.contains("plugin_ok:custom_echo:")
    assert outs[1].output.contains("hello_workflow")

    assert outs[2].ok
    assert outs[2].output.contains("lang=magic")
    assert outs[2].output.contains("bin=magic")

    assert outs[3].ok
    assert outs[3].output.contains("L1: fn demo() -> i64 {")

    let env_map: Map<str, str> = {}
    let _ = exec_run_ex("git", ["init"], dir, env_map, "", 10000)?
    let _ = exec_run_ex("git", ["config", "user.name", "test"], dir, env_map, "", 5000)?
    let _ = exec_run_ex("git", ["config", "user.email", "test@local"], dir, env_map, "", 5000)?
    let _ = exec_run_ex("git", ["add", "demo.mg"], dir, env_map, "", 10000)?
    let _ = exec_run_ex("git", ["commit", "-m", "init"], dir, env_map, "", 10000)?
    fs_write_text(f"{dir}/demo.mg", "fn demo() -> i64 {\n    return 99\n}\n")?

    let (plug_reg, mcp_servers) = load_workspace_extensions(dir)
    assert plug_reg.tools.len() == 1
    assert plug_reg.hooks.len() == 1
    assert mcp_servers.len() == 1
    assert mcp_servers[0].name == "local_srv"

    let dummy_route = default_single_route("https://openrouter.ai/api/v1/chat/completions", "OPENROUTER_API_KEY", "deepseek/v3")
    let (a_diff, out_diff) = repl_handle_slash_command("/diff", dir, dummy_route, 2, 4, "completed", plug_reg, mcp_servers, false)
    assert a_diff == "handled"
    assert out_diff.contains("--- a/demo.mg")
    assert out_diff.contains("-    return 1")
    assert out_diff.contains("+    return 99")

    let (a_lsp, out_lsp) = repl_handle_slash_command("/lsp demo.mg", dir, dummy_route, 2, 4, "completed", plug_reg, mcp_servers, false)
    assert a_lsp == "handled"
    assert out_lsp.contains("lang=magic")

    let (a_mcp, out_mcp) = repl_handle_slash_command("/mcp", dir, dummy_route, 2, 4, "completed", plug_reg, mcp_servers, false)
    assert a_mcp == "handled"
    assert out_mcp.contains("local_srv")

    let (a_plg, out_plg) = repl_handle_slash_command("/plugins", dir, dummy_route, 2, 4, "completed", plug_reg, mcp_servers, false)
    assert a_plg == "handled"
    assert out_plg.contains("custom_echo")
    assert out_plg.contains("deny_run")

    let (a_cmp, out_cmp) = repl_handle_slash_command("/complete /p", dir, dummy_route, 2, 4, "completed", plug_reg, mcp_servers, false)
    assert a_cmp == "handled"
    assert out_cmp.contains("/plugins")

    let bar_plain = tui_render_status_bar(TuiStatus(
        route_name: "openrouter",
        model: "deepseek/v3",
        turns: 3,
        input_tokens: 1500,
        output_tokens: 400,
        cache_hit_pct: 60,
        cost_micro_usd: 2500,
        active_workers: 1,
        phase: "completed",
        elapsed_ms: 420,
        width: 120
    ), false)
    assert bar_plain.contains("[completed]")
    assert bar_plain.contains("openrouter/deepseek/v3")
    assert bar_plain.contains("3t")
    assert bar_plain.contains("$0.0025")
    assert tui_visible_len(bar_plain) == bar_plain.len()

    let (pwd_rc, pwd_out, _) = exec_run("pwd", [], "", 5000)?
    assert pwd_rc == 0
    let repo_root = pwd_out.trim()
    let bin = f"{repo_root}/mage"
    let mut repl_env: Map<str, str> = {}
    repl_env.set("NO_COLOR", "1")
    let (rc, rout, rerr) = if fs_exists(bin)? {
        exec_run_ex(bin, ["repl", "--dir", dir], dir, repl_env, "/diff\n/lsp demo.mg\n/mcp\n/plugins\n/complete /d\n/exit\n", 10000)?
    } else {
        exec_run_ex(resolve_magic_bin(), ["run", f"{repo_root}/src/main.mg", "--", "repl", "--dir", dir], dir, repl_env, "/diff\n/lsp demo.mg\n/mcp\n/plugins\n/complete /d\n/exit\n", 15000)?
    }
    assert rc == 0
    assert rerr == "" or not rerr.contains("panic")
    assert rout.contains("interactive session")
    assert rout.contains("+    return 99")
    assert rout.contains("lang=magic")
    assert rout.contains("local_srv")
    assert rout.contains("custom_echo")
    assert rout.contains("/diff")
    assert tui_visible_len(rout) == rout.len()
}

priv fn mock_429_any_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut calls: i64 = 0
    while calls < 5 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        let body = http_req_body(conn)
        if body.len() > 0 {
            calls += 1
        }
        let _ = http_respond(conn, 429, "application/json", "{\"error\":{\"message\":\"rate limited\"}}")
    }
    send(report_ch, f"calls={calls}")
}

priv fn g1_hold_permit_then_release_after(coord: Mutex<Coordinator>, ready: chan<i64>, delay_ms: i64) needs { clock, async } {
    match coord_acquire_provider_turn_ex(coord, 1000, 100) {
        Ok(tup) {
            let (lease, _, _) = tup
            send(ready, 1)
            sleep_ms(delay_ms)
            let _ = coord_refund_provider_turn(coord, move lease)
        }
        Err(_) => send(ready, 0)
    }
}

priv fn g1_supervisor_probe_real(
    coord: Mutex<Coordinator>,
    bmode: BillingMode,
    route: ModelRoute,
    trace_handle: TraceHandle,
    workdir: str,
    hard_ms: i64,
    done: chan<str>
) needs { net, exec, fs, clock, env, async } {
    let chk_req = TurnRequest(
        system_prompt: "You are a concise supervisor deciding whether a running coding session should CONTINUE or WRAP_UP.",
        messages: [CanonicalMessage(role: "user", content: "Soft-timeout health check at elapsed_s=0, turns=1/0, mutations=1, cost_micro_usd=0, active_jobs=0. Decide.", tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: 256,
        timeout_ms: 30000,
        stream: false,
        provider_ignore: [],
        workdir: workdir
    )
    match perform_soft_timeout_supervisor_check(coord, bmode, route, "k", chk_req, hard_ms, 0, trace_handle, "t_g1_exp", "w2", 1) {
        Ok(oc) => send(done, f"ok:{oc.decision}"),
        Err(reason) => send(done, f"err:{reason}")
    }
}

test "soft-timeout supervisor refuses to send when the hard deadline expires while waiting for a permit" with fs, net, exec, env, fake_clock(140000), async, rand {
    let dir = f"/tmp/mage_workflow_g1_wait_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/note.txt", "initial\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = ModelRoute(
        name: "g1-wait",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let trace_path = f"{dir}/.mage/trace.jsonl"
    let trace_handle = trace_new_with_run_id(trace_path, "run_g1_wait", 140000)?
    let sub_mode = parse_billing_mode("subscription")
    let coord_wait = coordinator_new(500000000, 10, 1, 1, 1)?
    let ready: chan<i64> = chan(1)
    let done: chan<str> = chan(1)
    let mut probe_out = ""

    scope {
        spawn mock_429_any_server(srv, ch)
        spawn g1_hold_permit_then_release_after(coord_wait, ready, 400)
        let got = recv(ready)
        assert got == 1
        spawn g1_supervisor_probe_real(coord_wait, sub_mode, route, trace_handle, dir, 100, done)
        probe_out = recv(done)
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let rep = recv(ch)
    assert rep == "calls=0"
    assert probe_out == "err:hard_timeout"
    let snap_wait = coord_snapshot(coord_wait)
    assert snap_wait.spent_units == 0
    assert snap_wait.total_refunds == 1
    assert snap_wait.total_forfeited_units == 0
    assert snap_wait.reserved_units == 0
    assert snap_wait.provider_inflight == 0
    assert snap_wait.turns_used == 0
    let tr_wait = fs_read_text(trace_path)?
    assert tr_wait.contains("soft_timeout_check_denied")
    assert tr_wait.contains("hard_timeout_after_wait")
    assert not tr_wait.contains("\"event\":\"llm_turn\"")
}

test "magic quick reference is injected only when magic.toml exists in the repo root" with fs, rand {
    let dir = f"/tmp/mage_workflow_quickref_{rand_u64()}"
    fs_mkdir_all(dir)?
    assert magic_quick_reference_for_workdir(dir) == ""
    fs_write_text(f"{dir}/magic.toml", "[package]\nname = \"demo\"\n")?
    let qr = magic_quick_reference_for_workdir(dir)
    assert qr.contains("Magic Quick Reference")
    assert qr.contains("fn ")
    assert qr.contains("struct ")
    assert qr.contains("enum ")
    assert qr.contains("Result<T, str>")
    assert qr.contains("Option<T>")
    assert qr.contains("match ")
    assert qr.contains("let mut")
    assert qr.contains("f\"")
    assert qr.contains("needs { fs, exec, net, clock")
    assert qr.contains("ZERO comments")
    assert qr.contains("magic check --json")
    assert qr.contains("magic test")
    assert qr.len() < 3000
}

test "tool_search_fast passes max-filesize and exclusion globs to rg" with fs, exec, rand {
    let dir = f"/tmp/mage_workflow_fastrg_{rand_u64()}"
    fs_mkdir_all(f"{dir}/src")?
    fs_mkdir_all(f"{dir}/.mage")?
    fs_mkdir_all(f"{dir}/target")?
    fs_write_text(f"{dir}/src/keep.mg", "needle_token here\n")?
    fs_write_text(f"{dir}/.mage/spill.log", "needle_token hidden\n")?
    fs_write_text(f"{dir}/target/out.txt", "needle_token hidden\n")?
    let (out, m, _, _) = tool_search_fast(dir, "needle_token", "", "", 50)?
    assert m == 1
    assert out.contains("src/keep.mg:1:")
    assert not out.contains("spill.log")
    assert not out.contains("target/out.txt")
}
