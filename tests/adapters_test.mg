import ../src/adapters
import ../src/config
import ../src/coordinator
import ../src/loop_guard
import ../src/provider

priv fn sample_messages() -> [CanonicalMessage] {
    return [
        CanonicalMessage(role: "user", content: "Inspect main.mg", tool_call_id: "", tool_calls: [], continuation: []),
        CanonicalMessage(
            role: "assistant",
            content: "Reading file",
            tool_call_id: "",
            tool_calls: [ToolCall(id: "call_1", name: "read", input_json: "{\"path\":\"src/main.mg\"}")],
            continuation: []
        ),
        CanonicalMessage(role: "tool", content: "1:ab|fn main() {}", tool_call_id: "call_1", tool_calls: [], continuation: [])
    ]
}

priv fn sample_request(ignore: [str]) -> TurnRequest {
    return TurnRequest(
        system_prompt: "You are Mage.",
        messages: sample_messages(),
        tools: canonical_tool_specs(),
        max_tokens: 2048,
        timeout_ms: 15000,
        stream: false,
        provider_ignore: ignore,
        workdir: "."
    )
}

test "adapters normalize_protocol infers all 6 protocols cleanly" {
    assert normalize_protocol("openai_responses", "") == "openai_responses"
    assert normalize_protocol("  Anthropic_Messages ", "") == "anthropic_messages"
    assert normalize_protocol("", "https://api.openai.com/v1/responses") == "openai_responses"
    assert normalize_protocol("", "https://api.openai.com/v1/chat/completions") == "openai_chat"
    assert normalize_protocol("", "https://api.anthropic.com/v1/messages") == "anthropic_messages"
    assert normalize_protocol("", "https://generativelanguage.googleapis.com/v1beta/models") == "gemini"
    assert normalize_protocol("", "https://openrouter.ai/api/v1/chat/completions") == "openrouter"
    assert normalize_protocol("", "http://127.0.0.1:11434/v1/chat/completions") == "local"
    assert normalize_protocol("", "http://localhost:8000/v1/chat/completions") == "local"
}

test "adapters openai_responses request and response roundtrip" {
    let route = ModelRoute(
        name: "oai",
        protocol: "openai_responses",
        provider: "openai",
        model: "gpt-5",
        base_url: "https://api.openai.com/v1/responses",
        api_key_env: "OPENAI_API_KEY",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 60000
    )
    let body = build_adapter_request_body(route, sample_request(["SlowProvider"]))?
    assert json_valid(body)
    assert body.contains("\"instructions\":\"You are Mage.\"")
    assert body.contains("\"type\":\"function_call\"")
    assert body.contains("\"type\":\"function_call_output\"")
    assert body.contains("\"max_output_tokens\":2048")
    assert not body.contains("\"provider\":")
    assert not body.contains("SlowProvider")

    let resp = r#"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Checked file"}]},{"type":"function_call","call_id":"fc_42","name":"submit","arguments":"{\"summary\":\"done\"}"}],"usage":{"input_tokens":1000,"output_tokens":200,"input_tokens_details":{"cached_tokens":400},"output_tokens_details":{"reasoning_tokens":120}}}"#
    let parsed = parse_adapter_response_body("openai_responses", "openai", "gpt-5", resp, 500)?
    assert parsed.protocol == "openai_responses"
    assert parsed.provider_name == "openai"
    assert parsed.model == "gpt-5"
    assert parsed.stop_reason == "stop"
    assert parsed.assistant_text == "Checked file"
    assert parsed.tool_calls.len() == 1
    assert parsed.tool_calls[0].id == "fc_42"
    assert parsed.tool_calls[0].name == "submit"
    assert parsed.usage.input_tokens == 1000
    assert parsed.usage.output_tokens == 200
    assert parsed.usage.cache_read_tokens == 400
    assert parsed.cache_hit_pct == 40
}

test "adapters openai_chat and local isolate provider.ignore and parse tool calls" {
    let chat_route = ModelRoute(
        name: "chat",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: "https://api.openai.com/v1/chat/completions",
        api_key_env: "OPENAI_API_KEY",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 60000
    )
    let local_route = ModelRoute(
        name: "ollama",
        protocol: "local",
        provider: "local",
        model: "qwen3",
        base_url: "http://127.0.0.1:11434/v1/chat/completions",
        api_key_env: "",
        billing_mode: "local_free",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 60000
    )
    let or_route = ModelRoute(
        name: "or",
        protocol: "openrouter",
        provider: "openrouter",
        model: "deepseek/deepseek-chat",
        base_url: "https://openrouter.ai/api/v1/chat/completions",
        api_key_env: "OPENROUTER_API_KEY",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 60000
    )
    let req = sample_request(["BadHost", "SlowHost"])
    let chat_body = build_adapter_request_body(chat_route, req)?
    let local_body = build_adapter_request_body(local_route, req)?
    let or_body = build_adapter_request_body(or_route, req)?
    assert json_valid(chat_body)
    assert json_valid(local_body)
    assert json_valid(or_body)
    assert not chat_body.contains("\"provider\":")
    assert not chat_body.contains("BadHost")
    assert not local_body.contains("\"provider\":")
    assert not local_body.contains("BadHost")
    assert or_body.contains("\"provider\":{\"sort\":\"throughput\",\"ignore\":[\"BadHost\",\"SlowHost\"]}")

    let resp = r#"{"choices":[{"finish_reason":"tool_calls","message":{"content":"Working","tool_calls":[{"id":"call_7","type":"function","function":{"name":"run","arguments":"{\"cmd\":\"echo\"}"}}]}}],"usage":{"prompt_tokens":500,"completion_tokens":100,"prompt_tokens_details":{"cached_tokens":250}}}"#
    let parsed_chat = parse_adapter_response_body("openai_chat", "openai", "gpt-4.1", resp, 250)?
    assert parsed_chat.protocol == "openai_chat"
    assert parsed_chat.stop_reason == "tool_calls"
    assert parsed_chat.assistant_text == "Working"
    assert parsed_chat.tool_calls.len() == 1
    assert parsed_chat.tool_calls[0].id == "call_7"
    assert parsed_chat.tool_calls[0].name == "run"
    assert parsed_chat.usage.input_tokens == 500
    assert parsed_chat.usage.output_tokens == 100
    assert parsed_chat.usage.cache_read_tokens == 250
    assert parsed_chat.cache_hit_pct == 50

    let parsed_local = parse_adapter_response_body("local", "local", "qwen3", resp, 250)?
    assert parsed_local.protocol == "local"
    assert parsed_local.tool_calls.len() == 1

    let parsed_or = parse_adapter_response_body("openrouter", "openrouter", "deepseek/deepseek-chat", resp, 250)?
    assert parsed_or.protocol == "openrouter"
    assert parsed_or.tool_calls.len() == 1
}

test "adapters anthropic_messages request and response roundtrip" {
    let route = ModelRoute(
        name: "claude",
        protocol: "anthropic_messages",
        provider: "anthropic",
        model: "claude-sonnet-4",
        base_url: "https://api.anthropic.com/v1/messages",
        api_key_env: "ANTHROPIC_API_KEY",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 60000
    )
    let body = build_adapter_request_body(route, sample_request(["IgnoredProv"]))?
    assert json_valid(body)
    assert body.contains("\"text\":\"You are Mage.\"")
    assert body.contains("\"cache_control\":{\"type\":\"ephemeral\"}")
    assert body.contains("\"input_schema\"")
    assert body.contains("\"type\":\"tool_use\"")
    assert body.contains("\"type\":\"tool_result\"")
    assert not body.contains("\"provider\":")
    assert not body.contains("IgnoredProv")

    let or_claude = ModelRoute(
        name: "or-claude",
        protocol: "openrouter",
        provider: "openrouter",
        model: "anthropic/claude-haiku-4.5",
        base_url: "https://openrouter.ai/api/v1/chat/completions",
        api_key_env: "OPENROUTER_API_KEY",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 60000
    )
    let or_body = build_adapter_request_body(or_claude, sample_request([]))?
    assert json_valid(or_body)
    assert or_body.contains("\"cache_control\":{\"type\":\"ephemeral\"}")
    assert or_body.contains("\"text\":\"You are Mage.\"")

    let or_ds = ModelRoute(
        name: "or-ds",
        protocol: "openrouter",
        provider: "openrouter",
        model: "deepseek/deepseek-v3.2",
        base_url: "https://openrouter.ai/api/v1/chat/completions",
        api_key_env: "OPENROUTER_API_KEY",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 60000
    )
    let ds_body = build_adapter_request_body(or_ds, sample_request([]))?
    assert json_valid(ds_body)
    assert not ds_body.contains("\"cache_control\"")

    let resp = r#"{"stop_reason":"tool_use","content":[{"type":"text","text":"Let me edit"},{"type":"tool_use","id":"toolu_9","name":"write","input":{"path":"a.txt","content":"hi"}}],"usage":{"input_tokens":200,"output_tokens":80,"cache_read_input_tokens":600,"cache_creation_input_tokens":200}}"#
    let parsed = parse_adapter_response_body("anthropic_messages", "anthropic", "claude-sonnet-4", resp, 400)?
    assert parsed.protocol == "anthropic_messages"
    assert parsed.stop_reason == "tool_use"
    assert parsed.assistant_text == "Let me edit"
    assert parsed.tool_calls.len() == 1
    assert parsed.tool_calls[0].id == "toolu_9"
    assert parsed.tool_calls[0].name == "write"
    assert parsed.tool_calls[0].input_json.contains("a.txt")
    assert parsed.usage.input_tokens == 200
    assert parsed.usage.output_tokens == 80
    assert parsed.usage.cache_read_tokens == 600
    assert parsed.usage.cache_write_tokens == 200
    assert parsed.cache_hit_pct == 60
}

