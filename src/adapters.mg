import std/http as http
import config
import provider
import oauth
import billing

struct CanonicalMessage {
    role: str
    content: str
    tool_call_id: str
    tool_calls: [ToolCall]
    continuation: [str]
}

struct CanonicalToolSpec {
    name: str
    description: str
    parameters_json: str
}

struct TurnRequest {
    system_prompt: str
    messages: [CanonicalMessage]
    tools: [CanonicalToolSpec]
    max_tokens: i64
    timeout_ms: i64
    stream: bool
    provider_ignore: [str]
    workdir: str
}

struct TurnResult {
    protocol: str
    provider_name: str
    model: str
    stop_reason: str
    assistant_text: str
    tool_calls: [ToolCall]
    continuation: [str]
    usage: TokenUsage
    ttft_ms: i64
    total_ms: i64
    decode_tps: i64
    cache_hit_pct: i64
    http_status: i64
    was_streamed: bool
    reported_cost_micro_usd: i64
}

fn canonical_tool_specs() -> [CanonicalToolSpec] {
    return [
        CanonicalToolSpec(
            name: "read",
            description: "Read file lines with Hashline tags and tracked revision.",
            parameters_json: r#"{"type":"object","properties":{"path":{"type":"string"},"start_line":{"type":"integer"},"max_lines":{"type":"integer"}},"required":["path"]}"#
        ),
        CanonicalToolSpec(
            name: "search",
            description: "Fast ripgrep-backed search across workspace files with optional path, glob, and context_lines (0-10) filters. When path targets a single file, returns rev=<12-hex> and records it for direct edit.",
            parameters_json: r#"{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string"},"glob":{"type":"string"},"max_matches":{"type":"integer"},"context_lines":{"type":"integer"}},"required":["pattern"]}"#
        ),
        CanonicalToolSpec(
            name: "find_files",
            description: "List workspace files matching an optional glob or substring pattern (.gitignore-aware).",
            parameters_json: r#"{"type":"object","properties":{"pattern":{"type":"string"},"max_files":{"type":"integer"}}}"#
        ),
        CanonicalToolSpec(
            name: "outline",
            description: "Extract declarations with 1-based line numbers from a source file, with optional case-insensitive filter and start_line/end_line range.",
            parameters_json: r#"{"type":"object","properties":{"path":{"type":"string"},"max_symbols":{"type":"integer"},"filter":{"type":"string"},"start_line":{"type":"integer"},"end_line":{"type":"integer"}},"required":["path"]}"#
        ),
        CanonicalToolSpec(
            name: "lsp_info",
            description: "Inspect language server configuration or run LSP hover/definition/references/diagnostics on a file.",
            parameters_json: r#"{"type":"object","properties":{"path":{"type":"string"},"action":{"type":"string"},"line":{"type":"integer"},"col":{"type":"integer"}},"required":["path"]}"#
        ),
        CanonicalToolSpec(
            name: "edit",
            description: "Atomic MVCC edit supporting Hashline anchors, exact replace, or multi-hunk edits array ([{old_text, new_text}]).",
            parameters_json: r#"{"type":"object","properties":{"path":{"type":"string"},"start_anchor":{"type":"string"},"end_anchor":{"type":"string"},"replacement":{"type":"string"},"expected_sha256":{"type":"string"},"expected_rev":{"type":"string"},"old_text":{"type":"string"},"new_text":{"type":"string"},"edits":{"type":"array","items":{"type":"object","properties":{"old_text":{"type":"string"},"new_text":{"type":"string"}},"required":["old_text","new_text"]}}},"required":["path"]}"#
        ),
        CanonicalToolSpec(
            name: "write",
            description: "Create or atomically replace a workspace file. Overwriting existing files > 300 lines requires force_overwrite=true (prefer edit).",
            parameters_json: r#"{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"},"expected_rev":{"type":"string"},"force_overwrite":{"type":"boolean"}},"required":["path","content"]}"#
        ),
        CanonicalToolSpec(
            name: "run",
            description: "Execute a command in workdir with bounded output and artifact spill.",
            parameters_json: r#"{"type":"object","properties":{"cmd":{"type":"string"},"args":{"type":"array","items":{"type":"string"}},"timeout_ms":{"type":"integer"}},"required":["cmd"]}"#
        ),
        CanonicalToolSpec(
            name: "list_dir",
            description: "List files and directories inside workdir.",
            parameters_json: r#"{"type":"object","properties":{"path":{"type":"string"}}}"#
        ),
        CanonicalToolSpec(
            name: "artifact",
            description: "Read numbered line slices from a spilled command output log.",
            parameters_json: r#"{"type":"object","properties":{"artifact":{"type":"string"},"start_line":{"type":"integer"},"max_lines":{"type":"integer"}},"required":["artifact"]}"#
        ),
        CanonicalToolSpec(
            name: "job_start",
            description: "Start a persistent background command and return its job_id.",
            parameters_json: r#"{"type":"object","properties":{"cmd":{"type":"string"},"cwd":{"type":"string"},"timeout_ms":{"type":"integer"}},"required":["cmd"]}"#
        ),
        CanonicalToolSpec(
            name: "job_status",
            description: "Check status and exit code of a background job.",
            parameters_json: r#"{"type":"object","properties":{"job_id":{"type":"string"}},"required":["job_id"]}"#
        ),
        CanonicalToolSpec(
            name: "job_logs",
            description: "Tail recent output lines from a background job log.",
            parameters_json: r#"{"type":"object","properties":{"job_id":{"type":"string"},"tail_lines":{"type":"integer"},"max_bytes":{"type":"integer"}},"required":["job_id"]}"#
        ),
        CanonicalToolSpec(
            name: "job_kill",
            description: "Terminate a running background job.",
            parameters_json: r#"{"type":"object","properties":{"job_id":{"type":"string"}},"required":["job_id"]}"#
        ),
        CanonicalToolSpec(
            name: "job_list",
            description: "List all background jobs in this session.",
            parameters_json: r#"{"type":"object","properties":{}}"#
        ),
        CanonicalToolSpec(
            name: "submit",
            description: "Finish the task with a concise summary.",
            parameters_json: r#"{"type":"object","properties":{"summary":{"type":"string"}},"required":["summary"]}"#
        )
    ]
}

fn normalize_protocol(protocol: str, base_url: str) -> str {
    let p = protocol.trim().to_lower()
    if p != "" {
        return p
    }
    let u = base_url.trim().to_lower()
    if u.contains("chatgpt.com/backend-api/codex") {
        return "openai_codex"
    }
    if u.contains("githubcopilot.com") {
        return "github_copilot"
    }
    if u.contains("anthropic") or u.ends_with("/messages") {
        return "anthropic_messages"
    }
    if u.contains("generativelanguage.googleapis.com") or u.contains(":generatecontent") or u.contains(":streamgeneratecontent") or u.contains("/v1beta/models") {
        return "gemini"
    }
    if u.contains("/responses") {
        return "openai_responses"
    }
    if u.contains("openrouter.ai") {
        return "openrouter"
    }
    if u.contains("127.0.0.1") or u.contains("localhost") {
        return "local"
    }
    return "openai_chat"
}

priv fn j_str_or(obj: str, key: str, dflt: str) -> str {
    match json_get_str(obj, key) {
        Ok(v) => return v
        Err(_) => return dflt
    }
}

priv fn j_i64_or(obj: str, key: str, dflt: i64) -> i64 {
    match json_get_i64(obj, key) {
        Ok(v) => return v
        Err(_) => return dflt
    }
}

priv fn j_raw_or(obj: str, key: str, dflt: str) -> str {
    match json_get_raw(obj, key) {
        Ok(v) => return v
        Err(_) => return dflt
    }
}

priv fn join_json_arr(items: [str]) -> str {
    let sb = StrBuf.new(256)
    sb.push("[")
    let mut i: i64 = 0
    while i < items.len() {
        if i > 0 {
            sb.push(",")
        }
        sb.push(items[i])
        i += 1
    }
    sb.push("]")
    return sb.to_str()
}

priv fn openai_tools_json(tools: [CanonicalToolSpec]) -> str {
    let mut parts: [str] = []
    for t in tools {
        let params = if json_valid(t.parameters_json) { t.parameters_json } else { "{\"type\":\"object\",\"properties\":{}}" }
        parts.push(f"{{\"type\":\"function\",\"function\":{{\"name\":{json_escape(t.name)},\"description\":{json_escape(t.description)},\"parameters\":{params}}}}}")
    }
    return join_json_arr(parts)
}

priv fn responses_tools_json(tools: [CanonicalToolSpec]) -> str {
    let mut parts: [str] = []
    for t in tools {
        let params = if json_valid(t.parameters_json) { t.parameters_json } else { "{\"type\":\"object\",\"properties\":{}}" }
        parts.push(f"{{\"type\":\"function\",\"name\":{json_escape(t.name)},\"description\":{json_escape(t.description)},\"parameters\":{params}}}")
    }
    return join_json_arr(parts)
}

priv fn anthropic_tools_json(tools: [CanonicalToolSpec]) -> str {
    let mut parts: [str] = []
    let n = tools.len()
    let mut i: i64 = 0
    while i < n {
        let t = tools[i]
        let schema = if json_valid(t.parameters_json) { t.parameters_json } else { "{\"type\":\"object\",\"properties\":{}}" }
        let cc = if i == n - 1 { ",\"cache_control\":{\"type\":\"ephemeral\"}" } else { "" }
        parts.push(f"{{\"name\":{json_escape(t.name)},\"description\":{json_escape(t.description)},\"input_schema\":{schema}{cc}}}")
        i += 1
    }
    return join_json_arr(parts)
}

priv fn gemini_tools_json(tools: [CanonicalToolSpec]) -> str {
    let mut decls: [str] = []
    for t in tools {
        let params = if json_valid(t.parameters_json) { t.parameters_json } else { "{\"type\":\"object\",\"properties\":{}}" }
        decls.push(f"{{\"name\":{json_escape(t.name)},\"description\":{json_escape(t.description)},\"parameters\":{params}}}")
    }
    return f"[{{\"functionDeclarations\":{join_json_arr(decls)}}}]"
}

priv fn is_anthropic_model(model: str) -> bool {
    let m = model.trim().to_lower()
    return m.contains("claude") or m.contains("anthropic/")
}

priv fn openai_messages_json(system_prompt: str, messages: [CanonicalMessage], cache_anthropic: bool) -> str {
    let mut parts: [str] = []
    if system_prompt.trim() != "" {
        if cache_anthropic {
            parts.push(f"{{\"role\":\"system\",\"content\":[{{\"type\":\"text\",\"text\":{json_escape(system_prompt)},\"cache_control\":{{\"type\":\"ephemeral\"}}}}]}}")
        } else {
            parts.push(f"{{\"role\":\"system\",\"content\":{json_escape(system_prompt)}}}")
        }
    }
    let mut last_cache_idx: i64 = -1
    if cache_anthropic {
        let mut k: i64 = messages.len() - 1
        while k >= 0 {
            let rk = messages[k].role.trim().to_lower()
            if (rk == "user" or rk == "tool") and messages[k].content.trim() != "" {
                last_cache_idx = k
                break
            }
            k -= 1
        }
    }
    let mut idx: i64 = 0
    while idx < messages.len() {
        let m = messages[idx]
        let r = m.role.trim().to_lower()
        let mark_cache = cache_anthropic and idx == last_cache_idx
        if r == "tool" {
            if mark_cache {
                parts.push(f"{{\"role\":\"tool\",\"tool_call_id\":{json_escape(m.tool_call_id)},\"content\":[{{\"type\":\"text\",\"text\":{json_escape(m.content)},\"cache_control\":{{\"type\":\"ephemeral\"}}}}]}}")
            } else {
                parts.push(f"{{\"role\":\"tool\",\"tool_call_id\":{json_escape(m.tool_call_id)},\"content\":{json_escape(m.content)}}}")
            }
        } else if r == "assistant" {
            let sb = StrBuf.new(256)
            sb.push("{\"role\":\"assistant\",\"content\":")
            if m.content == "" and m.tool_calls.len() > 0 {
                sb.push("null")
            } else {
                sb.push(json_escape(m.content))
            }
            if m.tool_calls.len() > 0 {
                sb.push(",\"tool_calls\":[")
                let mut i: i64 = 0
                while i < m.tool_calls.len() {
                    if i > 0 {
                        sb.push(",")
                    }
                    let tc = m.tool_calls[i]
                    let args = if tc.input_json.trim() == "" { "{}" } else { tc.input_json }
                    sb.push(f"{{\"id\":{json_escape(tc.id)},\"type\":\"function\",\"function\":{{\"name\":{json_escape(tc.name)},\"arguments\":{json_escape(args)}}}}}")
                    i += 1
                }
                sb.push("]")
            }
            sb.push("}")
            parts.push(sb.to_str())
        } else {
            if mark_cache {
                parts.push(f"{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":{json_escape(m.content)},\"cache_control\":{{\"type\":\"ephemeral\"}}}}]}}")
            } else {
                parts.push(f"{{\"role\":\"user\",\"content\":{json_escape(m.content)}}}")
            }
        }
        idx += 1
    }
    return join_json_arr(parts)
}

priv fn responses_input_json(messages: [CanonicalMessage]) -> str {
    let mut parts: [str] = []
    for m in messages {
        let r = m.role.trim().to_lower()
        if r == "tool" {
            parts.push(f"{{\"type\":\"function_call_output\",\"call_id\":{json_escape(m.tool_call_id)},\"output\":{json_escape(m.content)}}}")
        } else if r == "assistant" {
            for citem in m.continuation {
                let ct = citem.trim()
                if ct != "" and json_valid(ct) {
                    parts.push(ct)
                }
            }
            if m.content.trim() != "" {
                parts.push(f"{{\"role\":\"assistant\",\"content\":[{{\"type\":\"output_text\",\"text\":{json_escape(m.content)}}}]}}")
            }
            for tc in m.tool_calls {
                let args = if tc.input_json.trim() == "" { "{}" } else { tc.input_json }
                parts.push(f"{{\"type\":\"function_call\",\"call_id\":{json_escape(tc.id)},\"name\":{json_escape(tc.name)},\"arguments\":{json_escape(args)}}}")
            }
        } else {
            parts.push(f"{{\"role\":\"user\",\"content\":{json_escape(m.content)}}}")
        }
    }
    return join_json_arr(parts)
}

priv fn anthropic_messages_json(messages: [CanonicalMessage]) -> str {
    let mut parts: [str] = []
    let n = messages.len()
    let mut i: i64 = 0
    while i < n {
        let m = messages[i]
        let r = m.role.trim().to_lower()
        if r == "tool" {
            let mut tr_blocks: [str] = []
            while i < n and messages[i].role.trim().to_lower() == "tool" {
                let tm = messages[i]
                let is_last = i == n - 1
                let cc = if is_last { ",\"cache_control\":{\"type\":\"ephemeral\"}" } else { "" }
                tr_blocks.push(f"{{\"type\":\"tool_result\",\"tool_use_id\":{json_escape(tm.tool_call_id)},\"content\":{json_escape(tm.content)}{cc}}}")
                i += 1
            }
            parts.push(f"{{\"role\":\"user\",\"content\":{join_json_arr(tr_blocks)}}}")
        } else if r == "assistant" {
            let sb = StrBuf.new(256)
            sb.push("{\"role\":\"assistant\",\"content\":[")
            let mut first = true
            for citem in m.continuation {
                let ct = citem.trim()
                if ct == "" or not json_valid(ct) {
                    continue
                }
                let ck = j_str_or(ct, "type", "")
                if ck != "thinking" and ck != "redacted_thinking" {
                    continue
                }
                if not first {
                    sb.push(",")
                }
                sb.push(ct)
                first = false
            }
            if m.content.trim() != "" {
                if not first {
                    sb.push(",")
                }
                sb.push(f"{{\"type\":\"text\",\"text\":{json_escape(m.content)}}}")
                first = false
            }
            for tc in m.tool_calls {
                if not first {
                    sb.push(",")
                }
                let input = if json_valid(tc.input_json) and tc.input_json.trim() != "" { tc.input_json } else { "{}" }
                sb.push(f"{{\"type\":\"tool_use\",\"id\":{json_escape(tc.id)},\"name\":{json_escape(tc.name)},\"input\":{input}}}")
                first = false
            }
            if first {
                sb.push("{\"type\":\"text\",\"text\":\"\"}")
            }
            sb.push("]}")
            parts.push(sb.to_str())
            i += 1
        } else {
            let cc = if i == n - 1 and m.content.trim() != "" { ",\"cache_control\":{\"type\":\"ephemeral\"}" } else { "" }
            parts.push(f"{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":{json_escape(m.content)}{cc}}}]}}")
            i += 1
        }
    }
    return join_json_arr(parts)
}

