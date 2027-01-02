import std/http as http
import adapters

struct ToolCall {
    id: str
    name: str
    input_json: str
}

struct TokenUsage {
    input_tokens: i64
    output_tokens: i64
    cache_read_tokens: i64
    cache_write_tokens: i64
}

struct ProviderResponse {
    stop_reason: str
    assistant_text: str
    tool_calls: [ToolCall]
    raw_content_json: str
    continuation: [str]
    usage: TokenUsage
    http_status: i64
    request_bytes: i64
    start_ms: i64
    end_ms: i64
    ttft_ms: i64
    decode_ms: i64
    total_ms: i64
    decode_tps: i64
    cache_hit_pct: i64
    provider_name: str
    was_streamed: bool
    reasoning_chunks: i64
    reasoning_chars: i64
    reported_cost_micro_usd: i64
}

struct ProviderError {
    kind: str
    http_status: i64
    retry_after_ms: i64
    confirmed_pre_gen: bool
    request_bytes: i64
    start_ms: i64
    end_ms: i64
    provider_name: str
    message: str
}

struct ChatStreamCall {
    id: str
    call_id: str
    name: str
    argument_kind: str
    argument_parts: [str]
}

struct OpenAiStreamAcc {
    text_parts: [str]
    calls: Map<i64, ChatStreamCall>
    call_indices: [i64]
    stop_reason: str
    native_reason: str
    saw_done: bool
    saw_finish_reason: bool
    saw_message_snapshot: bool
    choice_index: i64
    provider_name: str
    input_tokens: i64
    output_tokens: i64
    cache_read_tokens: i64
    reasoning_chunks: i64
    reasoning_chars: i64
    reported_cost_micro_usd: i64
}

struct AnthropicStreamAcc {
    block_types: [str]
    block_closed: [bool]
    block_ids: [str]
    block_names: [str]
    block_inputs: [str]
    block_signatures: [str]
    block_raw: [str]
    block_extras: [str]
    chunk_blocks: [i64]
    chunk_texts: [str]
    stop_reason: str
    saw_message_stop: bool
    saw_stop_reason: bool
    input_tokens: i64
    output_tokens: i64
    cache_read_tokens: i64
    cache_write_tokens: i64
    reasoning_chunks: i64
    reasoning_chars: i64
}

fn compute_openai_cache_hit_pct(prompt_tokens: i64, cached_tokens: i64) -> i64 {
    requires prompt_tokens >= 0 and prompt_tokens <= 100000000
    requires cached_tokens >= 0 and cached_tokens <= 100000000
    ensures result >= 0 and result <= 100
    if prompt_tokens <= 0 or cached_tokens <= 0 {
        return 0
    }
    if cached_tokens >= prompt_tokens {
        return 100
    }
    return cached_tokens * 100 / prompt_tokens
}

fn compute_anthropic_cache_hit_pct(input_tokens: i64, cache_read_tokens: i64, cache_write_tokens: i64) -> i64 {
    requires input_tokens >= 0 and input_tokens <= 100000000
    requires cache_read_tokens >= 0 and cache_read_tokens <= 100000000
    requires cache_write_tokens >= 0 and cache_write_tokens <= 100000000
    ensures result >= 0 and result <= 100
    let denom = input_tokens + cache_read_tokens + cache_write_tokens
    if denom <= 0 or cache_read_tokens <= 0 {
        return 0
    }
    let pct = cache_read_tokens * 100 / denom
    if pct > 100 {
        return 100
    }
    return pct
}

fn compute_decode_tps(output_tokens: i64, decode_ms: i64) -> i64 {
    requires output_tokens >= 0 and output_tokens <= 100000000
    requires decode_ms >= 0
    ensures result >= 0
    if output_tokens <= 0 {
        return 0
    }
    let denom = if decode_ms > 0 { decode_ms } else { 1 }
    return output_tokens * 1000 / denom
}

fn effective_decode_ms(output_tokens: i64, decode_ms: i64, total_ms: i64) -> i64 {
    if decode_ms < 0 or (decode_ms < 10 and output_tokens >= 64 and total_ms > 100) {
        return max(total_ms, 1)
    }
    return max(decode_ms, 1)
}

fn adapter_decode_ms(turn: TurnResult) -> i64 {
    let interval = if turn.was_streamed and turn.ttft_ms < turn.total_ms { turn.total_ms - turn.ttft_ms } else { -1 }
    return effective_decode_ms(turn.usage.output_tokens, interval, turn.total_ms)
}

fn stream_error_kind(partial: bool) -> str {
    if partial {
        return "post_gen_fatal"
    }
    return "ambiguous_transport"
}

fn parse_retry_after_ms(header_val: str) -> i64 {
    let clean = header_val.trim()
    if clean == "" {
        return 0
    }
    match clean.parse_i64() {
        Some(secs) {
            if secs <= 0 {
                return 50
            }
            return clamp(secs * 1000, 50, 30000)
        }
        None {}
    }
    match clean.parse_f64() {
        Some(secs_f) {
            if secs_f <= 0.0 {
                return 50
            }
            let ms = i64(secs_f * 1000.0 + 0.5)
            return clamp(ms, 50, 30000)
        }
        None => return 0
    }
}

priv fn extract_error_provider_name(err_body: str) -> str {
    let trimmed = err_body.trim()
    if trimmed == "" or not json_valid(trimmed) {
        return ""
    }
    match json_get_str(trimmed, "provider") {
        Ok(p) {
            if p.trim() != "" {
                return p.trim()
            }
        }
        Err(_) {}
    }
    match json_get_raw(trimmed, "error") {
        Ok(eobj) {
            match json_get_str(eobj, "provider") {
                Ok(p) {
                    if p.trim() != "" {
                        return p.trim()
                    }
                }
                Err(_) {}
            }
            match json_get_raw(eobj, "metadata") {
                Ok(meta) {
                    match json_get_str(meta, "provider_name") {
                        Ok(p) {
                            if p.trim() != "" {
                                return p.trim()
                            }
                        }
                        Err(_) {}
                    }
                }
                Err(_) {}
            }
        }
        Err(_) {}
    }
    return ""
}

fn classify_http_error(status: i64, retry_after_hdr: str, err_body: str, req_bytes: i64, t0: i64, t1: i64) -> ProviderError {
    let preview = if err_body.len() > 300 { err_body[..300] } else { err_body }
    let ra_ms = parse_retry_after_ms(retry_after_hdr)
    let prov = extract_error_provider_name(err_body)
    if status == 402 and err_body.contains("in_flight_budget_exhausted") {
        let backoff = if ra_ms > 0 { ra_ms } else { 1500 }
        return ProviderError(
            kind: "retryable_rate_limit",
            http_status: status,
            retry_after_ms: backoff,
            confirmed_pre_gen: true,
            request_bytes: req_bytes,
            start_ms: t0,
            end_ms: t1,
            provider_name: prov,
            message: f"http_status_402_inflight: {preview}"
        )
    }
    if status == 429 {
        return ProviderError(
            kind: "retryable_rate_limit",
            http_status: status,
            retry_after_ms: ra_ms,
            confirmed_pre_gen: true,
            request_bytes: req_bytes,
            start_ms: t0,
            end_ms: t1,
            provider_name: prov,
            message: f"http_status_429: {preview}"
        )
    }
    if status == 503 {
        return ProviderError(
            kind: "retryable_server",
            http_status: status,
            retry_after_ms: ra_ms,
            confirmed_pre_gen: true,
            request_bytes: req_bytes,
            start_ms: t0,
            end_ms: t1,
            provider_name: prov,
            message: f"http_status_503: {preview}"
        )
    }
    if status == 529 {
        return ProviderError(
            kind: "retryable_server",
            http_status: status,
            retry_after_ms: ra_ms,
            confirmed_pre_gen: false,
            request_bytes: req_bytes,
            start_ms: t0,
            end_ms: t1,
            provider_name: prov,
            message: f"http_status_529: {preview}"
        )
    }
    if status >= 500 {
        return ProviderError(
            kind: "retryable_server",
            http_status: status,
            retry_after_ms: ra_ms,
            confirmed_pre_gen: false,
            request_bytes: req_bytes,
            start_ms: t0,
            end_ms: t1,
            provider_name: prov,
            message: f"http_status_{status}: {preview}"
        )
    }
    if status == 401 or status == 403 {
        return ProviderError(
            kind: "auth_fatal",
            http_status: status,
            retry_after_ms: 0,
            confirmed_pre_gen: true,
            request_bytes: req_bytes,
            start_ms: t0,
            end_ms: t1,
            provider_name: prov,
            message: f"http_status_{status}: {preview}"
        )
    }
    if status >= 400 and status < 500 {
        return ProviderError(
            kind: "bad_request",
            http_status: status,
            retry_after_ms: 0,
            confirmed_pre_gen: true,
            request_bytes: req_bytes,
            start_ms: t0,
            end_ms: t1,
            provider_name: prov,
            message: f"http_status_{status}: {preview}"
        )
    }
    return ProviderError(
        kind: "ambiguous_transport",
        http_status: status,
        retry_after_ms: 0,
        confirmed_pre_gen: false,
        request_bytes: req_bytes,
        start_ms: t0,
        end_ms: t1,
        provider_name: prov,
        message: f"http_status_{status}: {preview}"
    )
}

fn canonical_system_prompt() -> str {
    return "You are mage, a disciplined surgical coding agent operating inside a sandboxed workspace. Follow these rules strictly:\n1. Always read files before editing (owned files <= 24 KB are preloaded in Turn 1 with Hashlines). `read` returns Hashline-tagged lines (`<line>:<2-hex>| <content>`) plus `rev` (12-hex) and `file_sha256`, and automatically tracks the file revision for subsequent edits/writes.\n2. Prefer Hashline `edit` with `start_anchor` (e.g. `42:f1`), `end_anchor` (e.g. `48:9a`), and `replacement` (or classic `old_text`/`new_text`, or `edits` array `[{old_text, new_text}]` for multiple atomic changes in one turn). `expected_sha256`/`expected_rev` is auto-filled from your last preload/read/single-file-search/edit/write if omitted, or you may pass it explicitly.\n3. For large files (> 300 lines), NEVER use full-file `write`; instead use `outline` (with optional `filter`/`start_line`/`end_line`) or `search` (with `context_lines`), then `read(start_line, max_lines)` on the relevant section, and apply surgical changes with `edit` (preferring `edits[]` for multiple changes in one turn).\n4. Editing or writing a `.mg` file automatically runs `magic check --json` and returns inline `check_status`, diagnostics (`line`, `fn`, `code`, `message`, `hint`), and source line excerpts.\n5. Use `write` to create a new file or replace a small existing file (<= 300 lines) you have already read/preloaded (`expected_rev` is auto-tracked if omitted; unread existing files and > 300-line overwrites without `force_overwrite=true` are rejected).\n6. Use `run` to execute tests or build commands (shell syntax works even when `args` is omitted). Long outputs spill to disk and truncate to 12,000 chars (4,000 head + 8,000 tail); use `artifact` to inspect spilled log ranges.\n7. Never repeat an identical failing tool call; inspect errors and adapt.\n8. Batch independent read/search calls in the same turn; they run in parallel. Once verified, call `submit` with a concise summary."
}

