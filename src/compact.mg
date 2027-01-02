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

fn make_compact_config(context_limit_tokens: i64, trigger_pct: i64, keep_recent_messages: i64, max_summary_chars: i64) -> CompactConfig {
    let lim = if context_limit_tokens <= 0 { 128000 } else { context_limit_tokens }
    let pct = if trigger_pct < 10 { 10 } else if trigger_pct > 95 { 95 } else { trigger_pct }
    let keep = if keep_recent_messages < 1 { 1 } else { keep_recent_messages }
    let max_sum = if max_summary_chars < 256 { 256 } else { max_summary_chars }
    return CompactConfig(
        context_limit_tokens: lim,
        trigger_pct: pct,
        keep_recent_messages: keep,
        max_summary_chars: max_sum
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

fn compact_threshold_min_pct() -> i64 {
    return 20
}

fn compact_threshold_max_pct() -> i64 {
    return 95
}

fn clamp_compact_trigger_pct_runtime(pct: i64) -> i64 {
    let lo = compact_threshold_min_pct()
    let hi = compact_threshold_max_pct()
    if pct < lo {
        return lo
    }
    if pct > hi {
        return hi
    }
    return pct
}

fn estimate_request_overhead_tokens(system_prompt: str, tool_schemas_json: [str], reserved_output_tokens: i64) -> i64 {
    let sys = estimate_tokens(system_prompt)
    let tools = estimate_messages_tokens(tool_schemas_json)
    let reserved = if reserved_output_tokens < 0 { 0 } else { reserved_output_tokens }
    return sys + tools + reserved
}

fn effective_message_budget(cfg: CompactConfig, overhead_tokens: i64) -> i64 {
    ensures result >= 1
    let ov = if overhead_tokens < 0 { 0 } else { overhead_tokens }
    let avail = cfg.context_limit_tokens - ov
    if avail < 1 {
        return 1
    }
    return avail
}

priv fn cmp_with_budget(cfg: CompactConfig, budget: i64) -> CompactConfig {
    requires budget >= 1
    return CompactConfig(
        context_limit_tokens: budget,
        trigger_pct: clamp_compact_trigger_pct_runtime(cfg.trigger_pct),
        keep_recent_messages: cfg.keep_recent_messages,
        max_summary_chars: cfg.max_summary_chars
    )
}

fn compact_messages_with_overhead(messages_json: [str], cfg: CompactConfig, system_prompt: str, tool_schemas_json: [str], reserved_output_tokens: i64) -> CompactResult {
    let overhead = estimate_request_overhead_tokens(system_prompt, tool_schemas_json, reserved_output_tokens)
    let budget = effective_message_budget(cfg, overhead)
    let eff = cmp_with_budget(cfg, budget)
    let res = compact_messages(messages_json, eff)
    let total_after = res.tokens_after + overhead
    return CompactResult(
        compacted: res.compacted,
        messages_json: res.messages_json,
        original_count: res.original_count,
        compacted_count: res.compacted_count,
        dropped_count: res.dropped_count,
        tokens_before: res.tokens_before,
        tokens_after: res.tokens_after,
        summary_text: res.summary_text,
        exceeds_limit: total_after > cfg.context_limit_tokens
    )
}

fn compact_messages_strict_with_overhead(messages_json: [str], cfg: CompactConfig, system_prompt: str, tool_schemas_json: [str], reserved_output_tokens: i64) -> Result<CompactResult, str> {
    let overhead = estimate_request_overhead_tokens(system_prompt, tool_schemas_json, reserved_output_tokens)
    let res = compact_messages_with_overhead(messages_json, cfg, system_prompt, tool_schemas_json, reserved_output_tokens)
    let total_after = res.tokens_after + overhead
    if res.exceeds_limit or total_after > cfg.context_limit_tokens {
        return Err(f"context_limit_exceeded: tokens_after={total_after} limit={cfg.context_limit_tokens} overhead={overhead}")
    }
    return Ok(res)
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

priv fn cmp_is_summary_text(t: str) -> bool {
    let s = t.trim()
    if s == "" {
        return false
    }
    if s.starts_with("[compacted_history]") {
        return true
    }
    if s.starts_with("[supervisor handover]") {
        return true
    }
    if s.contains("[compacted_history]") {
        return true
    }
    if s.contains("[supervisor handover]") {
        return true
    }
    return false
}

priv fn cmp_prior_summary_text(msg_json: str) -> str {
    let raw = msg_json.trim()
    let mut content = ""
    if json_valid(raw) {
        match json_get_str(raw, "content") {
            Ok(c) => content = c
            Err(_) {}
        }
    }
    if content == "" {
        if cmp_is_summary_text(raw) {
            return raw
        }
        return ""
    }
    if cmp_is_summary_text(content) {
        return content
    }
    return ""
}

priv fn cmp_summary_signature(t: str) -> str {
    let s = t.trim()
    if s.len() > 120 {
        return cmp_slice(s, 0, 120)
    }
    return s
}

priv fn cmp_merge_summary_text(prior: str, fresh: str) -> str {
    let a = prior.trim()
    let b = fresh.trim()
    if a == "" {
        return b
    }
    if b == "" {
        return a
    }
    let sb = cmp_summary_signature(b)
    if cmp_summary_signature(a) == sb {
        return a
    }
    if sb != "" and a.contains(sb) {
        return a
    }
    return a + "\n" + b
}

priv fn cmp_roleish(msg_json: str) -> str {
    let r = cmp_role_of(msg_json)
    if r == "system" or r == "assistant" or r == "tool" {
        return r
    }
    return "user"
}

priv fn cmp_message_text_of(msg_json: str) -> str {
    let raw = msg_json.trim()
    if not json_valid(raw) {
        return ""
    }
    let fields = match cmp_object_fields(raw) {
        Ok(f) => f
        Err(_) => return ""
    }
    let content_raw = cmp_object_get(fields.1, fields.0, "content")
    if content_raw == "" {
        return ""
    }
    if not content_raw.starts_with("[") {
        return cmp_str_field_raw(fields.1, fields.0, "content")
    }
    let items = match json_array_items(content_raw) {
        Ok(it) => it
        Err(_) => return ""
    }
    let mut out = ""
    let mut i: i64 = 0
    while i < items.len() {
        let it = items[i]
        let kind = match json_get_str(it, "type") {
            Ok(s) => s
            Err(_) => ""
        }
        if kind == "text" or kind == "input_text" or kind == "output_text" {
            let t = match json_get_str(it, "text") {
                Ok(s) => s
                Err(_) => ""
            }
            if t != "" {
                if out != "" {
                    out = out + "\n"
                }
                out = out + t
            }
        }
        i += 1
    }
    return out
}

priv fn cmp_text_block_json(text: str) -> str {
    let sb = StrBuf.new(text.len() + 32)
    sb.push("{\"type\":\"text\",\"text\":")
    sb.push(json_escape(text))
    sb.push("}")
    return sb.to_str()
}

priv fn cmp_append_text_to_message(msg_json: str, extra: str) -> str {
    let raw = msg_json.trim()
    if extra == "" {
        return msg_json
    }
    if not json_valid(raw) {
        return msg_json
    }
    let fields = match cmp_object_fields(raw) {
        Ok(f) => f
        Err(_) => return msg_json
    }
    let keys = fields.0
    let vals = fields.1
    let content_raw = cmp_object_get(vals, keys, "content")
    if content_raw == "" {
        let (nk, nv) = cmp_object_set(keys, vals, "content", json_escape(extra))
        return cmp_render_fields(nk, nv)
    }
    if content_raw.starts_with("[") {
        let trimmed = content_raw.trim()
        let inner = cmp_slice(trimmed, 1, trimmed.len() - 1).trim()
        let block = cmp_text_block_json(extra)
        let new_raw = if inner == "" {
            "[" + block + "]"
        } else {
            "[" + block + "," + inner + "]"
        }
        let (nk, nv) = cmp_object_set(keys, vals, "content", new_raw)
        return cmp_render_fields(nk, nv)
    }
    let cur = cmp_str_field_raw(vals, keys, "content")
    let merged = if cur == "" { extra } else { cur + "\n\n" + extra }
    let (nk, nv) = cmp_object_set(keys, vals, "content", json_escape(merged))
    return cmp_render_fields(nk, nv)
}
priv fn cmp_collect_prior_summaries(messages_json: [str], split_idx: i64) -> str {
    let mut prior = ""
    let mut i: i64 = 1
    while i < split_idx {
        let found = cmp_prior_summary_text(messages_json[i])
        if found != "" {
            prior = cmp_merge_summary_text(prior, found)
        }
        i += 1
    }
    return prior
}

priv fn cmp_pick_summary_role(first_msg: str, tail_msg: str, tail_is_after_floor: bool) -> str {
    let first_role = cmp_roleish(first_msg)
    let first_floats = first_role == "system" or first_role == "tool"
    if first_floats {
        return "user"
    }
    if not tail_is_after_floor {
        return "user"
    }
    let tail_role = cmp_roleish(tail_msg)
    if tail_role == "user" {
        return "assistant"
    }
    return "user"
}

priv fn cmp_assemble_compacted(floor_msg: str, summary_msg: str, tail: [str], floor_floats: bool) -> [str] {
    let mut out: [str] = []
    let first_role = cmp_roleish(floor_msg)
    out.push(floor_msg)
    let tail_is_user = tail.len() > 0 and cmp_roleish(tail[0]) == "user"
    let sum_role = cmp_roleish(summary_msg)
    if sum_role == "user" and (first_role == "user" or tail_is_user) {
        let role_msg = f"{{\"role\":\"assistant\",\"content\":{json_escape(cmp_message_text_of(summary_msg))}}}"
        out.push(role_msg)
    } else {
        out.push(summary_msg)
    }
    for m in tail {
        out.push(m)
    }
    return out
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

priv fn cmp_skip_ws(t: str, from: i64) -> i64 {
    let n = t.len()
    let mut i = from
    while i < n {
        let ch = t[i..i + 1]
        if ch == " " or ch == "\n" or ch == "\t" or ch == "\r" {
            i += 1
        } else {
            return i
        }
    }
    return i
}

priv fn cmp_span_from(t: str, start: i64) -> i64 {
    let n = t.len()
    let s = cmp_skip_ws(t, start)
    if s >= n {
        return s
    }
    let first = t[s..s + 1]
    if first == "\"" {
        let mut i = s + 1
        while i < n {
            let ch = t[i..i + 1]
            if ch == "\\" {
                i += 2
            } else if ch == "\"" {
                return i + 1
            } else {
                i += 1
            }
        }
        return n
    }
    if first == "{" or first == "[" {
        let open = first
        let close = if first == "{" { "}" } else { "]" }
        let mut depth: i64 = 0
        let mut i = s
        while i < n {
            let ch = t[i..i + 1]
            if ch == "\"" {
                i = cmp_span_from(t, i)
                continue
            }
            if ch == open {
                depth += 1
            } else if ch == close {
                depth -= 1
                if depth <= 0 {
                    return i + 1
                }
            }
            i += 1
        }
        return n
    }
    let mut i = s
    while i < n {
        let ch = t[i..i + 1]
        if ch == "," or ch == "}" or ch == "]" or ch == " " or ch == "\n" or ch == "\t" or ch == "\r" {
            return i
        }
        i += 1
    }
    return n
}

priv fn cmp_object_fields(t: str) -> Result<([str], [str]), str> {
    let n = t.len()
    let s = cmp_skip_ws(t, 0)
    if s >= n or t[s..s + 1] != "{" {
        return Err("not_object")
    }
    let mut keys: [str] = []
    let mut vals: [str] = []
    let mut i = cmp_skip_ws(t, s + 1)
    if i < n and t[i..i + 1] == "}" {
        return Ok((keys, vals))
    }
    while i < n {
        let kstart = i
        let kend = cmp_span_from(t, kstart)
        let kraw = cmp_slice(t, kstart, kend)
        let k = match json_parse_str(kraw) {
            Ok(x) => x
            Err(_) => return Err("bad_key")
        }
        let colon = cmp_skip_ws(t, kend)
        if colon >= n or t[colon..colon + 1] != ":" {
            return Err("bad_colon")
        }
        let vstart = cmp_skip_ws(t, colon + 1)
        let vend = cmp_span_from(t, vstart)
        let vraw = cmp_slice(t, vstart, vend)
        keys.push(k)
        vals.push(vraw)
        i = cmp_skip_ws(t, vend)
        if i < n and t[i..i + 1] == "," {
            i = cmp_skip_ws(t, i + 1)
            continue
        }
        break
    }
    return Ok((keys, vals))
}

priv fn cmp_render_fields(keys: [str], vals: [str]) -> str {
    let sb = StrBuf.new(256)
    sb.push("{")
    let mut i = 0
    while i < keys.len() {
        if i > 0 {
            sb.push(",")
        }
        sb.push(json_escape(keys[i]))
        sb.push(":")
        sb.push(vals[i])
        i += 1
    }
    sb.push("}")
    return sb.to_str()
}

priv fn cmp_object_get(vals: [str], keys: [str], key: str) -> str {
    let mut i = 0
    while i < keys.len() {
        if keys[i] == key {
            return vals[i]
        }
        i += 1
    }
    return ""
}

priv fn cmp_object_set(keys: [str], vals: [str], key: str, new_raw: str) -> ([str], [str]) {
    let mut nk: [str] = []
    let mut nv: [str] = []
    let mut found = false
    let mut i = 0
    while i < keys.len() {
        if keys[i] == key {
            nk.push(key)
            nv.push(new_raw)
            found = true
        } else {
            nk.push(keys[i])
            nv.push(vals[i])
        }
        i += 1
    }
    if not found {
        nk.push(key)
        nv.push(new_raw)
    }
    return (nk, nv)
}

priv fn cmp_str_field_raw(vals: [str], keys: [str], key: str) -> str {
    let raw = cmp_object_get(vals, keys, key)
    if raw == "" {
        return ""
    }
    match json_parse_str(raw) {
        Ok(s) => return s
        Err(_) => return ""
    }
}

priv fn cmp_truncate_text_in_object(obj_json: str, new_content: str) -> str {
    let raw = obj_json.trim()
    if not json_valid(raw) {
        return obj_json
    }
    let fields = match cmp_object_fields(raw) {
        Ok(f) => f
        Err(_) => return obj_json
    }
    let mut keys = fields.0
    let mut vals = fields.1
    let (nk, nv) = cmp_object_set(keys, vals, "content", json_escape(new_content))
    keys = nk
    vals = nv
    return cmp_render_fields(keys, vals)
}

priv fn cmp_truncate_raw_content_in_object(obj_json: str, new_content_raw: str) -> str {
    let raw = obj_json.trim()
    if not json_valid(raw) {
        return obj_json
    }
    let fields = match cmp_object_fields(raw) {
        Ok(f) => f
        Err(_) => return obj_json
    }
    let mut keys = fields.0
    let mut vals = fields.1
    let (nk, nv) = cmp_object_set(keys, vals, "content", new_content_raw)
    keys = nk
    vals = nv
    return cmp_render_fields(keys, vals)
}

priv fn cmp_truncate_text_blocks_array(arr_raw: str, cap: i64) -> (str, bool) {
    if not arr_raw.starts_with("[") {
        return (arr_raw, false)
    }
    let items = match json_array_items(arr_raw) {
        Ok(it) => it
        Err(_) => return (arr_raw, false)
    }
    let mut changed = false
    let sb = StrBuf.new(256)
    sb.push("[")
    let mut i: i64 = 0
    while i < items.len() {
        if i > 0 {
            sb.push(",")
        }
        let it = items[i]
        if json_valid(it.trim()) {
            let fields = match cmp_object_fields(it.trim()) {
                Ok(f) => f
                Err(_) => {
                    sb.push(it)
                    i += 1
                    continue
                }
            }
            let keys = fields.0
            let vals = fields.1
            let txt = cmp_str_field_raw(vals, keys, "text")
            if txt != "" and txt.len() > cap {
                let clipped = cmp_clip(txt, cap) + " [truncated_for_context_limit]"
                let (nk, nv) = cmp_object_set(keys, vals, "text", json_escape(clipped))
                sb.push(cmp_render_fields(nk, nv))
                changed = true
            } else {
                sb.push(it)
            }
        } else {
            sb.push(it)
        }
        i += 1
    }
    sb.push("]")
    if not changed {
        return (arr_raw, false)
    }
    return (sb.to_str(), true)
}

priv fn cmp_truncate_tool_result_block(block_json: str, cap: i64) -> (str, bool) {
    let raw = block_json.trim()
    if not json_valid(raw) {
        return (block_json, false)
    }
    let fields = match cmp_object_fields(raw) {
        Ok(f) => f
        Err(_) => return (block_json, false)
    }
    let mut keys = fields.0
    let mut vals = fields.1
    let content_raw = cmp_object_get(vals, keys, "content")
    if content_raw == "" {
        return (block_json, false)
    }
    if content_raw.starts_with("[") {
        let (new_arr, did) = cmp_truncate_text_blocks_array(content_raw, cap)
        if not did {
            return (block_json, false)
        }
        let (nk, nv) = cmp_object_set(keys, vals, "content", new_arr)
        return (cmp_render_fields(nk, nv), true)
    }
    let c = cmp_str_field_raw(vals, keys, "content")
    if c == "" or c.len() <= cap {
        return (block_json, false)
    }
    let clipped = cmp_clip(c, cap) + " [truncated_for_context_limit]"
    let (nk, nv) = cmp_object_set(keys, vals, "content", json_escape(clipped))
    keys = nk
    vals = nv
    return (cmp_render_fields(keys, vals), true)
}

priv fn cmp_truncate_tool_result_msg(msg_json: str, max_content_chars: i64) -> (str, bool) {
    let raw = msg_json.trim()
    let cap = if max_content_chars < 32 { 32 } else { max_content_chars }
    if not json_valid(raw) {
        return (msg_json, false)
    }
    let role = cmp_role_of(raw)
    if role == "tool" {
        let fields = match cmp_object_fields(raw) {
            Ok(f) => f
            Err(_) => return (msg_json, false)
        }
        let keys = fields.0
        let vals = fields.1
        let content = cmp_str_field_raw(vals, keys, "content")
        if content.len() <= cap {
            return (msg_json, false)
        }
        let clipped = cmp_clip(content, cap) + " [truncated_for_context_limit]"
        return (cmp_truncate_text_in_object(raw, clipped), true)
    }
    if raw.contains("\"type\":\"tool_result\"") {
        let fields = match cmp_object_fields(raw) {
            Ok(f) => f
            Err(_) => return (msg_json, false)
        }
        let keys = fields.0
        let vals = fields.1
        let content_raw = cmp_object_get(vals, keys, "content")
        if content_raw == "" or not content_raw.starts_with("[") {
            return (msg_json, false)
        }
        let items = match json_array_items(content_raw) {
            Ok(it) => it
            Err(_) => return (msg_json, false)
        }
        let mut changed = false
        let sb = StrBuf.new(256)
        sb.push("[")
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
                let (nb, did) = cmp_truncate_tool_result_block(it, cap)
                if did {
                    sb.push(nb)
                    changed = true
                } else {
                    sb.push(it)
                }
            } else {
                sb.push(it)
            }
            i += 1
        }
        sb.push("]")
        if changed {
            return (cmp_truncate_raw_content_in_object(raw, sb.to_str()), true)
        }
    }
    return (msg_json, false)
}

priv fn cmp_clip_continuation_field(keys: [str], vals: [str], cap: i64) -> ([str], [str], bool) {
    let cont_raw = cmp_object_get(vals, keys, "continuation")
    if cont_raw == "" or cont_raw.len() <= cap {
        return (keys, vals, false)
    }
    let items = match json_array_items(cont_raw) {
        Ok(it) => it
        Err(_) => return (keys, vals, false)
    }
    let sb = StrBuf.new(256)
    sb.push("[")
    let mut i: i64 = 0
    while i < items.len() {
        if i > 0 {
            sb.push(",")
        }
        let it = items[i]
        if it.len() > cap {
            sb.push(json_escape(cmp_clip(it, cap) + " [truncated_reasoning_item]"))
        } else {
            sb.push(it)
        }
        i += 1
    }
    sb.push("]")
    let (nk, nv) = cmp_object_set(keys, vals, "continuation", sb.to_str())
    return (nk, nv, true)
}

priv fn cmp_truncate_keep_continuation(obj_json: str, new_content_raw: str, drop_oversized_cont: bool) -> str {
    let raw = obj_json.trim()
    if not json_valid(raw) {
        return obj_json
    }
    let fields = match cmp_object_fields(raw) {
        Ok(f) => f
        Err(_) => return obj_json
    }
    let mut keys = fields.0
    let mut vals = fields.1
    let (nk, nv) = cmp_object_set(keys, vals, "content", new_content_raw)
    keys = nk
    vals = nv
    if drop_oversized_cont {
        let cap = cmp_object_get(vals, keys, "continuation").len()
        let lim = if cap > 2048 { 2048 } else { cap }
        let (ck, cv, _did) = cmp_clip_continuation_field(keys, vals, lim)
        keys = ck
        vals = cv
    }
    return cmp_render_fields(keys, vals)
}

priv fn cmp_truncate_generic_msg(msg_json: str, max_content_chars: i64) -> (str, bool) {
    let raw = msg_json.trim()
    let cap = if max_content_chars < 32 { 32 } else { max_content_chars }
    if not json_valid(raw) {
        return (msg_json, false)
    }
    let role = cmp_role_of(raw)
    if role == "tool" or cmp_has_tool_result(raw) {
        return (msg_json, false)
    }
    let fields = match cmp_object_fields(raw) {
        Ok(f) => f
        Err(_) => return (msg_json, false)
    }
    let keys = fields.0
    let vals = fields.1
    let content_raw = cmp_object_get(vals, keys, "content")
    if content_raw == "" {
        return (msg_json, false)
    }
    if content_raw.starts_with("[") {
        let (new_arr, did) = cmp_truncate_text_blocks_array(content_raw, cap)
        if not did {
            return (msg_json, false)
        }
        return (cmp_truncate_keep_continuation(raw, new_arr, true), true)
    }
    let content = cmp_str_field_raw(vals, keys, "content")
    let cont_raw = cmp_object_get(vals, keys, "continuation")
    if content == "" and cont_raw != "" and cont_raw.len() > cap {
        let (ck, cv, cdid) = cmp_clip_continuation_field(keys, vals, cap)
        if not cdid {
            return (msg_json, false)
        }
        return (cmp_render_fields(ck, cv), true)
    }
    if content == "" or content.len() <= cap {
        return (msg_json, false)
    }
    let clipped = cmp_clip(content, cap) + " [truncated_for_context_limit]"
    return (cmp_truncate_text_in_object(raw, clipped), true)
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
    if cur.len() > 0 {
        let zcaps: [i64] = [2048, 512, 128, 48, 32]
        for zcap in zcaps {
            if estimate_messages_tokens(cur) <= cfg.context_limit_tokens {
                break
            }
            let (nm, did) = cmp_truncate_tool_result_msg(cur[0], zcap)
            if did {
                cur[0] = nm
                changed = true
            }
        }
        if estimate_messages_tokens(cur) > cfg.context_limit_tokens {
            let tiny = cfg.context_limit_tokens * 2
            let final_cap = if tiny < 32 { 32 } else { tiny }
            let (zm, zdid) = cmp_truncate_generic_msg(cur[0], final_cap)
            if zdid {
                cur[0] = zm
                changed = true
            }
        }
    }
    return (cur, changed)
}

priv fn cmp_list_has(items: [str], x: str) -> bool {
    for it in items {
        if it == x {
            return true
        }
    }
    return false
}

priv fn cmp_remove_at(items: [str], idx: i64) -> [str] {
    let mut out: [str] = []
    let mut i: i64 = 0
    while i < items.len() {
        if i != idx {
            out.push(items[i])
        }
        i += 1
    }
    return out
}

priv fn cmp_fresh_call_id(used: [str], start_at: i64) -> (str, i64) {
    let mut n = start_at
    let mut guard: i64 = 0
    while guard < 1000000 {
        let cand = f"call_cmp_{n}"
        if not cmp_list_has(used, cand) {
            return (cand, n + 1)
        }
        n += 1
        guard += 1
    }
    return (f"call_cmp_fallback_{start_at}", start_at + 1)
}

priv fn cmp_call_ids_of(msg_json: str) -> [str] {
    let mut ids: [str] = []
    let raw = msg_json.trim()
    if not json_valid(raw) {
        return ids
    }
    let fields = match cmp_object_fields(raw) {
        Ok(f) => f
        Err(_) => return ids
    }
    let tcs_raw = cmp_object_get(fields.1, fields.0, "tool_calls")
    if tcs_raw == "" {
        return ids
    }
    let items = match json_array_items(tcs_raw) {
        Ok(it) => it
        Err(_) => return ids
    }
    for it in items {
        let id = match json_get_str(it, "id") {
            Ok(s) => s
            Err(_) => ""
        }
        ids.push(id)
    }
    return ids
}

priv fn cmp_str_field_of(msg_json: str, key: str) -> str {
    let raw = msg_json.trim()
    if not json_valid(raw) {
        return ""
    }
    let fields = match cmp_object_fields(raw) {
        Ok(f) => f
        Err(_) => return ""
    }
    return cmp_str_field_raw(fields.1, fields.0, key)
}

priv fn cmp_apply_call_ids(msg_json: str, plan: [str]) -> (str, bool) {
    let raw = msg_json.trim()
    if not json_valid(raw) {
        return (msg_json, false)
    }
    let fields = match cmp_object_fields(raw) {
        Ok(f) => f
        Err(_) => return (msg_json, false)
    }
    let keys = fields.0
    let vals = fields.1
    let tcs_raw = cmp_object_get(vals, keys, "tool_calls")
    if tcs_raw == "" {
        return (msg_json, false)
    }
    let items = match json_array_items(tcs_raw) {
        Ok(it) => it
        Err(_) => return (msg_json, false)
    }
    let sb = StrBuf.new(tcs_raw.len() + 64)
    sb.push("[")
    let mut changed = false
    let mut i: i64 = 0
    while i < items.len() {
        if i > 0 {
            sb.push(",")
        }
        let it = items[i]
        let want = if i < plan.len() { plan[i] } else { "" }
        if want == "" {
            sb.push(it)
        } else {
            match cmp_object_fields(it.trim()) {
                Ok(f) {
                    let (nk, nv) = cmp_object_set(f.0, f.1, "id", json_escape(want))
                    sb.push(cmp_render_fields(nk, nv))
                    changed = true
                }
                Err(_) {
                    sb.push(it)
                }
            }
        }
        i += 1
    }
    sb.push("]")
    if not changed {
        return (msg_json, false)
    }
    let (ok, ov) = cmp_object_set(keys, vals, "tool_calls", sb.to_str())
    return (cmp_render_fields(ok, ov), true)
}

priv fn cmp_set_tool_call_id(msg_json: str, new_id: str) -> str {
    let raw = msg_json.trim()
    if not json_valid(raw) {
        return msg_json
    }
    let fields = match cmp_object_fields(raw) {
        Ok(f) => f
        Err(_) => return msg_json
    }
    let (nk, nv) = cmp_object_set(fields.0, fields.1, "tool_call_id", json_escape(new_id))
    return cmp_render_fields(nk, nv)
}

fn compact_sanitize_tool_ids(messages_json: [str]) -> ([str], i64) {
    let mut out: [str] = []
    let mut used: [str] = []
    let mut next_n: i64 = 0
    let mut repairs: i64 = 0
    let mut rename_from: [str] = []
    let mut rename_to: [str] = []
    for m in messages_json {
        let role = cmp_roleish(m)
        if role == "assistant" {
            let ids = cmp_call_ids_of(m)
            if ids.len() == 0 {
                out.push(m)
                continue
            }
            let mut plan: [str] = []
            let mut i: i64 = 0
            while i < ids.len() {
                let cur = ids[i]
                let bad = cur == "" or cmp_list_has(used, cur)
                if bad {
                    let (fid, nn) = cmp_fresh_call_id(used, next_n)
                    next_n = nn
                    plan.push(fid)
                    used.push(fid)
                    rename_from.push(cur)
                    rename_to.push(fid)
                    repairs += 1
                } else {
                    plan.push("")
                    used.push(cur)
                }
                i += 1
            }
            let (nm, _changed) = cmp_apply_call_ids(m, plan)
            out.push(nm)
            continue
        }
        if role == "tool" {
            let cid = cmp_str_field_of(m, "tool_call_id")
            let mut hit: i64 = -1
            let mut i: i64 = 0
            while i < rename_from.len() {
                if rename_from[i] == cid {
                    hit = i
                    break
                }
                i += 1
            }
            if hit >= 0 {
                let new_id = rename_to[hit]
                rename_from = cmp_remove_at(rename_from, hit)
                rename_to = cmp_remove_at(rename_to, hit)
                out.push(cmp_set_tool_call_id(m, new_id))
                repairs += 1
            } else {
                out.push(m)
            }
            continue
        }
        out.push(m)
    }
    return (out, repairs)
}

fn compact_messages(messages_json: [str], cfg: CompactConfig) -> CompactResult {
    let tok_before = estimate_messages_tokens(messages_json)
    let orig_len = messages_json.len()
    let (sanitized, repairs) = compact_sanitize_tool_ids(messages_json)
    let wire = sanitized
    if not needs_compaction(wire, cfg) {
        let mut bounded_msgs = wire
        let mut did_bound = repairs > 0
        if estimate_messages_tokens(wire) > cfg.context_limit_tokens {
            let (bnd, did_trunc) = cmp_enforce_upper_bound(wire, cfg)
            if did_trunc {
                bounded_msgs = bnd
                did_bound = true
            }
        }
        return CompactResult(
            compacted: did_bound,
            messages_json: bounded_msgs,
            original_count: orig_len,
            compacted_count: bounded_msgs.len(),
            dropped_count: 0,
            tokens_before: tok_before,
            tokens_after: estimate_messages_tokens(bounded_msgs),
            summary_text: "",
            exceeds_limit: estimate_messages_tokens(bounded_msgs) > cfg.context_limit_tokens
        )
    }
    let mut out: [str] = []
    let mut summary_text = ""
    let mut did_compact = repairs > 0
    let keep = if cfg.keep_recent_messages < 1 { 1 } else { cfg.keep_recent_messages }
    let mut split_idx = orig_len - keep
    if split_idx < 1 {
        split_idx = 1
    }
    while split_idx > 1 and cmp_needs_backstep(wire[split_idx]) {
        split_idx -= 1
    }
    let dropped = split_idx - 1
    if dropped > 0 {
        let prior = cmp_collect_prior_summaries(wire, split_idx)
        let fresh = cmp_build_summary(wire, split_idx, cfg.max_summary_chars)
        summary_text = cmp_merge_summary_text(prior, fresh)
        if summary_text.len() > cfg.max_summary_chars {
            let floor_keep = if prior != "" { prior.len() + 160 } else { 0 }
            let room = if cfg.max_summary_chars - floor_keep < 256 { 256 } else { cfg.max_summary_chars - floor_keep }
            let tail = cmp_clip(fresh, room)
            summary_text = cmp_merge_summary_text(prior, tail)
            if summary_text.len() > cfg.max_summary_chars {
                summary_text = cmp_clip(summary_text, cfg.max_summary_chars)
            }
        }
        let tail_idx = if split_idx < orig_len { split_idx } else { orig_len - 1 }
        let srole = cmp_pick_summary_role(wire[0], wire[tail_idx], split_idx > 1)
        let summary_msg = f"{{\"role\":{json_escape(srole)},\"content\":{json_escape(summary_text)}}}"
        let mut tail_msgs: [str] = []
        let mut j = split_idx
        while j < orig_len {
            tail_msgs.push(wire[j])
            j += 1
        }
        let f0 = cmp_roleish(wire[0])
        let floor_floats = f0 == "system" or f0 == "tool"
        out = cmp_assemble_compacted(wire[0], summary_msg, tail_msgs, floor_floats)
        did_compact = true
    } else {
        summary_text = cmp_collect_prior_summaries(wire, orig_len)
        for m in wire {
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