priv fn gemini_parts_for_user(content: str) -> str {
    return f"[{{\"text\":{json_escape(content)}}}]"
}

priv fn gemini_saved_parts(continuation: [str]) -> [str] {
    let mut parts: [str] = []
    let tag = "gemini_part:"
    for entry in continuation {
        if entry.starts_with(tag) {
            let part = entry[tag.len()..]
            if part.starts_with("{") and json_valid(part) {
                parts.push(part)
            }
        }
    }
    return parts
}

priv fn gemini_contents_json(messages: [CanonicalMessage]) -> str {
    let mut parts: [str] = []
    let mut id_to_name: Map<str, str> = {}
    let mut id_to_native_id: Map<str, str> = {}
    let mut i: i64 = 0
    while i < messages.len() {
        let m = messages[i]
        let r = m.role.trim().to_lower()
        if r == "tool" {
            let mut resp_parts: [str] = []
            while i < messages.len() and messages[i].role.trim().to_lower() == "tool" {
                let tm = messages[i]
                let cid = tm.tool_call_id.trim()
                let nm = match id_to_name.get(cid) {
                    Some(mapped) => mapped
                    None => if cid != "" { cid } else { "tool" }
                }
                let native_id = id_to_native_id.get(cid).unwrap_or(if cid == "" { "" } else { tm.tool_call_id })
                let id_field = if native_id == "" { "" } else { f",\"id\":{json_escape(native_id)}" }
                resp_parts.push(f"{{\"functionResponse\":{{\"name\":{json_escape(nm)}{id_field},\"response\":{{\"content\":{json_escape(tm.content)}}}}}}}")
                i += 1
            }
            parts.push(f"{{\"role\":\"user\",\"parts\":{join_json_arr(resp_parts)}}}")
        } else if r == "assistant" or r == "model" {
            let mut model_parts = gemini_saved_parts(m.continuation)
            if model_parts.len() > 0 {
                let mut call_index = 0
                for index in range(0, model_parts.len()) {
                    let fc = j_raw_or(model_parts[index], "functionCall", "")
                    if fc == "" { continue }
                    let native_id = j_str_or(fc, "id", "")
                    let cid = if call_index < m.tool_calls.len() {
                        m.tool_calls[call_index].id.trim()
                    } else if native_id == "" { f"call_{index}" } else { native_id.trim() }
                    id_to_name.set(cid, j_str_or(fc, "name", ""))
                    id_to_native_id.set(cid, native_id)
                    call_index += 1
                }
            } else {
                if m.content.trim() != "" {
                    model_parts.push(f"{{\"text\":{json_escape(m.content)}}}")
                }
                for tc in m.tool_calls {
                    let cid = tc.id.trim()
                    if cid != "" and tc.name.trim() != "" {
                        id_to_name.set(cid, tc.name.trim())
                        id_to_native_id.set(cid, tc.id)
                    }
                    let args = if json_valid(tc.input_json) and tc.input_json.trim() != "" { tc.input_json } else { "{}" }
                    let id_field = if cid == "" { "" } else { f",\"id\":{json_escape(tc.id)}" }
                    model_parts.push(f"{{\"functionCall\":{{\"name\":{json_escape(tc.name)}{id_field},\"args\":{args}}}}}")
                }
            }
            if model_parts.len() == 0 { model_parts.push("{\"text\":\"\"}") }
            parts.push(f"{{\"role\":\"model\",\"parts\":{join_json_arr(model_parts)}}}")
            i += 1
        } else {
            parts.push(f"{{\"role\":\"user\",\"parts\":{gemini_parts_for_user(m.content)}}}")
            i += 1
        }
    }
    return join_json_arr(parts)
}

priv fn adapter_openrouter_provider_json(provider_ignore: [str]) -> str {
    let mut clean: [str] = []
    for p in provider_ignore {
        let tr = p.trim()
        if tr != "" and not tr.contains("|") and not tr.contains("::") {
            clean.push(json_escape(tr))
        }
    }
    if clean.len() == 0 {
        return ",\"provider\":{\"sort\":\"throughput\"}"
    }
    return f",\"provider\":{{\"sort\":\"throughput\",\"ignore\":{join_json_arr(clean)}}}"
}

priv fn adapter_has_tools(req: TurnRequest) -> bool {
    return req.tools.len() > 0
}

priv fn adapter_eff_max_tokens(route: ModelRoute, req: TurnRequest) -> i64 {
    if req.max_tokens > 0 {
        return req.max_tokens
    }
    if route.max_tokens > 0 {
        return route.max_tokens
    }
    return 4096
}

priv fn build_responses_body(route: ModelRoute, req: TurnRequest, reasoning_effort: str, is_codex: bool) -> str {
    let sb = StrBuf.new(1024)
    sb.push("{\"model\":")
    sb.push(json_escape(route.model))
    sb.push(",\"instructions\":")
    let inst = if req.system_prompt.trim() != "" { req.system_prompt } else if is_codex { "You are a helpful coding assistant." } else { "" }
    sb.push(json_escape(inst))
    let mut first_user = ""
    for msg in req.messages {
        if msg.role.trim().to_lower() == "user" {
            first_user = msg.content
            break
        }
    }
    let cache_identity = join_json_arr([json_escape(route.model), json_escape(req.workdir), json_escape(req.system_prompt), json_escape(first_user)])
    let cache_hash = sha256_hex(cache_identity)
    sb.push(",\"prompt_cache_key\":\"mage-")
    sb.push(cache_hash[..32])
    sb.push("\"")
    sb.push(",\"input\":")
    sb.push(responses_input_json(req.messages))
    if adapter_has_tools(req) {
        sb.push(",\"tools\":")
        sb.push(responses_tools_json(req.tools))
    }
    if is_codex {
        sb.push(",\"store\":false")
    } else {
        sb.push(",\"max_output_tokens\":")
        sb.push_i64(adapter_eff_max_tokens(route, req))
    }
    let eff = reasoning_effort.trim()
    if eff != "" {
        sb.push(",\"reasoning\":{\"effort\":")
        sb.push(json_escape(eff))
        sb.push("}")
    }
    if is_codex or req.stream {
        sb.push(",\"stream\":true")
    }
    sb.push("}")
    return sb.to_str()
}

priv fn build_chat_body(route: ModelRoute, req: TurnRequest, is_openrouter: bool, reasoning_effort: str) -> str {
    let sb = StrBuf.new(1024)
    let cache_anth = is_openrouter and is_anthropic_model(route.model)
    sb.push("{\"model\":")
    sb.push(json_escape(route.model))
    sb.push(",\"messages\":")
    sb.push(openai_messages_json(req.system_prompt, req.messages, cache_anth))
    if adapter_has_tools(req) {
        sb.push(",\"tools\":")
        sb.push(openai_tools_json(req.tools))
        sb.push(",\"tool_choice\":\"auto\"")
    }
    let wire_max = if req.max_tokens > 0 {
        req.max_tokens
    } else if route.model.to_lower().contains("deepseek") {
        0
    } else {
        adapter_eff_max_tokens(route, req)
    }
    if wire_max > 0 {
        sb.push(",\"max_tokens\":")
        sb.push_i64(wire_max)
    }
    let eff = reasoning_effort.trim()
    if eff != "" {
        sb.push(",\"reasoning\":{\"effort\":")
        sb.push(json_escape(eff))
        sb.push("}")
    }
    if is_openrouter {
        sb.push(adapter_openrouter_provider_json(req.provider_ignore))
    }
    if req.stream {
        sb.push(",\"stream\":true,\"stream_options\":{\"include_usage\":true}")
    }
    sb.push("}")
    return sb.to_str()
}

priv fn build_anthropic_body(route: ModelRoute, req: TurnRequest) -> str {
    let sb = StrBuf.new(1024)
    sb.push("{\"model\":")
    sb.push(json_escape(route.model))
    sb.push(",\"max_tokens\":")
    sb.push_i64(adapter_eff_max_tokens(route, req))
    if req.system_prompt.trim() != "" {
        sb.push(",\"system\":[{\"type\":\"text\",\"text\":")
        sb.push(json_escape(req.system_prompt))
        sb.push(",\"cache_control\":{\"type\":\"ephemeral\"}}]")
    } else {
        sb.push(",\"system\":\"\"")
    }
    if adapter_has_tools(req) {
        sb.push(",\"tools\":")
        sb.push(anthropic_tools_json(req.tools))
    }
    sb.push(",\"messages\":")
    sb.push(anthropic_messages_json(req.messages))
    if req.stream {
        sb.push(",\"stream\":true")
    }
    sb.push("}")
    return sb.to_str()
}

priv fn build_gemini_body(route: ModelRoute, req: TurnRequest) -> str {
    let sb = StrBuf.new(1024)
    sb.push("{\"systemInstruction\":{\"parts\":[{\"text\":")
    sb.push(json_escape(req.system_prompt))
    sb.push("}]},\"contents\":")
    sb.push(gemini_contents_json(req.messages))
    if adapter_has_tools(req) {
        sb.push(",\"tools\":")
        sb.push(gemini_tools_json(req.tools))
    }
    sb.push(",\"generationConfig\":{\"maxOutputTokens\":")
    sb.push_i64(adapter_eff_max_tokens(route, req))
    sb.push("}}")
    return sb.to_str()
}

fn build_adapter_request_body_with_reasoning(route: ModelRoute, req: TurnRequest, reasoning_effort: str) -> Result<str, str> {
    let proto = normalize_protocol(route.protocol, route.base_url)
    let is_or = proto == "openrouter" or route.base_url.to_lower().contains("openrouter.ai")
    if proto == "openai_responses" {
        return Ok(build_responses_body(route, req, reasoning_effort, false))
    }
    if proto == "openai_codex" {
        return Ok(build_responses_body(route, req, reasoning_effort, true))
    }
    if proto == "anthropic_messages" {
        return Ok(build_anthropic_body(route, req))
    }
    if proto == "gemini" {
        return Ok(build_gemini_body(route, req))
    }
    if proto == "openrouter" or proto == "openai_chat" or proto == "local" or proto == "github_copilot" {
        return Ok(build_chat_body(route, req, is_or, reasoning_effort))
    }
    if proto == "cli_bridge" {
        return Ok(f"{{\"model\":{json_escape(route.model)},\"prompt\":{json_escape(req.system_prompt)}}}")
    }
    return Err(f"adapters: unknown protocol `{proto}`")
}

fn build_adapter_request_body(route: ModelRoute, req: TurnRequest) -> Result<str, str> {
    return build_adapter_request_body_with_reasoning(route, req, "")
}

fn build_peer_review_request(route: ModelRoute, req: TurnRequest) -> Result<str, str> {
    return build_adapter_request_body_with_reasoning(route, req, "low")
}

priv fn clamp_usage(v: i64) -> i64 {
    return clamp(v, 0, 100000000)
}

priv fn make_turn_result_ex(
    protocol: str,
    provider_name: str,
    model: str,
    stop_reason: str,
    assistant_text: str,
    tool_calls: [ToolCall],
    continuation: [str],
    usage: TokenUsage,
    cache_hit_pct: i64,
    elapsed_ms: i64,
    http_status: i64,
    was_streamed: bool
) -> TurnResult {
    let total_ms = max(elapsed_ms, 1)
    let decode_ms = max(total_ms, 1)
    return TurnResult(
        protocol: protocol,
        provider_name: provider_name,
        model: model,
        stop_reason: stop_reason,
        assistant_text: assistant_text,
        tool_calls: tool_calls,
        continuation: continuation,
        usage: usage,
        ttft_ms: total_ms,
        total_ms: total_ms,
        decode_tps: compute_decode_tps(usage.output_tokens, decode_ms),
        cache_hit_pct: clamp(cache_hit_pct, 0, 100),
        http_status: http_status,
        was_streamed: was_streamed,
        reported_cost_micro_usd: -1
    )
}

priv fn make_turn_result(
    protocol: str,
    provider_name: str,
    model: str,
    stop_reason: str,
    assistant_text: str,
    tool_calls: [ToolCall],
    usage: TokenUsage,
    cache_hit_pct: i64,
    elapsed_ms: i64,
    http_status: i64
) -> TurnResult {
    return make_turn_result_ex(
        protocol,
        provider_name,
        model,
        stop_reason,
        assistant_text,
        tool_calls,
        [],
        usage,
        cache_hit_pct,
        elapsed_ms,
        http_status,
        false
    )
}

fn unique_json_object_keys(raw: str) -> Result<[str], str> {
    let body = raw.trim()
    if not tool_arguments_are_object(body) {
        return Err("expected one JSON object")
    }
    let mut keys: [str] = []
    let mut seen: Set<str> = Set.new()
    let mut pos = envelope_json_ws(body, 1)
    while body.byte_at(pos) != 125 {
        let end = envelope_json_scalar_end(body, pos)
        let key = json_parse_str(body[pos..end])?
        if not seen.insert(key) {
            return Err(f"duplicate JSON field: {key}")
        }
        keys.push(key)
        let value = envelope_json_ws(body, envelope_json_ws(body, end) + 1)
        pos = envelope_json_ws(body, envelope_json_end(body, value))
        if body.byte_at(pos) == 44 { pos = envelope_json_ws(body, pos + 1) }
    }
    return Ok(keys)
}

fn provider_stop_is_incomplete(reason: str) -> bool {
    let stop = reason.trim().to_lower()
    return stop == "pause_turn" or stop == "paused" or provider_failure_event(stop)
}

fn validate_adapter_tool_calls(calls: [ToolCall]) -> Result<void, str> {
    check_tool_call_ids(calls)?
    for call in calls {
        if call.name == "submit" or call.name == "submit_task" {
            let keys = unique_json_object_keys(call.input_json)?
            if keys.len() != 1 or json_get_str(call.input_json, "summary").unwrap_or("").trim() == "" {
                return Err(f"adapters: invalid {call.name} submission: requires one nonblank summary")
            }
        }
    }
    return Ok()
}

priv fn validate_tool_identity_fields(record: str) -> Result<void, str> {
    for field in ["id", "call_id"] {
        let raw = j_raw_or(record, field, "null")
        if raw != "null" {
            let id = json_parse_str(raw)?
            if id != "" and id.trim() == "" { return Err("adapters: blank tool call id") }
        }
    }
    return Ok()
}

priv fn stop_declares_tools(reason: str) -> bool {
    return reason == "tool_calls" or reason == "tool_use" or reason == "function_call"
}

priv fn validate_native_tool_finish(reason: str, calls: [ToolCall]) -> Result<void, str> {
    if reason != "" and stop_declares_tools(reason) != (calls.len() > 0) {
        return Err("adapters: terminal reason contradicts tool calls")
    }
    return Ok()
}

priv fn sse_body(body: str) -> bool {
    return body.starts_with("event:") or body.starts_with("data:") or body.starts_with(":") or body.starts_with("id:") or body.starts_with("retry:")
}

priv fn responses_error_event(kind: str) -> bool {
    return provider_failure_event(kind)
}

priv fn has_uncompleted_status(body: str) -> bool {
    return j_raw_or(body, "status", "") != "" and j_str_or(body, "status", "") != "completed"
}

priv fn validate_responses_status(body: str, required: bool) -> Result<void, str> {
    if j_raw_or(body, "incomplete_details", "null") != "null" {
        return Err("adapters: responses incomplete_details indicates non-completion")
    }
    if has_uncompleted_status(body) or (required and j_str_or(body, "status", "") != "completed") {
        return Err("adapters: responses status must be completed")
    }
    return Ok()
}

priv fn completed_responses_payload(envelope: str, event_name: str) -> Result<str, str> {
    let kind = j_str_or(envelope, "type", "")
    let response = j_raw_or(envelope, "response", "").trim()
    if responses_error_event(kind) or responses_error_event(event_name) or responses_error_event(j_str_or(response, "type", "")) {
        return Err("adapters: responses error event")
    }
    if event_name != "" and event_name != "message" and kind != "" and event_name != kind {
        return Err("adapters: conflicting responses event types")
    }
    let event_kind = if kind != "" { kind } else { event_name }
    let policy = if event_kind == "response.completed" { "responses_terminal" } else { "responses_event" }
    validate_adapter_event_envelope(envelope, policy, event_kind)?
    if event_kind == "response.function_call_arguments.done" {
        let _ = json_get_str(envelope, "arguments")?
    } else if event_kind == "response.output_text.done" {
        let _ = json_get_str(envelope, "text")?
    }
    if event_kind == "response.output_item.done" or event_kind == "response.output_item.added" {
        let item = j_raw_or(envelope, "item", "").trim()
        if not item.starts_with("{") {
            return Err("adapters: responses item event missing item payload")
        }
        if responses_error_event(j_str_or(item, "type", "")) {
            return Err("adapters: responses error output item")
        }
        if event_kind == "response.output_item.done" {
            let item_kind = json_get_str(item, "type")?
            if item_kind.trim() == "" { return Err("adapters: responses done item missing type") }
            if item_kind == "function_call" {
                let args = json_get_str(item, "arguments")?
                if json_get_str(item, "name")?.trim() == "" or not tool_arguments_are_object(args) {
                    return Err("adapters: incomplete responses done function call")
                }
            }
            validate_responses_status(envelope, false)?
            validate_adapter_envelope(item, "responses_output")?
        }
    } else if event_kind == "response.function_call_arguments.done" or event_kind == "response.output_text.done" {
        validate_responses_status(envelope, false)?
    }
    if event_kind != "response.completed" {
        return Ok("")
    }
    validate_responses_status(envelope, false)?
    if not response.starts_with("{") {
        return Err("adapters: response.completed missing response payload")
    }
    validate_responses_status(response, true)?
    return Ok(response)
}