fn canonical_anthropic_tools_json() -> str {
    return r#"[{"name":"read","description":"Read Hashline-formatted lines (<line>:<2-hex>| content) plus rev and file_sha256 (max 400 lines / 24576 chars). Automatically records the file revision for subsequent edit/write calls.","input_schema":{"type":"object","properties":{"path":{"type":"string"},"start_line":{"type":"integer"},"max_lines":{"type":"integer"}},"required":["path"]}},{"name":"search","description":"Fast ripgrep-backed search across workspace files with optional path, glob, and context_lines (0-10) filters. When path targets a single file, returns rev=<12-hex> and records it for direct edit.","input_schema":{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string"},"glob":{"type":"string"},"max_matches":{"type":"integer"},"context_lines":{"type":"integer"}},"required":["pattern"]}},{"name":"find_files","description":"List workspace files matching an optional glob or substring pattern (.gitignore-aware).","input_schema":{"type":"object","properties":{"pattern":{"type":"string"},"max_files":{"type":"integer"}}}},{"name":"outline","description":"Extract declarations with 1-based line numbers from a source file, with optional case-insensitive filter and start_line/end_line range.","input_schema":{"type":"object","properties":{"path":{"type":"string"},"max_symbols":{"type":"integer"},"filter":{"type":"string"},"start_line":{"type":"integer"},"end_line":{"type":"integer"}},"required":["path"]}},{"name":"lsp_info","description":"Inspect language server configuration or run LSP hover/definition/references/diagnostics on a file.","input_schema":{"type":"object","properties":{"path":{"type":"string"},"action":{"type":"string"},"line":{"type":"integer"},"col":{"type":"integer"}},"required":["path"]}},{"name":"edit","description":"Atomic MVCC edit supporting Hashline mode (start_anchor, end_anchor, replacement), exact replace (old_text, new_text), or multi-hunk edits array ([{old_text, new_text}]). Automatically uses this worker's tracked revision from preload/read/search/edit/write when expected_sha256/expected_rev is omitted (rejects unread files); explicit expected_sha256 or expected_rev is also supported. Runs inline magic check on .mg files.","input_schema":{"type":"object","properties":{"path":{"type":"string"},"start_anchor":{"type":"string"},"end_anchor":{"type":"string"},"replacement":{"type":"string"},"expected_sha256":{"type":"string"},"expected_rev":{"type":"string"},"old_text":{"type":"string"},"new_text":{"type":"string"},"edits":{"type":"array","items":{"type":"object","properties":{"old_text":{"type":"string"},"new_text":{"type":"string"}},"required":["old_text","new_text"]}}},"required":["path"]}},{"name":"write","description":"Create a new file or version-checked atomic replace of an existing file. Automatically uses this worker's tracked revision from preload/read/search/edit/write when expected_rev is omitted (rejects unread existing files). Overwriting existing files > 300 lines is blocked unless force_overwrite=true (use edit instead). Runs inline magic check on .mg files.","input_schema":{"type":"object","properties":{"path":{"type":"string"},"expected_rev":{"type":"string"},"content":{"type":"string"},"force_overwrite":{"type":"boolean"}},"required":["path","content"]}},{"name":"run","description":"Execute a command in workdir with timeout (shell fallback if args omitted) and spill full output to an artifact log.","input_schema":{"type":"object","properties":{"cmd":{"type":"string"},"args":{"type":"array","items":{"type":"string"}},"timeout_ms":{"type":"integer"}},"required":["cmd"]}},{"name":"artifact","description":"Read numbered line slices from a spilled command output log.","input_schema":{"type":"object","properties":{"artifact":{"type":"string"},"start_line":{"type":"integer"},"max_lines":{"type":"integer"}},"required":["artifact"]}},{"name":"job_start","description":"Start a persistent background command and return its job_id.","input_schema":{"type":"object","properties":{"cmd":{"type":"string"},"cwd":{"type":"string"},"timeout_ms":{"type":"integer"}},"required":["cmd"]}},{"name":"job_status","description":"Poll status and exit code of a background job. Pass wait_ms (up to 30000) to wait for completion before returning.","input_schema":{"type":"object","properties":{"job_id":{"type":"string"},"wait_ms":{"type":"integer"}},"required":["job_id"]}},{"name":"job_logs","description":"Tail recent output lines from a background job log.","input_schema":{"type":"object","properties":{"job_id":{"type":"string"},"tail_lines":{"type":"integer"},"max_bytes":{"type":"integer"}},"required":["job_id"]}},{"name":"job_kill","description":"Terminate a running background job.","input_schema":{"type":"object","properties":{"job_id":{"type":"string"}},"required":["job_id"]}},{"name":"job_list","description":"List all background jobs in this session.","input_schema":{"type":"object","properties":{}}},{"name":"submit","description":"Complete the task and return a concise structured summary.","input_schema":{"type":"object","properties":{"summary":{"type":"string"}},"required":["summary"]},"cache_control":{"type":"ephemeral"}}]"#
}

fn canonical_openai_tools_json() -> str {
    return r#"[{"type":"function","function":{"name":"read","description":"Read Hashline-formatted lines (<line>:<2-hex>| content) plus rev and file_sha256 (max 400 lines / 24576 chars). Automatically records the file revision for subsequent edit/write calls.","parameters":{"type":"object","properties":{"path":{"type":"string"},"start_line":{"type":"integer"},"max_lines":{"type":"integer"}},"required":["path"]}}},{"type":"function","function":{"name":"search","description":"Fast ripgrep-backed search across workspace files with optional path, glob, and context_lines (0-10) filters. When path targets a single file, returns rev=<12-hex> and records it for direct edit.","parameters":{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string"},"glob":{"type":"string"},"max_matches":{"type":"integer"},"context_lines":{"type":"integer"}},"required":["pattern"]}}},{"type":"function","function":{"name":"find_files","description":"List workspace files matching an optional glob or substring pattern (.gitignore-aware).","parameters":{"type":"object","properties":{"pattern":{"type":"string"},"max_files":{"type":"integer"}}}}},{"type":"function","function":{"name":"outline","description":"Extract declarations with 1-based line numbers from a source file, with optional case-insensitive filter and start_line/end_line range.","parameters":{"type":"object","properties":{"path":{"type":"string"},"max_symbols":{"type":"integer"},"filter":{"type":"string"},"start_line":{"type":"integer"},"end_line":{"type":"integer"}},"required":["path"]}}},{"type":"function","function":{"name":"lsp_info","description":"Inspect language server configuration or run LSP hover/definition/references/diagnostics on a file.","parameters":{"type":"object","properties":{"path":{"type":"string"},"action":{"type":"string"},"line":{"type":"integer"},"col":{"type":"integer"}},"required":["path"]}}},{"type":"function","function":{"name":"edit","description":"Atomic MVCC edit supporting Hashline mode (start_anchor, end_anchor, replacement), exact replace (old_text, new_text), or multi-hunk edits array ([{old_text, new_text}]). Automatically uses this worker's tracked revision from preload/read/search/edit/write when expected_sha256/expected_rev is omitted (rejects unread files); explicit expected_sha256 or expected_rev is also supported. Runs inline magic check on .mg files.","parameters":{"type":"object","properties":{"path":{"type":"string"},"start_anchor":{"type":"string"},"end_anchor":{"type":"string"},"replacement":{"type":"string"},"expected_sha256":{"type":"string"},"expected_rev":{"type":"string"},"old_text":{"type":"string"},"new_text":{"type":"string"},"edits":{"type":"array","items":{"type":"object","properties":{"old_text":{"type":"string"},"new_text":{"type":"string"}},"required":["old_text","new_text"]}}},"required":["path"]}}},{"type":"function","function":{"name":"write","description":"Create a new file or version-checked atomic replace of an existing file. Automatically uses this worker's tracked revision from preload/read/search/edit/write when expected_rev is omitted (rejects unread existing files). Overwriting existing files > 300 lines is blocked unless force_overwrite=true (use edit instead). Runs inline magic check on .mg files.","parameters":{"type":"object","properties":{"path":{"type":"string"},"expected_rev":{"type":"string"},"content":{"type":"string"},"force_overwrite":{"type":"boolean"}},"required":["path","content"]}}},{"type":"function","function":{"name":"run","description":"Execute a command in workdir with timeout (shell fallback if args omitted) and spill full output to an artifact log.","parameters":{"type":"object","properties":{"cmd":{"type":"string"},"args":{"type":"array","items":{"type":"string"}},"timeout_ms":{"type":"integer"}},"required":["cmd"]}}},{"type":"function","function":{"name":"artifact","description":"Read numbered line slices from a spilled command output log.","parameters":{"type":"object","properties":{"artifact":{"type":"string"},"start_line":{"type":"integer"},"max_lines":{"type":"integer"}},"required":["artifact"]}}},{"type":"function","function":{"name":"job_start","description":"Start a persistent background command and return its job_id.","parameters":{"type":"object","properties":{"cmd":{"type":"string"},"cwd":{"type":"string"},"timeout_ms":{"type":"integer"}},"required":["cmd"]}}},{"type":"function","function":{"name":"job_status","description":"Poll status and exit code of a background job. Pass wait_ms (up to 30000) to wait for completion before returning.","parameters":{"type":"object","properties":{"job_id":{"type":"string"},"wait_ms":{"type":"integer"}},"required":["job_id"]}}},{"type":"function","function":{"name":"job_logs","description":"Tail recent output lines from a background job log.","parameters":{"type":"object","properties":{"job_id":{"type":"string"},"tail_lines":{"type":"integer"},"max_bytes":{"type":"integer"}},"required":["job_id"]}}},{"type":"function","function":{"name":"job_kill","description":"Terminate a running background job.","parameters":{"type":"object","properties":{"job_id":{"type":"string"}},"required":["job_id"]}}},{"type":"function","function":{"name":"job_list","description":"List all background jobs in this session.","parameters":{"type":"object","properties":{}}}},{"type":"function","function":{"name":"submit","description":"Complete the task and return a concise structured summary.","parameters":{"type":"object","properties":{"summary":{"type":"string"}},"required":["summary"]}}}]"#
}

fn make_user_text_message(text: str) -> str {
    return f"{{\"role\":\"user\",\"content\":{json_escape(text)}}}"
}

fn make_assistant_message_raw(raw_content_json: str) -> str {
    return f"{{\"role\":\"assistant\",\"content\":{raw_content_json}}}"
}

fn make_tool_result_block(tool_use_id: str, content: str, is_error: bool) -> str {
    let err_flag = if is_error { "true" } else { "false" }
    return f"{{\"type\":\"tool_result\",\"tool_use_id\":{json_escape(tool_use_id)},\"content\":{json_escape(content)},\"is_error\":{err_flag}}}"
}

fn make_user_tool_results_message(result_blocks: [str]) -> str {
    let joined = str_join(result_blocks, ",")
    return f"{{\"role\":\"user\",\"content\":[{joined}]}}"
}

fn make_openai_tool_result_message(tool_call_id: str, content: str) -> str {
    return f"{{\"role\":\"tool\",\"tool_call_id\":{json_escape(tool_call_id)},\"content\":{json_escape(content)}}}"
}

fn build_anthropic_request_ex(model: str, max_tokens: i64, messages_json: [str], stream: bool) -> str {
    let sb = StrBuf.new(4096)
    sb.push("{\"model\":")
    sb.push(json_escape(model))
    sb.push(",\"max_tokens\":")
    sb.push_i64(if max_tokens > 0 { max_tokens } else { 16384 })
    if stream {
        sb.push(",\"stream\":true")
    }
    sb.push(",\"system\":[{\"type\":\"text\",\"text\":")
    sb.push(json_escape(canonical_system_prompt()))
    sb.push(",\"cache_control\":{\"type\":\"ephemeral\"}}],\"tools\":")
    sb.push(canonical_anthropic_tools_json())
    sb.push(",\"messages\":[")
    let mut i: i64 = 0
    while i < messages_json.len() {
        if i > 0 {
            sb.push(",")
        }
        sb.push(messages_json[i])
        i += 1
    }
    sb.push("]}")
    return sb.to_str()
}

fn build_anthropic_request(model: str, max_tokens: i64, messages_json: [str]) -> str {
    return build_anthropic_request_ex(model, max_tokens, messages_json, false)
}

fn is_openrouter_endpoint(api_url: str) -> bool {
    return api_url.to_lower().contains("openrouter.ai")
}

priv fn append_provider_routing_json(sb: StrBuf, is_openrouter: bool, provider_ignore: [str]) {
    let mut clean: [str] = []
    for p in provider_ignore {
        let tr = p.trim()
        if tr != "" {
            clean.push(tr)
        }
    }
    if is_openrouter {
        if clean.len() == 0 {
            sb.push(",\"provider\":{\"sort\":\"throughput\"}")
            return
        }
        sb.push(",\"provider\":{\"sort\":\"throughput\",\"ignore\":[")
        let mut i: i64 = 0
        while i < clean.len() {
            if i > 0 {
                sb.push(",")
            }
            sb.push(json_escape(clean[i]))
            i += 1
        }
        sb.push("]}")
        return
    }
    if clean.len() == 0 {
        return
    }
    sb.push(",\"provider\":{\"ignore\":[")
    let mut i: i64 = 0
    while i < clean.len() {
        if i > 0 {
            sb.push(",")
        }
        sb.push(json_escape(clean[i]))
        i += 1
    }
    sb.push("]}")
}