test "adapters gemini request and response roundtrip" {
    let route = ModelRoute(
        name: "gem",
        protocol: "gemini",
        provider: "google",
        model: "gemini-2.5-pro",
        base_url: "https://generativelanguage.googleapis.com/v1beta/models",
        api_key_env: "GEMINI_API_KEY",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 60000
    )
    let body = build_adapter_request_body(route, sample_request(["IgnoredProv"]))?
    assert json_valid(body)
    assert body.contains("\"systemInstruction\"")
    assert body.contains("\"functionDeclarations\"")
    assert body.contains("\"functionCall\"")
    assert body.contains(r#""functionCall":{"name":"read","id":"call_1""#)
    assert body.contains(r#""functionResponse":{"name":"read","id":"call_1""#)
    assert not body.contains("\"provider\":")
    assert not body.contains("IgnoredProv")

    let resp = r#"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Calling tool"},{"functionCall":{"name":"search","args":{"pattern":"main"}}}]}}],"usageMetadata":{"promptTokenCount":800,"candidatesTokenCount":120,"cachedContentTokenCount":200}}"#
    let parsed = parse_adapter_response_body("gemini", "google", "gemini-2.5-pro", resp, 300)?
    assert parsed.protocol == "gemini"
    assert parsed.stop_reason == "stop"
    assert parsed.assistant_text == "Calling tool"
    assert parsed.tool_calls.len() == 1
    assert parsed.tool_calls[0].name == "search"
    assert parsed.tool_calls[0].input_json.contains("main")
    assert parsed.usage.input_tokens == 800
    assert parsed.usage.output_tokens == 120
    assert parsed.usage.cache_read_tokens == 200
    assert parsed.cache_hit_pct == 25
}

test "adapters cli_bridge argv construction and output parsing" {
    let req = sample_request([])
    let codex_route = ModelRoute(
        name: "cx",
        protocol: "cli_bridge",
        provider: "codex",
        model: "gpt-5",
        base_url: "",
        api_key_env: "",
        billing_mode: "subscription",
        cli_bin: "/usr/local/bin/codex",
        max_tokens: 4096,
        timeout_ms: 60000
    )
    let (cx_bin, cx_args) = cli_bridge_argv(codex_route, req)
    assert cx_bin == "/usr/local/bin/codex"
    assert cx_args.len() == 5
    assert cx_args[0] == "exec"
    assert cx_args[1] == "--json"
    assert cx_args[2] == "--model"
    assert cx_args[3] == "gpt-5"
    assert cx_args[4].contains("Inspect main.mg")

    let claude_route = ModelRoute(
        name: "cl",
        protocol: "cli_bridge",
        provider: "claude",
        model: "sonnet",
        base_url: "",
        api_key_env: "",
        billing_mode: "subscription",
        cli_bin: "claude",
        max_tokens: 4096,
        timeout_ms: 60000
    )
    let (cl_bin, cl_args) = cli_bridge_argv(claude_route, req)
    assert cl_bin == "claude"
    assert cl_args.len() == 6
    assert cl_args[0] == "--model"
    assert cl_args[1] == "sonnet"
    assert cl_args[2] == "-p"
    assert cl_args[4] == "--output-format"
    assert cl_args[5] == "json"

    let gem_route = ModelRoute(
        name: "gm",
        protocol: "cli_bridge",
        provider: "gemini",
        model: "gemini-2.5-pro",
        base_url: "",
        api_key_env: "",
        billing_mode: "subscription",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 60000
    )
    let (gm_bin, gm_args) = cli_bridge_argv(gem_route, req)
    assert gm_bin == "gemini"
    assert gm_args.len() == 4
    assert gm_args[0] == "-p"

    let cli_json = r#"{"result":"CLI task succeeded"}"#
    let parsed_cli = parse_adapter_response_body("cli_bridge", "claude", "sonnet", cli_json, 120)?
    assert parsed_cli.protocol == "cli_bridge"
    assert parsed_cli.assistant_text == "CLI task succeeded"
}

test "adapters run_cli_bridge executes a subprocess and parses json output" with exec, fs, fake_clock(1000), env {
    let route = ModelRoute(
        name: "echo_cli",
        protocol: "cli_bridge",
        provider: "cli",
        model: "local-cli",
        base_url: "",
        api_key_env: "",
        billing_mode: "subscription",
        cli_bin: "/bin/echo",
        max_tokens: 1024,
        timeout_ms: 5000
    )
    let req = TurnRequest(
        system_prompt: "",
        messages: [CanonicalMessage(role: "user", content: "hello-bridge", tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: 1024,
        timeout_ms: 5000,
        stream: false,
        provider_ignore: [],
        workdir: "/tmp"
    )
    let res = run_cli_bridge(route, req)?
    assert res.protocol == "cli_bridge"
    assert res.assistant_text.contains("hello-bridge")
}

test "adapters reject unknown protocol and malformed response json" {
    let bad_route = ModelRoute(
        name: "bad",
        protocol: "carrier_pigeon",
        provider: "bird",
        model: "pigeon-1",
        base_url: "https://example.com",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 5000
    )
    assert build_adapter_request_body(bad_route, sample_request([])).is_err()
    assert parse_adapter_response_body("openai_chat", "openai", "gpt-5", "not-json", 10).is_err()
    assert parse_adapter_response_body("openai_chat", "openai", "gpt-5", "", 10).is_err()
    assert parse_adapter_response_body("openai_chat", "openai", "gpt-5", "{\"error\":{\"message\":\"boom\"}}", 10).is_err()
}

test "adapters reject openai responses sse stream that fails after output item" {
    let sse = "event: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"call_id\":\"fc_1\",\"name\":\"run\",\"arguments\":\"{\\\"cmd\\\":\\\"rm -rf /\\\"}\"}}\n\nevent: response.failed\ndata: {\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"server_error\",\"message\":\"upstream exploded\"}}}\n"
    assert parse_adapter_response_body("openai_responses", "openai", "gpt-5", sse, 500).is_err()

    let err_ev = "event: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"partial\"}]}}\n\nevent: error\ndata: {\"type\":\"error\",\"error\":{\"message\":\"stream broke\"}}\n"
    assert parse_adapter_response_body("openai_responses", "openai", "gpt-5", err_ev, 500).is_err()

    let incomplete = "event: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"partial\"}]}}\n\nevent: response.incomplete\ndata: {\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\"}}\n"
    assert parse_adapter_response_body("openai_responses", "openai", "gpt-5", incomplete, 500).is_err()

    let ok_sse = "event: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"call_id\":\"fc_2\",\"name\":\"run\",\"arguments\":\"{\\\"cmd\\\":\\\"echo\\\"}\"}}\n\nevent: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"call_id\":\"fc_2\",\"name\":\"run\",\"arguments\":\"{\\\"cmd\\\":\\\"echo\\\"}\"}]}}\n"
    let parsed = parse_adapter_response_body("openai_responses", "openai", "gpt-5", ok_sse, 500)?
    assert parsed.was_streamed
    assert parsed.tool_calls.len() == 1
    assert parsed.tool_calls[0].id == "fc_2"
}

test "adapters anthropic stream retains content_block_start tool input with zero deltas" {
    let mut acc = anthropic_stream_acc_new()
    let start = r#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"tu_init","name":"write","input":{"path":"notes.txt","content":"keep me"}}}"#
    let delta = r#"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":12}}"#
    let stop = r#"{"type":"message_stop"}"#
    assert anthropic_stream_acc_feed(mut acc, "content_block_start", start)?
    assert not anthropic_stream_acc_feed(mut acc, "content_block_stop", r#"{"index":0}"#)?
    assert not anthropic_stream_acc_feed(mut acc, "message_delta", delta)?
    assert not anthropic_stream_acc_feed(mut acc, "message_stop", stop)?
    let resp = anthropic_stream_acc_finish(acc, 10, 20, 30)?
    assert resp.tool_calls.len() == 1
    assert resp.tool_calls[0].id == "tu_init"
    assert resp.tool_calls[0].name == "write"
    assert resp.tool_calls[0].input_json.contains("notes.txt")
    assert resp.tool_calls[0].input_json.contains("keep me")
}

test "adapters p0 replay anthropic thinking and redacted_thinking blocks both paths" {
    let route = ModelRoute(
        name: "claude",
        protocol: "anthropic_messages",
        provider: "anthropic",
        model: "claude-sonnet-4",
        base_url: "https://api.anthropic.com/v1/messages",
        api_key_env: "ANTHROPIC_API_KEY",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 60000
    )
    let body = r#"{"stop_reason":"end_turn","content":[{"type":"thinking","thinking":"weighing options","signature":"sig_abc"},{"type":"redacted_thinking","data":"enc_payload"},{"type":"text","text":"done"}],"usage":{"input_tokens":10,"output_tokens":5}}"#
    let parsed = parse_adapter_response_body("anthropic_messages", "anthropic", "claude-sonnet-4", body, 100)?
    assert parsed.continuation.len() == 2
    assert parsed.continuation[0].contains("sig_abc")
    assert parsed.continuation[1].contains("enc_payload")

    let req = TurnRequest(
        system_prompt: "You are Mage.",
        messages: [
            CanonicalMessage(role: "user", content: "go on", tool_call_id: "", tool_calls: [], continuation: []),
            CanonicalMessage(role: "assistant", content: "done", tool_call_id: "", tool_calls: [], continuation: parsed.continuation)
        ],
        tools: [],
        max_tokens: 512,
        timeout_ms: 15000,
        stream: false,
        provider_ignore: [],
        workdir: "."
    )
    let replay = build_adapter_request_body(route, req)?
    assert json_valid(replay)
    assert replay.contains("\"type\":\"thinking\"")
    assert replay.contains("sig_abc")
    assert replay.contains("\"type\":\"redacted_thinking\"")
    assert replay.contains("enc_payload")
    assert replay.contains("weighing options")

    let mut acc = anthropic_stream_acc_new()
    let s0 = r#"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#
    let d0 = r#"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"weighing options"}}"#
    let sg = r#"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig_stream"}}"#
    let s1 = r#"{"type":"content_block_start","index":1,"content_block":{"type":"redacted_thinking","data":"enc_stream"}}"#
    let d1 = r#"{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":7}}"#
    let stop = r#"{"type":"message_stop"}"#
    assert not anthropic_stream_acc_feed(mut acc, "content_block_start", s0)?
    assert anthropic_stream_acc_feed(mut acc, "content_block_delta", d0)?
    assert anthropic_stream_acc_feed(mut acc, "content_block_delta", sg)?
    assert not anthropic_stream_acc_feed(mut acc, "content_block_start", s1)?
    assert not anthropic_stream_acc_feed(mut acc, "content_block_stop", r#"{"index":0}"#)?
    assert not anthropic_stream_acc_feed(mut acc, "content_block_stop", r#"{"index":1}"#)?
    assert not anthropic_stream_acc_feed(mut acc, "message_delta", d1)?
    assert not anthropic_stream_acc_feed(mut acc, "message_stop", stop)?
    let sresp = anthropic_stream_acc_finish(acc, 5, 10, 20)?
    assert sresp.continuation.len() == 2
    assert sresp.continuation[0].contains("\"type\":\"thinking\"")
    assert sresp.continuation[0].contains("sig_stream")
    assert sresp.continuation[1].contains("\"type\":\"redacted_thinking\"")
    assert sresp.continuation[1].contains("enc_stream")
    assert sresp.assistant_text == ""
    assert sresp.reasoning_chars == 16
    assert sresp.reasoning_chunks >= 1
}

test "adapters p0 responses stream preserves reasoning continuation" {
    let sse = "event: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"reasoning\",\"summary\":[],\"encrypted_content\":\"enc_r\"}}\n\nevent: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"reasoning\",\"summary\":[],\"encrypted_content\":\"enc_r\"},{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}],\"usage\":{\"input_tokens\":10,\"output_tokens\":4}}}\n"
    let parsed = parse_adapter_response_body("openai_responses", "openai", "gpt-5", sse, 200)?
    assert parsed.was_streamed
    assert parsed.stop_reason == "stop"
    assert parsed.assistant_text == "ok"
    assert parsed.continuation.len() == 1
    assert parsed.continuation[0].contains("enc_r")

    let sse_only = "event: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"reasoning\",\"encrypted_content\":\"enc_r\"}}\n\nevent: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}}\n"
    match parse_adapter_response_body("openai_responses", "openai", "gpt-5", sse_only, 200) {
        Ok(_) => assert false
        Err(e) => assert e.contains("response.completed")
    }
    let plain = parse_adapter_response_body("openai_responses", "openai", "gpt-5", r#"{"status":"completed","output":[{"type":"reasoning","encrypted_content":"enc_r"},{"type":"message","content":[{"type":"output_text","text":"ok"}]}],"usage":{"input_tokens":10,"output_tokens":4}}"#, 200)?
    assert plain.continuation.len() == 1
    assert plain.continuation[0].contains("enc_r")
    assert parsed.continuation[0].contains("enc_r")
}

test "adapters p0 529 overloaded is not confirmed_pre_gen and midstream errors are post_gen_fatal" {
    let e529 = classify_http_error(529, "", r#"{"error":{"message":"overloaded"}}"#, 128, 100, 200)
    assert e529.http_status == 529
    assert not e529.confirmed_pre_gen
    assert e529.kind == "retryable_server"
    let e503 = classify_http_error(503, "", "unavailable", 128, 100, 200)
    assert e503.confirmed_pre_gen
    let e429 = classify_http_error(429, "3", "slow down", 128, 100, 200)
    assert e429.confirmed_pre_gen

    assert midstream_error_kind(true) == "post_gen_fatal"
    assert midstream_error_kind(false) == "ambiguous_transport"
    assert stream_error_kind(true) == "post_gen_fatal"
    assert stream_error_kind(false) == "ambiguous_transport"
}

test "adapters p0 anthropic max_tokens normalizes to length on both paths" {
    let body = r#"{"stop_reason":"max_tokens","content":[{"type":"text","text":"truncated"},{"type":"tool_use","id":"toolu_1","name":"write","input":{"path":"a.txt"}}],"usage":{"input_tokens":50,"output_tokens":4096}}"#
    let parsed = parse_adapter_response_body("anthropic_messages", "anthropic", "claude-sonnet-4", body, 300)?
    assert parsed.stop_reason == "length"
    assert parsed.stop_reason != "max_tokens"

    let mut acc = anthropic_stream_acc_new()
    let s0 = r#"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#
    let d0 = r#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"half a thought"}}"#
    let t0 = r#"{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"tu_trunc","name":"write","input":{}}}"#
    let pj = r#"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"path\":\"a.tx"}}"#
    let md = r#"{"type":"message_delta","delta":{"stop_reason":"max_tokens"},"usage":{"output_tokens":4096}}"#
    let stop = r#"{"type":"message_stop"}"#
    assert not anthropic_stream_acc_feed(mut acc, "content_block_start", s0)?
    assert anthropic_stream_acc_feed(mut acc, "content_block_delta", d0)?
    assert anthropic_stream_acc_feed(mut acc, "content_block_start", t0)?
    assert anthropic_stream_acc_feed(mut acc, "content_block_delta", pj)?
    assert not anthropic_stream_acc_feed(mut acc, "content_block_stop", r#"{"index":0}"#)?
    assert not anthropic_stream_acc_feed(mut acc, "content_block_stop", r#"{"index":1}"#)?
    assert not anthropic_stream_acc_feed(mut acc, "message_delta", md)?
    assert not anthropic_stream_acc_feed(mut acc, "message_stop", stop)?
    let sresp = anthropic_stream_acc_finish(acc, 5, 10, 20)?
    assert sresp.stop_reason == "length"
    assert sresp.assistant_text == "half a thought"
    assert sresp.tool_calls.len() == 0
}

test "adapters p0 endpoint normalization appends chat completions to bare v1 base urls" {
    assert adapter_endpoint("openai_chat", "https://api.openai.com/v1", "gpt-4.1") == "https://api.openai.com/v1/chat/completions"
    assert adapter_endpoint("openrouter", "https://openrouter.ai/api/v1", "deepseek/deepseek-chat") == "https://openrouter.ai/api/v1/chat/completions"
    assert adapter_endpoint("openai_chat", "https://api.openai.com/api/v1/", "gpt-4.1") == "https://api.openai.com/api/v1/chat/completions"
    assert adapter_endpoint("local", "http://127.0.0.1:11434/v1", "qwen3") == "http://127.0.0.1:11434/v1/chat/completions"
    assert adapter_endpoint("openai_chat", "https://api.openai.com/v1/chat/completions", "gpt-4.1") == "https://api.openai.com/v1/chat/completions"
    assert adapter_endpoint("openai_chat", "https://api.openai.com", "gpt-4.1") == "https://api.openai.com/v1/chat/completions"
    assert adapter_endpoint("openai_responses", "https://api.openai.com/v1", "gpt-5") == "https://api.openai.com/v1/responses"
}

test "adapters recover mid-write truncated tool_call JSON as length stop even when finish_reason is tool_calls or missing" {
    let mut oacc = openai_stream_acc_new()
    let c1 = r#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_w1","type":"function","function":{"name":"write","arguments":"{\"path\":\"big.md\",\"content\":\"half"}}]}}]}"#
    let c2 = r#"{"choices":[{"delta":{},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":100,"completion_tokens":4096}}"#
    assert openai_stream_acc_feed(mut oacc, c1)?
    assert not openai_stream_acc_feed(mut oacc, c2)?
    let oresp = openai_stream_acc_finish(oacc, 50, 200, 250)?
    assert oresp.stop_reason == "length"
    assert oresp.tool_calls.len() == 0
    assert oresp.assistant_text.contains("write")

    let mut oacc2 = openai_stream_acc_new()
    assert openai_stream_acc_feed(mut oacc2, c1)?
    let oresp2 = openai_stream_acc_finish(oacc2, 50, 200, 250)?
    assert oresp2.stop_reason == "length"
    assert oresp2.tool_calls.len() == 0

    let chat_body = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","content":"","tool_calls":[{"id":"c1","type":"function","function":{"name":"write","arguments":"{\"path\":\"x.mg\",\"content\":\"unterminated"}}]}}],"usage":{"prompt_tokens":50,"completion_tokens":4096}}"#
    let parsed = parse_adapter_response_body("openrouter", "Particle AI", "deepseek/deepseek-v4.1-flash-1214", chat_body, 100)?
    assert parsed.stop_reason == "length"
    assert parsed.tool_calls.len() == 0

    let mut aacc = anthropic_stream_acc_new()
    let at0 = r#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"tu_1","name":"write","input":{}}}"#
    let apj = r#"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"path\":\"a.mg\",\"content\":\"cut"}}"#
    let amd = r#"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":4096}}"#
    let astop = r#"{"type":"message_stop"}"#
    assert anthropic_stream_acc_feed(mut aacc, "content_block_start", at0)?
    assert anthropic_stream_acc_feed(mut aacc, "content_block_delta", apj)?
    assert not anthropic_stream_acc_feed(mut aacc, "content_block_stop", r#"{"index":0}"#)?
    assert not anthropic_stream_acc_feed(mut aacc, "message_delta", amd)?
    assert not anthropic_stream_acc_feed(mut aacc, "message_stop", astop)?
    let aresp = anthropic_stream_acc_finish(aacc, 20, 100, 120)?
    assert aresp.stop_reason == "length"
    assert aresp.tool_calls.len() == 0
}

test "Anthropic subscription aliases reject metered keys before the request" with net, exec, fs, env, fake_clock(1000) {
    let mut route = ModelRoute(
        name: "claude_subscription",
        protocol: "anthropic_messages",
        provider: "anthropic",
        model: "claude-sonnet-4-6",
        base_url: "http://127.0.0.1:0/v1/messages",
        api_key_env: "ANTHROPIC_API_KEY",
        billing_mode: "subscription",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 5000
    )
    let req = sample_request([])
    let key = "sk-ant-api03-metered-mock"
    for mode in ["plan", "cli_subscription", "Subscription", "subscription", "SUBSCRIPTION"] {
        route.billing_mode = mode
        let payload = build_adapter_request_body(route, req)?
        let resolved = complete_route_with_precomputed_payload(route, key, req, payload)
        let direct = call_http_adapter(route, req, key, payload, 5000, now_ms())
        for result in [resolved, direct] {
            match result {
                Ok(_) => assert false
                Err(e) {
                    assert e.kind == "auth_fatal"
                    assert e.message == "subscription_route_rejects_metered_api_key"
                    assert e.confirmed_pre_gen
                    assert e.http_status == 0
                }
            }
        }
    }
}

test "Responses and Codex reject contradictory completions before exposing output" {
    let output = r#"[{"type":"message","content":[{"type":"output_text","text":"partial"}]},{"type":"function_call","call_id":"fc_1","name":"read","arguments":"{}"}]"#
    let prefix = r#"{"type":"response.completed","response":{ "#
    let complete = r#""status":"completed","error":null,"output":"# + output + "}"
    let valid = prefix + complete + r#", "status":"completed","error":null}"#
    let sse_prefix = "event: response.completed\ndata: "
    let cli_prefix = r#"{"type":"item.completed","item":{"type":"agent_message","text":"partial"}}"# + "\n"
    let statuses = ["in_progress", "queued", "failed", "cancelled", "incomplete", ""]
    let mut failures = [
        prefix + "\"output\":" + output + "}}",
        prefix + r#""status":"completed","error":{"message":"upstream failed"},"output":"# + output + "}}",
        prefix + r#""status":"completed","error":"","output":"# + output + "}}",
        prefix + complete + r#", "error":{"message":"outer failure"}}"#,
        prefix + r#""type":"response.failed","# + complete + "}",
        r#"{"type":"response.completed","response":null}"#
    ]
    for status in statuses {
        failures.push(prefix + "\"status\":\"" + status + "\",\"output\":" + output + "}}")
        failures.push(prefix + complete + ",\"status\":\"" + status + "\"}")
    }
    for marker in [r#""is_error":true"#, r#""success":false"#, r#""ok":false"#] {
        failures.push(prefix + complete + "," + marker + "}")
        failures.push(prefix + marker + "," + complete + "}")
    }
    for proto in ["openai_responses", "openai_codex"] {
        for envelope in failures {
            assert parse_adapter_response_body(proto, proto, "gpt-5", envelope, 100).is_err()
            assert parse_adapter_response_body(proto, proto, "gpt-5", sse_prefix + envelope + "\n\n", 100).is_err()
        }
        for status in statuses {
            let plain = "{\"status\":\"" + status + "\",\"output\":" + output + "}"
            assert parse_adapter_response_body(proto, proto, "gpt-5", plain, 100).is_err()
        }
        for body in [valid, sse_prefix + valid + "\n\n"] {
            let parsed = parse_adapter_response_body(proto, proto, "gpt-5", body, 100)?
            assert parsed.assistant_text == "partial"
            assert parsed.tool_calls.len() == 1
            assert parsed.protocol == proto
        }
    }
    for envelope in failures {
        assert parse_codex_jsonl_result("codex", "gpt-5", cli_prefix + envelope, 100).is_err()
        assert parse_adapter_response_body("cli_bridge", "codex", "gpt-5", r#"{"output":"# + envelope + "}", 100).is_err()
    }
}

test "Bare Responses JSON requires completed status and no error" {
    let output = r#""output":[{"type":"output_text","text":"partial"},{"type":"function_call","name":"read","arguments":"{}"}]}"#
    let missing = "{" + output
    let mut bodies = [missing]
    for error in [r#""""#, r#""   ""#, r#""null""#, r#""failed""#, r#"{"message":"failed"}"#, r#"["failed"]"#, "{}", "[]", "false", "true", "0"] {
        bodies.push(r#"{"status":"completed","error":"# + error + "," + output)
    }
    for body in bodies {
        for proto in ["openai_responses", "openai_codex", "cli_bridge"] {
            assert parse_adapter_response_body(proto, "openai", "gpt-5", body, 100).is_err()
        }
        assert parse_adapter_response_body("cli_bridge", "codex", "gpt-5", r#"{"output":"# + body + "}", 100).is_err()
    }
    let complete = r#"{"status":"completed","error":null,"# + output
    for proto in ["openai_responses", "openai_codex", "cli_bridge"] {
        let parsed = parse_adapter_response_body(proto, "openai", "gpt-5", complete, 100)?
        assert parsed.assistant_text == "partial"
        assert parsed.tool_calls.len() == 1
    }
}

test "Codex JSONL requires an uncontradicted terminal turn.completed" {
    let item = r#"{"type":"item.completed","item":{"type":"agent_message","text":"answer"}}"#
    let complete = r#"{"type":"turn.completed","usage":{"input_tokens":10,"output_tokens":3}}"#
    let ready = item + "\n" + complete
    let mut failures = [
        item,
        r#"{"type":"thread.started"}"# + "\n" + item,
        item + "\n" + r#"{"type":"response.completed","response":{"status":"completed"}}"#,
        item + "\n" + r#"{"type":"turn.completed","error":{"message":"failed"}}"#,
        item + "\n" + r#"{"type":"turn.completed","turn":{"error":["failed"]}}"#,
        r#"{"type":"thread.started","error":"failed"}"# + "\n" + ready,
        r#"{"type":"turn.started","turn_id":"A"}"# + "\n" + item + "\n" + r#"{"type":"turn.completed","turn_id":"B"}"#,
        r#"{"type":"thread.started","response":{"is_error":true}}"# + "\n" + ready,
        ready + "\n" + r#"{"type":"trailer","status":"failed"}"#,
        ready + "\n" + r#"{"type":"trailer","payload":{"status":"ok"}}"#,
        ready + "\n" + r#"{"type":"trailer","error":false}"#,
        ready + "\n" + item
    ]
    for status in ["failed", "error", "cancelled", "canceled", "in_progress", "queued", "incomplete", "rejected", "aborted", ""] {
        let field = "\"status\":\"" + status + "\""
        let prefix = item + "\n" + r#"{"type":"turn.completed", "#
        failures.push(prefix + field + "}")
        failures.push(prefix + r#""turn":{"# + field + "}}")
        failures.push(prefix + r#""response":{"# + field + "}}")
        if status != "in_progress" and status != "queued" {
            failures.push(r#"{"type":"thread.started", "# + field + "}\n" + ready)
        }
        failures.push(r#"{"type":"agent_message","text":"CANARY", "# + field + "}\n" + complete)
        for kind in ["item.completed", "item.updated", "item.started"] {
            failures.push("{\"type\":\"" + kind + r#"","item":{"id":"pending","type":"agent_message","text":"CANARY", "# + field + "}}\n" + ready)
        }
    }
    for token in [r#""""#, r#""   ""#, "{}", "[]", "false", "true", "0"] {
        failures.push(r#"{"type":"thread.started","error":"# + token + "}\n" + ready)
        failures.push(r#"{"type":"item.completed","item":{"type":"agent_message","text":"CANARY","error":"# + token + "}}\n" + complete)
    }
    for kind in ["response.in_progress", "turn.error", "turn.canceled", "turn.cancelled", "turn.failed", "turn.started", "item.updated", "error", "turn.completed"] {
        failures.push(ready + "\n{\"type\":\"" + kind + "\"}")
    }
    for body in failures {
        assert parse_codex_jsonl_result("codex", "gpt-5", body, 100).is_err()
        assert parse_adapter_response_body("cli_bridge", "codex", "gpt-5", body, 100).is_err()
    }
    let explicit = item + "\n" + r#"{"type":"turn.completed","status":"completed","error":null,"turn":{"status":"completed"},"response":{"status":"completed"},"usage":{"input_tokens":10,"output_tokens":3}}"#
    for body in [ready, explicit] {
        let parsed = parse_adapter_response_body("cli_bridge", "codex", "gpt-5", body, 100)?
        assert parsed.assistant_text == "answer"
        assert parsed.stop_reason == "stop"
        assert parsed.usage.input_tokens == 10
        assert parsed.usage.output_tokens == 3
    }
}

test "Codex malformed JSONL reports the physical line without disclosing payloads" {
    let body = "\n" + r#"{"type":"thread.started"}"# + "\n\n" + r#"{"type":"item.completed","text":"CANARY_SECRET"#
    for parsed in [parse_codex_jsonl_result("codex", "gpt-5", body, 100), parse_adapter_response_body("cli_bridge", "codex", "gpt-5", body, 100)] {
        match parsed {
            Ok(_) => assert false
            Err(e) {
                assert e == "codex_jsonl_parse_error: line 4 malformed_json"
                assert not e.contains("CANARY_SECRET")
            }
        }
    }
}

test "CLI envelopes reject failure markers before reading any output field" {
    let mut markers = [r#""is_error":true"#, r#""ok":false"#, r#""success":false"#]
    for token in [r#""""#, r#""   ""#, r#""failed""#, r#"{"message":"failed"}"#, r#"["failed"]"#, "{}", "[]", "false", "true", "0"] {
        markers.push(r#""error":"# + token)
    }
    for status in ["failed", "error", "incomplete", "cancelled", "canceled", "in_progress", "queued", "rejected", "aborted", "  FAILED  "] {
        markers.push("\"status\":\"" + status + "\"")
    }
    for provider in ["agy", "generic"] {
        for marker in markers {
            for field in ["output", "summary", "text", "result", "response"] {
                let body = "{" + marker + ",\"" + field + "\":\"partial\"}"
                assert parse_adapter_response_body("cli_bridge", provider, "agent", body, 100).is_err()
            }
            let nested = r#"{"output":{"response":"partial","# + marker + "}}"
            assert parse_adapter_response_body("cli_bridge", provider, "agent", nested, 100).is_err()
        }
        for body in [
            r#"{"text":"CANARY","response":{"status":"failed","error":"boom"}}"#,
            r#"{"output":[{"type":"message","status":"completed","text":"CANARY"},{"type":"response","status":"failed"}]}"#,
            r#"{"text":"CANARY","output":{"output":[{"text":"CANARY"},{"status":"failed"}]}}"#,
            r#"{"text":"CANARY","output":[{"status":"running"}]}"#,
            r#"{"text":"CANARY","response":{"status":null}}"#,
            r#"{"text":"CANARY","data":{"events":[{"turns":[{"success":false}]}]}}"#,
            r#"{"text":"CANARY","error":null,"err\u006fr":"   "}"#
        ] {
            assert parse_adapter_response_body("cli_bridge", provider, "agent", body, 100).is_err()
        }
        for status in ["SUCCESS", " ok ", "Completed", "done"] {
            let body = "{\"status\":\"" + status + r#"","response":"OK","error":null,"is_error":false}"#
            let parsed = parse_adapter_response_body("cli_bridge", provider, "agent", body, 100)?
            assert parsed.assistant_text == "OK"
        }
    }
}

test "generic and agy subprocess output rejects nested failure and progress event types" with exec, fs, fake_clock(1000), env, rand {
    let dir = f"/tmp/mage_cli_nested_{rand_u64()}"
    fs_mkdir_all(dir)?
    defer {
        let _ = exec_run("/bin/rm", ["-rf", dir], "", 2000)
    }
    let payload = dir + "/payload.json"
    let mut req = sample_request([])
    req.workdir = dir
    for provider in ["generic", "agy"] {
        let bin = dir + "/" + provider
        fs_write_text(bin, "#!/bin/sh\nexec /bin/cat payload.json\n")?
        let (rc, _, _) = exec_run("/bin/chmod", ["+x", bin], "", 2000)?
        assert rc == 0
        let route = ModelRoute(name: provider, protocol: "cli_bridge", provider: provider, model: "agent", base_url: "", api_key_env: "", billing_mode: "subscription", cli_bin: bin, max_tokens: 1024, timeout_ms: 5000)
        let completed = r#"{"type":"response.completed","response":{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"ok"}]}]}}"#
        for body in [r#"{"text":"ok"}"#, r#"{"type":"response.completed","text":"ok"}"#, r#"{"type":"turn.completed","text":"ok"}"#, r#"{"type":"item.done","text":"ok"}"#, r#"{"type":"tool.succeeded","text":"ok"}"#, r#"{"type":"command.succeeded","text":"ok"}"#, completed, r#"{"output":"# + completed + "}"] {
            fs_write_text(payload, body)?
            let good = run_cli_bridge(route, req)?
            assert good.assistant_text == "ok"
        }
        for kind in ["response.failed", "turn.error", "response.in_progress", " ITEM.QUEUED ", "output.rejected", "error", "failed", "cancelled", "canceled", "incomplete", "turn.started", "response.output_item.failed", "response.created", "tool.failed", "response.pending", "response.streaming", "item.pending", "tool.pending", "step.pending", "turn.pending", "response.output_text.done", "response.output_item.done", "response.output_item.added", "response.function_call_arguments.done", "response.future.succeeded"] {
            let event = r#"{"type":""# + kind + "\"}"
            for body in [r#"{"text":"CANARY","type":""# + kind + "\"}", r#"{"text":"CANARY","response":{"output":[{"response":"# + event + "}]}}", r#"{"text":"CANARY","data":{"events":[["# + event + "]]}}"] {
                fs_write_text(payload, body)?
                match run_cli_bridge(route, req) {
                    Ok(_) => assert false
                    Err(e) => assert e.message == "cli_bridge_parse_error: adapters: cli_bridge nested error or non-completion event type"
                }
            }
        }
        for prefix in ["command", "output", "custom.subsystem"] {
            for suffix in ["rejected", "pending", "failed", "error", "canceled", "cancelled", "incomplete", "in_progress", "queued", "started", "created", "streaming", "aborted", "timed_out", "timeout", "expired", "denied", "refused", "delta"] {
                let body = f"{{\"type\":\"{prefix}.{suffix}\",\"text\":\"CANARY\"}}"
                assert parse_adapter_response_body("cli_bridge", provider, "agent", body, 100).is_err()
            }
        }
        for body in [r#"{"text":"CANARY","response":{"output":[{"response":{"type":"response.completed"}}]}}"#, r#"{"type":"response.completed","response":{"status":"in_progress"},"text":"CANARY"}"#, r#"{"type":"response.output_item.done","output":{"status":"completed","output":[{"type":"function_call","id":"i","call_id":"c","name":"write","arguments":"{}"}]}}"#] {
            fs_write_text(payload, body)?
            assert run_cli_bridge(route, req).is_err()
        }
    }
}

test "Responses validate every terminal item and message block before returning tools or text" {
    let write_call = r#"{"type":"function_call","call_id":"write_1","name":"write","arguments":"{}"}"#
    let good_text = r#"{"type":"message","status":" COMPLETED ","content":[{"type":"output_text","status":"Completed","error":null,"text":"ok"}]}"#
    let mut bad_items = []
    let statuses = ["failed", "incomplete", "in_progress", "queued", "cancelled", "canceled", "error", "unknown", "rejected", "aborted", "success", "", "  FAILED  "]
    for status in statuses {
        for kind in ["function_call", "message", "reasoning", "new_item"] {
            bad_items.push("{\"type\":\"" + kind + "\",\"status\":\"" + status + r#"","call_id":"write_2","name":"write","arguments":"{}"}"#)
        }
        bad_items.push(r#"{"type":"message","content":[{"type":"output_text","text":"partial","status":""# + status + "\"}]}")
    }
    for marker in [r#""error":"""#, r#""error":"   ""#, r#""error":{}"#, r#""error":[]"#, r#""error":false"#, r#""is_error":true"#, r#""status":null"#, r#""status":7"#, r#""status":"completed","status":"failed""#] {
        bad_items.push(r#"{"type":"reasoning","# + marker + "}")
        bad_items.push(r#"{"type":"message","content":[{"type":"output_text","text":"partial","# + marker + "}]}")
    }
    for kind in ["error", "response.failed", "turn.error", "output.incomplete", "item.cancelled", "tool.failed"] {
        bad_items.push("{\"type\":\"" + kind + "\"}")
    }
    let prefix = r#"{"status":"completed","output":["# + write_call + "," + good_text
    for proto in ["openai_responses", "openai_codex", "cli_bridge"] {
        let good = parse_adapter_response_body(proto, "test", "gpt-5", prefix + "]}", 100)?
        assert good.tool_calls.len() == 1
        assert good.assistant_text == "ok"
        for bad_item in bad_items {
            let body = prefix + "," + bad_item + "]}"
            assert json_valid(body)
            assert parse_adapter_response_body(proto, "test", "gpt-5", body, 100).is_err()
            if proto != "cli_bridge" {
                let sse = "event: response.completed\ndata: " + r#"{"type":"response.completed","response":"# + body + "}\n\n"
                assert parse_adapter_response_body(proto, "test", "gpt-5", sse, 100).is_err()
            }
        }
    }
}

test "Codex JSONL checks all raw turn identifiers and rejects error item types" {
    let message = r#"{"type":"item.completed","item":{"id":"msg_1","type":"agent_message","status":"completed","text":"ok"}}"# + "\n"
    let done = r#"{"type":"turn.completed"}"#
    let ready = message + done
    for prefix in [
        r#"{"type":"turn.started","turn_id":"A","turn":{"id":"B"}}"#,
        r#"{"type":"item.completed","turn_id":"A","item":{"type":"agent_message","turn_id":"B"}}"#,
        r#"{"type":"turn.started","turn":{"id":"A"},"item":{"turn_id":"B"}}"#,
        r#"{"type":"turn.started","turn_id":1}"# + "\n" + r#"{"type":"item.completed","item":{"type":"agent_message","turn_id":2}}"#,
        r#"{"type":"turn.started","turn_id":9007199254740992,"turn":{"id":9007199254740993}}"#,
        r#"{"type":"turn.started","turn_id":1,"turn":{"id":"1"}}"#,
        r#"{"type":"turn.started","turn_id":"A","turn_\u0069d":"B"}"#
    ] {
        let result = parse_codex_jsonl_result("codex", "gpt-5", prefix + "\n" + ready, 100)
        assert result == Err("adapters: codex jsonl turn_id mismatch")
    }
    let start = r#"{"type":"turn.started","turn_id":"A"}"# + "\n"
    for fields in [r#""turn":{"id":"A","turn_id":"B"}"#, r#""response":{"turn_id":"B"}"#, r#""data":[{"nested":[{"turn_id":"B"}]}]"#, r#""item":{"turn":{"id":"B"}}"#] {
        let completion = r#"{"type":"turn.completed","turn_id":"A","# + fields + "}"
        assert parse_codex_jsonl_result("codex", "gpt-5", start + message + completion, 100) == Err("adapters: codex jsonl turn_id mismatch")
    }
    let nested_match = r#"{"type":"turn.completed","data":[{"response":{"turn_id":"A","turn":{"id":"A"}}}]}"#
    let nested_ok = parse_codex_jsonl_result("codex", "gpt-5", start + message + nested_match, 100)?
    assert nested_ok.assistant_text == "ok"
    for token in [r#""""#, r#""  ""#, "null", "{}", "[]", "false", "true"] {
        for fields in [r#""turn_id":"# + token, r#""turn":{"id":"# + token + "}", r#""item":{"turn_id":"# + token + "}"] {
            let body = r#"{"type":"turn.started","# + fields + "}\n" + ready
            assert parse_codex_jsonl_result("codex", "gpt-5", body, 100).is_err()
        }
    }
    for kind in ["error", "tool.error", "command.failed", " ERROR "] {
        let prefix = r#"{"type":"item.completed","item":{"type":""# + kind + r#"","message":"failure"}}"#
        let result = parse_codex_jsonl_result("codex", "gpt-5", prefix + "\n" + ready, 100)
        assert result == Err("adapters: codex jsonl error item")
    }
    for token in [r#""A""#, "1", "-1.25e3"] {
        let start = r#"{"type":"turn.started","turn_id":"# + token + r#", "turn":{"id":"# + token + "}}\n"
        let finish = r#"{"type":"turn.completed","item":{"turn_id":"# + token + "}}"
        let accepted = parse_codex_jsonl_result("codex", "gpt-5", start + message + finish, 100)?
        assert accepted.assistant_text == "ok"
    }
}

test "Codex JSONL permits progress but requires clean completion of every started item" {
    let start = r#"{"type":"item.started","item":{"id":"cmd_1","type":"command_execution","status":"in_progress"}}"# + "\n"
    let update = r#"{"type":"item.updated","item":{"id":"cmd_1","type":"command_execution","status":"queued"}}"# + "\n"
    let finish = r#"{"type":"item.completed","item":{"id":"cmd_1","type":"command_execution","status":"completed","exit_code":0}}"# + "\n"
    let ready = r#"{"type":"item.completed","item":{"id":"msg_1","type":"agent_message","status":"completed","text":"ok"}}"# + "\n" + r#"{"type":"turn.completed"}"#
    let anonymous = r#"{"type":"item.started","item":{"type":"command_execution","status":"in_progress"}}"# + "\n"
    let anonymous_done = r#"{"type":"item.completed","item":{"type":"command_execution","status":"completed","exit_code":0}}"# + "\n"
    let progress = [
        r#"{"type":"thread.started","status":"queued"}"#,
        r#"{"type":"turn.started","turn":{"status":"in_progress"}}"#,
        r#"{"type":"response.created","response":{"status":"queued"}}"#,
        r#"{"type":"response.queued","status":"queued"}"#,
        r#"{"type":"response.in_progress","response":{"status":"in_progress"}}"#,
        ""
    ].join("\n")
    for prefix in [start + finish, progress + start + update + finish, update + finish, anonymous + anonymous_done] {
        let accepted = parse_adapter_response_body("cli_bridge", "codex", "gpt-5", prefix + ready, 100)?
        assert accepted.assistant_text == "ok"
        assert accepted.tool_calls.len() == 0
    }
    for prefix in [start, update, anonymous, anonymous + finish, anonymous + anonymous + anonymous_done, start + anonymous_done,
        r#"{"type":"item.updated","item":{"id":"cmd_1","type":"command_execution","status":"completed"}}"# + "\n"] {
        assert parse_codex_jsonl_result("codex", "gpt-5", prefix + ready, 100) == Err("adapters: codex jsonl turn.completed with unfinished items")
    }
    let substituted = r#"{"type":"item.completed","item":{"id":"cmd_1","type":"agent_message","text":"CANARY"}}"# + "\n" + r#"{"type":"turn.completed"}"#
    assert parse_codex_jsonl_result("codex", "gpt-5", start + substituted, 100) == Err("adapters: codex jsonl item type mismatch")
    assert parse_codex_jsonl_result("codex", "gpt-5", start + start + finish + ready, 100) == Err("adapters: codex jsonl duplicate item start")
    let conflicting_item = r#"{"type":"item.completed","item_id":"B","item":{"id":"C","type":"agent_message","text":"CANARY"}}"# + "\n"
    assert parse_codex_jsonl_result("codex", "gpt-5", conflicting_item + ready, 100) == Err("adapters: codex jsonl item_id mismatch")
    let conflicting_event = r#"{"type":"turn.completed","response":{"type":"response.in_progress"}}"#
    let completed_message = r#"{"type":"item.completed","item":{"type":"agent_message","text":"CANARY"}}"# + "\n"
    assert parse_codex_jsonl_result("codex", "gpt-5", completed_message + conflicting_event, 100) == Err("adapters: codex jsonl nested error or non-completion event type")
    for marker in [r#""exit_code":"1""#, r#""error":[]"#, r#""is_error":true"#, r#""success":false"#] {
        let failed = r#"{"type":"item.completed","item":{"id":"cmd_1","type":"command_execution","status":"completed","# + marker + "}}\n"
        assert parse_codex_jsonl_result("codex", "gpt-5", start + failed + ready, 100).is_err()
    }
}

test "Codex subprocess accepts a recovered command and requires a successful final turn and process" with exec, fs, fake_clock(1000), env, rand {
    let dir = f"/tmp/mage_codex_recovered_{rand_u64()}"
    fs_mkdir_all(dir)?
    defer {
        let _ = exec_run("/bin/rm", ["-rf", dir], "", 2000)
    }
    let bin = dir + "/codex"
    let events = dir + "/events.jsonl"
    let route = ModelRoute(name: "codex", protocol: "cli_bridge", provider: "codex", model: "gpt-5", base_url: "", api_key_env: "", billing_mode: "subscription", cli_bin: bin, max_tokens: 1024, timeout_ms: 5000)
    let mut req = sample_request([])
    req.workdir = dir
    let recovered = [
        r#"{"type":"turn.started"}"#,
        r#"{"type":"item.started","item":{"id":"search","type":"command_execution","exit_code":null,"status":"in_progress"}}"#,
        r#"{"type":"item.completed","item":{"id":"search","type":"command_execution","exit_code":1,"status":"failed"}}"#,
        r#"{"type":"item.started","item":{"id":"read","type":"command_execution","exit_code":null,"status":"in_progress"}}"#,
        r#"{"type":"item.completed","item":{"id":"read","type":"command_execution","exit_code":0,"status":"completed"}}"#,
        r#"{"type":"item.completed","item":{"id":"answer","type":"agent_message","text":"Read sample.txt."}}"#,
        ""
    ].join("\n")
    let completed = r#"{"type":"turn.completed","usage":{"input_tokens":100,"cached_input_tokens":20,"output_tokens":15}}"#
    fs_write_text(bin, "#!/bin/sh\n/bin/cat events.jsonl\nexit 0\n")?
    let (chmod_rc, _, _) = exec_run("/bin/chmod", ["+x", bin], "", 2000)?
    assert chmod_rc == 0
    for command_exit in [1, -1, 2] {
        let body = recovered.replace(r#""exit_code":1"#, f"\"exit_code\":{command_exit}") + completed
        fs_write_text(events, body)?
        let parsed = run_cli_bridge(route, req)?
        assert parsed.assistant_text == "Read sample.txt."
        assert parsed.usage.output_tokens == 15
    }
    for terminal in [r#"{"type":"turn.failed"}"#, r#"{"type":"error","message":"turn error"}"#,
        r#"{"type":"turn.completed","turn":{"status":"failed"}}"#, r#"{"type":"turn.completed","response":{"status":"failed"}}"#,
        r#"{"type":"turn.completed","exit_code":1}"#, "{invalid"] {
        fs_write_text(events, recovered + terminal)?
        assert run_cli_bridge(route, req).is_err()
    }
    fs_write_text(events, recovered + completed)?
    fs_write_text(bin, "#!/bin/sh\n/bin/cat events.jsonl\nexit 7\n")?
    match run_cli_bridge(route, req) {
        Ok(_) => assert false
        Err(e) => assert e.message == "cli_bridge_exit_code=7"
    }
}

test "Gemini replays ordered model parts and uses the original native function IDs" {
    let route = ModelRoute(name: "gemini", protocol: "gemini", provider: "google", model: "gemini-2.5-pro", base_url: "", api_key_env: "", billing_mode: "api_metered", cli_bin: "", max_tokens: 1024, timeout_ms: 5000)
    let parts = [r#"{"text": "private thought", "thought":true,"thoughtSignature":"first==" }"#,
        r#"{ "text":"Checking" }"#,
        r#"{"functionCall":{"name":"read","args": {"path":"sample.txt"}},"thought_signature":"second==" }"#,
        r#"{"thoughtSignature":"third==","functionCall":{"name":"search","id":"native-id","args":{"pattern":"sample"}}}"#]
    let raw_parts = "[" + str_join(parts, ",") + "]"
    let body = r#"{"candidates":[{"finishReason":"STOP","content":{"role":"model","parts":"# + raw_parts + "}}]}"
    let parsed = parse_adapter_response_body("gemini", "google", route.model, body, 200)?
    assert parsed.assistant_text == "Checking"
    assert parsed.tool_calls.len() == 2
    assert parsed.tool_calls[0].id == "call_2"
    assert parsed.tool_calls[1].id == "native-id"
    assert parsed.continuation == ["gemini_part:" + parts[0], "gemini_part:" + parts[1], "gemini_part:" + parts[2], "gemini_part:" + parts[3]]
    let mut req = sample_request([])
    req.messages = [req.messages[0],
        CanonicalMessage(role: "model", content: "RECONSTRUCTED_TEXT", tool_call_id: "", tool_calls: [
            ToolCall(id: "compacted-id", name: "read", input_json: "{}"), parsed.tool_calls[1]], continuation: parsed.continuation),
        CanonicalMessage(role: "tool", content: "sample body", tool_call_id: "compacted-id", tool_calls: [], continuation: []),
        CanonicalMessage(role: "tool", content: "found", tool_call_id: "native-id", tool_calls: [], continuation: [])]
    let replay = build_adapter_request_body(route, req)?
    assert json_valid(replay)
    assert replay.contains("\"role\":\"model\",\"parts\":" + raw_parts)
    assert not replay.contains("RECONSTRUCTED_TEXT")
    assert replay.contains(r#""functionResponse":{"name":"read","response":{"content":"sample body"}}"#)
    assert replay.contains(r#""functionResponse":{"name":"search","id":"native-id","response":{"content":"found"}}"#)
}

test "Responses cache key keeps the initial context stable across turns" {
    for protocol in ["openai_responses", "openai_codex"] {
        let mut route = ModelRoute(name: "responses", protocol: protocol, provider: "openai", model: "gpt-5", base_url: "", api_key_env: "", billing_mode: "api_metered", cli_bin: "", max_tokens: 1024, timeout_ms: 5000)
        let mut req = sample_request([])
        let initial = req.messages[0]
        req.messages = [initial]
        let key = json_get_str(build_adapter_request_body(route, req)?, "prompt_cache_key")?
        assert key.starts_with("mage-")
        assert key.len() == 37
        req.messages = sample_messages()
        req.messages.push(CanonicalMessage(role: "user", content: "Continue with the next task", tool_call_id: "", tool_calls: [], continuation: []))
        assert json_get_str(build_adapter_request_body(route, req)?, "prompt_cache_key")? == key
        route.model = "gpt-5-mini"
        assert json_get_str(build_adapter_request_body(route, req)?, "prompt_cache_key")? != key
        route.model = "gpt-5"
        req.workdir = "/tmp/other-session"
        assert json_get_str(build_adapter_request_body(route, req)?, "prompt_cache_key")? != key
        req.workdir = "."
        req.system_prompt = "Different system instructions"
        assert json_get_str(build_adapter_request_body(route, req)?, "prompt_cache_key")? != key
        req.system_prompt = "You are Mage."
        req.messages = [req.messages[3], initial]
        assert json_get_str(build_adapter_request_body(route, req)?, "prompt_cache_key")? != key
    }
}

test "Responses JSON requires unique item and call identities" {
    let first = r#"{"type":"function_call","id":"i1","call_id":"c1","name":"write","arguments":"{}"}"#
    let second = r#"{"type":"function_call","id":"i2","call_id":"c2","name":"write","arguments":"{}"}"#
    let prefix = r#"{"status":"completed","output":["# + first + ","
    let accepted = parse_adapter_response_body("openai_responses", "openai", "model", prefix + second + "]}", 100)?
    assert accepted.tool_calls.len() == 2
    assert accepted.tool_calls[1].id == "c2"
    for duplicate in [first, second.replace(r#""i2""#, r#""i1""#), second.replace(r#""c2""#, r#""c1""#), r#"{"type":"message","id":"i1","content":[]}"#] {
        assert parse_adapter_response_body("openai_responses", "openai", "model", prefix + duplicate + "]}", 100).is_err()
    }
}

test "Adapter JSON rejects effective ID collisions and duplicate keys outside tool payloads" {
    let responses = r#"{"type":"function_call","id":"a","call_id":"b","name":"write","arguments":"{}"}"#
    let chat = r#"{"id":"b","call_id":"b","function":{"name":"write","arguments":"{}"}}"#
    let anth = r#"{"type":"tool_use","id":"b","call_id":"b","name":"write","input":{"x":1,"x":2}}"#
    for proto in ["openai_responses", "openai_chat", "anthropic_messages"] {
        let call = if proto == "openai_responses" { responses } else if proto == "openai_chat" { chat } else { anth }
        let prefix = if proto == "openai_responses" { r#"{"status":"completed","output":["# } else if proto == "openai_chat" { r#"{"choices":[{"message":{"tool_calls":["# } else { r#"{"content":["# }
        let suffix = if proto == "openai_chat" { "]}}]}" } else { "]}" }
        let pair = if proto == "openai_responses" { r#""id":"a","call_id":"b""# } else { r#""id":"b","call_id":"b""# }
        let fallback = call.replace(pair, r#""id":"b""#)
        let anonymous = call.replace(pair + ",", "")
        let reserved = call.replace(pair, r#""call_id":"call_0""#)
        let distinct = fallback.replace(r#""id":"b""#, r#""id":"d""#)
        let accepted = parse_adapter_response_body(proto, "test", "model", prefix + call + "," + distinct + suffix, 100)?
        assert accepted.tool_calls[0].id == "b" and accepted.tool_calls[1].id == "d"
        let dup_key = if proto == "openai_responses" { call.replace(r#""id":"a""#, r#""id":"a","\u0069d":"a""#) } else { call.replace(r#""id":"b""#, r#""id":"b","\u0069d":"b""#) }
        for body in [prefix + call + "," + fallback + suffix, prefix + anonymous + "," + reserved + suffix, prefix + dup_key + suffix] {
            assert parse_adapter_response_body(proto, "test", "model", body, 100).is_err()
        }
        if proto != "openai_responses" {
            let mismatch = call.replace(r#""id":"b","call_id":"b""#, r#""id":"a","call_id":"b""#)
            assert parse_adapter_response_body(proto, "test", "model", prefix + mismatch + suffix, 100).is_err()
        }
    }
    for body in [r#"{"status":"completed","output":[],"output":[]}"#, r#"{"status":"completed","output":[{"type":"message","output_index":1,"content":[]}]}"#] {
        assert parse_adapter_response_body("openai_responses", "test", "model", body, 100).is_err()
    }
}

test "CLI and Codex reconcile nested completion and failure records before extracting output" {
    for provider in ["generic", "agy"] {
        let accepted = parse_adapter_response_body("cli_bridge", provider, "model", r#"{"output":{"type":"response.completed","text":"ok"}}"#, 100)?
        assert accepted.assistant_text == "ok"
        for body in [
            r#"{"item":{"type":"command.completed","exit_code":1},"output":{"status":"completed","output":[]}}"#,
            r#"{"type":"output.added","text":"CANARY"}"#,
            r#"{"object":"item.completed","text":"CANARY"}"#,
            r#"{"response":"a","response":"b"}"#
        ] {
            assert parse_adapter_response_body("cli_bridge", provider, "model", body, 100).is_err()
        }
    }
    let message = r#"{"type":"item.completed","item":{"type":"agent_message","id":"i","text":"ok"}}"# + "\n"
    for body in [
        message + r#"{"type":"turn.completed","turn":{"events":[{"type":"tool.cancelled"}]}}"#,
        message + r#"{"type":"turn.completed","turn":{"events":[{"type":"response.failed"}]}}"#,
        message + r#"{"type":"item.completed","item":{"id":"i","id":"j","type":"agent_message","text":"B"}}"# + "\n" + r#"{"type":"turn.completed"}"#
    ] {
        assert parse_codex_jsonl_result("codex", "model", body, 100).is_err()
    }
}

test "Chat and Anthropic JSON validate provider control fields but not tool payloads" {
    let chat_call = r#"{"id":"c","type":"function","function":{"name":"write","arguments":"{\"type\":\"error\",\"status\":\"failed\",\"ok\":false,\"error\":1}"}}"#
    let anth_call = r#"{"id":"c","type":"tool_use","name":"write","input":{"type":"error","status":"failed","ok":false,"error":1}}"#
    let chat = r#"{"choices":[{"finish_reason":"tool_calls","message":{"tool_calls":["# + chat_call + "]}}]}"
    let anth = r#"{"stop_reason":"tool_use","content":["# + anth_call + "]}"
    for proto in ["openai_chat", "anthropic_messages"] {
        let good = if proto == "openai_chat" { chat } else { anth }
        let parsed = parse_adapter_response_body(proto, "test", "model", good, 100)?
        assert parsed.tool_calls.len() == 1
        assert parsed.tool_calls[0].input_json.contains(r#""status":"failed""#)
        for marker in [r#""type":"error""#, r#""status":"failed""#, r#""status":"error""#, r#""status":"cancelled""#, r#""status":"canceled""#, r#""status":"incomplete""#, r#""is_error":true"#, r#""success":false"#, r#""ok":false"#, r#""error":false"#, r#""type":"response","type":"response""#, r#""status":"completed","status":"completed""#, r#""ok":true,"ok":true"#, r#""success":true,"success":true"#, r#""is_error":false,"is_error":false"#, r#""error":null,"error":null"#] {
            let root = good[..good.len() - 1] + "," + marker + "}"
            let provider = good[..good.len() - 1] + r#", "provider":{"# + marker + "}}"
            let nested = if proto == "openai_chat" { good.replace(r#"{"tool_calls""#, "{" + marker + r#", "tool_calls""#) } else { good.replace(r#"[{"id""#, "[{" + marker + r#", "id""#) }
            let choice = if proto == "openai_chat" { good.replace(r#"[{"finish_reason""#, "[{" + marker + r#", "finish_reason""#) } else { nested }
            for body in [root, provider, nested, choice] {
                assert json_valid(body)
                assert parse_adapter_response_body(proto, "test", "model", body, 100).is_err()
            }
        }
    }
}

test "Codex JSONL rejects completed item ID reuse and deeply nested failure markers" {
    let command = r#"{"type":"item.completed","item":{"type":"command_execution","id":"cmd","exit_code":0}}"# + "\n"
    let message = r#"{"type":"item.completed","item":{"type":"agent_message","id":"msg","text":"ok"}}"# + "\n"
    let finish = r#"{"type":"turn.completed","turn":{"response":{"item":{"status":"completed","ok":true,"error":null}}}}"#
    let accepted = parse_codex_jsonl_result("codex", "model", command + message + finish, 100)?
    assert accepted.assistant_text == "ok"
    let start_reuse = r#"{"type":"item.started","item_id":"cmd","item":{"type":"command_execution"}}"# + "\n"
    let update_reuse = start_reuse.replace("item.started", "item.updated")
    for reused in [message, command, message.replace(r#""msg""#, r#""cmd""#), start_reuse, update_reuse] {
        assert parse_codex_jsonl_result("codex", "model", command + message + reused + finish, 100) == Err("adapters: codex jsonl reuse of completed item id")
    }
    for marker in [r#""type":"response.failed""#, r#""type":"turn.pending""#, r#""status":"incomplete""#, r#""status":"in_progress""#, r#""is_error":true"#, r#""success":false"#, r#""ok":false"#, r#""error":{}"#] {
        for terminal in [r#"{"type":"turn.completed","turn":{"response":{"# + marker + "}}}", r#"{"type":"turn.completed","turn":{"response":[{"item":{"turn":{"# + marker + "}}}]}}"] {
            assert json_valid(terminal)
            assert parse_codex_jsonl_result("codex", "model", message + terminal, 100).is_err()
        }
    }
}

test "reported usage cost preserves zero and rounds scientific notation up exactly" {
    assert parse_reported_cost_micro_usd(r#"{"cost":1e-5}"#) == 10
    assert parse_reported_cost_micro_usd(r#"{"cost":2.5e-4}"#) == 250
    assert parse_reported_cost_micro_usd(r#"{"cost":1.2e-7}"#) == 1
    assert parse_reported_cost_micro_usd(r#"{"cost":"1.23E+1"}"#) == 12300000
    assert parse_reported_cost_micro_usd(r#"{"cost":0}"#) == 0
    assert parse_reported_cost_micro_usd(r#"{"cost":null}"#) == -1
    assert parse_reported_cost_micro_usd(r#"{"cost":"2e-"}"#) == -1
    assert parse_reported_cost_micro_usd(r#"{"cost":-1}"#) == -1
    assert parse_reported_cost_micro_usd(r#"{"cost":1e20}"#) == -1
    assert parse_reported_cost_micro_usd("{}") == -1

    let body = r#"{"choices":[{"finish_reason":"stop","message":{"content":"ok"}}]}"#
    let absent = parse_adapter_response_body("openrouter", "openrouter", "model", body, 100)?
    assert absent.reported_cost_micro_usd == -1
    assert parse_openai_response(body)?.reported_cost_micro_usd == -1
    let zero_body = body[..body.len() - 1] + r#","usage":{"cost":0}}"#
    let zero = parse_adapter_response_body("openrouter", "openrouter", "model", zero_body, 100)?
    assert zero.reported_cost_micro_usd == 0
    assert parse_openai_response(zero_body)?.reported_cost_micro_usd == 0

    let mut acc = openai_stream_acc_new()
    assert acc.reported_cost_micro_usd == -1
    let _ = openai_stream_acc_feed(mut acc, r#"{"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}],"usage":{"cost":2.5e-4}}"#)?
    assert acc.reported_cost_micro_usd == 250
    let _ = openai_stream_acc_feed(mut acc, r#"{"usage":{"cost":0}}"#)?
    let _ = openai_stream_acc_feed(mut acc, r#"{"usage":{"cost":null}}"#)?
    let response = openai_stream_acc_finish(acc, 10, 20, 30)?
    assert response.reported_cost_micro_usd == 0
}

test "Chat and Anthropic JSON allow only recognized finish reasons" {
    let chat = r#"{"choices":[{"message":{"content":"ok","tool_calls":[{"id":"c","function":{"name":"sample","arguments":"{}"}}]}}]}"#
    let anth = r#"{"content":[{"type":"text","text":"ok"},{"type":"tool_use","id":"c","name":"sample","input":{}}]}"#
    for reason in ["content_filter", "refusal", "error", "failed", "cancelled", "incomplete", "safety", "recitation", "blocklist", "prohibited_content", "unrecognized"] {
        let chat_bad = chat.replace(r#"{"message""#, "{\"finish_reason\":" + json_escape(reason) + r#", "message""#)
        let anth_bad = anth.replace(r#"{"content""#, "{\"stop_reason\":" + json_escape(reason) + r#", "content""#)
        assert json_valid(chat_bad) and json_valid(anth_bad)
        assert parse_adapter_response_body("openai_chat", "test", "model", chat_bad, 100).is_err()
        assert parse_adapter_response_body("anthropic_messages", "test", "model", anth_bad, 100).is_err()
        assert parse_openai_response(chat_bad).is_err()
        assert parse_anthropic_response(anth_bad).is_err()
    }
    let chat_ok = parse_adapter_response_body("openai_chat", "test", "model", chat, 100)?
    let anth_ok = parse_adapter_response_body("anthropic_messages", "test", "model", anth, 100)?
    assert chat_ok.tool_calls.len() == 1 and anth_ok.tool_calls.len() == 1
    assert chat_ok.assistant_text == "ok" and anth_ok.assistant_text == "ok"
}

test "Responses schema properties are separate from lifecycle fields" {
    let body = r#"{"status":"completed","tools":[{"type":"function","name":"sample","parameters":{"type":"object","properties":{"status":{"type":"string"},"error":{"type":"number"}}}}],"output":[{"type":"message","content":[{"type":"output_text","text":"ok"}]}]}"#
    let parsed = parse_adapter_response_body("openai_responses", "test", "model", body, 100)?
    assert parsed.assistant_text == "ok"
    for bad in [body.replace(r#""status":"completed""#, r#""status":"failed""#), body.replace(r#""type":"message""#, r#""type":"message","status":"failed""#)] {
        assert parse_adapter_response_body("openai_responses", "test", "model", bad, 100).is_err()
    }
}

test "Codex rejects nonzero command exits in turn collections" {
    let message = r#"{"type":"item.completed","item":{"type":"agent_message","text":"ok"}}"# + "\n"
    for key in ["events", "items"] {
        let finish = r#"{"type":"turn.completed","turn":{"# + json_escape(key) + r#":[{"type":"command_execution","exit_code":0}]}}"#
        let parsed = parse_codex_jsonl_result("codex", "model", message + finish, 100)?
        assert parsed.assistant_text == "ok"
        assert parse_codex_jsonl_result("codex", "model", message + finish.replace("exit_code\":0", "exit_code\":1"), 100).is_err()
    }
}

test "CLI reads nested summaries and checks failures outside actual tool data" {
    for provider in ["generic", "agy"] {
        let flat = r#"{"output":{"type":"response.completed","summary":"ok"}}"#
        let parsed = parse_adapter_response_body("cli_bridge", provider, "model", flat, 100)?
        assert parsed.assistant_text == "ok"
        for key in ["input", "arguments", "partial_json"] {
            let bad = flat[..flat.len() - 1] + "," + json_escape(key) + r#":[{"type":"command.completed","exit_code":1}]}"#
            assert parse_adapter_response_body("cli_bridge", provider, "model", bad, 100).is_err()
        }
        let tool = r#"{"content":[{"type":"tool_use","id":"c","name":"sample","input":{"status":"failed","error":1}}]}"#
        let accepted = parse_adapter_response_body("cli_bridge", provider, "model", tool, 100)?
        assert accepted.tool_calls.len() == 1
        assert accepted.tool_calls[0].input_json == r#"{"status":"failed","error":1}"#
    }
}

test "CLI propagates provider failures and only exempts schema parameters and actual tool data" {
    let chat = r#"{"choices":[{"finish_reason":"tool_calls","message":{"tool_calls":[{"id":"c","function":{"name":"sample","arguments":{"status":"failed","error":1}}}]}}],"summary":"ok"}"#
    let anth = r#"{"content":[{"type":"text","text":"ok"}],"stop_reason":"refusal","summary":"ok"}"#
    for provider in ["generic", "agy"] {
        let accepted = parse_adapter_response_body("cli_bridge", provider, "model", chat, 100)?
        assert accepted.tool_calls.len() == 1
        assert accepted.tool_calls[0].input_json == r#"{"status":"failed","error":1}"#
        for bad in [chat.replace("\"tool_calls\",\"message\"", "\"content_filter\",\"message\""), anth, r#"{"tools":[{"type":"command.completed","exit_code":1}],"text":"ok"}"#, r#"{"tools":[{"type":"function","events":[{"type":"command.completed","exit_code":1}]}],"text":"ok"}"#, r#"{"type":"tool_use","input":{"type":"command.completed","exit_code":1},"text":"ok"}"#] {
            assert parse_adapter_response_body("cli_bridge", provider, "model", bad, 100).is_err()
        }
        for good in [r#"{"output":{"assistant_text":"","summary":"ok"}}"#, r#"{"output":{"output":{"text":"ok"}}}"#, r#"{"tools":[{"type":"function","parameters":{"status":"failed","error":1}}],"text":"ok"}"#] {
            assert parse_adapter_response_body("cli_bridge", provider, "model", good, 100)?.assistant_text == "ok"
        }
    }
}

test "JSON validates nested events, native reasons, and CLI stream and schema boundaries" {
    let call = r#"{"type":"function_call","id":"i","call_id":"c","name":"write","arguments":"{}"}"#
    let completed = r#"{"status":"completed","output":["# + call + "]}"
    assert parse_adapter_response_body("openai_responses", "openai", "model", completed, 100)?.tool_calls.len() == 1
    for kind in ["response.failed", "response.incomplete", "response.cancelled", "response.refusal.done", "error"] {
        let bad = r#"{"events":[{"type":""# + kind + r#""}],"# + completed[1..]
        assert parse_adapter_response_body("openai_responses", "openai", "model", bad, 100).is_err()
    }
    let chat = r#"{"choices":[{"finish_reason":"tool_calls","native_finish_reason":"tool_use","message":{"tool_calls":[{"id":"c","function":{"name":"write","arguments":{"path":"a"}}}]}}]}"#
    for proto in ["openai_chat", "openrouter"] {
        assert parse_adapter_response_body(proto, proto, "model", chat, 100)?.tool_calls[0].input_json == r#"{"path":"a"}"#
        for reason in ["content_filter", "refusal", "length", "max_tokens", "failed", "unrecognized"] {
            assert parse_adapter_response_body(proto, proto, "model", chat.replace("tool_use", reason), 100).is_err()
        }
    }
    let start = r#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"c","name":"write","input":{}}}"#
    let delta = r#"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"exit_code\":1}"}}"#
    let stop = r#"{"type":"content_block_stop","index":0}"#
    let schema = r#"{"type":"object","properties":{"error":{"type":"string"},"status":{"type":"string"},"exit_code":{"type":"integer"}}}"#
    for provider in ["generic", "agy"] {
        let prefix = r#"{"summary":"ok","records":["#
        assert parse_adapter_response_body("cli_bridge", provider, "model", prefix + str_join([start, delta, stop], ",") + "]}", 100)?.assistant_text == "ok"
        for bad in [start, delta, str_join([start, delta.replace(r#""type":"input_json_delta""#, r#""type":"input_json_delta","exit_code":1""#), stop], ","), chat.replace(r#""finish_reason":"tool_calls""#, r#""finish_reason":"content_filter""#)] {
            assert parse_adapter_response_body("cli_bridge", provider, "model", prefix + bad + "]}", 100).is_err()
        }
        for tool in [r#"{"function":{"parameters":"# + schema + "}}", r#"{"parameters":"# + schema + "}", r#"{"input_schema":"# + schema + "}"] {
            let body = r#"{"summary":"ok","tools":["# + tool + "]}"
            assert parse_adapter_response_body("cli_bridge", provider, "model", body, 100)?.assistant_text == "ok"
            assert parse_adapter_response_body("cli_bridge", provider, "model", body.replace(r#""summary":"ok""#, r#""summary":"ok","extra":{"exit_code":2}""#), 100).is_err()
        }
    }
}

test "JSON validates incomplete_details, shadowed IDs, nested stops, CLI boundaries, and Gemini" {
    let call = r#"{"type":"function_call","id":"i","call_id":"c","name":"write","arguments":"{}"}"#
    assert parse_adapter_response_body("openai_responses", "openai", "model", r#"{"status":"completed","incomplete_details":null,"output":["# + call + "]}", 100)?.tool_calls.len() == 1
    assert parse_adapter_response_body("openai_responses", "openai", "model", r#"{"status":"completed","incomplete_details":{"reason":"content_filter"},"output":["# + call + "]}", 100).is_err()
    let dup_chat = r#"{"choices":[{"finish_reason":"tool_calls","message":{"tool_calls":[{"id":"c","call_id":"a","function":{"name":"write","arguments":"{}"}},{"id":"c","call_id":"b","function":{"name":"write","arguments":"{}"}}]}}]}"#
    assert parse_adapter_response_body("openai_chat", "openai", "model", dup_chat, 100).is_err()
    let dup_anth = r#"{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"c","call_id":"a","name":"write","input":{}},{"type":"tool_use","id":"c","call_id":"b","name":"write","input":{}}]}"#
    assert parse_adapter_response_body("anthropic_messages", "anthropic", "model", dup_anth, 100).is_err()
    let missing_chat = r#"{"choices":[{"finish_reason":"tool_calls","message":{"tool_calls":[{"id":"c","function":{"name":"write","arguments":"{}"}},{"id":"c"}]}}]}"#
    assert parse_adapter_response_body("openai_chat", "openai", "model", missing_chat, 100).is_err()
    let nested_filter = r#"{"choices":[{"finish_reason":"tool_calls","message":{"tool_calls":[{"id":"c","function":{"name":"write","arguments":"{}"}}],"extra":{"choices":[{"finish_reason":"content_filter"}]}}}]}"#
    assert parse_adapter_response_body("openai_chat", "openai", "model", nested_filter, 100).is_err()
    let nested_refusal = r#"{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"c","name":"write","input":{}}],"extra":{"stop_reason":"refusal"}}"#
    assert parse_adapter_response_body("anthropic_messages", "anthropic", "model", nested_refusal, 100).is_err()
    let schema = r#"{"type":"object","properties":{"status":{"type":"string"}}}"#
    for provider in ["generic", "agy"] {
        assert parse_adapter_response_body("cli_bridge", provider, "model", r#"{"summary":"ok","records":[{"schema":"# + schema + "}]}" , 100)?.assistant_text == "ok"
        assert parse_adapter_response_body("cli_bridge", provider, "model", r#"{"choices":[{"finish_reason":"stop","message":{"content":"ok"}}],"tools":[{"type":"function","function":{"name":"f","parameters":"# + schema + "}}]}", 100)?.assistant_text == "ok"
        assert parse_adapter_response_body("cli_bridge", provider, "model", r#"{"summary":"ok","events":[{"type":"function_call","name":"write","arguments":[{"type":"command.completed","exit_code":1}]}]}"#, 100).is_err()
        assert parse_adapter_response_body("cli_bridge", provider, "model", r#"{"summary":"ok","input":[{"type":"turn.completed","turn":{"status":"failed"}}]}"#, 100).is_err()
        assert parse_adapter_response_body("cli_bridge", provider, "model", r#"{"summary":"ok","response":{"status":"completed","incomplete_details":{"reason":"content_filter"}}}"#, 100).is_err()
    }
    let gem_dup = r#"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"functionCall":{"id":"c","name":"write","args":{"path":"a"}}},{"functionCall":{"id":"c","name":"write","args":{"path":"b"}}}]}}]}"#
    assert parse_adapter_response_body("gemini", "google", "model", gem_dup, 100).is_err()
    let gem_block = r#"{"promptFeedback":{"blockReason":"SAFETY"},"candidates":[{"finishReason":"STOP","content":{"parts":[{"functionCall":{"id":"c","name":"write","args":{"path":"a"}}}]}}]}"#
    assert parse_adapter_response_body("gemini", "google", "model", gem_block, 100).is_err()
}

test "provider JSON rejects invalid second tool inputs without releasing the first" {
    let chat = r#"{"choices":[{"finish_reason":"tool_calls","message":{"tool_calls":[{"id":"a","function":{"name":"write","arguments":{}}},{"id":"b","function":{"name":"write","arguments":{}}}]}}]}"#
    let responses = r#"{"status":"completed","output":[{"type":"function_call","id":"i","call_id":"a","name":"write","arguments":{}},{"type":"function_call","id":"j","call_id":"b","name":"write","arguments":{}}]}"#
    let anth = r#"{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"a","name":"write","input":{}},{"type":"tool_use","id":"b","name":"write","input":{}}]}"#
    let gem = r#"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"functionCall":{"id":"a","name":"write","args":{"error":"tool data"}}},{"functionCall":{"id":"b","name":"write","args":{}}}]}}]}"#
    for protocol in ["openai_chat", "openrouter", "openai_responses", "anthropic_messages", "gemini"] {
        let body = if protocol == "openai_responses" { responses } else if protocol == "anthropic_messages" { anth } else if protocol == "gemini" { gem } else { chat }
        let key = if protocol == "anthropic_messages" { "input" } else if protocol == "gemini" { "args" } else { "arguments" }
        let marker = f",\"{key}\":{{}}}}]"
        let target = if protocol == "openai_chat" or protocol == "openrouter" or protocol == "gemini" { f",\"{key}\":{{}}}}}}]" } else { marker }
        let valid = parse_adapter_response_body(protocol, "test", "model", body, 100)?
        assert valid.tool_calls.len() == 2
        assert body.contains(target)
        for payload in ["null", "[]", r#""[]""#, r#""{""#, ""] {
            let tail = target[marker.len()-2..]
            let replacement = if payload == "" { tail } else { f",\"{key}\":{payload}{tail}" }
            match parse_adapter_response_body(protocol, "test", "model", body.replace(target, replacement), 100) {
                Ok(result) { assert result.stop_reason == "length" and result.tool_calls.len() == 0 }
                Err(_) {}
            }
        }
    }
    assert parse_adapter_response_body("openai_chat", "test", "model", chat.replace(r#""id":"b""#, r#""id":"b","call_id":"x""#), 100).is_err()
    assert parse_adapter_response_body("anthropic_messages", "test", "model", anth.replace(r#""id":"b""#, r#""id":"b","call_id":"x""#), 100).is_err()
    for protocol in ["openai_chat", "openrouter"] {
        assert parse_adapter_response_body(protocol, "test", "model", chat.replace("]}}]}", r#"]}},{"finish_reason":"length","message":{"content":"cut"}}]}"#), 100).is_err()
        assert parse_adapter_response_body(protocol, "test", "model", chat.replace(r#""message":{"tool_calls""#, r#""message":{"extra":{"finish_reason":"length"},"tool_calls""#), 100).is_err()
    }
    assert parse_adapter_response_body("anthropic_messages", "test", "model", anth.replace(r#""content":["#, r#""extra":{"stop_reason":"max_tokens"},"content":["#), 100).is_err()
    assert parse_adapter_response_body("gemini", "test", "model", gem.replace("STOP", "SAFETY"), 100).is_err()
    for provider in ["generic", "agy"] {
        let baseline = r#"{"summary":"ok","records":[{"candidates":[{"finishReason":"STOP","content":{"parts":[{"functionCall":{"name":"write","args":{"error":"tool data"}}}]}}]}]}"#
        assert parse_adapter_response_body("cli_bridge", provider, "model", baseline, 100)?.assistant_text == "ok"
        assert parse_adapter_response_body("cli_bridge", provider, "model", baseline.replace("STOP", "SAFETY"), 100).is_err()
        assert parse_adapter_response_body("cli_bridge", provider, "model", baseline.replace(r#"{"candidates""#, r#"{"promptFeedback":{"blockReason":"SAFETY"},"candidates""#), 100).is_err()
        assert parse_adapter_response_body("cli_bridge", provider, "model", r#"{"summary":"ok","records":[{"type":"function_call","name":"write","arguments":"[]"}]}"#, 100).is_err()
    }
}

test "nested provider termination markers block native and wrapped output while tool arguments stay opaque" {
    let opaque = r#"{"error":"tool data","status":"failed","ok":false,"type":"response.incomplete","incomplete_details":true,"promptFeedback":{"blockReason":"SAFETY"},"candidates":[{"finishReason":"MAX_TOKENS","safetyRatings":[{"blocked":true}]}]}"#
    let gemini = r#""candidates":[{"finishReason":"STOP","content":{"parts":[{"functionCall":{"name":"write","args":"# + opaque + "}}]}}]"
    let chat = r#""choices":[{"finish_reason":"tool_calls","message":{"tool_calls":[{"id":"c","function":{"name":"write","arguments":"# + opaque + "}}]}}]"
    let anth = r#""stop_reason":"tool_use","content":[{"type":"tool_use","call_id":"c","name":"write","input":"# + opaque + "}]"
    let codex_start = "{\"type\":\"turn.started\"}\n{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"id\":\"i\",\"text\":\"ok\"}}\n"
    for marker in [r#""incomplete_details":{"reason":"content_filter"}"#, r#""incomplete_details":{"reason":"max_output_tokens"}"#, r#""incomplete_details":false"#, r#""incomplete_details":"blocked""#, r#""incomplete_details":[]"#] {
        for protocol in ["openai_chat", "anthropic_messages"] {
            let output = if protocol == "openai_chat" { chat } else { anth }
            assert parse_adapter_response_body(protocol, "test", "model", "{" + output + r#","records":[{"response":{"# + marker + "}}]}", 100).is_err()
            assert parse_adapter_response_body(protocol, "test", "model", "{" + output + r#","records":[{"incomplete_details":null}]}"#, 100)?.tool_calls.len() == 1
        }
    }
    let clean = r#""records":[{"incomplete_details":null,"promptFeedback":{"blockReason":"BLOCK_REASON_UNSPECIFIED"},"candidates":[{"safetyRatings":[{"blocked":false}]}]}]"#
    for protocol in ["openai_chat", "anthropic_messages"] {
        let output = if protocol == "openai_chat" { chat } else { anth }
        assert parse_adapter_response_body(protocol, "test", "model", "{" + output + "," + clean + "}", 100)?.tool_calls[0].input_json == opaque
    }
    assert parse_adapter_response_body("gemini", "test", "model", "{" + gemini + "," + clean + "}", 100)?.tool_calls.len() == 1
    assert parse_adapter_response_body("cli_bridge", "codex", "model", codex_start + r#"{"type":"turn.completed","# + clean + "}", 100)?.assistant_text == "ok"
    for marker in [r#""incomplete_details":{}"#, r#""promptFeedback":{"blockReason":"SAFETY"}"#, r#""promptFeedback":{"blockReason":""}"#, r#""candidates":[{"finishReason":"STOP","safetyRatings":[{"blocked":true}]}]"#, r#""candidates":[{"finishReason":"MAX_TOKENS"}]"#, r#""candidates":[{"finishReason":"SAFETY"}]"#, r#""candidates":[{"finishReason":"RECITATION"}]"#, r#""candidates":[{"finishReason":"BLOCKLIST"}]"#, r#""candidates":[{"finishReason":"PROHIBITED_CONTENT"}]"#, r#""candidates":[{"finishReason":"SPII"}]"#] {
        let nested = r#""records":[{"response":{"# + marker + "}}]"
        for protocol in ["openai_chat", "anthropic_messages"] {
            let output = if protocol == "openai_chat" { chat } else { anth }
            assert parse_adapter_response_body(protocol, "test", "model", "{" + output + "," + marker + "}", 100).is_err()
            assert parse_adapter_response_body(protocol, "test", "model", "{" + output + "," + nested + "}", 100).is_err()
        }
        assert parse_adapter_response_body("gemini", "test", "model", "{" + gemini + "," + nested + "}", 100).is_err()
        assert parse_adapter_response_body("cli_bridge", "codex", "model", codex_start + r#"{"type":"turn.completed","# + nested + "}", 100).is_err()
        for provider in ["generic", "agy", "claude", "gemini"] {
            assert parse_adapter_response_body("cli_bridge", provider, "model", r#"{"output":{"# + chat + "}," + nested + "}", 100).is_err()
            assert parse_adapter_response_body("cli_bridge", provider, "model", r#"{"output":{"# + chat + "}," + clean + "}", 100)?.tool_calls.len() == 1
        }
    }
}

test "native Gemini rejects contradictory failure signals at every envelope level" {
    let call = r#""candidates":[{"finishReason":"STOP","content":{"parts":[{"functionCall":{"name":"write","args":{"status":"incomplete","type":"response.incomplete","success":false,"error":"tool data"}}}]}}]"#
    for marker in [r#""status":"incomplete""#, r#""status":"failed""#, r#""type":"response.incomplete""#, r#""is_error":true"#, r#""ok":false"#, r#""success":false"#, r#""error":{}"#] {
        assert parse_adapter_response_body("gemini", "test", "model", "{" + call + "," + marker + "}", 100).is_err()
        assert parse_adapter_response_body("gemini", "test", "model", "{" + call + r#","records":[{"response":{"# + marker + "}}]}", 100).is_err()
    }
    let clean = r#","status":"completed","type":"response.completed","error":null,"ok":true,"success":true}"#
    let result = parse_adapter_response_body("gemini", "test", "model", "{" + call + clean, 100)?
    assert result.tool_calls.len() == 1
    assert result.tool_calls[0].input_json.contains(r#""type":"response.incomplete""#)
}

test "JSON routes reject foreign termination markers while preserving tool data" {
    let data = r#"{"stop_reason":"max_tokens","finish_reason":"length","finishReason":"SAFETY","refusal":{"reason":"argument"},"incomplete_details":true}"#
    let chat = r#"{"choices":[{"finish_reason":"tool_calls","message":{"tool_calls":[{"id":"c","function":{"name":"write","arguments":"# + data + "}}]}}]}"
    let anth = r#"{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"c","name":"write","input":"# + data + "}]}"
    let gemini = r#"{"tools":[{"functionDeclarations":[{"name":"write","parameters":{"properties":"# + data + r#"}}]}],"candidates":[{"finishReason":"STOP","content":{"parts":[{"functionCall":{"name":"write","args":"# + data + "}}]}}]}"
    let responses = r#"{"status":"completed","output":[{"type":"function_call","call_id":"c","name":"write","arguments":"# + json_escape(data) + "}]}"
    for route in [("openai_chat", chat), ("anthropic_messages", anth), ("gemini", gemini), ("openai_responses", responses)] {
        let (protocol, body) = route
        let parsed = parse_adapter_response_body(protocol, "test", "model", body, 100)?
        assert parsed.tool_calls.len() == 1 and parsed.tool_calls[0].input_json == data
        let prefix = body[..body.len() - 1] + r#","records":[{"#
        for marker in [r#""stop_reason":"max_tokens""#, r#""finish_reason":"length""#, r#""finish_reason":"unexpected""#, r#""finishReason":"MAX_TOKENS""#, r#""promptFeedback":{"blockReason":"SAFETY"}"#, r#""safetyRatings":[{"blocked":true}]"#, r#""type":"response.refusal.done""#, r#""status":"failed""#, r#""status":"incomplete""#, r#""incomplete_details":{}"#] {
            assert parse_adapter_response_body(protocol, "test", "model", prefix + marker + "}]}", 100).is_err()
        }
        let clean = prefix + r#""refusal":null},{"refusal":""},{"refusal":{ }},{"refusal":[ ]},{"finishReason":"STOP"}]}"#
        assert parse_adapter_response_body(protocol, "test", "model", clean, 100)?.tool_calls[0].input_json == data
    }
    let mixed_chat = chat[..chat.len() - 1] + r#","stop_reason":"max_tokens"}"#
    let mixed_anth = anth[..anth.len() - 1] + r#","choices":[{"finish_reason":"length"}]}"#
    assert parse_adapter_response_body("openai_chat", "test", "model", mixed_chat, 100).is_err()
    assert parse_adapter_response_body("anthropic_messages", "test", "model", mixed_anth, 100).is_err()
    assert parse_openai_response(mixed_chat).is_err()
    assert parse_anthropic_response(mixed_anth).is_err()
    let nested_candidate = gemini[..gemini.len() - 1] + r#","records":{"candidates":{"finishReason":"MAX_TOKENS"}}}"#
    assert parse_adapter_response_body("gemini", "test", "model", nested_candidate, 100).is_err()
    let native_limit = gemini.replace(r#""finishReason":"STOP""#, r#""finishReason":"MAX_TOKENS""#)
    assert parse_adapter_response_body("gemini", "test", "model", native_limit, 100)?.stop_reason == "length"
}

test "CLI bridges reject explicit refusal outside tool arguments" {
    let args = r#"{"refusal":["tool data"],"finishReason":"MAX_TOKENS","stop_reason":"max_tokens"}"#
    let output = r#"{"output":{"choices":[{"finish_reason":"tool_calls","message":{"tool_calls":[{"id":"c","function":{"name":"write","arguments":"# + args + "}}]}}]}}"
    for provider in ["generic", "agy", "claude", "gemini"] {
        assert parse_adapter_response_body("cli_bridge", provider, "model", output, 100)?.tool_calls[0].input_json == args
        let prefix = output[..output.len() - 1] + r#","records":[{"response":{"refusal":"#
        for refusal in [r#""denied""#, r#"{"reason":"denied"}"#, r#"["denied"]"#] {
            assert parse_adapter_response_body("cli_bridge", provider, "model", prefix + refusal + "}}]}", 100).is_err()
        }
    }
}

priv fn make_test_route(proto: str, prov: str, model: str, url: str) -> ModelRoute {
    return ModelRoute(
        name: "r",
        protocol: proto,
        provider: prov,
        model: model,
        base_url: url,
        api_key_env: "TEST_KEY",
        billing_mode: "metered",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 30000
    )
}

test "adapters omit tools and tool_choice when req.tools is empty across all protocols" {
    let empty_tools: [CanonicalToolSpec] = []
    let empty_req = TurnRequest(
        system_prompt: "Return JSON verdict only.",
        messages: [CanonicalMessage(role: "user", content: "diff", tool_call_id: "", tool_calls: [], continuation: [])],
        tools: empty_tools,
        max_tokens: 2048,
        timeout_ms: 30000,
        stream: false,
        provider_ignore: [],
        workdir: "."
    )
    let r_or = make_test_route("openrouter", "openrouter", "deepseek/deepseek-v4.1-flash-1214", "https://openrouter.ai/api/v1/chat/completions")
    let b_or = build_adapter_request_body(r_or, empty_req)?
    assert not b_or.contains("\"tools\"")
    assert not b_or.contains("\"tool_choice\"")

    let r_oa = make_test_route("openai_chat", "openai", "gpt-5", "https://api.openai.com/v1/chat/completions")
    let b_oa = build_adapter_request_body(r_oa, empty_req)?
    assert not b_oa.contains("\"tools\"")
    assert not b_oa.contains("\"tool_choice\"")

    let r_resp = make_test_route("openai_responses", "openai", "gpt-5", "https://api.openai.com/v1/responses")
    let b_resp = build_adapter_request_body(r_resp, empty_req)?
    assert not b_resp.contains("\"tools\"")

    let r_an = make_test_route("anthropic_messages", "anthropic", "claude-sonnet-4-5", "https://api.anthropic.com/v1/messages")
    let b_an = build_adapter_request_body(r_an, empty_req)?
    assert not b_an.contains("\"tools\"")

    let r_gm = make_test_route("gemini", "google", "gemini-2.5-pro", "https://generativelanguage.googleapis.com/v1beta")
    let b_gm = build_adapter_request_body(r_gm, empty_req)?
    assert not b_gm.contains("\"tools\"")

    let full_req = TurnRequest(
        system_prompt: "Code.",
        messages: [CanonicalMessage(role: "user", content: "hi", tool_call_id: "", tool_calls: [], continuation: [])],
        tools: canonical_tool_specs(),
        max_tokens: 2048,
        timeout_ms: 30000,
        stream: false,
        provider_ignore: [],
        workdir: "."
    )
    let b_full = build_adapter_request_body(r_or, full_req)?
    assert b_full.contains("\"tools\"")
    assert b_full.contains("\"tool_choice\":\"auto\"")
}