struct ResponsesPart {
    index: i64,
    kind: str,
    text: str,
    initial_text: str,
    partial: bool
}

struct ResponsesItem {
    id: str,
    index: i64,
    kind: str,
    call_id: str,
    name: str,
    arguments: str,
    initial_arguments: str,
    parts: [ResponsesPart],
    parts_complete: bool,
    done_seen: bool,
    finalized: bool
}

struct ResponsesUpdate {
    id: str,
    index: i64,
    call_id: str,
    anonymous: i64,
    content_index: i64,
    value: str,
    delta: bool,
    done: bool
}

struct ResponsesProgress {
    value: str,
    done: bool
}

struct ResponsesItems {
    items: [ResponsesItem],
    anonymous_items: [ResponsesItem],
    ids: Map<str, i64>,
    indices: Map<i64, i64>,
    call_ids: Map<str, i64>,
    updates: [ResponsesUpdate],
    anonymous_slots: [i64],
    response_id: str,
    saw_done_marker: bool
}

priv fn responses_items_new() -> ResponsesItems {
    return ResponsesItems(items: [], anonymous_items: [], ids: {}, indices: {}, call_ids: {}, updates: [], anonymous_slots: [], response_id: "", saw_done_marker: false)
}

priv fn responses_index(obj: str, key: str, fallback: i64) -> Result<i64, str> {
    let raw = j_raw_or(obj, key, "")
    if raw == "" {
        return Ok(fallback)
    }
    let index = raw.parse_i64().unwrap_or(-1)
    if index < 0 {
        return Err("adapters: invalid responses item index")
    }
    return Ok(index)
}

priv fn responses_value(obj: str, key: str) -> str {
    let raw = j_raw_or(obj, key, "")
    match json_parse_str(raw) {
        Ok(value) => return "s:" + value
        Err(_) => return raw
    }
}

priv fn responses_part_record(part: str, index: i64, partial: bool) -> Result<ResponsesPart, str> {
    let kind = j_str_or(part, "type", "")
    let text = responses_value(part, "text")
    if kind == "" or ((kind == "output_text" or kind == "text") and not text.starts_with("s:")) {
        return Err("adapters: invalid responses content part")
    }
    return Ok(ResponsesPart(index: index, kind: kind, text: text, initial_text: if partial and text.starts_with("s:") { text[2..] } else { "" }, partial: partial))
}

priv fn responses_item_record(item: str, id: str, index: i64, done: bool, final_output: bool) -> Result<ResponsesItem, str> {
    if not item.starts_with("{") {
        return Err("adapters: responses output item is not an object")
    }
    validate_tool_identity_fields(item)?
    let kind = j_str_or(item, "type", "")
    let complete = done or j_str_or(item, "status", "") == "completed"
    let mut parts: [ResponsesPart] = []
    if kind == "message" {
        let contents = json_array_items(j_raw_or(item, "content", "[]"))?
        for part in contents {
            let index = parts.len()
            parts.push(responses_part_record(part, index, not complete)?)
        }
    } else if kind == "output_text" {
        parts.push(responses_part_record(item, 0, not complete)?)
    }
    let argument_token = j_raw_or(item, "arguments", "")
    let args = if argument_token.starts_with("{") { "s:" + argument_token } else { responses_value(item, "arguments") }
    let prefix = not complete and kind == "function_call" and argument_token.starts_with("\"")
    return Ok(ResponsesItem(id: id, index: index, kind: kind, call_id: j_str_or(item, "call_id", ""), name: responses_value(item, "name"), arguments: if complete or (kind == "function_call" and not prefix) { args } else { "" }, initial_arguments: if prefix { args } else { "" }, parts: parts, parts_complete: complete and (kind == "message" or kind == "output_text"), done_seen: done and not final_output, finalized: final_output))
}

priv fn responses_merge_value(a: str, b: str, require_b: bool) -> Result<str, str> {
    if a != "" and (b != "" or require_b) and a != b {
        return Err("adapters: conflicting responses output item records")
    }
    return Ok(if b == "" { a } else { b })
}

priv fn responses_merge_parts(a: ResponsesItem, b: ResponsesItem) -> Result<[ResponsesPart], str> {
    let mut parts: [ResponsesPart] = []
    for part in b.parts { parts.push(part) }
    let mut matched = 0
    for part in a.parts {
        let mut i = 0
        while i < b.parts.len() and part.index != b.parts[i].index { i += 1 }
        if i == b.parts.len() {
            if b.parts_complete {
                return Err("adapters: conflicting responses content parts")
            }
            parts.push(part)
        } else {
            let other = b.parts[i]
            let kind = if part.kind == "" { other.kind } else { part.kind }
            let text_event = part.kind == "" or other.kind == ""
            let a_prefix = part.partial and other.text.starts_with(part.text)
            let b_prefix = other.partial and part.text.starts_with(other.text)
            if (part.text != other.text and not a_prefix and not b_prefix) or (text_event and kind != "" and kind != "output_text" and kind != "text") or (not text_event and part.kind != other.kind) {
                return Err("adapters: conflicting responses content parts")
            }
            let text = if a_prefix { other.text } else { part.text }
            parts[i] = ResponsesPart(index: part.index, kind: kind, text: text, initial_text: if part.initial_text.len() >= other.initial_text.len() { part.initial_text } else { other.initial_text }, partial: part.partial and other.partial)
            matched += 1
        }
    }
    if a.parts_complete and matched != b.parts.len() {
        return Err("adapters: conflicting responses content parts")
    }
    return Ok(parts)
}

priv fn responses_merge_item(a: ResponsesItem, b: ResponsesItem) -> Result<ResponsesItem, str> {
    if a.finalized or (a.index >= 0 and b.index >= 0 and a.index != b.index) {
        return Err("adapters: conflicting responses output item indices")
    }
    if a.done_seen and b.done_seen {
        return Err("adapters: duplicate responses output_item.done")
    }
    let id = responses_merge_value(a.id, b.id, b.finalized)?
    let kind = responses_merge_value(a.kind, b.kind, b.finalized)?
    let call_id = responses_merge_value(a.call_id, b.call_id, b.finalized)?
    let name = responses_merge_value(a.name, b.name, b.finalized)?
    let arguments = responses_merge_value(a.arguments, b.arguments, b.finalized)?
    if not a.initial_arguments.starts_with(b.initial_arguments) and not b.initial_arguments.starts_with(a.initial_arguments) {
        return Err("adapters: conflicting responses argument prefixes")
    }
    let initial_arguments = if a.initial_arguments.len() >= b.initial_arguments.len() { a.initial_arguments } else { b.initial_arguments }
    if initial_arguments != "" and (arguments != "" or b.finalized) and not arguments.starts_with(initial_arguments) {
        return Err("adapters: conflicting responses argument prefix")
    }
    let parts = responses_merge_parts(a, b)?
    return Ok(ResponsesItem(id: id, index: if b.index < 0 { a.index } else { b.index }, kind: kind, call_id: call_id, name: name, arguments: arguments, initial_arguments: initial_arguments, parts: parts, parts_complete: a.parts_complete or b.parts_complete, done_seen: a.done_seen or b.done_seen, finalized: b.finalized))
}

priv fn responses_track_item(mut state: ResponsesItems, record: ResponsesItem) -> Result<void, str> {
    let unidentified = record.id == "" and record.index < 0 and record.call_id == ""
    let anonymous = if unidentified { state.anonymous_items.len() } else { -1 }
    for part in record.parts {
        if part.text.starts_with("s:") and (part.kind == "output_text" or part.kind == "text" or part.kind == "") {
            state.updates.push(ResponsesUpdate(id: record.id, index: record.index, call_id: record.call_id, anonymous: anonymous, content_index: part.index, value: part.text[2..], delta: false, done: not part.partial))
        }
    }
    let args = if record.arguments == "" { record.initial_arguments } else { record.arguments }
    if record.kind == "function_call" and args != "" {
        let value = if args.starts_with("s:") { args[2..] } else { args }
        state.updates.push(ResponsesUpdate(id: record.id, index: record.index, call_id: record.call_id, anonymous: anonymous, content_index: -1, value: value, delta: false, done: record.arguments != ""))
    }
    if unidentified {
        if record.kind == "" or record.kind == "function_call" {
            return Err("adapters: responses output item event has no identity")
        }
        state.anonymous_items.push(record)
        return Ok()
    }
    let slots = [state.ids.get(record.id).unwrap_or(-1), state.indices.get(record.index).unwrap_or(-1), state.call_ids.get(record.call_id).unwrap_or(-1)]
    let mut matched: [i64] = []
    let mut target = state.items.len()
    let mut merged = record
    for slot in slots {
        if slot >= 0 and not matched.contains(slot) {
            let mut prior = state.items[slot]
            if matched.len() == 0 {
                target = slot
                merged = prior
            } else {
                merged = responses_merge_item(merged, prior)?
                prior.finalized = true
                state.items[slot] = prior
            }
            matched.push(slot)
        }
    }
    if matched.len() > 0 {
        merged = responses_merge_item(merged, record)?
        state.items[target] = merged
    } else {
        state.items.push(merged)
    }
    if merged.id != "" { state.ids.set(merged.id, target) }
    if merged.index >= 0 { state.indices.set(merged.index, target) }
    if merged.call_id != "" { state.call_ids.set(merged.call_id, target) }
    return Ok()
}

priv fn responses_text_part(item: ResponsesItem, index: i64) -> str {
    for part in item.parts {
        if part.index == index and (part.kind == "output_text" or part.kind == "text") { return part.text }
    }
    return ""
}

priv fn responses_update_slot(state: ResponsesItems, update: ResponsesUpdate) -> Result<i64, str> {
    if update.anonymous >= 0 { return Ok(state.anonymous_slots[update.anonymous]) }
    if update.id != "" { return Ok(state.ids.get(update.id).unwrap_or(-1)) }
    if update.index >= 0 { return Ok(state.indices.get(update.index).unwrap_or(-1)) }
    if update.call_id != "" { return Ok(state.call_ids.get(update.call_id).unwrap_or(-1)) }
    let mut match_slot = -1
    for slot in range(0, state.items.len()) {
        let item = state.items[slot]
        if item.index >= 0 and state.indices.get(item.index).unwrap_or(-1) == slot and responses_text_part(item, update.content_index) != "" {
            if match_slot >= 0 { return Err("adapters: ambiguous responses text delta") }
            match_slot = slot
        }
    }
    return Ok(match_slot)
}

priv fn responses_check_updates(state: ResponsesItems) -> Result<void, str> {
    let mut progress: Map<str, ResponsesProgress> = {}
    for update in state.updates {
        let slot = responses_update_slot(state, update)?
        if slot < 0 { return Err("adapters: responses stream data missing from completion") }
        let item = state.items[slot]
        let final_value = if update.content_index < 0 { item.arguments } else { responses_text_part(item, update.content_index) }
        if final_value == "" { return Err("adapters: responses stream data missing from completion") }
        let final_text = if final_value.starts_with("s:") { final_value[2..] } else { final_value }
        let key = f"{slot}:{update.content_index}"
        let prior = progress.get(key).unwrap_or(ResponsesProgress(value: "", done: false))
        if update.delta and prior.done { return Err("adapters: responses delta after done") }
        let value = if update.delta { prior.value + update.value } else { update.value }
        if not value.starts_with(prior.value) or (prior.done and value != prior.value) or not final_text.starts_with(value) or (update.done and value != final_text) {
            return Err("adapters: conflicting responses stream data")
        }
        progress.set(key, ResponsesProgress(value: value, done: prior.done or update.done))
    }
    return Ok()
}

priv fn responses_reconcile_anonymous_items(mut state: ResponsesItems) -> Result<void, str> {
    for anonymous in state.anonymous_items {
        let mut target = -1
        let mut merged = anonymous
        for slot in range(0, state.items.len()) {
            let item = state.items[slot]
            if item.index >= 0 and state.indices.get(item.index).unwrap_or(-1) == slot {
                match responses_merge_item(anonymous, item) {
                    Ok(record) {
                        if target >= 0 { return Err("adapters: ambiguous responses output item event") }
                        target = slot
                        merged = record
                    }
                    Err(_) {}
                }
            }
        }
        if target < 0 { return Err("adapters: responses output item missing from completion") }
        state.items[target] = merged
        state.anonymous_slots.push(target)
    }
    return Ok()
}

priv fn responses_track_final_item(mut state: ResponsesItems, item: str, index: i64, call_index: i64) -> Result<void, str> {
    if responses_index(item, "output_index", index)? != index {
        return Err("adapters: conflicting responses output item indices")
    }
    let mut record = responses_item_record(item, j_str_or(item, "id", ""), index, true, true)?
    if record.kind == "function_call" { record.call_id = effective_tool_call_id(item, call_index) }
    return responses_track_item(mut state, record)
}

priv fn responses_track_snapshot_item(mut state: ResponsesItems, item: str, index: i64) -> Result<void, str> {
    if responses_index(item, "output_index", index)? != index {
        return Err("adapters: conflicting responses output item indices")
    }
    let record = responses_item_record(item, j_str_or(item, "id", ""), index, false, false)?
    return responses_track_item(mut state, record)
}

priv fn responses_reconcile_event(mut state: ResponsesItems, envelope: str, event_name: str, response: str) -> Result<void, str> {
    let resp_obj = if response != "" { response } else { j_raw_or(envelope, "response", "") }
    let rid = j_str_or(resp_obj, "id", "")
    if rid != "" {
        if state.response_id != "" and rid != state.response_id {
            return Err("adapters: conflicting responses response id")
        }
        state.response_id = rid
    }
    if response != "" {
        let output = json_array_items(j_raw_or(response, "output", "[]"))?
        let mut index = 0
        let mut call_index = 0
        for item in output {
            responses_track_final_item(mut state, item, index, call_index)?
            if j_str_or(item, "type", "") == "function_call" { call_index += 1 }
            index += 1
        }
        for tracked in state.items {
            if not tracked.finalized {
                return Err("adapters: responses output item missing from completion")
            }
        }
        responses_reconcile_anonymous_items(mut state)?
        return responses_check_updates(state)
    }
    let event_type = j_str_or(envelope, "type", "")
    let kind = if event_type == "" { event_name } else { event_type }
    if kind == "response.created" or kind == "response.in_progress" or kind == "response.queued" {
        let output = json_array_items(j_raw_or(resp_obj, "output", "[]"))?
        for index in range(0, output.len()) {
            responses_track_snapshot_item(mut state, output[index], index)?
        }
    }
    if kind == "response.output_item.added" or kind == "response.output_item.done" {
        let item = j_raw_or(envelope, "item", "")
        let id = responses_merge_value(j_str_or(envelope, "item_id", ""), j_str_or(item, "id", ""), false)?
        let index = responses_index(envelope, "output_index", -1)?
        let item_index = responses_index(item, "output_index", index)?
        if index >= 0 and index != item_index {
            return Err("adapters: conflicting responses output item indices")
        }
        let mut record = responses_item_record(item, id, item_index, kind == "response.output_item.done", false)?
        record.call_id = responses_merge_value(j_str_or(envelope, "call_id", ""), record.call_id, false)?
        return responses_track_item(mut state, record)
    }
    let is_function = kind == "response.function_call_arguments.done" or kind == "response.function_call_arguments.delta"
    let added_part = kind == "response.content_part.added"
    let is_text = kind == "response.output_text.done" or kind == "response.output_text.delta" or kind == "response.content_part.done" or added_part
    if is_function or is_text {
        let mut parts: [ResponsesPart] = []
        if added_part or kind == "response.content_part.done" {
            parts.push(responses_part_record(j_raw_or(envelope, "part", ""), responses_index(envelope, "content_index", 0)?, added_part)?)
        } else if kind == "response.output_text.done" {
            let text = json_get_str(envelope, "text")?
            parts.push(ResponsesPart(index: responses_index(envelope, "content_index", 0)?, kind: "", text: "s:" + text, initial_text: "", partial: false))
        }
        let id = j_str_or(envelope, "item_id", "")
        let index = responses_index(envelope, "output_index", -1)?
        let call_id = j_str_or(envelope, "call_id", "")
        let record = ResponsesItem(id: id, index: index, kind: if is_text { "message" } else { "function_call" }, call_id: call_id, name: responses_value(envelope, "name"), arguments: if kind == "response.function_call_arguments.done" { responses_value(envelope, "arguments") } else { "" }, initial_arguments: "", parts: parts, parts_complete: false, done_seen: false, finalized: false)
        let anonymous_text = kind == "response.output_text.delta" and id == "" and index < 0 and call_id == ""
        if not anonymous_text { responses_track_item(mut state, record)? }
        if kind == "response.function_call_arguments.delta" or kind == "response.output_text.delta" {
            let value = json_get_str(envelope, "delta")?
            let content_index = if is_text { responses_index(envelope, "content_index", 0)? } else { -1 }
            state.updates.push(ResponsesUpdate(id: id, index: index, call_id: call_id, anonymous: -1, content_index: content_index, value: value, delta: true, done: false))
        }
    }
    return Ok()
}