fn build_openai_request_for_url(
    api_url: str,
    model: str,
    max_tokens: i64,
    messages_json: [str],
    stream: bool,
    provider_ignore: [str],
    reasoning_effort: str
) -> str {
    let sb = StrBuf.new(4096)
    sb.push("{\"model\":")
    sb.push(json_escape(model))
    if max_tokens > 0 {
        sb.push(",\"max_tokens\":")
        sb.push_i64(max_tokens)
    }
    if stream {
        sb.push(",\"stream\":true,\"stream_options\":{\"include_usage\":true}")
    }
    let eff = reasoning_effort.trim()
    if eff != "" {
        sb.push(",\"reasoning\":{\"effort\":")
        sb.push(json_escape(eff))
        sb.push("}")
    }
    append_provider_routing_json(sb, is_openrouter_endpoint(api_url), provider_ignore)
    sb.push(",\"tools\":")
    sb.push(canonical_openai_tools_json())
    sb.push(",\"tool_choice\":\"auto\",\"messages\":[{\"role\":\"system\",\"content\":")
    sb.push(json_escape(canonical_system_prompt()))
    sb.push("}")
    for m in messages_json {
        sb.push(",")
        sb.push(m)
    }
    sb.push("]}")
    return sb.to_str()
}

fn build_openai_request_with_ignore(
    model: str,
    max_tokens: i64,
    messages_json: [str],
    stream: bool,
    provider_ignore: [str]
) -> str {
    return build_openai_request_for_url("", model, max_tokens, messages_json, stream, provider_ignore, "")
}

fn build_openai_request_ex(model: str, max_tokens: i64, messages_json: [str], stream: bool) -> str {
    let empty: [str] = []
    return build_openai_request_with_ignore(model, max_tokens, messages_json, stream, empty)
}

fn build_openai_request(model: str, max_tokens: i64, messages_json: [str]) -> str {
    return build_openai_request_ex(model, max_tokens, messages_json, false)
}

fn build_openai_raw_chat_request_for_url(
    api_url: str,
    model: str,
    system_prompt: str,
    user_prompt: str,
    max_tokens: i64,
    provider_ignore: [str],
    reasoning_effort: str
) -> str {
    let sb = StrBuf.new(2048)
    sb.push("{\"model\":")
    sb.push(json_escape(model))
    if max_tokens > 0 {
        sb.push(",\"max_tokens\":")
        sb.push_i64(max_tokens)
    }
    let eff = reasoning_effort.trim()
    if eff != "" {
        sb.push(",\"reasoning\":{\"effort\":")
        sb.push(json_escape(eff))
        sb.push("}")
    }
    append_provider_routing_json(sb, is_openrouter_endpoint(api_url), provider_ignore)
    sb.push(",\"messages\":[{\"role\":\"system\",\"content\":")
    sb.push(json_escape(system_prompt))
    sb.push("},{\"role\":\"user\",\"content\":")
    sb.push(json_escape(user_prompt))
    sb.push("}]}")
    return sb.to_str()
}

fn build_openai_raw_chat_request(
    model: str,
    system_prompt: str,
    user_prompt: str,
    max_tokens: i64,
    provider_ignore: [str]
) -> str {
    return build_openai_raw_chat_request_for_url("", model, system_prompt, user_prompt, max_tokens, provider_ignore, "low")
}

fn build_anthropic_raw_chat_request(
    model: str,
    system_prompt: str,
    user_prompt: str,
    max_tokens: i64
) -> str {
    let sb = StrBuf.new(2048)
    sb.push("{\"model\":")
    sb.push(json_escape(model))
    sb.push(",\"max_tokens\":")
    sb.push_i64(max_tokens)
    sb.push(",\"system\":")
    sb.push(json_escape(system_prompt))
    sb.push(",\"messages\":[{\"role\":\"user\",\"content\":")
    sb.push(json_escape(user_prompt))
    sb.push("}]}")
    return sb.to_str()
}

fn openai_stream_acc_new() -> OpenAiStreamAcc {
    return OpenAiStreamAcc(
        text_parts: [],
        calls: {},
        call_indices: [],
        stop_reason: "",
        native_reason: "",
        saw_done: false,
        saw_finish_reason: false,
        saw_message_snapshot: false,
        choice_index: -1,
        provider_name: "",
        input_tokens: 0,
        output_tokens: 0,
        cache_read_tokens: 0,
        reasoning_chunks: 0,
        reasoning_chars: 0,
        reported_cost_micro_usd: -1
    )
}

fn parse_reported_cost_micro_usd(usage_json: str) -> i64 {
    if not json_valid(usage_json) {
        return -1
    }
    let raw = match json_get_raw(usage_json, "cost") {
        Ok(r) => r.trim()
        Err(_) => return -1
    }
    let s = if raw.starts_with("\"") {
        match json_get_str(usage_json, "cost") {
            Ok(v) => v.trim()
            Err(_) => return -1
        }
    } else {
        raw
    }
    let mut digits: i64 = 0
    let mut whole_digits: i64 = 0
    let mut saw_dot = false
    let mut i: i64 = 0
    while i < s.len() {
        let b = s.byte_at(i)
        if b == 101 or b == 69 {
            break
        }
        if b == 46 and not saw_dot {
            saw_dot = true
        } else if b >= 48 and b <= 57 {
            digits += 1
            if not saw_dot {
                whole_digits += 1
            }
        } else {
            return -1
        }
        i += 1
    }
    if digits == 0 {
        return -1
    }
    let mantissa_end = i
    let mut exponent: i64 = 0
    if i < s.len() {
        i += 1
        let mut negative_exponent = false
        if i < s.len() {
            let sign = s.byte_at(i)
            if sign == 43 or sign == 45 {
                negative_exponent = sign == 45
                i += 1
            }
        }
        if i == s.len() {
            return -1
        }
        let exponent_limit = s.len() + 32
        while i < s.len() {
            let b = s.byte_at(i)
            if b < 48 or b > 57 {
                return -1
            }
            if exponent < exponent_limit {
                exponent = min(exponent * 10 + i64(b - 48), exponent_limit)
            }
            i += 1
        }
        if negative_exponent {
            exponent = -exponent
        }
    }
    let micro_digits = whole_digits + exponent + 6
    let max_cost = 9223372036854775807
    let mut total: i64 = 0
    let mut digit_index: i64 = 0
    let mut round_up = false
    i = 0
    while i < mantissa_end {
        let b = s.byte_at(i)
        if b != 46 {
            let d = i64(b - 48)
            if digit_index < micro_digits {
                if total > (max_cost - d) / 10 {
                    return -1
                }
                total = total * 10 + d
            } else if d != 0 {
                round_up = true
            }
            digit_index += 1
        }
        i += 1
    }
    while total != 0 and digit_index < micro_digits {
        if total > max_cost / 10 {
            return -1
        }
        total *= 10
        digit_index += 1
    }
    if round_up {
        if total == max_cost {
            return -1
        }
        total += 1
    }
    return total
}

fn provider_failure_event(event_name: str) -> bool {
    let kind = event_name.trim().to_lower()
    if kind == "response.refusal.delta" or kind == "response.refusal.done" { return true }
    for failure in ["failed", "failure", "error", "incomplete", "cancelled", "canceled", "aborted", "timed_out", "timeout", "expired", "denied", "refused", "rejected", "refusal", "content_filter", "filtered", "truncated", "length", "max_tokens", "max_output_tokens"] {
        if kind == failure or kind.ends_with("." + failure) { return true }
    }
    return false
}

fn provider_progress_event(kind: str) -> bool {
    return (kind.starts_with("response.") or kind.starts_with("turn.") or kind.starts_with("item.") or kind.starts_with("tool.") or kind.starts_with("step.") or kind.starts_with("output.")) and (kind.ends_with(".in_progress") or kind.ends_with(".queued"))
}

fn terminal_provider_status(status: str) -> bool {
    return status == "completed" or status == "complete" or status == "succeeded" or status == "success" or status == "ok" or status == "done" or status == "finished"
}

fn provider_progress_status(status: str) -> bool {
    return status == "in_progress" or status == "queued"
}

fn validate_provider_status(token: str, allow_progress: bool) -> Result<str, str> {
    let status = json_parse_str(token)?.trim().to_lower()
    if status != "" and not terminal_provider_status(status) and not (allow_progress and provider_progress_status(status)) {
        return Err("provider: json envelope status indicates failure or non-completion")
    }
    return Ok(status)
}

fn provider_tool_data(obj: str, key: str, context: str, streaming: bool) -> Result<bool, str> {
    let kind = json_get_str(obj, "type").unwrap_or("")
    let raw = json_get_raw(obj, key).unwrap_or("null")
    if key == "partial_json" {
        return Ok((context == "anthropic_delta" or context == "cli_block_delta") and kind == "input_json_delta" and raw.starts_with("\""))
    }
    let anth = key == "input" and kind == "tool_use"
    let responses = key == "arguments" and kind == "function_call"
    let chat = key == "arguments" and context == "chat_function"
    let gemini = key == "args" and context == "gemini_call"
    let mcp = (context == "codex_item" or context == "codex_completed_item") and kind == "mcp_tool_call" and (key == "arguments" or key == "input")
    if not (anth or responses or chat or gemini or mcp) { return Ok(false) }
    if raw != "null" and not raw.starts_with("{") and not ((chat or responses) and raw.starts_with("\"")) {
        return Err("provider: invalid tool argument payload")
    }
    let placed = (anth and context == "anthropic_block") or (responses and context == "responses_item") or chat or gemini
    let named = json_get_str(obj, "name").unwrap_or("").trim() != ""
    return Ok(mcp or (placed and (named or (chat and streaming))))
}

fn provider_schema_field(context: str, key: str) -> bool {
    if context == "tool_definition" or context == "tool_function" {
        return ["parameters", "parametersJsonSchema", "input_schema", "schema"].contains(key)
    }
    return context == "schema_record" and key == "schema"
}

fn provider_child_context(context: str, key: str, kind: str) -> str {
    if key == "" { return context }
    if key == "choices" { return "chat_choice" }
    if (context == "chat_choice" or context == "chat_root_choice") and (key == "message" or key == "delta") { return "chat_message" }
    if context == "chat_message" and key == "tool_calls" { return "chat_call" }
    if context == "chat_call" and key == "function" { return "chat_function" }
    if context == "tool_definition" and key == "function" { return "tool_function" }
    if context == "tool_definition" and key == "functionDeclarations" { return "tools_array" }
    if key == "output" or (key == "item" and (kind == "response.output_item.added" or kind == "response.output_item.done")) { return "responses_item" }
    if key == "content" and (context == "gemini_candidate" or context == "gemini_root_candidate") { return "gemini_content" }
    if key == "content" or (key == "content_block" and kind == "content_block_start") { return "anthropic_block" }
    if key == "delta" and kind == "content_block_delta" { return "anthropic_delta" }
    if key == "delta" and kind == "message_delta" { return "anthropic_message_delta" }
    if key == "candidates" { return "gemini_candidate" }
    if key == "safetyRatings" { return "gemini_safety_rating" }
    if key == "parts" and context == "gemini_content" { return "gemini_part" }
    if key == "functionCall" and context == "gemini_part" { return "gemini_call" }
    if key == "records" { return "schema_record" }
    if key == "response" or key == "turn" or key == "outputs" { return "wrapper" }
    return ""
}

fn provider_index(obj: str, key: str, fallback: i64) -> Result<i64, str> {
    let raw = json_get_raw(obj, key).unwrap_or("")
    if raw == "" { return Ok(fallback) }
    let index = raw.parse_i64().unwrap_or(-1)
    if index < 0 { return Err(f"provider: invalid {key}") }
    return Ok(index)
}

fn effective_tool_call_id(obj: str, index: i64) -> str {
    let call_id = json_get_str(obj, "call_id").unwrap_or("")
    if call_id != "" { return call_id }
    let id = json_get_str(obj, "id").unwrap_or("")
    return if id != "" { id } else { f"call_{index}" }
}

priv fn register_tool_identities(mut seen: Map<str, i64>, index: i64, identities: [str]) -> Result<void, str> {
    for id in identities {
        if id == "" { continue }
        if seen.get(id).unwrap_or(index) != index {
            return Err("provider: duplicate tool call identity")
        }
        seen.set(id, index)
    }
    return Ok()
}

fn tool_arguments_are_object(args: str) -> bool {
    return args.trim().starts_with("{") and json_valid(args.trim())
}

fn check_tool_call_ids(calls: [ToolCall]) -> Result<void, str> {
    let mut seen: Map<str, i64> = {}
    for call in calls {
        if call.name.trim() == "" { return Err("provider: incomplete tool call") }
        if not tool_arguments_are_object(call.input_json) { return Err("provider: tool arguments must be a JSON object") }
    }
    for i in range(0, calls.len()) {
        register_tool_identities(mut seen, i, [calls[i].id])?
    }
    return Ok()
}

