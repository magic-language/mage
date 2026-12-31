struct CompactConfig {
    context_limit_tokens: i64
    trigger_pct: i64
    keep_recent_messages: i64
    max_summary_chars: i64
    invariant context_limit_tokens > 0 and trigger_pct >= 10 and trigger_pct <= 95 and keep_recent_messages >= 1 and max_summary_chars >= 256
}

struct CompactResult {
    compacted: bool
    messages_json: [str]
    original_count: i64
    compacted_count: i64
    dropped_count: i64
    tokens_before: i64
    tokens_after: i64
    summary_text: str
    exceeds_limit: bool
}

fn default_compact_config(context_limit_tokens: i64) -> CompactConfig {
    let lim = if context_limit_tokens <= 0 { 128000 } else { context_limit_tokens }
    return CompactConfig(
        context_limit_tokens: lim,
        trigger_pct: 75,
        keep_recent_messages: 6,
        max_summary_chars: 4096
    )
}

fn estimate_tokens_from_chars(char_count: i64) -> i64 {
    requires char_count >= 0 and char_count <= 4000000000
    ensures result >= 0
    if char_count == 0 {
        return 0
    }
    return (char_count + 3) / 4
}

fn estimate_tokens(text: str) -> i64 {
    let n = text.len()
    if n <= 0 {
        return 0
    }
    if n > 4000000000 {
        return 1000000000
    }
    return estimate_tokens_from_chars(n)
}

fn estimate_messages_tokens(messages_json: [str]) -> i64 {
    let mut total: i64 = 0
    for m in messages_json {
        total += estimate_tokens(m) + 4
    }
    return total
}

fn compaction_threshold_tokens(cfg: CompactConfig) -> i64 {
    requires cfg.context_limit_tokens <= 100000000
    ensures result >= 0 and result <= cfg.context_limit_tokens
    return cfg.context_limit_tokens * cfg.trigger_pct / 100
}

fn needs_compaction(messages_json: [str], cfg: CompactConfig) -> bool {
    if messages_json.len() <= 1 {
        return false
    }
    if cfg.context_limit_tokens > 100000000 {
        return false
    }
    let est = estimate_messages_tokens(messages_json)
    if est > cfg.context_limit_tokens {
        return true
    }
    if messages_json.len() <= cfg.keep_recent_messages + 1 {
        return false
    }
    return est >= compaction_threshold_tokens(cfg)
}

priv fn cmp_slice(t: str, start: i64, stop: i64) -> str {
    let n = t.len()
    let a = if start < 0 { 0 } else { start }
    let b = if stop > n { n } else { stop }
    if a >= b {
        return ""
    }
    return t.slice(a, b)
}

priv fn cmp_clip(t: str, max_chars: i64) -> str {
    let n = t.len()
    if max_chars <= 0 {
        return ""
    }
    if n <= max_chars {
        return t
    }
    if max_chars <= 3 {
        return cmp_slice(t, 0, max_chars)
    }
    return cmp_slice(t, 0, max_chars - 3) + "..."
}

priv fn cmp_find(t: str, needle: str) -> i64 {
    return t.find(needle)
}

priv fn cmp_role_of(msg_json: str) -> str {
    let raw = msg_json.trim()
    if json_valid(raw) {
        match json_get_str(raw, "role") {
            Ok(r) {
                if r != "" {
                    return r
                }
            }
            Err(_) {}
        }
    }
    if raw.contains("\"role\":\"tool\"") {
        return "tool"
    }
    if raw.contains("\"role\":\"assistant\"") {
        return "assistant"
    }
    if raw.contains("\"role\":\"system\"") {
        return "system"
    }
    return "user"
}

priv fn cmp_has_tool_call(msg_json: str) -> bool {
    if msg_json.contains("\"tool_calls\"") {
        return true
    }
    if msg_json.contains("\"type\":\"tool_use\"") {
        return true
    }
    return false
}

priv fn cmp_has_tool_result(msg_json: str) -> bool {
    if msg_json.contains("\"type\":\"tool_result\"") {
        return true
    }
    if msg_json.contains("\"role\":\"tool\"") {
        return true
    }
    if msg_json.contains("\"tool_call_id\"") {
        return true
    }
    return false
}

priv fn cmp_needs_backstep(msg_json: str) -> bool {
    if cmp_has_tool_result(msg_json) {
        return true
    }
    if cmp_role_of(msg_json) == "tool" {
        return true
    }
    return false
}

priv fn cmp_extract_names(raw: str) -> str {
    let mut out = ""
    let mut rest = raw
    let mut count = 0
    while count < 4 {
        let idx = cmp_find(rest, "\"name\":\"")
        if idx < 0 {
            count = 4
        } else {
            let tail = cmp_slice(rest, idx + 8, rest.len())
            let endq = cmp_find(tail, "\"")
            let nm = if endq < 0 {
                cmp_clip(tail, 24)
            } else {
                cmp_slice(tail, 0, endq)
            }
            if nm != "" {
                if out == "" {
                    out = nm
                } else {
                    out = out + "," + nm
                }
            }
            if endq < 0 {
                count = 4
            } else {
                rest = cmp_slice(tail, endq + 1, tail.len())
                count += 1
            }
        }
    }
    return out
}