priv fn responses_sse_payload(payload: str, event_name: str, completed: bool, mut state: ResponsesItems) -> Result<str, str> {
    if responses_error_event(event_name) {
        return Err("adapters: responses error event")
    }
    if (payload == "" or payload == "[DONE]") and event_name.starts_with("response.") {
        return Err("adapters: responses event missing payload")
    }
    if payload == "" { return Ok("") }
    if payload == "[DONE]" {
        if state.saw_done_marker or not completed {
            return Err("adapters: unexpected responses sse [DONE] marker")
        }
        state.saw_done_marker = true
        return Ok("")
    }
    if state.saw_done_marker {
        return Err("adapters: responses sse activity after [DONE]")
    }
    if not json_valid(payload) or not payload.starts_with("{") {
        return Err("adapters: responses sse malformed json event")
    }
    if completed {
        return Err("adapters: responses sse activity after response.completed")
    }
    let response = completed_responses_payload(payload, event_name)?
    responses_reconcile_event(mut state, payload, event_name, response)?
    return Ok(response)
}

priv fn parse_responses_sse_result(provider_name: str, model: str, body: str, elapsed_ms: i64) -> Result<TurnResult, str> {
    let mut items = responses_items_new()
    let mut completed_resp = ""
    let mut event_name = ""
    let mut data = ""
    for raw_line in (body + "\n\n").lines() {
        let line = raw_line.trim()
        if line.starts_with("event:") {
            event_name = line[6..].trim()
        } else if line == "" {
            let response = responses_sse_payload(data.trim(), event_name, completed_resp != "", mut items)?
            if response != "" {
                completed_resp = response
            }
            event_name = ""
            data = ""
        } else if line.starts_with("data:") {
            data = data + line[5..] + "\n"
        }
    }
    return finish_responses_sse(provider_name, model, completed_resp, elapsed_ms)
}

priv fn finish_responses_sse(provider_name: str, model: str, completed_resp: str, elapsed_ms: i64) -> Result<TurnResult, str> {
    if completed_resp == "" {
        return Err("adapters: responses sse stream ended before response.completed")
    }
    let mut r = parse_responses_output(provider_name, model, completed_resp, elapsed_ms)?
    r.was_streamed = true
    return Ok(r)
}

priv fn parse_responses_result(provider_name: str, model: str, body: str, elapsed_ms: i64) -> Result<TurnResult, str> {
    let kind = j_str_or(body, "type", "")
    if kind.starts_with("response.") or kind == "error" {
        let response = completed_responses_payload(body, "")?
        if response == "" {
            return Err("adapters: responses event is not response.completed")
        }
        return parse_responses_output(provider_name, model, response, elapsed_ms)
    }
    validate_adapter_envelope(body, "responses_event")?
    validate_responses_status(body, true)?
    return parse_responses_output(provider_name, model, body, elapsed_ms)
}

priv fn parse_responses_output(provider_name: str, model: str, body: str, elapsed_ms: i64) -> Result<TurnResult, str> {
    validate_adapter_envelope(body, "responses_output")?
    let output_raw = j_raw_or(body, "output", "[]")
    let items = match json_array_items(output_raw) {
        Ok(v) => v
        Err(_) => return Err("adapters: responses output is not an array")
    }
    let mut item_ids: Map<str, bool> = {}
    let mut call_ids: Map<str, bool> = {}
    let text_buf = StrBuf.new(256)
    let mut calls: [ToolCall] = []
    let mut continuation: [str] = []
    let mut index = 0
    for it in items {
        if not it.starts_with("{") {
            return Err("adapters: responses output item is not an object")
        }
        if responses_index(it, "output_index", index)? != index {
            return Err("adapters: conflicting responses output item indices")
        }
        index += 1
        validate_tool_identity_fields(it)?
        let id = j_str_or(it, "id", "")
        let call_id = j_str_or(it, "call_id", "")
        if (id != "" and item_ids.get(id).unwrap_or(false)) or (call_id != "" and call_ids.get(call_id).unwrap_or(false)) {
            return Err("adapters: duplicate responses output item id or call_id")
        }
        if id != "" { item_ids.set(id, true) }
        if call_id != "" { call_ids.set(call_id, true) }
        let kind = j_str_or(it, "type", "")
        if kind == "reasoning" {
            if json_valid(it) {
                continuation.push(it)
            }
        } else if kind == "message" {
            let content_raw = j_raw_or(it, "content", "[]")
            match json_array_items(content_raw) {
                Ok(parts) {
                    for p in parts {
                        let pk = j_str_or(p, "type", "")
                        if pk == "output_text" or pk == "text" {
                            let t = j_str_or(p, "text", "")
                            if text_buf.len() > 0 and t != "" {
                                text_buf.push("\n")
                            }
                            text_buf.push(t)
                        }
                    }
                }
                Err(_) {}
            }
        } else if kind == "function_call" {
            let id = effective_tool_call_id(it, calls.len())
            let nm = j_str_or(it, "name", "")
            let raw = json_get_raw(it, "arguments")?
            let args = if raw.starts_with("\"") { json_parse_str(raw)? } else { raw }
            calls.push(ToolCall(id: id, name: nm, input_json: args))
        } else if kind == "output_text" {
            let t = j_str_or(it, "text", "")
            if text_buf.len() > 0 and t != "" {
                text_buf.push("\n")
            }
            text_buf.push(t)
        } else if kind != "" and json_valid(it) {
            continuation.push(it)
        }
    }
    validate_adapter_tool_calls(calls)?
    let stop_reason = "stop"
    let usage_obj = j_raw_or(body, "usage", "{}")
    let inp = clamp_usage(j_i64_or(usage_obj, "input_tokens", 0))
    let outp = clamp_usage(j_i64_or(usage_obj, "output_tokens", 0))
    let mut cached = 0
    match json_get_raw(usage_obj, "input_tokens_details") {
        Ok(d) {
            cached = clamp_usage(j_i64_or(d, "cached_tokens", 0))
        }
        Err(_) {}
    }
    let hit_pct = compute_openai_cache_hit_pct(inp, cached)
    let mut result = make_turn_result_ex(
        "openai_responses",
        provider_name,
        model,
        stop_reason,
        text_buf.to_str(),
        calls,
        continuation,
        TokenUsage(input_tokens: inp, output_tokens: outp, cache_read_tokens: cached, cache_write_tokens: 0),
        hit_pct,
        elapsed_ms,
        200,
        false
    )
    result.reported_cost_micro_usd = parse_reported_cost_micro_usd(usage_obj)
    return Ok(result)
}

priv fn parse_chat_result(protocol: str, provider_name: str, model: str, body: str, elapsed_ms: i64) -> Result<TurnResult, str> {
    validate_provider_envelope(body, "openai_chat")?
    let choices = json_array_items(j_raw_or(body, "choices", "[]"))?
    if choices.len() == 0 {
        return Err("adapters: chat response has empty choices")
    }
    validate_chat_choices(choices, false)?
    let mut calls: [ToolCall] = []
    let mut stop_reason = ""
    let mut text = ""
    for i in range(0, choices.len()) {
        let choice = choices[i]
        let msg = json_get_raw(choice, "message")?
        if not msg.starts_with("{") {
            return Err("adapters: chat message must be an object")
        }
        if j_raw_or(choice, "delta", "null") != "null" {
            return Err("adapters: unexpected delta in completed chat response")
        }
        let reason = provider_stop_reason(choice, "finish_reason", "", false)?
        let native_reason = j_str_or(choice, "native_finish_reason", "").trim().to_lower()
        let records = j_raw_or(msg, "tool_calls", "null")
        let mut choice_calls: [ToolCall] = []
        let mut truncated_name = ""
        if records != "null" {
            for tc in json_array_items(records)? {
                validate_tool_identity_fields(tc)?
                let call_type = j_str_or(tc, "type", "function")
                if call_type != "function" { return Err("adapters: unsupported chat tool call type") }
                let fn_obj = json_get_raw(tc, "function")?
                let name = json_get_str(fn_obj, "name")?
                let raw = json_get_raw(fn_obj, "arguments")?
                let args = if raw.starts_with("\"") { json_parse_str(raw)? } else { raw }
                if args.trim().starts_with("{") and not json_valid(args) {
                    truncated_name = name
                }
                choice_calls.push(ToolCall(id: effective_tool_call_id(tc, choice_calls.len()), name: name, input_json: args))
            }
        }
        let incomplete = provider_stop_is_incomplete(reason) or truncated_name != ""
        if incomplete {
            choice_calls = []
            if choices.len() > 1 { return Err("adapters: incomplete chat choice") }
        } else {
            validate_adapter_tool_calls(choice_calls)?
            validate_native_tool_finish(reason, choice_calls)?
            validate_native_tool_finish(native_reason, choice_calls)?
        }
        if i == 0 {
            calls = choice_calls
            stop_reason = if incomplete or (reason == "" and calls.len() == 0) { "length" } else if reason == "" { "tool_calls" } else { reason }
            text = j_str_or(msg, "content", "")
            if text.trim() == "" and truncated_name != "" {
                text = f"(truncated tool_call arguments JSON for `{truncated_name}`)"
            }
        }
    }
    let usage_obj = j_raw_or(body, "usage", "{}")
    let inp = clamp_usage(j_i64_or(usage_obj, "prompt_tokens", 0))
    let outp = clamp_usage(j_i64_or(usage_obj, "completion_tokens", 0))
    let mut cached = 0
    match json_get_raw(usage_obj, "prompt_tokens_details") {
        Ok(d) {
            cached = clamp_usage(j_i64_or(d, "cached_tokens", 0))
        }
        Err(_) {}
    }
    let hit_pct = compute_openai_cache_hit_pct(inp, cached)
    let mut eff_provider = provider_name
    if protocol == "openrouter" {
        let up = j_str_or(body, "provider", "").trim()
        if up != "" {
            eff_provider = up
        }
    }
    let mut r = make_turn_result(
        protocol,
        eff_provider,
        model,
        stop_reason,
        text,
        calls,
        TokenUsage(input_tokens: inp, output_tokens: outp, cache_read_tokens: cached, cache_write_tokens: 0),
        hit_pct,
        elapsed_ms,
        200
    )
    r.reported_cost_micro_usd = parse_reported_cost_micro_usd(usage_obj)
    return Ok(r)
}

priv fn parse_anthropic_result(provider_name: str, model: str, body: str, elapsed_ms: i64) -> Result<TurnResult, str> {
    validate_provider_envelope(body, "anthropic_messages")?
    let reason = provider_stop_reason(body, "stop_reason", "", true)?
    let incomplete = provider_stop_is_incomplete(reason)
    let blocks = match json_array_items(j_raw_or(body, "content", "[]")) {
        Ok(v) => v
        Err(_) => return Err("adapters: anthropic content is not an array")
    }
    validate_tool_records(blocks, true)?
    let text_buf = StrBuf.new(256)
    let mut calls: [ToolCall] = []
    let mut continuation: [str] = []
    for blk in blocks {
        let kind = j_str_or(blk, "type", "")
        if kind == "text" {
            let t = j_str_or(blk, "text", "")
            if text_buf.len() > 0 and t != "" {
                text_buf.push("\n")
            }
            text_buf.push(t)
        } else if kind == "thinking" {
            let th = j_str_or(blk, "thinking", "")
            let sig = j_str_or(blk, "signature", "")
            if (th != "" or sig != "") and json_valid(blk) {
                continuation.push(blk)
            }
        } else if kind == "redacted_thinking" {
            let data = j_str_or(blk, "data", "")
            if data != "" and json_valid(blk) {
                continuation.push(blk)
            }
        } else if kind == "tool_use" {
            validate_tool_identity_fields(blk)?
            let id = effective_tool_call_id(blk, calls.len())
            let nm = j_str_or(blk, "name", "")
            let input_json = json_get_raw(blk, "input")?
            if nm != "" {
                calls.push(ToolCall(id: id, name: nm, input_json: input_json))
            }
        }
    }
    if incomplete {
        calls = []
    } else {
        validate_adapter_tool_calls(calls)?
        validate_native_tool_finish(reason, calls)?
    }
    let stop_reason = if incomplete or (reason == "" and calls.len() == 0) { "length" } else if reason == "" { "tool_use" } else { reason }
    let usage_obj = j_raw_or(body, "usage", "{}")
    let inp = clamp_usage(j_i64_or(usage_obj, "input_tokens", 0))
    let outp = clamp_usage(j_i64_or(usage_obj, "output_tokens", 0))
    let cr = clamp_usage(j_i64_or(usage_obj, "cache_read_input_tokens", 0))
    let cw = clamp_usage(j_i64_or(usage_obj, "cache_creation_input_tokens", 0))
    let hit_pct = compute_anthropic_cache_hit_pct(inp, cr, cw)
    let mut result = make_turn_result_ex(
        "anthropic_messages",
        provider_name,
        model,
        stop_reason,
        text_buf.to_str(),
        calls,
        continuation,
        TokenUsage(input_tokens: inp, output_tokens: outp, cache_read_tokens: cr, cache_write_tokens: cw),
        hit_pct,
        elapsed_ms,
        200,
        false
    )
    result.reported_cost_micro_usd = parse_reported_cost_micro_usd(usage_obj)
    return Ok(result)
}

priv fn validate_gemini_feedback(feedback: str) -> Result<void, str> {
    if feedback == "null" { return Ok() }
    if not feedback.starts_with("{") { return Err("adapters: invalid gemini promptFeedback") }
    let block = j_raw_or(feedback, "blockReason", "null")
    if block != "null" {
        let reason = json_parse_str(block)?.trim().to_upper()
        if reason != "BLOCK_REASON_UNSPECIFIED" { return Err("adapters: gemini prompt blocked") }
    }
    return Ok()
}

priv fn gemini_finish_reason(candidate: str) -> Result<str, str> {
    if not candidate.starts_with("{") { return Err("adapters: invalid gemini candidate") }
    let raw = j_raw_or(candidate, "finishReason", "null")
    if raw == "null" { return Ok("stop") }
    let reason = json_parse_str(raw)?.trim().to_upper()
    if reason == "STOP" { return Ok("stop") }
    if reason == "MAX_TOKENS" { return Ok("length") }
    return Err(f"adapters: invalid gemini finishReason: {reason}")
}

fn validate_gemini_marker(obj: str, key: str, token: str, context: str, allow_length: bool) -> Result<void, str> {
    if key == "promptFeedback" { validate_gemini_feedback(token)? }
    if key == "blocked" and context == "gemini_safety_rating" and token == "true" {
        return Err("adapters: blocked Gemini safety rating")
    }
    if key == "finishReason" and gemini_finish_reason(obj)? == "length" and not allow_length {
        return Err("adapters: incomplete Gemini record")
    }
    return Ok()
}

struct GeminiTurn {
    parts: [str]
    stop_reason: str
    input_tokens: i64
    candidate_tokens: i64
    thought_tokens: i64
    cached_tokens: i64
    reported_cost_micro_usd: i64
}