fn validate_tool_records(records: [str], anthropic: bool) -> Result<void, str> {
    for record in records {
        if anthropic and json_get_str(record, "type").unwrap_or("") != "tool_use" { continue }
        let id = json_get_str(record, "id").unwrap_or("")
        let call_id = json_get_str(record, "call_id").unwrap_or("")
        if id != "" and call_id != "" and id != call_id { return Err("provider: conflicting tool call identities") }
        let function = if anthropic { record } else { json_get_raw(record, "function").unwrap_or("{}") }
        if json_get_str(function, "name").unwrap_or("").trim() == "" {
            return Err("provider: incomplete tool call")
        }
    }
    let mut seen: Map<str, i64> = {}
    let mut index = 0
    for record in records {
        if anthropic and json_get_str(record, "type").unwrap_or("") != "tool_use" { continue }
        register_tool_identities(mut seen, index, [effective_tool_call_id(record, index), json_get_str(record, "id").unwrap_or(""), json_get_str(record, "call_id").unwrap_or("")])?
        index += 1
    }
    return Ok()
}

priv fn native_finish_reason(choice: str) -> Result<str, str> {
    let raw = json_get_raw(choice, "native_finish_reason").unwrap_or("null")
    if raw == "null" { return Ok("") }
    let reason = json_parse_str(raw)?.trim().to_lower()
    if ["stop", "end_turn", "stop_sequence", "tool_calls", "tool_use", "function_call"].contains(reason) {
        return Ok(reason)
    }
    if reason == "length" or reason == "max_tokens" or reason == "max_output_tokens" {
        let fr = json_get_str(choice, "finish_reason").unwrap_or("").trim().to_lower()
        if fr == "" or fr == "length" or fr == "max_tokens" {
            return Ok(reason)
        }
    }
    return Err(f"provider: invalid native_finish_reason: {reason}")
}

fn validate_chat_choices(choices: [str], streaming: bool) -> Result<void, str> {
    for choice in choices {
        if not choice.starts_with("{") { return Err("provider: invalid chat choice") }
        let _ = provider_index(choice, "index", 0)?
        let reason = provider_stop_reason(choice, "finish_reason", "", false)?
        if choices.len() > 1 and provider_failure_event(reason) { return Err("provider: incomplete chat choice") }
        let _ = native_finish_reason(choice)?
        for key in ["message", "delta"] {
            let mut indices: Map<i64, bool> = {}
            let msg = json_get_raw(choice, key).unwrap_or("{}")
            let calls = json_get_raw(msg, "tool_calls").unwrap_or("null")
            if calls != "null" {
                let records = json_array_items(calls)?
                for call in records {
                    if not call.starts_with("{") { return Err("provider: invalid chat tool call") }
                    let index = provider_index(call, "index", 0)?
                    if streaming and key == "delta" {
                        if indices.get(index).unwrap_or(false) { return Err("sse_duplicate_tool_call_index") }
                        indices.set(index, true)
                    }
                }
                if not streaming or key == "message" { validate_tool_records(records, false)? }
            }
        }
    }
    return Ok()
}

fn provider_stop_reason(obj: str, key: str, fallback: str, anthropic: bool) -> Result<str, str> {
    let raw = json_get_raw(obj, key).unwrap_or("null")
    if raw == "null" { return Ok(fallback) }
    let reason = json_parse_str(raw)?
    let common = reason == "" or reason == "end_turn" or reason == "tool_use" or reason == "length" or reason == "max_tokens"
    let allowed = if anthropic { reason == "stop_sequence" or reason == "pause_turn" } else { reason == "stop" or reason == "tool_calls" or reason == "function_call" }
    if not common and not allowed { return Err(f"provider: invalid {key}: {reason}") }
    return Ok(reason)
}

priv fn provider_has_refusal(token: str) -> bool {
    if token == "null" { return false }
    if token.starts_with("{") { return token.byte_at(envelope_json_ws(token, 1)) != 125 }
    if token.starts_with("[") { return token.byte_at(envelope_json_ws(token, 1)) != 93 }
    return json_parse_str(token).unwrap_or("refusal") != ""
}

fn validate_provider_markers(obj: str, key: str, token: str, context: str, native_stop: bool) -> Result<void, str> {
    if key == "incomplete_details" and token != "null" {
        return Err("provider: incomplete_details indicates non-completion")
    }
    if key == "refusal" and provider_has_refusal(token) {
        return Err("provider: refusal in json envelope")
    }
    if key == "error" and token != "null" {
        return Err("provider: json envelope contains an error")
    }
    if (key == "is_error" and token == "true") or ((key == "ok" or key == "success") and token == "false") {
        return Err("provider: json envelope contains a failure flag")
    }
    if key == "finish_reason" or key == "stop_reason" {
        let reason = provider_stop_reason(obj, key, "", key == "stop_reason")?
        if not native_stop and provider_failure_event(reason) {
            return Err(f"provider: incomplete json envelope {key}")
        }
    }
    if key == "native_finish_reason" { let _ = native_finish_reason(obj)? }
    return validate_gemini_marker(obj, key, token, context, native_stop)
}

fn envelope_json_ws(body: str, start: i64) -> i64 {
    let mut pos = start
    while pos < body.len() {
        let b = body.byte_at(pos)
        if b != 32 and b != 9 and b != 10 and b != 13 { break }
        pos += 1
    }
    return pos
}

fn envelope_json_scalar_end(body: str, start: i64) -> i64 {
    let mut pos = start
    if body.byte_at(pos) == 34 {
        pos += 1
        while pos < body.len() {
            let b = body.byte_at(pos)
            pos += 1
            if b == 34 { break }
            if b == 92 { pos += 1 }
        }
    } else {
        while pos < body.len() {
            let b = body.byte_at(pos)
            if b == 44 or b == 93 or b == 125 or b == 32 or b == 9 or b == 10 or b == 13 { break }
            pos += 1
        }
    }
    return pos
}

fn envelope_json_end(body: str, start: i64) -> i64 {
    if body.byte_at(start) != 123 and body.byte_at(start) != 91 {
        return envelope_json_scalar_end(body, start)
    }
    let mut nesting = 1
    let mut pos = start + 1
    while nesting > 0 and pos < body.len() {
        let b = body.byte_at(pos)
        if b == 34 {
            pos = envelope_json_scalar_end(body, pos)
        } else {
            if b == 123 or b == 91 { nesting += 1 }
            if b == 125 or b == 93 { nesting -= 1 }
            pos += 1
        }
    }
    return pos
}

priv fn provider_json_values_equal(left: str, right: str, depth: i64) -> bool {
    let a = left.trim()
    let b = right.trim()
    if a == b { return true }
    if depth >= 32 or a.byte_at(0) != b.byte_at(0) { return false }
    if a.starts_with("{") {
        if not json_valid(b) { return false }
        let mut seen: Map<str, bool> = {}
        let mut pos = envelope_json_ws(a, 1)
        while a.byte_at(pos) != 125 {
            let key_end = envelope_json_scalar_end(a, pos)
            let key = json_parse_str(a[pos..key_end]).unwrap_or("")
            if seen.get(key).unwrap_or(false) { return false }
            seen.set(key, true)
            pos = envelope_json_ws(a, envelope_json_ws(a, key_end) + 1)
            let end = envelope_json_end(a, pos)
            let other = json_get_raw(b, key).unwrap_or("")
            if not provider_json_values_equal(a[pos..end], other, depth + 1) { return false }
            pos = envelope_json_ws(a, end)
            if a.byte_at(pos) == 44 { pos = envelope_json_ws(a, pos + 1) }
        }
        pos = envelope_json_ws(b, 1)
        let mut count = 0
        while b.byte_at(pos) != 125 {
            let key_end = envelope_json_scalar_end(b, pos)
            pos = envelope_json_ws(b, envelope_json_ws(b, key_end) + 1)
            pos = envelope_json_ws(b, envelope_json_end(b, pos))
            if b.byte_at(pos) == 44 { pos = envelope_json_ws(b, pos + 1) }
            count += 1
        }
        return count == seen.len()
    }
    if a.starts_with("[") {
        let aa = json_array_items(a).unwrap_or([])
        let bb = match json_array_items(b) { Ok(items) => items, Err(_) => return false }
        if aa.len() != bb.len() { return false }
        for i in range(0, aa.len()) {
            if not provider_json_values_equal(aa[i], bb[i], depth + 1) { return false }
        }
        return true
    }
    return a.starts_with("\"") and json_parse_str(a).unwrap_or("") == json_parse_str(b).unwrap_or(b)
}

priv fn validate_provider_value(body: str, start: i64, depth: i64, protocol: str, streaming: bool, context: str, event_kind: str) -> Result<i64, str> {
    let first = body.byte_at(start)
    if first != 123 and first != 91 { return Ok(envelope_json_scalar_end(body, start)) }
    if depth >= 16 { return Err("provider: json envelope exceeds nesting limit") }
    let close = if first == 123 { 125 } else { 93 }
    let mut pos = envelope_json_ws(body, start + 1)
    let mut seen: [str] = []
    let obj = if first == 123 { body[start..envelope_json_end(body, start)] } else { "" }
    let kind = if event_kind == "" { json_get_str(obj, "type").unwrap_or("") } else { event_kind }
    while body.byte_at(pos) != close {
        let mut key = ""
        if first == 123 {
            let key_end = envelope_json_scalar_end(body, pos)
            key = json_parse_str(body[pos..key_end])?
            if seen.contains(key) { return Err("provider: duplicate json envelope field") }
            seen.push(key)
            pos = envelope_json_ws(body, envelope_json_ws(body, key_end) + 1)
        }
        let tools = key == "tools" and body.byte_at(pos) == 91 and (depth == 0 or context == "schema_record" or context == "wrapper" or context == "responses_item")
        let next_context = if protocol == "openai_chat" and depth == 0 and key == "choices" and body.byte_at(pos) == 91 {
            "chat_root_choices"
        } else if first == 91 and context == "chat_root_choices" and body.byte_at(pos) == 123 {
            "chat_root_choice"
        } else if tools {
            "tools_array"
        } else if first == 91 and context == "tools_array" {
            if body.byte_at(pos) == 123 { "tool_definition" } else { "" }
        } else {
            provider_child_context(context, key, kind)
        }
        let tool_data = ["arguments", "input", "partial_json", "args"].contains(key) and provider_tool_data(obj, key, context, streaming)?
        let opaque = (provider_schema_field(context, key) and body.byte_at(pos) == 123) or tool_data
        let end = if opaque { envelope_json_end(body, pos) } else { validate_provider_value(body, pos, depth + 1, protocol, streaming, next_context, "")? }
        let token = body[pos..end]
        let chat_stop = key == "finish_reason" and context == "chat_root_choice" and depth == 2
        let anthropic_stop = protocol == "anthropic_messages" and key == "stop_reason" and (depth == 0 or (streaming and depth == 1 and context == "anthropic_message_delta"))
        validate_provider_markers(obj, key, token, context, chat_stop or anthropic_stop)?
        if key == "choices" { validate_chat_choices(json_array_items(token)?, streaming)? }
        if key == "type" {
            let kind = json_parse_str(token).unwrap_or("").trim().to_lower()
            if provider_failure_event(kind) or (not streaming and provider_progress_event(kind)) {
                return Err("provider: json envelope contains an error or non-completion type")
            }
        }
        if key == "status" {
            let _ = validate_provider_status(token, streaming)?
        }
        pos = envelope_json_ws(body, end)
        if body.byte_at(pos) == 44 { pos = envelope_json_ws(body, pos + 1) }
    }
    return Ok(pos + 1)
}

fn validate_provider_envelope(body: str, protocol: str) -> Result<void, str> {
    return validate_provider_event_envelope(body, protocol, false, "")
}

priv fn validate_provider_event_envelope(body: str, protocol: str, streaming: bool, event_kind: str) -> Result<void, str> {
    let trimmed = body.trim()
    if not trimmed.starts_with("{") or not json_valid(trimmed) {
        return Err(if streaming { "sse_malformed_json" } else { "provider: invalid json envelope" })
    }
    let _ = validate_provider_value(trimmed, 0, 0, protocol, streaming, "", event_kind)?
    return Ok()
}
priv fn chat_stream_call_new() -> ChatStreamCall {
    return ChatStreamCall(id: "", call_id: "", name: "", argument_kind: "", argument_parts: [])
}

priv fn chat_stream_field(previous: str, next: str) -> Result<str, str> {
    if next == "" { return Ok(previous) }
    if previous != "" and previous != next { return Err("sse_conflicting_tool_call_field") }
    return Ok(next)
}