priv fn cmp_snippet(msg_json: str, budget: i64) -> str {
    let raw = msg_json.trim()
    let mut content = ""
    if json_valid(raw) {
        match json_get_str(raw, "content") {
            Ok(c) => content = c
            Err(_) {}
        }
    }
    let is_tool = cmp_has_tool_call(raw) or cmp_has_tool_result(raw)
    if content == "" {
        return cmp_clip(raw, budget)
    }
    if not is_tool {
        return cmp_clip(content, budget)
    }
    let head_budget = if budget / 2 < 16 { 16 } else { budget / 2 }
    let tail_budget = if budget - head_budget < 16 { 16 } else { budget - head_budget }
    return cmp_clip(content, head_budget) + " | " + cmp_clip(raw, tail_budget)
}

priv fn cmp_tool_note(msg_json: str) -> str {
    let raw = msg_json.trim()
    let is_call = cmp_has_tool_call(raw)
    let is_res = cmp_has_tool_result(raw)
    if not is_call and not is_res {
        return ""
    }
    let names = cmp_extract_names(raw)
    if is_call {
        if names != "" {
            return f" tool_call[{names}]"
        }
        return " tool_call"
    }
    return " tool_result"
}

priv fn cmp_build_summary(messages_json: [str], split_idx: i64, max_chars: i64) -> str {
    let n = messages_json.len()
    let dropped = split_idx - 1
    let mut body = f"[compacted_history]\nCompacted {dropped} earlier message(s) from a {n}-message history.\n"
    let raw_budget = max_chars / 4
    let bounded = if raw_budget < 24 { 24 } else { raw_budget }
    let per_budget = if bounded > 160 { 160 } else { bounded }
    let mut i = 1
    while i < split_idx {
        let m = messages_json[i]
        let role = cmp_role_of(m)
        let note = cmp_tool_note(m)
        let snip = cmp_snippet(m, per_budget)
        body = body + f"{i}. [{role}]{note}: {snip}\n"
        i += 1
    }
    if body.len() <= max_chars {
        return body
    }
    return cmp_clip(body, max_chars)
}

priv fn cmp_truncate_tool_result_msg(msg_json: str, max_content_chars: i64) -> (str, bool) {
    let raw = msg_json.trim()
    let cap = if max_content_chars < 32 { 32 } else { max_content_chars }
    if not json_valid(raw) {
        return (msg_json, false)
    }
    let role = cmp_role_of(raw)
    if role == "tool" {
        let cid = match json_get_str(raw, "tool_call_id") {
            Ok(s) => s
            Err(_) => ""
        }
        let content = match json_get_str(raw, "content") {
            Ok(s) => s
            Err(_) => ""
        }
        if content.len() <= cap {
            return (msg_json, false)
        }
        let clipped = cmp_clip(content, cap) + " [truncated_for_context_limit]"
        return (f"{{\"role\":\"tool\",\"tool_call_id\":{json_escape(cid)},\"content\":{json_escape(clipped)}}}", true)
    }
    if raw.contains("\"type\":\"tool_result\"") {
        match json_get_raw(raw, "content") {
            Ok(arr_raw) {
                match json_array_items(arr_raw) {
                    Ok(items) {
                        let mut changed = false
                        let sb = StrBuf.new(256)
                        sb.push("{\"role\":\"user\",\"content\":[")
                        let mut i: i64 = 0
                        while i < items.len() {
                            if i > 0 {
                                sb.push(",")
                            }
                            let it = items[i]
                            let kind = match json_get_str(it, "type") {
                                Ok(s) => s
                                Err(_) => ""
                            }
                            if kind == "tool_result" {
                                let tid = match json_get_str(it, "tool_use_id") {
                                    Ok(s) => s
                                    Err(_) => ""
                                }
                                let c = match json_get_str(it, "content") {
                                    Ok(s) => s
                                    Err(_) => ""
                                }
                                if c.len() > cap {
                                    let clipped = cmp_clip(c, cap) + " [truncated_for_context_limit]"
                                    sb.push(f"{{\"type\":\"tool_result\",\"tool_use_id\":{json_escape(tid)},\"content\":{json_escape(clipped)}}}")
                                    changed = true
                                } else {
                                    sb.push(it)
                                }
                            } else {
                                sb.push(it)
                            }
                            i += 1
                        }
                        sb.push("]}")
                        if changed {
                            return (sb.to_str(), true)
                        }
                    }
                    Err(_) {}
                }
            }
            Err(_) {}
        }
    }
    return (msg_json, false)
}