priv fn gemini_part_tool(part: str, index: i64) -> Result<Option<ToolCall>, str> {
    let raw = j_raw_or(part, "functionCall", "")
    if raw == "" { return Ok(None) }
    if not raw.starts_with("{") { return Err("adapters: invalid Gemini functionCall") }
    validate_tool_identity_fields(raw)?
    let id = j_str_or(raw, "id", "")
    let call_id = j_str_or(raw, "call_id", "")
    if id != "" and call_id != "" and id != call_id {
        return Err("adapters: conflicting Gemini tool call identifiers")
    }
    let call = ToolCall(id: effective_tool_call_id(raw, index), name: json_get_str(raw, "name")?, input_json: json_get_raw(raw, "args")?)
    return Ok(Some(call))
}

priv fn gemini_feed(mut turn: GeminiTurn, body: str) -> Result<void, str> {
    if not body.starts_with("{") or not json_valid(body) {
        return Err("adapters: malformed gemini response")
    }
    validate_adapter_envelope(body, "gemini")?
    let cands = match json_array_items(j_raw_or(body, "candidates", "[]")) {
        Ok(v) => v
        Err(_) => return Err("adapters: gemini candidates is not an array")
    }
    let mut seen_indices: Set<i64> = Set.new()
    for i in range(0, cands.len()) {
        let candidate = cands[i]
        let reason = gemini_finish_reason(candidate)?
        if cands.len() > 1 and reason == "length" { return Err("adapters: incomplete gemini candidate") }
        let index = provider_index(candidate, "index", i)?
        if not seen_indices.insert(index) {
            return Err("adapters: duplicate Gemini candidate index")
        }
        let content = j_raw_or(candidate, "content", "{}")
        let parts = json_array_items(j_raw_or(content, "parts", "[]"))?
        let terminal = j_raw_or(candidate, "finishReason", "null") != "null"
        if index == 0 {
            if turn.stop_reason != "" and (terminal or parts.len() > 0) {
                return Err("adapters: gemini activity after candidate completion")
            }
            for part in parts {
                if not part.starts_with("{") { return Err("adapters: gemini part is not an object") }
                turn.parts.push(part)
            }
            if terminal { turn.stop_reason = reason }
        } else {
            let mut calls: [ToolCall] = []
            for part_index in range(0, parts.len()) {
                let part = parts[part_index]
                if not part.starts_with("{") { return Err("adapters: gemini part is not an object") }
                match gemini_part_tool(part, part_index)? {
                    Some(call) { calls.push(call) }
                    None {}
                }
            }
            validate_adapter_tool_calls(calls)?
        }
    }
    let usage_obj = j_raw_or(body, "usageMetadata", "{}")
    turn.input_tokens = clamp_usage(j_i64_or(usage_obj, "promptTokenCount", turn.input_tokens))
    turn.candidate_tokens = clamp_usage(j_i64_or(usage_obj, "candidatesTokenCount", turn.candidate_tokens))
    turn.thought_tokens = clamp_usage(j_i64_or(usage_obj, "thoughtsTokenCount", j_i64_or(usage_obj, "thinkingTokenCount", turn.thought_tokens)))
    turn.cached_tokens = clamp_usage(j_i64_or(usage_obj, "cachedContentTokenCount", turn.cached_tokens))
    let reported = parse_reported_cost_micro_usd(usage_obj)
    if reported >= 0 { turn.reported_cost_micro_usd = reported }
    return Ok()
}

priv fn parse_gemini_result(provider_name: str, model: str, body: str, elapsed_ms: i64) -> Result<TurnResult, str> {
    let streaming = not body.starts_with("{")
    let mut turn = GeminiTurn(parts: [], stop_reason: "", input_tokens: 0, candidate_tokens: 0, thought_tokens: 0, cached_tokens: 0, reported_cost_micro_usd: -1)
    if not streaming {
        gemini_feed(mut turn, body)?
    } else if body.starts_with("[") {
        for frame in json_array_items(body)? {
            gemini_feed(mut turn, frame)?
        }
    } else if sse_body(body) {
        let mut data = ""
        for raw_line in (body + "\n\n").lines() {
            let line = raw_line.trim()
            if line.starts_with("event:") and provider_failure_event(line[6..].trim()) {
                return Err("adapters: gemini error event")
            }
            if line.starts_with("data:") {
                data = data + line[5..] + "\n"
            } else if line == "" and data != "" {
                gemini_feed(mut turn, data.trim())?
                data = ""
            }
        }
    } else {
        return Err("adapters: malformed gemini response")
    }
    if streaming and turn.stop_reason == "" {
        return Err("adapters: gemini stream ended before candidate completion")
    }
    let mut texts: [str] = []
    let mut calls: [ToolCall] = []
    let mut continuation: [str] = []
    for i in range(0, turn.parts.len()) {
        let part = turn.parts[i]
        continuation.push("gemini_part:" + part)
        let text = j_str_or(part, "text", "")
        if j_raw_or(part, "thought", "false") != "true" and text != "" {
            texts.push(text)
        }
        if turn.stop_reason != "length" {
            match gemini_part_tool(part, i)? {
                Some(call) { calls.push(call) }
                None {}
            }
        }
    }
    validate_adapter_tool_calls(calls)?
    if calls.len() > 0 and turn.stop_reason == "" {
        return Err("adapters: gemini tool response missing finishReason")
    }
    let outp = gemini_generated_tokens(turn.candidate_tokens, turn.thought_tokens)
    let hit_pct = compute_openai_cache_hit_pct(turn.input_tokens, turn.cached_tokens)
    let mut result = make_turn_result_ex(
        "gemini",
        provider_name,
        model,
        if turn.stop_reason == "" { "length" } else { turn.stop_reason },
        str_join(texts, if streaming { "" } else { "\n" }),
        calls,
        continuation,
        TokenUsage(input_tokens: turn.input_tokens, output_tokens: outp, cache_read_tokens: turn.cached_tokens, cache_write_tokens: 0),
        hit_pct,
        elapsed_ms,
        200,
        streaming
    )
    result.reported_cost_micro_usd = turn.reported_cost_micro_usd
    return Ok(result)
}

fn parse_adapter_response_body(
    protocol: str,
    provider_name: str,
    model: str,
    body: str,
    elapsed_ms: i64
) -> Result<TurnResult, str> {
    let proto = normalize_protocol(protocol, "")
    let trimmed = body.trim()
    if trimmed == "" {
        return Err("adapters: empty response body")
    }
    if (proto == "openai_responses" or proto == "openai_codex") and sse_body(trimmed) {
        let mut r = parse_responses_sse_result(provider_name, model, trimmed, elapsed_ms)?
        r.protocol = proto
        return Ok(r)
    }
    if proto == "cli_bridge" {
        return parse_cli_result_ex("cli_bridge", provider_name, model, body, elapsed_ms, true)
    }
    if proto == "gemini" {
        return parse_gemini_result(provider_name, model, trimmed, elapsed_ms)
    }
    if sse_body(trimmed) and (proto == "anthropic_messages" or proto == "openai_chat" or proto == "openrouter" or proto == "local" or proto == "github_copilot") {
        return parse_native_sse_result(proto, provider_name, model, trimmed, elapsed_ms)
    }
    if not json_valid(trimmed) {
        return Err("adapters: invalid json response")
    }
    if proto == "openai_responses" or proto == "openai_codex" {
        let mut r = parse_responses_result(provider_name, model, trimmed, elapsed_ms)?
        r.protocol = proto
        return Ok(r)
    }
    if proto == "anthropic_messages" {
        return parse_anthropic_result(provider_name, model, trimmed, elapsed_ms)
    }
    if proto == "openai_chat" or proto == "openrouter" or proto == "local" or proto == "github_copilot" {
        return parse_chat_result(proto, provider_name, model, trimmed, elapsed_ms)
    }
    return Err(f"adapters: unknown protocol `{proto}`")
}

priv fn extract_item_agent_text(item_obj: str) -> str {
    let direct = j_str_or(item_obj, "text", "").trim()
    if direct != "" {
        return direct
    }
    let msg = j_str_or(item_obj, "message", "").trim()
    if msg != "" {
        return msg
    }
    let content_raw = j_raw_or(item_obj, "content", "")
    if content_raw.trim().starts_with("[") {
        match json_array_items(content_raw) {
            Ok(parts) {
                let sb = StrBuf.new(128)
                for p in parts {
                    let pt = j_str_or(p, "text", "").trim()
                    if pt != "" {
                        if sb.len() > 0 {
                            sb.push("\n")
                        }
                        sb.push(pt)
                    }
                }
                return sb.to_str()
            }
            Err(_) {}
        }
    }
    return j_str_or(item_obj, "content", "").trim()
}

priv fn codex_id_token(raw: str) -> Result<str, str> {
    if raw == "" {
        return Ok("")
    }
    if raw.starts_with("\"") {
        let value = json_parse_str(raw)?.trim()
        if value != "" {
            return Ok("s:" + value)
        }
    } else {
        let first = raw.byte_at(0)
        if first == 45 or (first >= 48 and first <= 57) {
            return Ok("n:" + raw)
        }
    }
    return Err("adapters: codex jsonl invalid id token")
}

fn parse_codex_jsonl_result(provider_name: str, model: str, raw: str, elapsed_ms: i64) -> Result<TurnResult, str> {
    if raw.trim() == "" {
        return Err("adapters: codex cli jsonl output is empty")
    }
    let mut final_text = ""
    let mut saw_turn_started = false
    let mut saw_turn_completed = false
    let mut active_turn_id = ""
    let mut open_items: Map<str, str> = {}
    let mut completed_items: Map<str, bool> = {}
    let mut open_anonymous: Map<str, i64> = {}
    let mut anonymous_count: i64 = 0
    let mut line_no: i64 = 0
    let mut inp: i64 = 0
    let mut outp: i64 = 0
    let mut cached: i64 = 0
    for raw_line in raw.split("\n") {
        line_no += 1
        let line = raw_line.trim()
        if line == "" {
            continue
        }
        if not line.starts_with("{") or not json_valid(line) {
            return Err(f"codex_jsonl_parse_error: line {line_no} malformed_json")
        }
        if saw_turn_completed {
            return Err("adapters: codex jsonl event after turn.completed")
        }
        let ev_type = j_str_or(line, "type", "")
        let item = j_raw_or(line, "item", "")
        let item_type = j_str_or(item, "type", "").trim().to_lower()
        if error_item_type(item_type) {
            return Err("adapters: codex jsonl error item")
        }
        let progress = codex_progress_event(ev_type)
        if ev_type == "turn.started" {
            if saw_turn_started {
                return Err("adapters: codex jsonl duplicate turn.started")
            }
            saw_turn_started = true
        }
        if not progress and (blocked_cli_event(ev_type.trim().to_lower()) or error_item_type(ev_type.trim().to_lower())) {
            return Err("adapters: codex jsonl error or non-completion event")
        }
        let policy = if progress { "codex_progress" } else { "codex" }
        let _ = validate_adapter_value(line, 0, 0, policy, true, false, "", ev_type, mut active_turn_id)?
        if ev_type == "item.started" or ev_type == "item.updated" or ev_type == "item.completed" {
            if not item.starts_with("{") {
                return Err("adapters: codex jsonl item event missing item object")
            }
            let item_id = codex_id_token(j_raw_or(item, "id", ""))?
            let outer_item_id = codex_id_token(j_raw_or(line, "item_id", ""))?
            if outer_item_id != "" and item_id != "" and outer_item_id != item_id {
                return Err("adapters: codex jsonl item_id mismatch")
            }
            let tracked_id = if item_id != "" { item_id } else { outer_item_id }
            let item_status = j_str_or(item, "status", "").trim().to_lower()
            let pending = open_anonymous.get(item_type).unwrap_or(0)
            if tracked_id != "" {
                if completed_items.get(tracked_id).unwrap_or(false) {
                    return Err("adapters: codex jsonl reuse of completed item id")
                }
                match open_items.get(tracked_id) {
                    Some(open_type) {
                        if item_type != open_type {
                            return Err("adapters: codex jsonl item type mismatch")
                        }
                        if ev_type == "item.started" {
                            return Err("adapters: codex jsonl duplicate item start")
                        }
                    }
                    None {}
                }
                if ev_type == "item.completed" {
                    let _ = open_items.remove(tracked_id)
                    completed_items.set(tracked_id, true)
                } else {
                    open_items.set(tracked_id, item_type)
                }
            } else if ev_type == "item.completed" {
                if pending > 0 {
                    open_anonymous.set(item_type, pending - 1)
                    anonymous_count -= 1
                }
            } else if (provider_progress_status(item_status) or item_status == "") and (ev_type == "item.started" or pending == 0) {
                open_anonymous.set(item_type, pending + 1)
                anonymous_count += 1
            }
        }
        if ev_type.starts_with("response.") {
            let completion = completed_responses_payload(line, "")?
            if completion != "" {
                validate_adapter_envelope(completion, "responses_output")?
                let usage = j_raw_or(completion, "usage", "{}")
                inp = clamp_usage(j_i64_or(usage, "input_tokens", inp))
                outp = clamp_usage(j_i64_or(usage, "output_tokens", outp))
                cached = clamp_usage(j_i64_or(usage, "cached_input_tokens", j_i64_or(usage, "cached_tokens", cached)))
            }
        } else if ev_type == "turn.completed" {
            if open_items.len() != 0 or anonymous_count != 0 {
                return Err("adapters: codex jsonl turn.completed with unfinished items")
            }
            saw_turn_completed = true
            let usage = j_raw_or(line, "usage", "{}")
            inp = clamp_usage(j_i64_or(usage, "input_tokens", inp))
            outp = clamp_usage(j_i64_or(usage, "output_tokens", outp))
            cached = clamp_usage(j_i64_or(usage, "cached_input_tokens", j_i64_or(usage, "cached_tokens", cached)))
        } else {
            let mut text = ""
            if is_codex_message(ev_type) {
                text = extract_item_agent_text(line)
            } else if ev_type == "item.completed" and is_codex_message(item_type) {
                text = extract_item_agent_text(item)
            }
            if text != "" {
                final_text = text
            }
        }
    }
    if not saw_turn_completed {
        return Err("adapters: codex jsonl stream ended before turn.completed")
    }
    if final_text == "" {
        return Err("adapters: codex jsonl stream contained no agent_message item")
    }
    let hit_pct = compute_openai_cache_hit_pct(inp, cached)
    return Ok(make_turn_result(
        "cli_bridge",
        provider_name,
        model,
        "stop",
        final_text,
        [],
        TokenUsage(input_tokens: inp, output_tokens: outp, cache_read_tokens: cached, cache_write_tokens: 0),
        hit_pct,
        elapsed_ms,
        200
    ))
}

priv fn adapter_json_ws(body: str, start: i64) -> i64 {
    let mut pos = start
    while pos < body.len() {
        let b = body.byte_at(pos)
        if b != 32 and b != 9 and b != 10 and b != 13 {
            break
        }
        pos += 1
    }
    return pos
}

priv fn adapter_json_scalar_end(body: str, start: i64) -> i64 {
    let mut pos = start
    if body.byte_at(pos) == 34 {
        pos += 1
        while pos < body.len() {
            let b = body.byte_at(pos)
            pos += 1
            if b == 34 {
                break
            }
            if b == 92 {
                pos += 1
            }
        }
    } else {
        while pos < body.len() {
            let b = body.byte_at(pos)
            if b == 44 or b == 93 or b == 125 or b == 32 or b == 9 or b == 10 or b == 13 {
                break
            }
            pos += 1
        }
    }
    return pos
}

priv fn lifecycle_event(kind: str) -> bool {
    return kind.starts_with("turn.") or kind.starts_with("response.") or kind.starts_with("item.") or kind.starts_with("tool.") or kind.starts_with("step.")
}

priv fn cli_wrapper(kind: str) -> bool {
    return kind == "response" or kind == "turn" or kind == "output" or kind == "outputs" or lifecycle_event(kind) or kind.starts_with("output.")
}

priv fn blocked_adapter_event(kind: str) -> bool {
    return provider_failure_event(kind) or provider_progress_event(kind)
}

priv fn blocked_cli_event(kind: str) -> bool {
    if kind.starts_with("response.") {
        return kind != "response.completed"
    }
    if blocked_adapter_event(kind) {
        return true
    }
    for progress in ["started", "created", "in_progress", "queued", "delta", "pending", "streaming", "running", "processing", "updated", "interrupted", "stopped", "added"] {
        if kind == progress or kind.ends_with("." + progress) {
            return true
        }
    }
    return lifecycle_event(kind) and not (kind.ends_with(".completed") or kind.ends_with(".done") or kind.ends_with(".succeeded"))
}

priv fn error_item_type(kind: str) -> bool {
    return kind == "error" or kind.ends_with(".error") or kind.ends_with(".failed")
}

priv fn codex_progress_event(kind: str) -> bool {
    return kind == "item.started" or kind == "item.updated" or kind == "turn.started" or kind == "thread.started" or kind == "response.created" or kind == "response.in_progress" or kind == "response.queued"
}