priv fn feed_chat_stream_call(mut acc: OpenAiStreamAcc, record: str) -> Result<bool, str> {
    let index = provider_index(record, "index", 0)?
    if acc.calls.get(index).is_none() { acc.call_indices.push(index) }
    let mut call = acc.calls.get(index).unwrap_or(chat_stream_call_new())
    let id = json_get_str(record, "id").unwrap_or("")
    let call_id = json_get_str(record, "call_id").unwrap_or("")
    let function = json_get_raw(record, "function").unwrap_or("{}")
    let name = json_get_str(function, "name").unwrap_or("")
    call.id = chat_stream_field(call.id, id)?
    call.call_id = chat_stream_field(call.call_id, call_id)?
    if call.id != "" and call.call_id != "" and call.id != call.call_id {
        return Err("sse_conflicting_tool_call_field")
    }
    call.name = chat_stream_field(call.name, name)?
    let raw = json_get_raw(function, "arguments").unwrap_or("null")
    let mut argument = ""
    if raw != "null" {
        let kind = if raw.starts_with("{") { "object" } else { "string" }
        argument = if kind == "object" { raw } else { json_parse_str(raw)? }
        if call.argument_kind != "" and call.argument_kind != kind {
            return Err("sse_conflicting_tool_argument_representation")
        }
        call.argument_kind = kind
        let mut parts = call.argument_parts
        if kind == "object" and parts.len() > 0 {
            if not provider_json_values_equal(parts[0], argument, 0) { return Err("sse_conflicting_tool_arguments") }
        } else if argument != "" {
            parts.push(argument)
            call.argument_parts = parts
        }
    }
    acc.calls.set(index, call)
    return Ok(id != "" or call_id != "" or name != "" or argument != "")
}

priv fn reconcile_chat_message(acc: OpenAiStreamAcc, message: str) -> Result<bool, str> {
    if message == "null" { return Ok(false) }
    if not message.starts_with("{") { return Err("sse_invalid_chat_message") }
    let raw_calls = json_get_raw(message, "tool_calls").unwrap_or("")
    let raw_text = json_get_raw(message, "content").unwrap_or("")
    let text = if ["", "null", "[]"].contains(raw_text) { "" } else { json_parse_str(raw_text)? }
    let records: [str] = if raw_calls == "" or raw_calls == "null" { [] } else { json_array_items(raw_calls)? }
    if text != str_join(acc.text_parts, "") or records.len() != acc.call_indices.len() {
        return Err("sse_conflicting_chat_message")
    }
    let mut indices = acc.call_indices
    indices.sort()
    for i in range(0, records.len()) {
        let record = records[i]
        let index = indices[i]
        let call = acc.calls.get(index).unwrap_or(chat_stream_call_new())
        let id = if call.call_id != "" { call.call_id } else { call.id }
        let fn_obj = json_get_raw(record, "function")?
        let raw_args = json_get_raw(fn_obj, "arguments")?
        let args = if raw_args.starts_with("\"") { json_parse_str(raw_args)? } else { raw_args }
        let delta_args = str_join(call.argument_parts, "")
        let msg_id = json_get_str(record, "call_id").unwrap_or(json_get_str(record, "id").unwrap_or(""))
        if id == "" or msg_id != id or provider_index(record, "index", index)? != index or call.name != json_get_str(fn_obj, "name")? or not tool_arguments_are_object(args) or not tool_arguments_are_object(delta_args) or not provider_json_values_equal(delta_args, args, 0) {
            return Err("sse_conflicting_chat_message_tool_call")
        }
    }
    return Ok(true)
}

fn openai_stream_acc_feed(mut acc: OpenAiStreamAcc, data_json: str) -> Result<bool, str> {
    return openai_stream_acc_feed_event(mut acc, "", data_json)
}

fn openai_stream_acc_feed_event(mut acc: OpenAiStreamAcc, event_name: str, data_json: str) -> Result<bool, str> {
    if provider_failure_event(event_name) { return Err("sse_provider_error") }
    let trimmed = data_json.trim()
    if trimmed == "" { return Ok(false) }
    if acc.saw_done {
        return Err(if trimmed == "[DONE]" { "sse_duplicate_done" } else { "sse_activity_after_completion" })
    }
    if trimmed == "[DONE]" {
        acc.saw_done = true
        return Ok(false)
    }
    validate_provider_event_envelope(trimmed, "openai_chat", true, "")?
    match json_get_str(trimmed, "provider") {
        Ok(p) {
            if p != "" {
                acc.provider_name = p
            }
        }
        Err(_) {}
    }
    match json_get_raw(trimmed, "usage") {
        Ok(u) {
            if u != "null" and u != "" {
                match json_get_i64(u, "prompt_tokens") {
                    Ok(v) { acc.input_tokens = v }
                    Err(_) {}
                }
                match json_get_i64(u, "completion_tokens") {
                    Ok(v) { acc.output_tokens = v }
                    Err(_) {}
                }
                match json_get_raw(u, "prompt_tokens_details") {
                    Ok(d) {
                        if d != "null" and d != "" {
                            match json_get_i64(d, "cached_tokens") {
                                Ok(v) { acc.cache_read_tokens = v }
                                Err(_) {}
                            }
                        }
                    }
                    Err(_) {}
                }
                let rc_micro = parse_reported_cost_micro_usd(u)
                if rc_micro >= 0 {
                    acc.reported_cost_micro_usd = rc_micro
                }
            }
        }
        Err(_) {}
    }
    let mut got_token = false
    match json_get_raw(trimmed, "choices") {
        Ok(choices_raw) {
            match json_array_items(choices_raw) {
                Ok(choices) {
                    validate_chat_choices(choices, true)?
                    if choices.len() > 1 { return Err("sse_multiple_chat_choices") }
                    if choices.len() > 0 {
                        let c0 = choices[0]
                        let index = provider_index(c0, "index", 0)?
                        if acc.choice_index >= 0 and acc.choice_index != index { return Err("sse_conflicting_choice_index") }
                        acc.choice_index = index
                        let fr = provider_stop_reason(c0, "finish_reason", "", false)?
                        let native = native_finish_reason(c0)?
                        if native != "" {
                            if acc.native_reason != "" and acc.native_reason != native { return Err("sse_conflicting_native_finish_reason") }
                            acc.native_reason = native
                        }
                        if acc.saw_finish_reason and fr != "" and fr != acc.stop_reason { return Err("sse_conflicting_finish_reason") }
                        let delta = json_get_raw(c0, "delta").unwrap_or("{}")
                        let raw_calls = json_get_raw(delta, "tool_calls").unwrap_or("null")
                        let raw_text = json_get_raw(delta, "content").unwrap_or("null")
                        let delta_text = if raw_text == "null" or raw_text == "[]" { "" } else { json_parse_str(raw_text)? }
                        if (acc.saw_finish_reason or acc.saw_message_snapshot) and (delta_text != "" or (raw_calls != "null" and json_array_items(raw_calls)?.len() > 0)) {
                            return Err("sse_activity_after_chat_completion")
                        }
                        if fr != "" {
                            acc.stop_reason = fr
                            acc.saw_finish_reason = true
                        }
                        match json_get_raw(c0, "delta") {
                            Ok(delta) {
                                let mut r_chars: i64 = 0
                                match json_get_str(delta, "reasoning") {
                                    Ok(rtxt) {
                                        if rtxt != "" {
                                            r_chars = rtxt.len()
                                            got_token = true
                                        }
                                    }
                                    Err(_) {}
                                }
                                if r_chars == 0 {
                                    match json_get_str(delta, "reasoning_content") {
                                        Ok(rtxt) {
                                            if rtxt != "" {
                                                r_chars = rtxt.len()
                                                got_token = true
                                            }
                                        }
                                        Err(_) {}
                                    }
                                }
                                if r_chars == 0 {
                                    match json_get_raw(delta, "reasoning_details") {
                                        Ok(rd_raw) {
                                            match json_array_items(rd_raw) {
                                                Ok(rds) {
                                                    for rd in rds {
                                                        match json_get_str(rd, "text") {
                                                            Ok(rtxt) {
                                                                if rtxt != "" {
                                                                    r_chars = r_chars + rtxt.len()
                                                                    got_token = true
                                                                }
                                                            }
                                                            Err(_) {}
                                                        }
                                                    }
                                                }
                                                Err(_) {}
                                            }
                                        }
                                        Err(_) {}
                                    }
                                }
                                if r_chars > 0 {
                                    acc.reasoning_chunks = acc.reasoning_chunks + 1
                                    acc.reasoning_chars = acc.reasoning_chars + r_chars
                                }
                                if delta_text != "" {
                                    acc.text_parts.push(delta_text)
                                    got_token = true
                                }
                                if raw_calls != "null" {
                                    for tc in json_array_items(raw_calls)? {
                                        if feed_chat_stream_call(mut acc, tc)? { got_token = true }
                                    }
                                }
                            }
                            Err(_) {}
                        }
                        let message = json_get_raw(c0, "message").unwrap_or("null")
                        if reconcile_chat_message(acc, message)? { acc.saw_message_snapshot = true }
                    }
                }
                Err(_) {}
            }
        }
        Err(_) {}
    }
    return Ok(got_token)
}

priv fn build_openai_assistant_raw(assistant_text: str, calls: [ToolCall]) -> str {
    let sb = StrBuf.new(512)
    sb.push("{\"role\":\"assistant\",\"content\":")
    sb.push(json_escape(assistant_text))
    if calls.len() > 0 {
        sb.push(",\"tool_calls\":[")
        let mut i: i64 = 0
        while i < calls.len() {
            if i > 0 {
                sb.push(",")
            }
            sb.push("{\"id\":")
            sb.push(json_escape(calls[i].id))
            sb.push(",\"type\":\"function\",\"function\":{\"name\":")
            sb.push(json_escape(calls[i].name))
            sb.push(",\"arguments\":")
            sb.push(json_escape(calls[i].input_json))
            sb.push("}}")
            i += 1
        }
        sb.push("]")
    }
    sb.push("}")
    return sb.to_str()
}

fn openai_stream_acc_finish(acc: OpenAiStreamAcc, ttft_ms: i64, decode_ms: i64, total_ms: i64) -> Result<ProviderResponse, str> {
    let mut indices = acc.call_indices
    indices.sort()
    for index in indices {
        if acc.calls.get(index).unwrap_or(chat_stream_call_new()).name.trim() == "" {
            return Err("sse_incomplete: unnamed chat tool call")
        }
    }
    let text = str_join(acc.text_parts, "")
    let mut calls: [ToolCall] = []
    let mut seen: Map<str, i64> = {}
    let mut truncated_tc = false
    let mut truncated_name = ""
    for index in indices {
        let call = acc.calls.get(index).unwrap_or(chat_stream_call_new())
        let id = if call.call_id != "" { call.call_id } else if call.id != "" { call.id } else { f"call_{index}" }
        register_tool_identities(mut seen, index, [id, call.id, call.call_id])?
        let args = str_join(call.argument_parts, "")
        if not args.trim().starts_with("{") {
            if acc.stop_reason == "length" or acc.stop_reason == "max_tokens" {
                truncated_tc = true
                truncated_name = call.name
                continue
            }
            return Err("provider: tool arguments must be a JSON object")
        }
        if not json_valid(args) {
            truncated_tc = true
            truncated_name = call.name
        }
        calls.push(ToolCall(id: id, name: call.name, input_json: args))
    }
    if not acc.saw_done and not acc.saw_finish_reason and not truncated_tc {
        return Err("sse_incomplete: stream ended without [DONE] or finish_reason")
    }
    let mut eff_stop = if acc.stop_reason == "max_tokens" { "length" } else { acc.stop_reason }
    let mut eff_text = text
    if truncated_tc {
        calls = []
        eff_stop = "length"
        if eff_text.trim() == "" {
            eff_text = f"(truncated tool_call arguments JSON for `{truncated_name}`)"
        }
    }
    if eff_stop == "" {
        if calls.len() > 0 {
            eff_stop = "tool_calls"
        } else if eff_text != "" {
            eff_stop = "stop"
        } else {
            return Err("sse_incomplete: empty stream without finish_reason")
        }
    }
    let safe_in = clamp(acc.input_tokens, 0, 100000000)
    let safe_out = clamp(acc.output_tokens, 0, 100000000)
    let safe_cr = clamp(acc.cache_read_tokens, 0, 100000000)
    let safe_dec = effective_decode_ms(safe_out, decode_ms, total_ms)
    let hit_pct = compute_openai_cache_hit_pct(safe_in, safe_cr)
    let tps = compute_decode_tps(safe_out, safe_dec)
    let raw_msg = build_openai_assistant_raw(eff_text, calls)
    return Ok(ProviderResponse(
        stop_reason: eff_stop,
        assistant_text: eff_text,
        tool_calls: calls,
        raw_content_json: raw_msg,
        continuation: [],
        usage: TokenUsage(
            input_tokens: safe_in,
            output_tokens: safe_out,
            cache_read_tokens: safe_cr,
            cache_write_tokens: 0
        ),
        http_status: 200,
        request_bytes: 0,
        start_ms: 0,
        end_ms: 0,
        ttft_ms: max(ttft_ms, 0),
        decode_ms: safe_dec,
        total_ms: max(total_ms, 1),
        decode_tps: tps,
        cache_hit_pct: hit_pct,
        provider_name: acc.provider_name,
        was_streamed: true,
        reasoning_chunks: acc.reasoning_chunks,
        reasoning_chars: acc.reasoning_chars,
        reported_cost_micro_usd: acc.reported_cost_micro_usd
    ))
}