priv fn cmp_truncate_generic_msg(msg_json: str, max_content_chars: i64) -> (str, bool) {
    let raw = msg_json.trim()
    let cap = if max_content_chars < 32 { 32 } else { max_content_chars }
    if not json_valid(raw) {
        return (msg_json, false)
    }
    if cmp_has_tool_call(raw) or cmp_has_tool_result(raw) {
        return (msg_json, false)
    }
    let role = cmp_role_of(raw)
    let content = match json_get_str(raw, "content") {
        Ok(s) => s
        Err(_) => return (msg_json, false)
    }
    if content.len() <= cap {
        return (msg_json, false)
    }
    let clipped = cmp_clip(content, cap) + " [truncated_for_context_limit]"
    return (f"{{\"role\":{json_escape(role)},\"content\":{json_escape(clipped)}}}", true)
}

priv fn cmp_enforce_upper_bound(msgs: [str], cfg: CompactConfig) -> ([str], bool) {
    let mut cur: [str] = []
    for m in msgs {
        cur.push(m)
    }
    let mut changed = false
    if estimate_messages_tokens(cur) <= cfg.context_limit_tokens {
        return (cur, false)
    }
    let mut caps: [i64] = [2048, 512, 128, 48]
    for cap in caps {
        if estimate_messages_tokens(cur) <= cfg.context_limit_tokens {
            break
        }
        let mut i: i64 = 1
        while i < cur.len() {
            if estimate_messages_tokens(cur) <= cfg.context_limit_tokens {
                break
            }
            let (nm, did) = cmp_truncate_tool_result_msg(cur[i], cap)
            if did {
                cur[i] = nm
                changed = true
            }
            i += 1
        }
    }
    for cap in caps {
        if estimate_messages_tokens(cur) <= cfg.context_limit_tokens {
            break
        }
        let mut i: i64 = 1
        while i < cur.len() {
            if estimate_messages_tokens(cur) <= cfg.context_limit_tokens {
                break
            }
            let (nm, did) = cmp_truncate_generic_msg(cur[i], cap)
            if did {
                cur[i] = nm
                changed = true
            }
            i += 1
        }
    }
    return (cur, changed)
}

fn compact_messages(messages_json: [str], cfg: CompactConfig) -> CompactResult {
    let tok_before = estimate_messages_tokens(messages_json)
    let orig_len = messages_json.len()
    if not needs_compaction(messages_json, cfg) {
        return CompactResult(
            compacted: false,
            messages_json: messages_json,
            original_count: orig_len,
            compacted_count: orig_len,
            dropped_count: 0,
            tokens_before: tok_before,
            tokens_after: tok_before,
            summary_text: "",
            exceeds_limit: tok_before > cfg.context_limit_tokens
        )
    }
    let keep = if cfg.keep_recent_messages < 1 { 1 } else { cfg.keep_recent_messages }
    let mut split_idx = orig_len - keep
    if split_idx < 1 {
        split_idx = 1
    }
    while split_idx > 1 and cmp_needs_backstep(messages_json[split_idx]) {
        split_idx -= 1
    }
    let dropped = split_idx - 1
    let mut out: [str] = []
    let mut summary_text = ""
    let mut did_compact = false
    if dropped > 0 {
        summary_text = cmp_build_summary(messages_json, split_idx, cfg.max_summary_chars)
        let summary_msg = f"{{\"role\":\"user\",\"content\":{json_escape(summary_text)}}}"
        out.push(messages_json[0])
        out.push(summary_msg)
        let mut j = split_idx
        while j < orig_len {
            out.push(messages_json[j])
            j += 1
        }
        did_compact = true
    } else {
        for m in messages_json {
            out.push(m)
        }
    }
    if estimate_messages_tokens(out) > cfg.context_limit_tokens {
        let (bounded, did_trunc) = cmp_enforce_upper_bound(out, cfg)
        if did_trunc {
            out = bounded
            did_compact = true
            if summary_text == "" {
                summary_text = "[compacted_history]\nTruncated oversized messages to enforce context limit."
            }
        }
    }
    let tok_after = estimate_messages_tokens(out)
    return CompactResult(
        compacted: did_compact,
        messages_json: out,
        original_count: orig_len,
        compacted_count: out.len(),
        dropped_count: if dropped > 0 { dropped } else { 0 },
        tokens_before: tok_before,
        tokens_after: tok_after,
        summary_text: summary_text,
        exceeds_limit: tok_after > cfg.context_limit_tokens
    )
}

fn compact_messages_strict(messages_json: [str], cfg: CompactConfig) -> Result<CompactResult, str> {
    let res = compact_messages(messages_json, cfg)
    if res.exceeds_limit or res.tokens_after > cfg.context_limit_tokens {
        return Err(f"context_limit_exceeded: tokens_after={res.tokens_after} limit={cfg.context_limit_tokens}")
    }
    return Ok(res)
}
