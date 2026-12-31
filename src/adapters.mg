import config
import provider

struct CanonicalMessage {
    role: str
    content: str
    tool_call_id: str
    tool_calls: [ToolCall]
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
    usage: TokenUsage
    ttft_ms: i64
    total_ms: i64
    decode_tps: i64
    cache_hit_pct: i64
    http_status: i64
    was_streamed: bool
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
            description: "Bounded literal substring search across workspace files.",
            parameters_json: r#"{"type":"object","properties":{"pattern":{"type":"string"},"max_matches":{"type":"integer"}},"required":["pattern"]}"#
        ),
        CanonicalToolSpec(
            name: "edit",
            description: "Atomic MVCC edit supporting Hashline anchors or exact replace.",
            parameters_json: r#"{"type":"object","properties":{"path":{"type":"string"},"start_anchor":{"type":"string"},"end_anchor":{"type":"string"},"replacement":{"type":"string"},"old_text":{"type":"string"},"new_text":{"type":"string"}},"required":["path"]}"#
        ),
        CanonicalToolSpec(
            name: "write",
            description: "Create or atomically replace a workspace file.",
            parameters_json: r#"{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"},"expected_rev":{"type":"string"}},"required":["path","content"]}"#
        ),
        CanonicalToolSpec(
            name: "run",
            description: "Execute a command in workdir with bounded output and artifact spill.",
            parameters_json: r#"{"type":"object","properties":{"cmd":{"type":"string"},"args":{"type":"array","items":{"type":"string"}},"timeout_ms":{"type":"integer"}},"required":["cmd"]}"#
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
    if u.contains("anthropic") {
        return "anthropic_messages"
    }
    if u.contains("generativelanguage.googleapis.com") {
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

fn build_adapter_request_body(route: ModelRoute, req: TurnRequest) -> Result<str, str> {
    let _ = req.messages.len()
    return Err(f"adapters: build_adapter_request_body not implemented for {route.protocol}")
}

fn parse_adapter_response_body(
    protocol: str,
    provider_name: str,
    model: str,
    body: str,
    elapsed_ms: i64
) -> Result<TurnResult, str> {
    let _ = provider_name
    let _ = model
    let _ = body
    let _ = elapsed_ms
    return Err(f"adapters: parse_adapter_response_body not implemented for {protocol}")
}

fn run_cli_bridge(route: ModelRoute, req: TurnRequest) -> Result<TurnResult, ProviderError> needs { exec, fs, clock, env } {
    let t0 = now_ms()
    let _ = env_get("PATH")
    let _ = fs_exists(req.workdir)
    if false {
        let _ = exec_run("true", [], "", 100)
    }
    let t1 = now_ms()
    return Err(ProviderError(
        kind: "bad_request",
        http_status: 0,
        retry_after_ms: 0,
        confirmed_pre_gen: true,
        request_bytes: 0,
        start_ms: t0,
        end_ms: t1,
        provider_name: route.provider,
        message: "adapters: run_cli_bridge not implemented"
    ))
}

fn complete_route(route: ModelRoute, req: TurnRequest) -> Result<TurnResult, ProviderError> needs { net, exec, fs, clock, env } {
    if false {
        let _ = http_get("http://127.0.0.1:1")
    }
    return run_cli_bridge(route, req)
}