fn anthropic_stream_acc_new() -> AnthropicStreamAcc {
    return AnthropicStreamAcc(
        block_types: [],
        block_closed: [],
        block_ids: [],
        block_names: [],
        block_inputs: [],
        block_signatures: [],
        block_raw: [],
        block_extras: [],
        chunk_blocks: [],
        chunk_texts: [],
        stop_reason: "",
        saw_message_stop: false,
        saw_stop_reason: false,
        input_tokens: 0,
        output_tokens: 0,
        cache_read_tokens: 0,
        cache_write_tokens: 0,
        reasoning_chunks: 0,
        reasoning_chars: 0
    )
}

fn anthropic_stream_acc_feed(mut acc: AnthropicStreamAcc, ev_name: str, data_json: str) -> Result<bool, str> {
    let event = ev_name.trim()
    if provider_failure_event(event) { return Err("sse_provider_error") }
    let trimmed = data_json.trim()
    if trimmed == "" and event != "message_stop" { return Ok(false) }
    if acc.saw_message_stop { return Err("sse_activity_after_completion") }
    let body = if trimmed == "" { "{}" } else { trimmed }
    let raw_kind = json_get_raw(body, "type").unwrap_or("\"\"")
    let data_kind = json_parse_str(raw_kind)?
    if event != "" and event != "message" and data_kind != "" and event != data_kind {
        return Err("sse_conflicting_anthropic_event_type")
    }
    let kind = if data_kind == "" { event } else { data_kind }
    validate_provider_event_envelope(body, "anthropic_messages", true, kind)?
    if acc.saw_stop_reason and (kind == "content_block_start" or kind == "content_block_delta" or kind == "message_start") {
        return Err("sse_activity_after_stop_reason")
    }
    let reason_obj = if kind == "message_start" { json_get_raw(body, "message").unwrap_or("{}") } else if kind == "message_delta" { json_get_raw(body, "delta").unwrap_or("{}") } else { "{}" }
    for obj in [body, reason_obj] {
        let reason = provider_stop_reason(obj, "stop_reason", "", true)?
        if reason != "" {
            if acc.saw_stop_reason and acc.stop_reason != reason { return Err("sse_conflicting_stop_reason") }
            acc.stop_reason = reason
            acc.saw_stop_reason = true
        }
    }
    if kind == "message_stop" {
        acc.saw_message_stop = true
        return Ok(false)
    }
    if kind == "message_start" {
        match json_get_raw(trimmed, "message") {
            Ok(msg) {
                match json_get_raw(msg, "usage") {
                    Ok(u) {
                        acc.input_tokens = match json_get_i64(u, "input_tokens") { Ok(v) => v, Err(_) => acc.input_tokens }
                        acc.cache_read_tokens = match json_get_i64(u, "cache_read_input_tokens") { Ok(v) => v, Err(_) => acc.cache_read_tokens }
                        acc.cache_write_tokens = match json_get_i64(u, "cache_creation_input_tokens") { Ok(v) => v, Err(_) => acc.cache_write_tokens }
                    }
                    Err(_) {}
                }
            }
            Err(_) {}
        }
        return Ok(false)
    }
    if kind == "content_block_start" {
        let idx = json_get_i64(trimmed, "index")?
        if idx < 0 { return Err("sse_invalid_content_block_index") }
        if idx < acc.block_types.len() and acc.block_types[idx] != "" {
            return Err("sse_duplicate_content_block_start")
        }
        while acc.block_types.len() <= idx {
            acc.block_types.push("")
            acc.block_closed.push(false)
            acc.block_ids.push("")
            acc.block_names.push("")
            acc.block_inputs.push("")
            acc.block_signatures.push("")
            acc.block_raw.push("")
            acc.block_extras.push("")
        }
        match json_get_raw(trimmed, "content_block") {
            Ok(cb) {
                let btype = json_get_str(cb, "type")?
                if btype != "text" and btype != "tool_use" and btype != "thinking" and btype != "redacted_thinking" {
                    return Err("sse_invalid_content_block_type")
                }
                acc.block_types[idx] = btype
                if btype == "tool_use" {
                    acc.block_raw[idx] = cb
                    acc.block_ids[idx] = effective_tool_call_id(cb, idx)
                    acc.block_names[idx] = match json_get_str(cb, "name") { Ok(s) => s, Err(_) => "" }
                    match json_get_raw(cb, "input") {
                        Ok(ini) {
                            let it = ini.trim()
                            if it != "null" {
                                if not it.starts_with("{") { return Err("sse_invalid_initial_tool_input") }
                                if it.byte_at(envelope_json_ws(it, 1)) != 125 { acc.block_inputs[idx] = it }
                            }
                        }
                        Err(_) {}
                    }
                    return Ok(true)
                }
                if btype == "text" {
                    let t = match json_get_str(cb, "text") { Ok(s) => s, Err(_) => "" }
                    if t != "" {
                        acc.chunk_blocks.push(idx)
                        acc.chunk_texts.push(t)
                        return Ok(true)
                    }
                }
                if btype == "thinking" or btype == "redacted_thinking" {
                    let sig = match json_get_str(cb, "signature") { Ok(s) => s, Err(_) => "" }
                    if sig != "" {
                        acc.block_signatures[idx] = sig
                    }
                    let raw_data = match json_get_str(cb, "data") { Ok(s) => s, Err(_) => "" }
                    if raw_data != "" {
                        acc.block_extras[idx] = raw_data
                    }
                    let t = match json_get_str(cb, "thinking") { Ok(s) => s, Err(_) => "" }
                    if t != "" {
                        acc.chunk_blocks.push(idx)
                        acc.chunk_texts.push(t)
                        acc.reasoning_chunks = acc.reasoning_chunks + 1
                        acc.reasoning_chars = acc.reasoning_chars + t.len()
                        return Ok(true)
                    }
                }
            }
            Err(e) => return Err(e)
        }
        return Ok(false)
    }
    if kind == "content_block_delta" or kind == "content_block_stop" {
        let idx = json_get_i64(trimmed, "index")?
        if idx < 0 or idx >= acc.block_types.len() or acc.block_types[idx] == "" or acc.block_closed[idx] {
            return Err("sse_inactive_content_block")
        }
        if kind == "content_block_stop" {
            acc.block_closed[idx] = true
            return Ok(false)
        }
        let btype = acc.block_types[idx]
        match json_get_raw(trimmed, "delta") {
            Ok(d) {
                let dtype = json_get_str(d, "type")?
                let compatible = (dtype == "text_delta" and btype == "text") or (dtype == "input_json_delta" and btype == "tool_use") or ((dtype == "thinking_delta" or dtype == "signature_delta") and btype == "thinking")
                if not compatible { return Err("sse_incompatible_content_block_delta") }
                if dtype == "text_delta" {
                    let t = match json_get_str(d, "text") { Ok(s) => s, Err(_) => "" }
                    if t != "" {
                        acc.chunk_blocks.push(idx)
                        acc.chunk_texts.push(t)
                        return Ok(true)
                    }
                } else if dtype == "input_json_delta" {
                    for record in [trimmed, d] {
                        for key in ["id", "call_id"] {
                            if json_get_raw(record, key).is_ok() and json_get_str(record, key)? != acc.block_ids[idx] {
                                return Err("sse_conflicting_tool_call_field")
                            }
                        }
                    }
                    let pj = json_get_str(d, "partial_json")?
                    acc.chunk_blocks.push(idx)
                    acc.chunk_texts.push(pj)
                    return Ok(pj != "")
                } else if dtype == "thinking_delta" {
                    let th = match json_get_str(d, "thinking") { Ok(s) => s, Err(_) => "" }
                    if th != "" {
                        acc.chunk_blocks.push(idx)
                        acc.chunk_texts.push(th)
                        acc.reasoning_chunks = acc.reasoning_chunks + 1
                        acc.reasoning_chars = acc.reasoning_chars + th.len()
                        return Ok(true)
                    }
                } else if dtype == "signature_delta" {
                    let sg = match json_get_str(d, "signature") { Ok(s) => s, Err(_) => "" }
                    if sg != "" {
                        acc.block_signatures[idx] = acc.block_signatures[idx] + sg
                        return Ok(true)
                    }
                }
            }
            Err(e) => return Err(e)
        }
        return Ok(false)
    }
    if kind == "message_delta" {
        match json_get_raw(trimmed, "usage") {
            Ok(u) {
                match json_get_i64(u, "output_tokens") {
                    Ok(v) { acc.output_tokens = v }
                    Err(_) {}
                }
            }
            Err(_) {}
        }
        return Ok(false)
    }
    return Ok(false)
}