priv fn adapter_opaque_end(body: str, start: i64) -> i64 {
    if body.byte_at(start) != 123 and body.byte_at(start) != 91 {
        return adapter_json_scalar_end(body, start)
    }
    let mut nesting = 1
    let mut pos = start + 1
    while nesting > 0 and pos < body.len() {
        let b = body.byte_at(pos)
        if b == 34 {
            pos = adapter_json_scalar_end(body, pos)
        } else {
            if b == 123 or b == 91 { nesting += 1 }
            if b == 125 or b == 93 { nesting -= 1 }
            pos += 1
        }
    }
    return pos
}

priv fn cli_block_event(kind: str) -> bool {
    return kind == "content_block_start" or kind == "content_block_delta" or kind == "content_block_stop"
}

priv fn validate_adapter_value(body: str, start: i64, depth: i64, policy: str, wrapper: bool, turn_object: bool, context: str, event_kind: str, mut active_turn_id: str) -> Result<i64, str> {
    let first = body.byte_at(start)
    if first != 123 and first != 91 {
        return Ok(envelope_json_scalar_end(body, start))
    }
    if depth >= 16 {
        return Err("adapters: json envelope exceeds nesting limit")
    }
    let mut pos = envelope_json_ws(body, start + 1)
    let close = if first == 123 { 125 } else { 93 }
    let mut strict_status = wrapper
    let mut nonterminal_status = false
    let mut noncompleted_status = false
    let mut response_completion = false
    let mut response_payload = ""
    let mut flat_completion_text = false
    let codex = policy == "codex" or policy == "codex_progress"
    let cli = policy == "cli"
    let gemini = policy == "gemini"
    let responses_output = policy == "responses_output"
    let responses_terminal = policy == "responses_terminal"
    let responses_event = policy == "responses_event" or responses_terminal
    let allow_progress = (policy == "codex_progress" and wrapper and depth <= 1) or (responses_event and not responses_terminal)
    let mut seen: [str] = []
    let mut open_blocks: Map<i64, str> = {}
    let mut completed_blocks: Map<i64, bool> = {}
    let obj = if first == 123 { body[start..envelope_json_end(body, start)] } else { "" }
    let kind = if event_kind == "" { j_str_or(obj, "type", "") } else { event_kind }
    while body.byte_at(pos) != close {
        let mut key = ""
        let mut codex_id = false
        if first == 123 {
            let key_end = envelope_json_scalar_end(body, pos)
            key = json_parse_str(body[pos..key_end])?
            codex_id = codex and (key == "turn_id" or (turn_object and key == "id"))
            if seen.contains(key) {
                if codex_id { return Err("adapters: codex jsonl turn_id mismatch") }
                return Err("adapters: duplicate json envelope field")
            }
            seen.push(key)
            pos = envelope_json_ws(body, envelope_json_ws(body, key_end) + 1)
        }
        let child_wrapper = if first == 91 { wrapper } else if codex { key == "item" or key == "turn" or key == "response" } else if responses_output { wrapper and (key == "content" or (depth == 0 and key == "output")) } else { cli_wrapper(key) }
        let child_turn = key == "turn" or (first == 91 and turn_object)
        let record_entry = context == "cli_record_entry"
        let codex_item = context == "codex_item" or context == "codex_completed_item"
        let tools = key == "tools" and body.byte_at(pos) == 91 and (depth == 0 or context == "schema_record" or context == "wrapper" or context == "responses_item" or codex_item or (cli and (wrapper or record_entry)))
        let block_delta = cli and (context == "cli_array_entry" or record_entry) and key == "delta" and kind == "content_block_delta"
        let child_context = if gemini and depth == 0 and key == "candidates" and body.byte_at(pos) == 91 {
            "gemini_root_candidates"
        } else if first == 91 and context == "gemini_root_candidates" and body.byte_at(pos) == 123 {
            "gemini_root_candidate"
        } else if tools {
            "tools_array"
        } else if first == 91 and context == "tools_array" {
            if body.byte_at(pos) == 123 { "tool_definition" } else { "" }
        } else if first == 91 and cli and context == "schema_record" {
            "cli_record_entry"
        } else if first == 91 and cli and context == "" {
            "cli_array_entry"
        } else if codex and depth == 0 and key == "item" and kind.starts_with("item.") {
            if kind == "item.completed" { "codex_completed_item" } else { "codex_item" }
        } else if block_delta {
            "cli_block_delta"
        } else {
            provider_child_context(context, key, kind)
        }
        let tool_data = ["arguments", "input", "partial_json", "args"].contains(key) and provider_tool_data(obj, key, context, false)?
        let schema_context = if record_entry { "schema_record" } else { context }
        let opaque = (provider_schema_field(schema_context, key) and body.byte_at(pos) == 123) or tool_data
        let end = if opaque { envelope_json_end(body, pos) } else { validate_adapter_value(body, pos, depth + 1, policy, child_wrapper, child_turn, child_context, "", mut active_turn_id)? }
        let token = body[pos..end]
        let gemini_stop = key == "finishReason" and context == "gemini_root_candidate" and depth == 2
        validate_provider_markers(obj, key, token, context, gemini_stop)?
        if key == "stop_reason" and json_parse_str(token).unwrap_or("") == "pause_turn" {
            return Err("adapters: paused response")
        }
        if codex_id {
            let id = codex_id_token(token)?
            if active_turn_id != "" and id != active_turn_id {
                return Err("adapters: codex jsonl turn_id mismatch")
            }
            active_turn_id = id
        }
        if cli and first == 91 and (child_context == "cli_array_entry" or child_context == "cli_record_entry") {
            let kind = j_str_or(token, "type", "")
            if cli_block_event(kind) {
                let index = provider_index(token, "index", -1)?
                if index < 0 { return Err("adapters: cli_bridge stream block has no index") }
                let active = open_blocks.get(index).unwrap_or("")
                if kind == "content_block_start" {
                    let block = j_raw_or(token, "content_block", "{}")
                    let block_type = j_str_or(block, "type", "")
                    if active != "" or completed_blocks.get(index).unwrap_or(false) or not ["tool_use", "text", "thinking", "redacted_thinking"].contains(block_type) {
                        return Err("adapters: cli_bridge invalid content block start")
                    }
                    open_blocks.set(index, block_type)
                } else {
                    if active == "" { return Err("adapters: cli_bridge inactive content block") }
                    if kind == "content_block_stop" {
                        open_blocks.remove(index)
                        completed_blocks.set(index, true)
                    } else {
                        let delta = j_raw_or(token, "delta", "{}")
                        let delta_type = j_str_or(delta, "type", "")
                        let compatible = (active == "tool_use" and delta_type == "input_json_delta" and json_get_str(delta, "partial_json").is_ok()) or (active == "text" and delta_type == "text_delta") or (active == "thinking" and ["thinking_delta", "signature_delta"].contains(delta_type))
                        if not compatible { return Err("adapters: cli_bridge invalid content block delta") }
                    }
                }
            }
        }
        if cli and key == "choices" {
            let choices = json_array_items(token)?
            validate_chat_choices(choices, false)?
        }
        if cli and key == "arguments" and (kind == "function_call" or context == "chat_function") {
            let args = if token.starts_with("\"") { json_parse_str(token)? } else { token }
            if not tool_arguments_are_object(args) { return Err("adapters: cli_bridge tool arguments must be a JSON object") }
        }
        if cli and key == "response" { response_payload = token }
        if cli and (key == "text" or key == "result" or key == "summary") and json_parse_str(token).unwrap_or("").trim() != "" {
            flat_completion_text = true
        }
        let command_completed = context == "codex_completed_item" and kind == "command_execution"
        if (cli or codex) and key == "exit_code" and token != "null" {
            match token.parse_i64() {
                Some(exit_code) {
                    if exit_code != 0 and not command_completed { return Err("adapters: non-zero or invalid exit code") }
                }
                None => return Err("adapters: non-zero or invalid exit code")
            }
        }
        if key == "status" {
            let command_failed = command_completed and token == "\"failed\""
            if not command_failed {
                let status = validate_provider_status(token, allow_progress)?
                if not terminal_provider_status(status) { nonterminal_status = true }
                if status != "completed" and not (allow_progress and provider_progress_status(status)) { noncompleted_status = true }
            }
        }
        if key == "type" or (cli and key == "object") {
            let raw_kind = json_parse_str(token).unwrap_or("")
            let kind = raw_kind.trim().to_lower()
            if cli {
                if blocked_cli_event(kind) or kind == "item.completed" or (kind == "turn.completed" and depth > 0) or (key == "type" and kind.starts_with("response.") and raw_kind != "response.completed") {
                    return Err("adapters: cli_bridge nested error or non-completion event type")
                }
                if (cli_block_event(kind) and ((context != "cli_array_entry" and not record_entry) or kind != raw_kind or key != "type")) or (kind == "input_json_delta" and context != "cli_block_delta") {
                    return Err("adapters: cli_bridge standalone streaming record")
                }
                if key == "type" and raw_kind == "response.completed" { response_completion = true }
                if cli_wrapper(kind) { strict_status = true }
            }
            if gemini and blocked_adapter_event(kind) {
                return Err("adapters: json envelope contains an error")
            }
            if (responses_output or responses_event) and (provider_failure_event(kind) or ((responses_output or responses_terminal) and provider_progress_event(kind))) {
                return Err("adapters: responses error or refusal record")
            }
            if codex and depth > 0 {
                if error_item_type(kind) {
                    return Err("adapters: codex jsonl error item")
                }
                if blocked_cli_event(kind) and not (allow_progress and codex_progress_event(kind)) {
                    return Err("adapters: codex jsonl nested error or non-completion event type")
                }
            }
        }
        pos = adapter_json_ws(body, end)
        if body.byte_at(pos) == 44 {
            pos = adapter_json_ws(body, pos + 1)
        }
    }
    if open_blocks.len() > 0 { return Err("adapters: cli_bridge unclosed content block") }
    if response_completion {
        if response_payload.starts_with("{") {
            validate_responses_status(response_payload, true)?
        } else if response_payload != "" or (depth > 0 and not flat_completion_text) {
            return Err("adapters: response.completed missing response payload")
        }
    }
    if policy == "cli" and strict_status and nonterminal_status {
        return Err("adapters: cli_bridge wrapper status must be terminal")
    }
    if codex and wrapper and noncompleted_status {
        return Err("adapters: codex jsonl invalid lifecycle status")
    }
    if responses_output and wrapper and noncompleted_status {
        return Err("adapters: responses output status must be completed when present")
    }
    return Ok(pos + 1)
}

priv fn validate_adapter_envelope(body: str, policy: str) -> Result<void, str> {
    return validate_adapter_event_envelope(body, policy, "")
}

priv fn validate_adapter_event_envelope(body: str, policy: str, event_kind: str) -> Result<void, str> {
    let mut active_turn_id = ""
    let _ = validate_adapter_value(body, envelope_json_ws(body, 0), 0, policy, true, false, "", event_kind, mut active_turn_id)?
    return Ok()
}

priv fn is_codex_message(kind: str) -> bool {
    return kind == "agent_message" or kind == "message" or kind == "assistant_message"
}

priv fn is_codex_jsonl_event(kind: str) -> bool {
    return kind.starts_with("item.") or kind.starts_with("turn.") or kind.starts_with("thread.") or kind == "error" or kind == "agent_message"
}

priv fn is_responses_json(body: str) -> bool {
    let kind = j_str_or(body, "type", "")
    if j_str_or(body, "object", "") == "response" {
        return true
    }
    if kind.starts_with("response.") {
        if kind != "response.completed" or j_raw_or(body, "response", "") != "" or j_raw_or(body, "output", "") != "" {
            return true
        }
    }
    match json_array_items(j_raw_or(body, "output", "")) {
        Ok(items) {
            for item in items {
                let kind = j_str_or(item, "type", "")
                if kind == "message" or kind == "function_call" or kind == "reasoning" or kind == "output_text" {
                    return true
                }
            }
        }
        Err(_) {}
    }
    return false
}

priv fn parse_cli_result_ex(protocol: str, provider_name: str, model: str, raw: str, elapsed_ms: i64, strict_json: bool) -> Result<TurnResult, str> {
    let trimmed = raw.trim()
    if trimmed == "" {
        return Err("adapters: empty cli_bridge output")
    }
    let valid_json = json_valid(trimmed)
    let codex = provider_name.trim().to_lower() == "codex"
    if codex and not valid_json and trimmed.starts_with("{") and trimmed.contains("\n") {
        return parse_codex_jsonl_result(provider_name, model, raw, elapsed_ms)
    }
    if valid_json {
        validate_adapter_envelope(trimmed, "cli")?
        if codex and is_codex_jsonl_event(j_str_or(trimmed, "type", "")) {
            return parse_codex_jsonl_result(provider_name, model, raw, elapsed_ms)
        }
        if is_responses_json(trimmed) {
            return parse_responses_result(provider_name, model, trimmed, elapsed_ms)
        }
        if cli_provider_payload(trimmed) {
            return parse_any_json_result(protocol, provider_name, model, trimmed, elapsed_ms)
        }
        let inner = j_raw_or(trimmed, "output", "")
        if inner != "" {
            if inner.starts_with("{") {
                if codex and is_codex_jsonl_event(j_str_or(inner, "type", "")) {
                    return parse_codex_jsonl_result(provider_name, model, inner, elapsed_ms)
                }
                if is_responses_json(inner) {
                    return parse_responses_result(provider_name, model, inner, elapsed_ms)
                }
                return parse_any_json_result(protocol, provider_name, model, inner, elapsed_ms)
            }
            let model_name = j_str_or(trimmed, "model", model)
            let usage_obj = j_raw_or(trimmed, "usage", "{}")
            let inp = clamp_usage(j_i64_or(usage_obj, "input_tokens", j_i64_or(usage_obj, "prompt_tokens", 0)))
            let outp = clamp_usage(j_i64_or(usage_obj, "output_tokens", j_i64_or(usage_obj, "completion_tokens", 0)))
            return Ok(make_turn_result(
                protocol,
                provider_name,
                model_name,
                "stop",
                inner,
                [],
                TokenUsage(input_tokens: inp, output_tokens: outp, cache_read_tokens: 0, cache_write_tokens: 0),
                0,
                elapsed_ms,
                200
            ))
        }
        let parsed = parse_any_json_result(protocol, provider_name, model, trimmed, elapsed_ms)?
        if parsed.assistant_text != "" or parsed.tool_calls.len() > 0 {
            return Ok(parsed)
        }
        let text = j_str_or(trimmed, "summary", j_str_or(trimmed, "text", j_str_or(trimmed, "result", j_str_or(trimmed, "response", ""))))
        if text != "" {
            let u_obj = j_raw_or(trimmed, "usage", "{}")
            let inp = clamp_usage(j_i64_or(u_obj, "input_tokens", j_i64_or(u_obj, "prompt_tokens", 0)))
            let outp = clamp_usage(j_i64_or(u_obj, "output_tokens", j_i64_or(u_obj, "completion_tokens", 0)))
            let cr = clamp_usage(j_i64_or(u_obj, "cache_read_tokens", 0))
            let hit = compute_openai_cache_hit_pct(inp, cr)
            return Ok(make_turn_result(
                protocol,
                provider_name,
                model,
                "stop",
                text,
                [],
                TokenUsage(input_tokens: inp, output_tokens: outp, cache_read_tokens: cr, cache_write_tokens: 0),
                hit,
                elapsed_ms,
                200
            ))
        }
        if strict_json {
            return Err("adapters: cli_bridge json output missing recognizable text or tool calls")
        }
    } else if strict_json or trimmed.starts_with("{") or trimmed.starts_with("[") {
        return Err("adapters: malformed cli_bridge json output")
    }
    let outp = clamp_usage(i64(trimmed.len() / 4))
    return Ok(make_turn_result(
        protocol,
        provider_name,
        model,
        "stop",
        trimmed,
        [],
        TokenUsage(input_tokens: 0, output_tokens: outp, cache_read_tokens: 0, cache_write_tokens: 0),
        0,
        elapsed_ms,
        200
    ))
}

priv fn cli_flat_completion_text(body: str) -> str {
    for key in ["text", "result", "summary"] {
        let value = j_str_or(body, key, "")
        if value.trim() != "" { return value }
    }
    return ""
}

priv fn cli_provider_payload(body: str) -> bool {
    return j_raw_or(body, "choices", "") != "" or j_raw_or(body, "candidates", "") != "" or is_anthropic_payload(body)
}

priv fn is_anthropic_payload(body: str) -> bool {
    return j_str_or(body, "type", "") == "message" or j_raw_or(body, "stop_reason", "") != "" or j_raw_or(body, "content", "").starts_with("[")
}