fn anthropic_stream_acc_finish(acc: AnthropicStreamAcc, ttft_ms: i64, decode_ms: i64, total_ms: i64) -> Result<ProviderResponse, str> {
    if not acc.saw_message_stop and not acc.saw_stop_reason {
        return Err("sse_incomplete: anthropic stream ended without message_stop or stop_reason")
    }
    for i in range(0, acc.block_types.len()) {
        if acc.block_types[i] != "" and not acc.block_closed[i] { return Err("sse_incomplete: unclosed anthropic content block") }
    }
    validate_tool_records(acc.block_raw, true)?
    let nblocks = acc.block_types.len()
    let mut grouped: Map<i64, [str]> = {}
    let mut ci: i64 = 0
    while ci < acc.chunk_blocks.len() {
        let bidx = acc.chunk_blocks[ci]
        let mut cur = match grouped.get(bidx) {
            Some(v) => v
            None => []
        }
        cur.push(acc.chunk_texts[ci])
        grouped.set(bidx, cur)
        ci += 1
    }
    let mut assembled: [str] = []
    let mut bi: i64 = 0
    while bi < nblocks {
        let sb = StrBuf.new(64)
        match grouped.get(bi) {
            Some(parts) {
                for p in parts {
                    sb.push(p)
                }
            }
            None {}
        }
        assembled.push(sb.to_str())
        bi += 1
    }
    let text_buf = StrBuf.new(256)
    let raw_buf = StrBuf.new(512)
    raw_buf.push("[")
    let mut calls: [ToolCall] = []
    let mut thinking_blocks: [str] = []
    let mut emitted: i64 = 0
    let mut truncated_tc = false
    let mut truncated_name = ""
    let mut i: i64 = 0
    while i < nblocks {
        let bt = acc.block_types[i]
        if bt == "thinking" {
            let th_txt = assembled[i]
            let sig = acc.block_signatures[i]
            if th_txt != "" or sig != "" {
                let blk = f"{{\"type\":\"thinking\",\"thinking\":{json_escape(th_txt)},\"signature\":{json_escape(sig)}}}"
                thinking_blocks.push(blk)
                if emitted > 0 {
                    raw_buf.push(",")
                }
                raw_buf.push(blk)
                emitted += 1
            }
        } else if bt == "redacted_thinking" {
            let data = acc.block_extras[i]
            if data != "" {
                let blk = f"{{\"type\":\"redacted_thinking\",\"data\":{json_escape(data)}}}"
                thinking_blocks.push(blk)
                if emitted > 0 {
                    raw_buf.push(",")
                }
                raw_buf.push(blk)
                emitted += 1
            }
        } else if bt == "text" {
            let txt = assembled[i]
            if text_buf.len() > 0 {
                text_buf.push("\n")
            }
            text_buf.push(txt)
            if emitted > 0 {
                raw_buf.push(",")
            }
            raw_buf.push("{\"type\":\"text\",\"text\":")
            raw_buf.push(json_escape(txt))
            raw_buf.push("}")
            emitted += 1
        } else if bt == "tool_use" {
            let cid = acc.block_ids[i]
            let cname = acc.block_names[i]
            let initial = acc.block_inputs[i]
            if initial != "" and grouped.get(i).is_some() and not provider_json_values_equal(initial, assembled[i], 0) {
                return Err("sse_conflicting_initial_tool_input")
            }
            let raw_in = if grouped.get(i).is_some() { assembled[i] } else { json_get_raw(acc.block_raw[i], "input")? }
            if not raw_in.trim().starts_with("{") { return Err("provider: tool arguments must be a JSON object") }
            if not json_valid(raw_in) {
                truncated_tc = true
                truncated_name = cname
                break
            }
            calls.push(ToolCall(id: cid, name: cname, input_json: raw_in))
            if emitted > 0 {
                raw_buf.push(",")
            }
            raw_buf.push("{\"type\":\"tool_use\",\"id\":")
            raw_buf.push(json_escape(cid))
            raw_buf.push(",\"name\":")
            raw_buf.push(json_escape(cname))
            raw_buf.push(",\"input\":")
            raw_buf.push(raw_in)
            raw_buf.push("}")
            emitted += 1
        }
        i += 1
    }
    raw_buf.push("]")
    check_tool_call_ids(calls)?
    let mut eff_stop = if acc.stop_reason != "" { acc.stop_reason } else if calls.len() > 0 { "tool_use" } else { "end_turn" }
    if eff_stop == "max_tokens" {
        eff_stop = "length"
    }
    let mut eff_text = text_buf.to_str()
    let mut eff_raw = raw_buf.to_str()
    if truncated_tc {
        calls = []
        eff_stop = "length"
        if eff_text.trim() == "" {
            eff_text = f"(truncated tool_use input JSON for `{truncated_name}`)"
        }
        eff_raw = f"[{{\"type\":\"text\",\"text\":{json_escape(eff_text)}}}]"
    }
    let safe_in = clamp(acc.input_tokens, 0, 100000000)
    let safe_out = clamp(acc.output_tokens, 0, 100000000)
    let safe_cr = clamp(acc.cache_read_tokens, 0, 100000000)
    let safe_cw = clamp(acc.cache_write_tokens, 0, 100000000)
    let safe_dec = effective_decode_ms(safe_out, decode_ms, total_ms)
    let hit_pct = compute_anthropic_cache_hit_pct(safe_in, safe_cr, safe_cw)
    let tps = compute_decode_tps(safe_out, safe_dec)
    return Ok(ProviderResponse(
        stop_reason: eff_stop,
        assistant_text: eff_text,
        tool_calls: calls,
        raw_content_json: eff_raw,
        continuation: thinking_blocks,
        usage: TokenUsage(
            input_tokens: safe_in,
            output_tokens: safe_out,
            cache_read_tokens: safe_cr,
            cache_write_tokens: safe_cw
        ),
        http_status: 200,
        request_bytes: 0,
        start_ms: 0,
        end_ms: 0,
        ttft_ms: max(ttft_ms, 0),
        decode_ms: safe_dec,
        total_ms: max(total_ms, 1),
        decode_tps: tps,
        cache_hit_pct: hit_pct,
        provider_name: "Anthropic",
        was_streamed: true,
        reasoning_chunks: acc.reasoning_chunks,
        reasoning_chars: acc.reasoning_chars,
        reported_cost_micro_usd: -1
    ))
}

fn parse_anthropic_response(body: str) -> Result<ProviderResponse, str> {
    validate_provider_envelope(body, "anthropic_messages")?
    let stop_reason = provider_stop_reason(body, "stop_reason", "end_turn", true)?
    let raw_content = json_get_raw(body, "content")?
    let blocks = json_array_items(raw_content)?
    validate_tool_records(blocks, true)?

    let text_buf = StrBuf.new(256)
    let mut calls: [ToolCall] = []
    let mut history: [str] = []
    let mut thinking_blocks: [str] = []
    let mut reasoning_chars: i64 = 0
    let mut reasoning_chunks: i64 = 0
    for blk in blocks {
        let mut replay = blk
        let kind = match json_get_str(blk, "type") {
            Ok(k) => k
            Err(_) => ""
        }
        if kind == "text" {
            match json_get_str(blk, "text") {
                Ok(t) {
                    if text_buf.len() > 0 {
                        text_buf.push("\n")
                    }
                    text_buf.push(t)
                }
                Err(_) {}
            }
        } else if kind == "thinking" {
            let th = match json_get_str(blk, "thinking") { Ok(s) => s, Err(_) => "" }
            let sig = match json_get_str(blk, "signature") { Ok(s) => s, Err(_) => "" }
            if th != "" {
                reasoning_chars = reasoning_chars + th.len()
                reasoning_chunks = reasoning_chunks + 1
            }
            if th != "" or sig != "" {
                thinking_blocks.push(f"{{\"type\":\"thinking\",\"thinking\":{json_escape(th)},\"signature\":{json_escape(sig)}}}")
            }
        } else if kind == "redacted_thinking" {
            let data = match json_get_str(blk, "data") { Ok(s) => s, Err(_) => "" }
            if data != "" {
                thinking_blocks.push(f"{{\"type\":\"redacted_thinking\",\"data\":{json_escape(data)}}}")
            }
        } else if kind == "tool_use" {
            let id = effective_tool_call_id(blk, calls.len())
            let name = json_get_str(blk, "name")?
            let input_json = json_get_raw(blk, "input")?
            calls.push(ToolCall(id: id, name: name, input_json: input_json))
            if json_get_str(blk, "id").unwrap_or("") == "" {
                replay = f"{{\"type\":\"tool_use\",\"id\":{json_escape(id)},\"name\":{json_escape(name)},\"input\":{input_json}}}"
            }
        }
        history.push(replay)
    }
    check_tool_call_ids(calls)?
    let eff_stop = if stop_reason == "max_tokens" { "length" } else { stop_reason }

    let mut inp: i64 = 0
    let mut outp: i64 = 0
    let mut cr: i64 = 0
    let mut cw: i64 = 0
    match json_get_raw(body, "usage") {
        Ok(u) {
            inp = match json_get_i64(u, "input_tokens") { Ok(v) => v, Err(_) => 0 }
            outp = match json_get_i64(u, "output_tokens") { Ok(v) => v, Err(_) => 0 }
            cr = match json_get_i64(u, "cache_read_input_tokens") { Ok(v) => v, Err(_) => 0 }
            cw = match json_get_i64(u, "cache_creation_input_tokens") { Ok(v) => v, Err(_) => 0 }
        }
        Err(_) {}
    }

    let safe_in = clamp(inp, 0, 100000000)
    let safe_out = clamp(outp, 0, 100000000)
    let safe_cr = clamp(cr, 0, 100000000)
    let safe_cw = clamp(cw, 0, 100000000)
    let hit_pct = compute_anthropic_cache_hit_pct(safe_in, safe_cr, safe_cw)

    return Ok(ProviderResponse(
        stop_reason: eff_stop,
        assistant_text: text_buf.to_str(),
        tool_calls: calls,
        raw_content_json: "[" + str_join(history, ",") + "]",
        continuation: thinking_blocks,
        usage: TokenUsage(
            input_tokens: safe_in,
            output_tokens: safe_out,
            cache_read_tokens: safe_cr,
            cache_write_tokens: safe_cw
        ),
        http_status: 200,
        request_bytes: 0,
        start_ms: 0,
        end_ms: 0,
        ttft_ms: 0,
        decode_ms: 1,
        total_ms: 1,
        decode_tps: 0,
        cache_hit_pct: hit_pct,
        provider_name: "Anthropic",
        was_streamed: false,
        reasoning_chunks: reasoning_chunks,
        reasoning_chars: reasoning_chars,
        reported_cost_micro_usd: -1
    ))
}

fn parse_openai_response(body: str) -> Result<ProviderResponse, str> {
    validate_provider_envelope(body, "openai_chat")?
    let prov = match json_get_str(body, "provider") {
        Ok(p) => p
        Err(_) => ""
    }
    let choices_raw = json_get_raw(body, "choices")?
    let choices = json_array_items(choices_raw)?
    if choices.len() == 0 {
        return Err("provider: empty choices")
    }
    validate_chat_choices(choices, false)?
    let choice0 = choices[0]
    let stop_reason = provider_stop_reason(choice0, "finish_reason", "stop", false)?
    let msg = json_get_raw(choice0, "message")?
    let assistant_text = match json_get_str(msg, "content") {
        Ok(s) => s
        Err(_) => ""
    }
    let mut calls: [ToolCall] = []
    let mut truncated_tc = false
    match json_get_raw(msg, "tool_calls") {
        Ok(tcs_raw) {
            match json_array_items(tcs_raw) {
                Ok(tcs) {
                    for tc in tcs {
                        let id = effective_tool_call_id(tc, calls.len())
                        let fn_obj = json_get_raw(tc, "function")?
                        let name = json_get_str(fn_obj, "name")?
                        let raw = json_get_raw(fn_obj, "arguments")?
                        let args_str = if raw.starts_with("\"") { json_parse_str(raw)? } else { raw }
                        if not args_str.trim().starts_with("{") { return Err("provider: tool arguments must be a JSON object") }
                        if not json_valid(args_str) {
                            truncated_tc = true
                            break
                        }
                        calls.push(ToolCall(id: id, name: name, input_json: args_str))
                    }
                }
                Err(_) {}
            }
        }
        Err(_) {}
    }
    check_tool_call_ids(calls)?
    let mut eff_stop = if stop_reason == "max_tokens" { "length" } else { stop_reason }
    if truncated_tc {
        calls = []
        eff_stop = "length"
    }

    let mut inp: i64 = 0
    let mut outp: i64 = 0
    let mut cr: i64 = 0
    let mut reported_cost: i64 = -1
    match json_get_raw(body, "usage") {
        Ok(u) {
            inp = match json_get_i64(u, "prompt_tokens") { Ok(v) => v, Err(_) => 0 }
            outp = match json_get_i64(u, "completion_tokens") { Ok(v) => v, Err(_) => 0 }
            reported_cost = parse_reported_cost_micro_usd(u)
            match json_get_raw(u, "prompt_tokens_details") {
                Ok(d) {
                    cr = match json_get_i64(d, "cached_tokens") { Ok(v) => v, Err(_) => 0 }
                }
                Err(_) {}
            }
        }
        Err(_) {}
    }

    let safe_in = clamp(inp, 0, 100000000)
    let safe_out = clamp(outp, 0, 100000000)
    let safe_cr = clamp(cr, 0, 100000000)
    let hit_pct = compute_openai_cache_hit_pct(safe_in, safe_cr)

    return Ok(ProviderResponse(
        stop_reason: eff_stop,
        assistant_text: assistant_text,
        tool_calls: calls,
        raw_content_json: build_openai_assistant_raw(assistant_text, calls),
        continuation: [],
        usage: TokenUsage(
            input_tokens: safe_in,
            output_tokens: safe_out,
            cache_read_tokens: safe_cr,
            cache_write_tokens: 0
        ),
        http_status: 200,
        request_bytes: 0,
        start_ms: 0,
        end_ms: 0,
        ttft_ms: 0,
        decode_ms: 1,
        total_ms: 1,
        decode_tps: 0,
        cache_hit_pct: hit_pct,
        provider_name: prov,
        was_streamed: false,
        reasoning_chunks: 0,
        reasoning_chars: 0,
        reported_cost_micro_usd: reported_cost
    ))
}

priv fn is_responses_endpoint(api_url: str) -> bool {
    return api_url.contains("/responses")
}

fn is_openai_endpoint(api_url: str) -> bool {
    return api_url.contains("/chat/completions") or legacy_adapter_protocol(api_url) != ""
}

priv fn legacy_adapter_protocol(api_url: str) -> str {
    if normalize_protocol("", api_url) == "gemini" { return "gemini" }
    if is_responses_endpoint(api_url) { return "openai_responses" }
    return ""
}