priv fn parse_any_json_result(protocol: str, provider_name: str, model: str, body: str, elapsed_ms: i64) -> Result<TurnResult, str> {
    match json_get_raw(body, "choices") {
        Ok(_c) {
            return parse_chat_result(protocol, provider_name, model, body, elapsed_ms)
        }
        Err(_) {}
    }
    match json_get_raw(body, "candidates") {
        Ok(_c) {
            return parse_gemini_result(provider_name, model, body, elapsed_ms)
        }
        Err(_) {}
    }
    if is_anthropic_payload(body) {
        return parse_anthropic_result(provider_name, model, body, elapsed_ms)
    }
    if is_responses_json(body) {
        return parse_responses_result(provider_name, model, body, elapsed_ms)
    }
    let inner = j_raw_or(body, "output", "")
    if inner.starts_with("{") {
        return parse_any_json_result(protocol, provider_name, model, inner, elapsed_ms)
    }
    let assistant_text = j_str_or(body, "assistant_text", "")
    return Ok(make_turn_result(
        protocol,
        provider_name,
        model,
        "stop",
        if assistant_text == "" { cli_flat_completion_text(body) } else { assistant_text },
        [],
        TokenUsage(input_tokens: 0, output_tokens: 0, cache_read_tokens: 0, cache_write_tokens: 0),
        0,
        elapsed_ms,
        200
    ))
}

priv fn cli_bin_base(cli_bin: str) -> str {
    let b = cli_bin.trim()
    let mut slash: i64 = -1
    let mut i: i64 = 0
    while i < b.len() {
        if b.byte_at(i) == 47 {
            slash = i
        }
        i += 1
    }
    if slash >= 0 and slash + 1 < b.len() {
        return b[slash + 1..]
    }
    return b
}

priv fn cli_prompt_text(req: TurnRequest) -> str {
    let sb = StrBuf.new(512)
    if req.system_prompt.trim() != "" {
        sb.push(req.system_prompt.trim())
        sb.push("\n\n")
    }
    let mut i: i64 = 0
    while i < req.messages.len() {
        let m = req.messages[i]
        sb.push(m.role)
        sb.push(": ")
        sb.push(m.content)
        sb.push("\n")
        i += 1
    }
    return sb.to_str()
}

fn cli_bridge_argv(route: ModelRoute, req: TurnRequest) -> (str, [str]) {
    let bin_raw = route.cli_bin.trim()
    let mut bin = bin_raw
    if bin == "" {
        let prov_low = route.provider.trim().to_lower()
        if prov_low == "claude" {
            bin = "claude"
        } else if prov_low == "gemini" {
            bin = "gemini"
        } else {
            bin = "codex"
        }
    }
    let prompt = cli_prompt_text(req)
    let base = cli_bin_base(bin).to_lower()
    let mut args: [str] = []
    if base == "codex" {
        args.push("exec")
        args.push("--json")
        if route.model.trim() != "" {
            args.push("--model")
            args.push(route.model.trim())
        }
        args.push(prompt)
    } else if base == "claude" or base == "gemini" or base == "agy" {
        if (base == "claude" or base == "agy") and route.model.trim() != "" {
            args.push("--model")
            args.push(route.model.trim())
        }
        args.push("-p")
        args.push(prompt)
        args.push("--output-format")
        args.push("json")
    } else {
        args.push(prompt)
    }
    return (bin, args)
}

fn run_cli_bridge(route: ModelRoute, req: TurnRequest) -> Result<TurnResult, ProviderError> needs { exec, fs, clock, env } {
    let t0 = now_ms()
    let (bin, args) = cli_bridge_argv(route, req)
    let base = cli_bin_base(bin).to_lower()
    let prompt = cli_prompt_text(req)
    let workdir = if req.workdir.trim() != "" { req.workdir.trim() } else { "." }
    let eff_timeout = if req.timeout_ms <= 0 { 60000 } else { clamp(req.timeout_ms, 100, 600000) }
    let env_map: Map<str, str> = {}
    let path_probe = env_get("PATH")
    match path_probe {
        Some(_p) {}
        None {}
    }
    match fs_exists(workdir) {
        Ok(_exists) {}
        Err(_) {}
    }
    let run_res = exec_run_ex(bin, args, workdir, env_map, "", eff_timeout)
    match run_res {
        Err(e) {
            let t1 = now_ms()
            return Err(ProviderError(
                kind: "ambiguous_transport",
                http_status: 0,
                retry_after_ms: 0,
                confirmed_pre_gen: false,
                request_bytes: prompt.len(),
                start_ms: t0,
                end_ms: t1,
                provider_name: route.provider,
                message: f"cli_bridge_exec_error: {e}"
            ))
        }
        Ok(tup) {
            let (exit_code, stdout, _stderr) = tup
            let t1 = now_ms()
            if exit_code != 0 {
                return Err(ProviderError(
                    kind: "bad_request",
                    http_status: 0,
                    retry_after_ms: 0,
                    confirmed_pre_gen: true,
                    request_bytes: prompt.len(),
                    start_ms: t0,
                    end_ms: t1,
                    provider_name: route.provider,
                    message: f"cli_bridge_exit_code={exit_code}"
                ))
            }
            let elapsed = max(t1 - t0, 1)
            let parsed: Result<TurnResult, str> = if base == "codex" {
                parse_codex_jsonl_result(route.provider, route.model, stdout, elapsed)
            } else if base == "claude" or base == "gemini" or base == "agy" {
                parse_cli_result_ex("cli_bridge", route.provider, route.model, stdout, elapsed, true)
            } else {
                parse_cli_result_ex("cli_bridge", route.provider, route.model, stdout, elapsed, false)
            }
            match parsed {
                Ok(r) => return Ok(r)
                Err(e) => return Err(ProviderError(
                    kind: "ambiguous_transport",
                    http_status: 0,
                    retry_after_ms: 0,
                    confirmed_pre_gen: false,
                    request_bytes: prompt.len(),
                    start_ms: t0,
                    end_ms: t1,
                    provider_name: route.provider,
                    message: f"cli_bridge_parse_error: {e}"
                ))
            }
        }
    }
}

priv fn read_stream_all_text_deadline(stream: http.StreamResponse, deadline_ms: i64) -> Result<str, str> needs { net, clock } {
    let mut buf: [u8] = []
    while true {
        let rem = deadline_ms - now_ms()
        if rem <= 0 {
            return Err("request_deadline_exceeded")
        }
        let chunk = stream.read_chunk(8192, min(rem, 45000))?
        if chunk.len() == 0 {
            break
        }
        let mut i: i64 = 0
        while i < chunk.len() {
            buf.push(chunk[i])
            i += 1
        }
    }
    return bytes_to_str(buf)
}

fn midstream_error_kind(partial: bool) -> str {
    if partial {
        return "post_gen_fatal"
    }
    return "ambiguous_transport"
}

priv fn turn_result_from_stream(
    protocol: str,
    provider_name: str,
    model: str,
    resp: ProviderResponse,
    http_status: i64
) -> TurnResult {
    let eff_provider = if protocol == "openrouter" and resp.provider_name != "" { resp.provider_name } else { provider_name }
    return TurnResult(
        protocol: protocol,
        provider_name: eff_provider,
        model: model,
        stop_reason: resp.stop_reason,
        assistant_text: resp.assistant_text,
        tool_calls: resp.tool_calls,
        continuation: resp.continuation,
        usage: resp.usage,
        ttft_ms: resp.ttft_ms,
        total_ms: resp.total_ms,
        decode_tps: resp.decode_tps,
        cache_hit_pct: clamp(resp.cache_hit_pct, 0, 100),
        http_status: http_status,
        was_streamed: true,
        reported_cost_micro_usd: resp.reported_cost_micro_usd
    )
}

fn validate_provider_turn_for_dispatch(response: ProviderResponse) -> Result<ProviderResponse, str> {
    let mut result = response
    if provider_stop_is_incomplete(result.stop_reason) {
        result.stop_reason = "length"
        result.tool_calls = []
        result.raw_content_json = ""
    } else {
        validate_adapter_tool_calls(result.tool_calls)?
    }
    return Ok(result)
}

priv fn validated_provider_stream(finished: Result<ProviderResponse, str>) -> Result<ProviderResponse, str> {
    let response = validate_provider_turn_for_dispatch(finished?)?
    if response.stop_reason != "length" {
        validate_native_tool_finish(response.stop_reason, response.tool_calls)?
    }
    return Ok(response)
}

priv fn finish_adapter_chat_stream(acc: OpenAiStreamAcc, ttft_ms: i64, decode_ms: i64, total_ms: i64) -> Result<ProviderResponse, str> {
    let response = validated_provider_stream(openai_stream_acc_finish(acc, ttft_ms, decode_ms, total_ms))?
    if response.stop_reason != "length" {
        validate_native_tool_finish(acc.native_reason, response.tool_calls)?
    }
    return Ok(response)
}

priv fn finish_adapter_anthropic_stream(mut acc: AnthropicStreamAcc, ttft_ms: i64, decode_ms: i64, total_ms: i64, reported_cost: i64) -> Result<ProviderResponse, str> {
    if not acc.saw_message_stop {
        return Err("adapters: anthropic stream ended before message_stop")
    }
    let mut tool_index = 0
    for block_index in range(0, acc.block_types.len()) {
        if acc.block_types[block_index] == "tool_use" {
            if acc.block_ids[block_index] == "" { acc.block_ids[block_index] = f"call_{tool_index}" }
            tool_index += 1
        }
    }
    let mut response = validated_provider_stream(anthropic_stream_acc_finish(acc, ttft_ms, decode_ms, total_ms))?
    response.reported_cost_micro_usd = reported_cost
    return Ok(response)
}

priv fn anthropic_stream_reported_cost(frame: str, previous: i64) -> i64 {
    let usage = j_raw_or(frame, "usage", j_raw_or(j_raw_or(frame, "message", "{}"), "usage", "{}"))
    let cost = parse_reported_cost_micro_usd(usage)
    return if cost >= 0 { cost } else { previous }
}

priv fn parse_native_sse_result(protocol: str, provider_name: str, model: str, body: str, elapsed_ms: i64) -> Result<TurnResult, str> {
    let anthropic = protocol == "anthropic_messages"
    let mut chat = openai_stream_acc_new()
    let mut messages = anthropic_stream_acc_new()
    let mut anthropic_cost = -1
    let mut event = ""
    let mut data = ""
    for raw in (body + "\n\n").lines() {
        let line = raw.trim()
        if line.starts_with("event:") {
            event = line[6..].trim()
        } else if line.starts_with("data:") {
            data = data + line[5..] + "\n"
        } else if line == "" {
            if anthropic {
                let _ = anthropic_stream_acc_feed(mut messages, event, data.trim())?
                anthropic_cost = anthropic_stream_reported_cost(data.trim(), anthropic_cost)
            } else {
                let _ = openai_stream_acc_feed_event(mut chat, event, data.trim())?
            }
            event = ""
            data = ""
        }
    }
    let elapsed = max(elapsed_ms, 1)
    let response = if anthropic {
        finish_adapter_anthropic_stream(mut messages, elapsed, -1, elapsed, anthropic_cost)?
    } else {
        finish_adapter_chat_stream(chat, elapsed, -1, elapsed)?
    }
    return Ok(turn_result_from_stream(protocol, provider_name, model, response, 200))
}


fn call_http_adapter_with_account(
    route: ModelRoute,
    req: TurnRequest,
    api_key: str,
    account_id: str,
    payload: str,
    eff_timeout: i64,
    t0: i64
) -> Result<TurnResult, ProviderError> needs { net, clock } {
    let proto = normalize_protocol(route.protocol, route.base_url)
    let url = adapter_endpoint(proto, route.base_url, route.model)
    return call_http_adapter_at_url(route, req, api_key, account_id, payload, eff_timeout, t0, url)
}

fn call_adapter_from_legacy(protocol: str, api_url: str, api_key: str, model: str, messages: [str], system_prompt: str, max_tokens: i64, timeout: i64, with_tools: bool, t0: i64) -> Result<(TurnResult, i64), ProviderError> needs { net, clock } {
    let gemini = protocol == "gemini"
    let provider_name = if gemini { "google" } else { "openai" }
    let route = ModelRoute(name: "legacy", protocol: protocol, provider: provider_name, model: model, base_url: api_url, api_key_env: "", billing_mode: "api_metered", cli_bin: "", max_tokens: max_tokens, timeout_ms: timeout)
    let mut history: [CanonicalMessage] = []
    for msg in messages {
        let role = j_str_or(msg, "role", "user")
        let mut calls: [ToolCall] = []
        for call in json_array_items(j_raw_or(msg, "tool_calls", "[]")).unwrap_or([]) {
            let fobj = j_raw_or(call, "function", "{}")
            calls.push(ToolCall(id: effective_tool_call_id(call, calls.len()), name: j_str_or(fobj, "name", ""), input_json: j_str_or(fobj, "arguments", j_raw_or(fobj, "arguments", "{}"))))
        }
        let mut continuation: [str] = []
        for entry in json_array_items(j_raw_or(msg, "continuation", "[]")).unwrap_or([]) {
            continuation.push(if gemini { json_parse_str(entry).unwrap_or("") } else { entry })
        }
        history.push(CanonicalMessage(role: role, content: j_str_or(msg, "content", ""), tool_call_id: j_str_or(msg, "tool_call_id", ""), tool_calls: calls, continuation: continuation))
    }
    let tools = if with_tools { canonical_tool_specs() } else { [] }
    let req = TurnRequest(system_prompt: system_prompt, messages: history, tools: tools, max_tokens: max_tokens, timeout_ms: timeout, stream: true, provider_ignore: [], workdir: ".")
    let payload = if gemini { build_gemini_body(route, req) } else { build_responses_body(route, req, "", false) }
    let url = if gemini { adapter_endpoint(protocol, api_url, model) } else { api_url }
    let turn = call_http_adapter_at_url(route, req, api_key, "", payload, timeout, t0, url)?
    return Ok((turn, payload.len()))
}

priv fn call_http_adapter_at_url(
    route: ModelRoute,
    req: TurnRequest,
    api_key: str,
    account_id: str,
    payload: str,
    eff_timeout: i64,
    t0: i64,
    url: str
) -> Result<TurnResult, ProviderError> needs { net, clock } {
    let proto = normalize_protocol(route.protocol, route.base_url)
    let req_bytes = payload.len()
    let deadline_ms = t0 + eff_timeout
    let want_sse = proto == "openai_codex" or (req.stream and (proto == "openrouter" or proto == "openai_chat" or proto == "anthropic_messages" or proto == "openai_responses" or proto == "github_copilot"))
    let headers: Map<str, str> = {}
    headers.set("content-type", "application/json")
    if want_sse or (proto == "gemini" and url.to_lower().contains(":streamgeneratecontent")) {
        headers.set("accept", "text/event-stream, application/json")
    }
    if proto == "anthropic_messages" {
        headers.set("anthropic-beta", "prompt-caching-2024-07-31")
        if is_anthropic_oauth_token(api_key) {
            headers.set("authorization", f"Bearer {api_key}")
            headers.set("anthropic-beta", "oauth-2025-04-20,prompt-caching-2024-07-31")
        } else if api_key.trim() != "" {
            if parse_billing_mode(route.billing_mode) == BillingMode.Subscription {
                return Err(ProviderError(
                    kind: "auth_fatal",
                    http_status: 0,
                    retry_after_ms: 0,
                    confirmed_pre_gen: true,
                    request_bytes: req_bytes,
                    start_ms: t0,
                    end_ms: now_ms(),
                    provider_name: route.provider,
                    message: "subscription_route_rejects_metered_api_key"
                ))
            }
            headers.set("x-api-key", api_key)
        }
        headers.set("anthropic-version", "2023-06-01")
    } else if proto == "openai_codex" {
        if api_key != "" {
            headers.set("authorization", f"Bearer {api_key}")
        }
        if account_id.trim() != "" {
            headers.set("chatgpt-account-id", account_id.trim())
        }
    } else if proto == "gemini" {
        headers.set("x-goog-api-key", api_key)
    } else if api_key != "" {
        headers.set("authorization", f"Bearer {api_key}")
    }
    let open_timeout = if want_sse { min(eff_timeout, 20000) } else { eff_timeout }
    let mut stream = match http.open_stream("POST", url, headers, payload, open_timeout) {
        Ok(s) => s
        Err(e) => return Err(ProviderError(
            kind: "ambiguous_transport",
            http_status: 0,
            retry_after_ms: 0,
            confirmed_pre_gen: false,
            request_bytes: req_bytes,
            start_ms: t0,
            end_ms: now_ms(),
            provider_name: route.provider,
            message: f"http_transport_error: {e}"
        ))
    }
    defer stream.close()
    let http_status = stream.status
    if http_status < 200 or http_status >= 300 {
        let ra_hdr = stream.header("retry-after")
        let err_deadline = min(deadline_ms, now_ms() + 5000)
        let err_body = match read_stream_all_text_deadline(stream, err_deadline) {
            Ok(s) => s
            Err(_) => ""
        }
        let mut err = classify_http_error(http_status, ra_hdr, err_body, req_bytes, t0, now_ms())
        err.message = if http_status == 402 and err.kind == "retryable_rate_limit" { "http_status_402_inflight" } else { f"http_status_{http_status}" }
        if err.provider_name == "" {
            err.provider_name = route.provider
        }
        return Err(err)
    }
    let ctype = stream.header("content-type").to_lower()
    let responses = proto == "openai_responses" or proto == "openai_codex"
    if (want_sse or responses) and ctype.contains("text/event-stream") {
        if responses {
            let mut response_items = responses_items_new()
            let mut completed_response = ""
            let mut r_first_ms: i64 = -1
            let mut r_saw_output = false
            while true {
                let rem = deadline_ms - now_ms()
                if rem <= 0 {
                    return Err(ProviderError(
                        kind: "ambiguous_transport",
                        http_status: http_status,
                        retry_after_ms: 0,
                        confirmed_pre_gen: false,
                        request_bytes: req_bytes,
                        start_ms: t0,
                        end_ms: now_ms(),
                        provider_name: route.provider,
                        message: "request_deadline_exceeded"
                    ))
                }
                let maybe_ev = match stream.next_sse(min(rem, 45000)) {
                    Ok(ev) => ev
                    Err(e) => return Err(ProviderError(
                        kind: midstream_error_kind(r_saw_output),
                        http_status: http_status,
                        retry_after_ms: 0,
                        confirmed_pre_gen: false,
                        request_bytes: req_bytes,
                        start_ms: t0,
                        end_ms: now_ms(),
                        provider_name: route.provider,
                        message: f"sse_read_error: {e}"
                    ))
                }
                match maybe_ev {
                    None => break
                    Some(ev) {
                        let d = ev.data.trim()
                        match responses_sse_payload(d, ev.event.trim(), completed_response != "", mut response_items) {
                            Ok(response) {
                                if response != "" {
                                    completed_response = response
                                }
                            }
                            Err(e) => return Err(ProviderError(
                                kind: midstream_error_kind(r_saw_output),
                                http_status: http_status,
                                retry_after_ms: 0,
                                confirmed_pre_gen: false,
                                request_bytes: req_bytes,
                                start_ms: t0,
                                end_ms: now_ms(),
                                provider_name: route.provider,
                                message: e
                            ))
                        }
                        let ev_t = j_str_or(d, "type", ev.event.trim())
                        if r_first_ms < 0 and ev_t.starts_with("response.") and ev_t.ends_with(".delta") and j_str_or(d, "delta", "") != "" {
                            r_first_ms = now_ms()
                        }
                        if r_first_ms >= 0 or ev_t == "response.output_item.added" or ev_t == "response.output_item.done" {
                            r_saw_output = true
                        }
                    }
                }
            }
            let r_end = now_ms()
            let r_total = max(r_end - t0, 1)
            let r_ttft = if r_first_ms >= 0 { max(r_first_ms - t0, 0) } else { r_total }
            match finish_responses_sse(route.provider, route.model, completed_response, r_total) {
                Ok(r0) {
                    let mut r = r0
                    r.protocol = proto
                    r.ttft_ms = clamp(r_ttft, 0, r_total)
                    r.total_ms = r_total
                    r.decode_tps = compute_decode_tps(r.usage.output_tokens, adapter_decode_ms(r))
                    r.http_status = http_status
                    r.was_streamed = true
                    return Ok(r)
                }
                Err(pe) => return Err(ProviderError(
                    kind: midstream_error_kind(r_saw_output),
                    http_status: http_status,
                    retry_after_ms: 0,
                    confirmed_pre_gen: false,
                    request_bytes: req_bytes,
                    start_ms: t0,
                    end_ms: r_end,
                    provider_name: route.provider,
                    message: pe
                ))
            }
        }
        if proto == "anthropic_messages" {
            let mut aacc = anthropic_stream_acc_new()
            let mut a_cost = -1
            let mut a_first_ms: i64 = -1
            while true {
                let rem = deadline_ms - now_ms()
                if rem <= 0 {
                    return Err(ProviderError(
                        kind: "ambiguous_transport",
                        http_status: http_status,
                        retry_after_ms: 0,
                        confirmed_pre_gen: false,
                        request_bytes: req_bytes,
                        start_ms: t0,
                        end_ms: now_ms(),
                        provider_name: route.provider,
                        message: "request_deadline_exceeded"
                    ))
                }
                let maybe_ev = match stream.next_sse(min(rem, 45000)) {
                    Ok(ev) => ev
                    Err(e) => return Err(ProviderError(
                        kind: "ambiguous_transport",
                        http_status: http_status,
                        retry_after_ms: 0,
                        confirmed_pre_gen: false,
                        request_bytes: req_bytes,
                        start_ms: t0,
                        end_ms: now_ms(),
                        provider_name: route.provider,
                        message: f"sse_read_error: {e}"
                    ))
                }
                match maybe_ev {
                    None => break
                    Some(ev) {
                        match anthropic_stream_acc_feed(mut aacc, ev.event, ev.data) {
                            Err(feed_err) => return Err(ProviderError(
                                kind: midstream_error_kind(a_first_ms >= 0),
                                http_status: http_status,
                                retry_after_ms: 0,
                                confirmed_pre_gen: false,
                                request_bytes: req_bytes,
                                start_ms: t0,
                                end_ms: now_ms(),
                                provider_name: route.provider,
                                message: feed_err
                            ))
                            Ok(got_tok) {
                                a_cost = anthropic_stream_reported_cost(ev.data, a_cost)
                                if got_tok and a_first_ms < 0 {
                                    a_first_ms = now_ms()
                                }
                            }
                        }
                    }
                }
            }
            let a_end = now_ms()
            let a_total = max(a_end - t0, 1)
            let a_ttft = if a_first_ms >= 0 { max(a_first_ms - t0, 0) } else { a_total }
            let a_decode = if a_first_ms >= 0 { a_total - a_ttft } else { -1 }
            let a_resp = match finish_adapter_anthropic_stream(mut aacc, a_ttft, a_decode, a_total, a_cost) {
                Ok(r) => r
                Err(fin_err) => return Err(ProviderError(
                    kind: "ambiguous_transport",
                    http_status: http_status,
                    retry_after_ms: 0,
                    confirmed_pre_gen: false,
                    request_bytes: req_bytes,
                    start_ms: t0,
                    end_ms: a_end,
                    provider_name: route.provider,
                    message: fin_err
                ))
            }
            return Ok(turn_result_from_stream(proto, route.provider, route.model, a_resp, http_status))
        }
        let mut acc = openai_stream_acc_new()
        let mut first_token_ms: i64 = -1
        while true {
            let rem = deadline_ms - now_ms()
            if rem <= 0 {
                return Err(ProviderError(
                    kind: "ambiguous_transport",
                    http_status: http_status,
                    retry_after_ms: 0,
                    confirmed_pre_gen: false,
                    request_bytes: req_bytes,
                    start_ms: t0,
                    end_ms: now_ms(),
                    provider_name: route.provider,
                    message: "request_deadline_exceeded"
                ))
            }
            let maybe_ev = match stream.next_sse(min(rem, 45000)) {
                Ok(ev) => ev
                Err(e) => return Err(ProviderError(
                    kind: "ambiguous_transport",
                    http_status: http_status,
                    retry_after_ms: 0,
                    confirmed_pre_gen: false,
                    request_bytes: req_bytes,
                    start_ms: t0,
                    end_ms: now_ms(),
                    provider_name: route.provider,
                    message: f"sse_read_error: {e}"
                ))
            }
            match maybe_ev {
                None => break
                Some(ev) {
                    match openai_stream_acc_feed_event(mut acc, ev.event, ev.data) {
                        Err(feed_err) => return Err(ProviderError(
                            kind: midstream_error_kind(first_token_ms >= 0),
                            http_status: http_status,
                            retry_after_ms: 0,
                            confirmed_pre_gen: false,
                            request_bytes: req_bytes,
                            start_ms: t0,
                            end_ms: now_ms(),
                            provider_name: route.provider,
                            message: feed_err
                        ))
                        Ok(got_tok) {
                            if got_tok and first_token_ms < 0 {
                                first_token_ms = now_ms()
                            }
                        }
                    }
                }
            }
        }
        let end_ms = now_ms()
        let total_ms = max(end_ms - t0, 1)
        let ttft_ms = if first_token_ms >= 0 { max(first_token_ms - t0, 0) } else { total_ms }
        let decode_ms = if first_token_ms >= 0 { total_ms - ttft_ms } else { -1 }
        let resp = match finish_adapter_chat_stream(acc, ttft_ms, decode_ms, total_ms) {
            Ok(r) => r
            Err(fin_err) => return Err(ProviderError(
                kind: "ambiguous_transport",
                http_status: http_status,
                retry_after_ms: 0,
                confirmed_pre_gen: false,
                request_bytes: req_bytes,
                start_ms: t0,
                end_ms: end_ms,
                provider_name: route.provider,
                message: fin_err
            ))
        }
        return Ok(turn_result_from_stream(proto, route.provider, route.model, resp, http_status))
    }
    let body = match read_stream_all_text_deadline(stream, deadline_ms) {
        Ok(b) => b
        Err(e) => return Err(ProviderError(
            kind: "ambiguous_transport",
            http_status: http_status,
            retry_after_ms: 0,
            confirmed_pre_gen: false,
            request_bytes: req_bytes,
            start_ms: t0,
            end_ms: now_ms(),
            provider_name: route.provider,
            message: f"body_read_error: {e}"
        ))
    }
    let t1 = now_ms()
    let elapsed = max(t1 - t0, 1)
    match parse_adapter_response_body(proto, route.provider, route.model, body, elapsed) {
        Ok(r) {
            let mut result = r
            result.http_status = http_status
            return Ok(result)
        }
        Err(e) => return Err(ProviderError(
            kind: "ambiguous_transport",
            http_status: http_status,
            retry_after_ms: 0,
            confirmed_pre_gen: false,
            request_bytes: req_bytes,
            start_ms: t0,
            end_ms: t1,
            provider_name: route.provider,
            message: f"adapter_parse_error: {e}"
        ))
    }
}

fn call_http_adapter(
    route: ModelRoute,
    req: TurnRequest,
    api_key: str,
    payload: str,
    eff_timeout: i64,
    t0: i64
) -> Result<TurnResult, ProviderError> needs { net, clock } {
    return call_http_adapter_with_account(route, req, api_key, "", payload, eff_timeout, t0)
}

fn adapter_endpoint(proto: str, base_url: str, model: str) -> str {
    let b = base_url.trim()
    let mut end = b.len()
    while end > 1 and b.byte_at(end - 1) == 47 {
        end -= 1
    }
    let base = if end < b.len() { b[..end] } else { b }
    if proto == "openai_codex" {
        if base.ends_with("/responses") {
            return base
        }
        return f"{base}/responses"
    }
    if proto == "github_copilot" {
        if base.ends_with("/chat/completions") {
            return base
        }
        return f"{base}/chat/completions"
    }
    if proto == "openai_responses" {
        if base.ends_with("/responses") {
            return base
        }
        if base.ends_with("/v1") {
            return f"{base}/responses"
        }
        return f"{base}/v1/responses"
    }
    if proto == "anthropic_messages" {
        if base.ends_with("/messages") {
            return base
        }
        return f"{base}/v1/messages"
    }
    if proto == "gemini" {
        let low = base.to_lower()
        if low.contains(":generatecontent") or low.contains(":streamgeneratecontent") {
            return base
        }
        let mdl = if model.trim() != "" { model.trim() } else { "gemini-2.5-pro" }
        if base.ends_with("/models") {
            return f"{base}/{mdl}:generateContent"
        }
        if base.ends_with("/v1beta") or base.ends_with("/v1") {
            return f"{base}/models/{mdl}:generateContent"
        }
        return f"{base}/v1beta/models/{mdl}:generateContent"
    }
    if base.ends_with("/chat/completions") {
        return base
    }
    if base.ends_with("/v1") or base.ends_with("/api/v1") {
        return f"{base}/chat/completions"
    }
    return f"{base}/v1/chat/completions"
}

fn complete_route_with_precomputed_payload(
    route: ModelRoute,
    api_key_override: str,
    req: TurnRequest,
    payload: str
) -> Result<TurnResult, ProviderError> needs { net, exec, fs, clock, env } {
    let proto = normalize_protocol(route.protocol, route.base_url)
    if proto == "cli_bridge" {
        return run_cli_bridge(route, req)
    }
    let t0 = now_ms()
    let mut api_key = api_key_override.trim()
    let mut account_id = ""
    if api_key == "" and route.api_key_env.trim() != "" {
        match env_get(route.api_key_env.trim()) {
            Some(v) => api_key = v.trim()
            None {}
        }
    }
    let mut oauth_expired_src = ""
    if api_key == "" and (proto == "anthropic_messages" or proto == "openai_codex" or proto == "github_copilot") {
        let cred = discover_oauth_for_protocol(proto)
        if cred.token != "" {
            api_key = cred.token
            account_id = cred.account_id
        } else if cred.expired {
            oauth_expired_src = cred.source
        }
    } else if proto == "openai_codex" {
        match env_get("OPENAI_CODEX_ACCOUNT_ID") {
            Some(v) => account_id = v.trim()
            None {}
        }
        if account_id == "" {
            let cred = discover_oauth_for_protocol("openai_codex")
            account_id = cred.account_id
        }
    }
    let low_base = route.base_url.trim().to_lower()
    let is_local_url = low_base.contains("127.0.0.1") or low_base.contains("localhost")
    if api_key == "" and proto != "local" and not (is_local_url and route.api_key_env.trim() == "") {
        let err_msg = if oauth_expired_src != "" {
            f"oauth_token_expired ({oauth_expired_src}): re-authenticate via CLI login or set {route.api_key_env}"
        } else {
            f"missing_api_key_env: {route.api_key_env}"
        }
        return Err(ProviderError(
            kind: "auth_fatal",
            http_status: 0,
            retry_after_ms: 0,
            confirmed_pre_gen: true,
            request_bytes: payload.len(),
            start_ms: t0,
            end_ms: now_ms(),
            provider_name: route.provider,
            message: err_msg
        ))
    }
    let eff_timeout = if req.timeout_ms > 0 {
        req.timeout_ms
    } else if route.timeout_ms > 0 {
        route.timeout_ms
    } else {
        60000
    }
    let eff_timeout = clamp(eff_timeout, 100, 600000)
    let _ = fs_exists(".")
    return call_http_adapter_with_account(route, req, api_key, account_id, payload, eff_timeout, t0)
}

fn complete_route_with_key_and_reasoning(route: ModelRoute, api_key_override: str, req: TurnRequest, reasoning_effort: str) -> Result<TurnResult, ProviderError> needs { net, exec, fs, clock, env } {
    let proto = normalize_protocol(route.protocol, route.base_url)
    if proto == "cli_bridge" {
        return run_cli_bridge(route, req)
    }
    let t0 = now_ms()
    let payload = match build_adapter_request_body_with_reasoning(route, req, reasoning_effort) {
        Ok(p) => p
        Err(e) => return Err(ProviderError(
            kind: "bad_request",
            http_status: 0,
            retry_after_ms: 0,
            confirmed_pre_gen: true,
            request_bytes: 0,
            start_ms: t0,
            end_ms: now_ms(),
            provider_name: route.provider,
            message: e
        ))
    }
    return complete_route_with_precomputed_payload(route, api_key_override, req, payload)
}

fn complete_route_with_key(route: ModelRoute, api_key_override: str, req: TurnRequest) -> Result<TurnResult, ProviderError> needs { net, exec, fs, clock, env } {
    return complete_route_with_key_and_reasoning(route, api_key_override, req, "")
}

fn complete_route_with_reasoning(route: ModelRoute, req: TurnRequest, reasoning_effort: str) -> Result<TurnResult, ProviderError> needs { net, exec, fs, clock, env } {
    return complete_route_with_key_and_reasoning(route, "", req, reasoning_effort)
}

fn complete_route(route: ModelRoute, req: TurnRequest) -> Result<TurnResult, ProviderError> needs { net, exec, fs, clock, env } {
    return complete_route_with_key(route, "", req)
}