priv fn call_legacy_adapter(protocol: str, api_url: str, api_key: str, model: str, messages: [str], system_prompt: str, max_tokens: i64, timeout_ms: i64, with_tools: bool) -> Result<ProviderResponse, ProviderError> needs { net, clock } {
    let t0 = now_ms()
    let timeout = if timeout_ms > 0 { timeout_ms } else { 180000 }
    let (turn, request_bytes) = call_adapter_from_legacy(protocol, api_url, api_key, model, messages, system_prompt, max_tokens, timeout, with_tools, t0)?
    let end = now_ms()
    let raw = build_openai_assistant_raw(turn.assistant_text, turn.tool_calls)
    let mut continuation_json: [str] = []
    for entry in turn.continuation {
        continuation_json.push(if protocol == "gemini" { json_escape(entry) } else { entry })
    }
    let history = if continuation_json.len() == 0 { raw } else { raw[0..raw.len() - 1] + ",\"continuation\":[" + str_join(continuation_json, ",") + "]}" }
    return Ok(ProviderResponse(
        stop_reason: turn.stop_reason,
        assistant_text: turn.assistant_text,
        tool_calls: turn.tool_calls,
        raw_content_json: history,
        continuation: turn.continuation,
        usage: turn.usage,
        http_status: turn.http_status,
        request_bytes: request_bytes,
        start_ms: t0,
        end_ms: end,
        ttft_ms: turn.ttft_ms,
        decode_ms: adapter_decode_ms(turn),
        total_ms: turn.total_ms,
        decode_tps: turn.decode_tps,
        cache_hit_pct: turn.cache_hit_pct,
        provider_name: turn.provider_name,
        was_streamed: turn.was_streamed,
        reasoning_chunks: 0,
        reasoning_chars: 0,
        reported_cost_micro_usd: turn.reported_cost_micro_usd
    ))
}

priv fn read_stream_all_text_deadline(stream: http.StreamResponse, deadline_ms: i64) -> Result<str, str> needs { net, clock } {
    let mut buf: [u8] = []
    while true {
        let rem = deadline_ms - now_ms()
        if rem <= 0 {
            return Err("request_deadline_exceeded")
        }
        let chunk = stream.read_chunk(8192, rem)?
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

priv fn execute_provider_http(
    api_url: str,
    api_key: str,
    payload: str,
    use_openai: bool,
    timeout_ms: i64
) -> Result<ProviderResponse, ProviderError> needs { net, clock } {
    let eff_timeout = if timeout_ms <= 0 { 60000 } else { timeout_ms }
    let req_bytes = payload.len()

    let headers: Map<str, str> = {}
    headers.set("content-type", "application/json")
    headers.set("accept", "text/event-stream, application/json")
    if use_openai {
        if api_key != "" {
            headers.set("authorization", f"Bearer {api_key}")
        }
    } else {
        if api_key != "" {
            headers.set("x-api-key", api_key)
        }
        headers.set("anthropic-version", "2023-06-01")
        headers.set("anthropic-beta", "prompt-caching-2024-07-31")
    }

    let t0 = now_ms()
    let deadline_ms = t0 + eff_timeout
    let mut stream = match http.open_stream("POST", api_url, headers, payload, eff_timeout) {
        Ok(s) => s
        Err(e) => return Err(ProviderError(
            kind: "ambiguous_transport",
            http_status: 0,
            retry_after_ms: 0,
            confirmed_pre_gen: false,
            request_bytes: req_bytes,
            start_ms: t0,
            end_ms: now_ms(),
            provider_name: "",
            message: f"transport_open_error: {e}"
        ))
    }
    defer stream.close()

    if stream.status < 200 or stream.status >= 300 {
        let ra_hdr = stream.header("retry-after")
        let err_deadline = min(deadline_ms, now_ms() + 5000)
        let err_body = match read_stream_all_text_deadline(stream, err_deadline) {
            Ok(s) => s
            Err(_) => ""
        }
        return Err(classify_http_error(stream.status, ra_hdr, err_body, req_bytes, t0, now_ms()))
    }

    let ctype = stream.header("content-type").to_lower()
    if ctype.contains("text/event-stream") {
        let mut first_token_ms: i64 = -1
        if use_openai {
            let mut acc = openai_stream_acc_new()
            while true {
                let rem = deadline_ms - now_ms()
                if rem <= 0 {
                    return Err(ProviderError(
                        kind: "ambiguous_transport",
                        http_status: stream.status,
                        retry_after_ms: 0,
                        confirmed_pre_gen: false,
                        request_bytes: req_bytes,
                        start_ms: t0,
                        end_ms: now_ms(),
                        provider_name: acc.provider_name,
                        message: "request_deadline_exceeded"
                    ))
                }
                let maybe_ev = match stream.next_sse(rem) {
                    Ok(ev) => ev
                    Err(e) => return Err(ProviderError(
                        kind: "ambiguous_transport",
                        http_status: stream.status,
                        retry_after_ms: 0,
                        confirmed_pre_gen: false,
                        request_bytes: req_bytes,
                        start_ms: t0,
                        end_ms: now_ms(),
                        provider_name: acc.provider_name,
                        message: f"sse_read_error: {e}"
                    ))
                }
                match maybe_ev {
                    None => break
                    Some(ev) {
                        let d = ev.data.trim()
                        match openai_stream_acc_feed_event(mut acc, ev.event, d) {
                            Err(feed_err) {
                                let ev_prov = if acc.provider_name != "" { acc.provider_name } else { extract_error_provider_name(d) }
                                return Err(ProviderError(
                                    kind: stream_error_kind(first_token_ms >= 0),
                                    http_status: stream.status,
                                    retry_after_ms: 0,
                                    confirmed_pre_gen: false,
                                    request_bytes: req_bytes,
                                    start_ms: t0,
                                    end_ms: now_ms(),
                                    provider_name: ev_prov,
                                    message: feed_err
                                ))
                            }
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
            let decode_ms = if first_token_ms >= 0 { max(end_ms - first_token_ms, 0) } else { -1 }
            let mut resp = match openai_stream_acc_finish(acc, ttft_ms, decode_ms, total_ms) {
                Ok(r) => r
                Err(fin_err) => return Err(ProviderError(
                    kind: "ambiguous_transport",
                    http_status: stream.status,
                    retry_after_ms: 0,
                    confirmed_pre_gen: false,
                    request_bytes: req_bytes,
                    start_ms: t0,
                    end_ms: end_ms,
                    provider_name: acc.provider_name,
                    message: fin_err
                ))
            }
            resp.http_status = stream.status
            resp.request_bytes = req_bytes
            resp.start_ms = t0
            resp.end_ms = end_ms
            return Ok(resp)
        } else {
            let mut acc = anthropic_stream_acc_new()
            while true {
                let rem = deadline_ms - now_ms()
                if rem <= 0 {
                    return Err(ProviderError(
                        kind: "ambiguous_transport",
                        http_status: stream.status,
                        retry_after_ms: 0,
                        confirmed_pre_gen: false,
                        request_bytes: req_bytes,
                        start_ms: t0,
                        end_ms: now_ms(),
                        provider_name: "Anthropic",
                        message: "request_deadline_exceeded"
                    ))
                }
                let maybe_ev = match stream.next_sse(rem) {
                    Ok(ev) => ev
                    Err(e) => return Err(ProviderError(
                        kind: "ambiguous_transport",
                        http_status: stream.status,
                        retry_after_ms: 0,
                        confirmed_pre_gen: false,
                        request_bytes: req_bytes,
                        start_ms: t0,
                        end_ms: now_ms(),
                        provider_name: "Anthropic",
                        message: f"sse_read_error: {e}"
                    ))
                }
                match maybe_ev {
                    None => break
                    Some(ev) {
                        match anthropic_stream_acc_feed(mut acc, ev.event, ev.data) {
                            Err(feed_err) => return Err(ProviderError(
                                kind: stream_error_kind(first_token_ms >= 0),
                                http_status: stream.status,
                                retry_after_ms: 0,
                                confirmed_pre_gen: false,
                                request_bytes: req_bytes,
                                start_ms: t0,
                                end_ms: now_ms(),
                                provider_name: "Anthropic",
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
            let decode_ms = if first_token_ms >= 0 { max(end_ms - first_token_ms, 0) } else { -1 }
            let mut resp = match anthropic_stream_acc_finish(acc, ttft_ms, decode_ms, total_ms) {
                Ok(r) => r
                Err(fin_err) => return Err(ProviderError(
                    kind: "ambiguous_transport",
                    http_status: stream.status,
                    retry_after_ms: 0,
                    confirmed_pre_gen: false,
                    request_bytes: req_bytes,
                    start_ms: t0,
                    end_ms: end_ms,
                    provider_name: "Anthropic",
                    message: fin_err
                ))
            }
            resp.http_status = stream.status
            resp.request_bytes = req_bytes
            resp.start_ms = t0
            resp.end_ms = end_ms
            return Ok(resp)
        }
    }

    let resp_body = match read_stream_all_text_deadline(stream, deadline_ms) {
        Ok(b) => b
        Err(e) => return Err(ProviderError(
            kind: "ambiguous_transport",
            http_status: stream.status,
            retry_after_ms: 0,
            confirmed_pre_gen: false,
            request_bytes: req_bytes,
            start_ms: t0,
            end_ms: now_ms(),
            provider_name: "",
            message: f"body_read_error: {e}"
        ))
    }
    let end_ms = now_ms()
    let total_ms = max(end_ms - t0, 1)
    let parse_res = if use_openai {
        parse_openai_response(resp_body)
    } else {
        parse_anthropic_response(resp_body)
    }
    let mut parsed = match parse_res {
        Ok(p) => p
        Err(e) => return Err(ProviderError(
            kind: "ambiguous_transport",
            http_status: stream.status,
            retry_after_ms: 0,
            confirmed_pre_gen: false,
            request_bytes: req_bytes,
            start_ms: t0,
            end_ms: end_ms,
            provider_name: extract_error_provider_name(resp_body),
            message: e
        ))
    }
    parsed.http_status = stream.status
    parsed.request_bytes = req_bytes
    parsed.start_ms = t0
    parsed.end_ms = end_ms
    parsed.ttft_ms = total_ms
    parsed.decode_ms = total_ms
    parsed.total_ms = total_ms
    parsed.decode_tps = compute_decode_tps(parsed.usage.output_tokens, total_ms)
    parsed.was_streamed = false
    return Ok(parsed)
}

fn call_provider_with_ignore(
    api_url: str,
    api_key: str,
    model: str,
    messages_json: [str],
    max_tokens: i64,
    timeout_ms: i64,
    provider_ignore: [str]
) -> Result<ProviderResponse, ProviderError> needs { net, clock } {
    let eff_max_tokens = if max_tokens <= 0 { 16384 } else { max_tokens }
    let protocol = legacy_adapter_protocol(api_url)
    if protocol != "" {
        return call_legacy_adapter(protocol, api_url, api_key, model, messages_json, canonical_system_prompt(), eff_max_tokens, timeout_ms, true)
    }
    let use_openai = is_openai_endpoint(api_url)
    let payload = if use_openai {
        build_openai_request_for_url(api_url, model, eff_max_tokens, messages_json, true, provider_ignore, "")
    } else {
        build_anthropic_request_ex(model, eff_max_tokens, messages_json, true)
    }
    return execute_provider_http(api_url, api_key, payload, use_openai, timeout_ms)
}

fn call_provider_raw_chat(
    api_url: str,
    api_key: str,
    model: str,
    system_prompt: str,
    user_prompt: str,
    max_tokens: i64,
    timeout_ms: i64,
    provider_ignore: [str]
) -> Result<ProviderResponse, ProviderError> needs { net, clock } {
    let eff_max_tokens = if max_tokens <= 0 { 1024 } else { max_tokens }
    let protocol = legacy_adapter_protocol(api_url)
    if protocol != "" {
        return call_legacy_adapter(protocol, api_url, api_key, model, [make_user_text_message(user_prompt)], system_prompt, eff_max_tokens, timeout_ms, false)
    }
    let use_openai = is_openai_endpoint(api_url)
    let payload = if use_openai {
        build_openai_raw_chat_request_for_url(api_url, model, system_prompt, user_prompt, eff_max_tokens, provider_ignore, "low")
    } else {
        build_anthropic_raw_chat_request(model, system_prompt, user_prompt, eff_max_tokens)
    }
    return execute_provider_http(api_url, api_key, payload, use_openai, timeout_ms)
}

fn call_provider_ex(
    api_url: str,
    api_key: str,
    model: str,
    messages_json: [str],
    max_tokens: i64,
    timeout_ms: i64
) -> Result<ProviderResponse, ProviderError> needs { net, clock } {
    let empty: [str] = []
    return call_provider_with_ignore(api_url, api_key, model, messages_json, max_tokens, timeout_ms, empty)
}

fn call_provider(api_url: str, api_key: str, model: str, messages_json: [str], timeout_ms: i64) -> Result<ProviderResponse, str> needs { net, clock } {
    return match call_provider_ex(api_url, api_key, model, messages_json, 16384, timeout_ms) {
        Ok(r) => Ok(r)
        Err(e) => Err(f"{e.kind}: {e.message}")
    }
}
