import std/http as http
import ../src/config
import ../src/provider
import ../src/adapters

priv fn stream_messages() -> [CanonicalMessage] {
    return [
        CanonicalMessage(role: "user", content: "Stream please", tool_call_id: "", tool_calls: [], continuation: [])
    ]
}

priv fn stream_request(streaming: bool) -> TurnRequest {
    return TurnRequest(
        system_prompt: "You are Mage.",
        messages: stream_messages(),
        tools: [],
        max_tokens: 1024,
        timeout_ms: 15000,
        stream: streaming,
        provider_ignore: [],
        workdir: "."
    )
}

priv fn stream_route(proto: str, provider_name: str, base_url: str) -> ModelRoute {
    return ModelRoute(
        name: "r",
        protocol: proto,
        provider: provider_name,
        model: "gpt-4.1",
        base_url: base_url,
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 15000
    )
}

priv fn uninit_result() -> Result<TurnResult, ProviderError> {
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

priv fn mock_sse_server(srv: i64, mode: str, report_ch: chan<str>) needs { net, async, clock } {
    let conn = match http_accept(srv) {
        Ok(c) => c
        Err(_) => return
    }
    let accept_hdr = http_req_header(conn, "accept")
    let body = http_req_body(conn)
    let saw_stream_true = body.contains("\"stream\":true")
    if mode == "chat_sse" {
        let _ = http_stream_start(conn, 200, "text/event-stream")
        sleep_ms(120)
        let _ = http_stream_write(conn, "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"Hel\"}}]}\n\n")
        sleep_ms(40)
        let _ = http_stream_write(conn, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"lo world\"}}]}\n\n")
        sleep_ms(40)
        let _ = http_stream_write(conn, "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}\n\n")
        let _ = http_stream_write(conn, "data: [DONE]\n\n")
        http_stream_end(conn)
    } else if mode == "anthropic_sse" {
        let _ = http_stream_start(conn, 200, "text/event-stream")
        sleep_ms(150)
        let _ = http_stream_write(conn, "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":90,\"cache_read_input_tokens\":30}}}\n\n")
        let _ = http_stream_write(conn, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n")
        sleep_ms(60)
        let _ = http_stream_write(conn, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"claude streamed\"}}\n\n")
        sleep_ms(60)
        let _ = http_stream_write(conn, "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":25}}\n\n")
        let _ = http_stream_write(conn, "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
        http_stream_end(conn)
    } else if mode == "chat_json" {
        let json_resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"json fallback\"}}],\"usage\":{\"prompt_tokens\":50,\"completion_tokens\":10}}"
        let _ = http_respond(conn, 200, "application/json", json_resp)
    } else {
        let _ = http_respond(conn, 429, "application/json", "{\"error\":{\"message\":\"slow down\"}}")
    }
    send(report_ch, f"accept={accept_hdr} stream_true={saw_stream_true}")
}

test "adapters stream payloads emit stream true for chat openrouter anthropic and responses" {
    let chat_body = build_adapter_request_body(stream_route("openai_chat", "openai", "http://127.0.0.1:9/v1/chat/completions"), stream_request(true))?
    assert json_valid(chat_body)
    assert chat_body.contains("\"stream\":true,\"stream_options\":{\"include_usage\":true}")
    assert not chat_body.contains("\"stream\":false")

    let or_body = build_adapter_request_body(stream_route("openrouter", "openrouter", "http://127.0.0.1:9/v1/chat/completions"), stream_request(true))?
    assert json_valid(or_body)
    assert or_body.contains("\"stream\":true,\"stream_options\":{\"include_usage\":true}")
    assert not or_body.contains("\"stream\":false")

    let plain_chat = build_adapter_request_body(stream_route("openai_chat", "openai", "http://127.0.0.1:9/v1/chat/completions"), stream_request(false))?
    assert not plain_chat.contains("\"stream\"")

    let anth_body = build_adapter_request_body(stream_route("anthropic_messages", "anthropic", "http://127.0.0.1:9/v1/messages"), stream_request(true))?
    assert json_valid(anth_body)
    assert anth_body.contains("\"stream\":true")
    assert not anth_body.contains("stream_options")

    let anth_plain = build_adapter_request_body(stream_route("anthropic_messages", "anthropic", "http://127.0.0.1:9/v1/messages"), stream_request(false))?
    assert not anth_plain.contains("\"stream\"")

    let resp_body = build_adapter_request_body(stream_route("openai_responses", "openai", "http://127.0.0.1:9/v1/responses"), stream_request(true))?
    assert json_valid(resp_body)
    assert resp_body.contains("\"stream\":true")
    assert not resp_body.contains("\"stream\":false")

    let resp_plain = build_adapter_request_body(stream_route("openai_responses", "openai", "http://127.0.0.1:9/v1/responses"), stream_request(false))?
    assert not resp_plain.contains("\"stream\"")
}

test "adapters call_http_adapter streams openai chat SSE with real ttft and was_streamed" with net, fake_clock(1000), async {
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = stream_route("openai_chat", "openai", f"http://127.0.0.1:{port}/v1/chat/completions")
    let req = stream_request(true)
    let payload = build_adapter_request_body(route, req)?
    let mut res = uninit_result()
    scope {
        spawn mock_sse_server(srv, "chat_sse", ch)
        let t0 = now_ms()
        res = call_http_adapter(route, req, "", payload, 15000, t0)
    }
    let rep = recv(ch)
    let r = res?
    assert r.was_streamed
    assert r.protocol == "openai_chat"
    assert r.http_status == 200
    assert r.stop_reason == "stop"
    assert r.assistant_text == "Hello world"
    assert r.usage.input_tokens == 100
    assert r.usage.output_tokens == 20
    assert r.ttft_ms >= 0
    assert r.ttft_ms <= r.total_ms
    assert rep.contains("accept=text/event-stream, application/json")
    assert rep.contains("stream_true=true")
}

test "adapters call_http_adapter streams anthropic SSE with real ttft and was_streamed" with net, fake_clock(2000), async {
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = stream_route("anthropic_messages", "anthropic", f"http://127.0.0.1:{port}/v1/messages")
    let req = stream_request(true)
    let payload = build_adapter_request_body(route, req)?
    let mut res = uninit_result()
    scope {
        spawn mock_sse_server(srv, "anthropic_sse", ch)
        let t0 = now_ms()
        res = call_http_adapter(route, req, "", payload, 15000, t0)
    }
    let rep = recv(ch)
    let r = res?
    assert r.was_streamed
    assert r.protocol == "anthropic_messages"
    assert r.http_status == 200
    assert r.stop_reason == "end_turn"
    assert r.assistant_text == "claude streamed"
    assert r.usage.input_tokens == 90
    assert r.usage.cache_read_tokens == 30
    assert r.usage.output_tokens == 25
    assert r.ttft_ms >= 0
    assert r.ttft_ms <= r.total_ms
    assert rep.contains("accept=text/event-stream, application/json")
    assert rep.contains("stream_true=true")
}

test "adapters call_http_adapter falls back to json body when content type is not sse" with net, fake_clock(3000), async {
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = stream_route("openai_chat", "openai", f"http://127.0.0.1:{port}/v1/chat/completions")
    let req = stream_request(true)
    let payload = build_adapter_request_body(route, req)?
    let mut res = uninit_result()
    scope {
        spawn mock_sse_server(srv, "chat_json", ch)
        let t0 = now_ms()
        res = call_http_adapter(route, req, "", payload, 15000, t0)
    }
    let rep = recv(ch)
    let r = res?
    assert not r.was_streamed
    assert r.assistant_text == "json fallback"
    assert r.usage.input_tokens == 50
    assert r.usage.output_tokens == 10
    assert r.http_status == 200
    assert rep.contains("stream_true=true")
}

test "adapters call_http_adapter returns Err with http status for non 200 sse requests" with net, fake_clock(4000), async {
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = stream_route("openai_chat", "openai", f"http://127.0.0.1:{port}/v1/chat/completions")
    let req = stream_request(true)
    let payload = build_adapter_request_body(route, req)?
    let mut res = uninit_result()
    scope {
        spawn mock_sse_server(srv, "err429", ch)
        let t0 = now_ms()
        res = call_http_adapter(route, req, "", payload, 15000, t0)
    }
    let _rep = recv(ch)
    match res {
        Ok(_) {
            assert false
        }
        Err(e) {
            assert e.http_status == 429
            assert e.kind == "retryable_rate_limit"
            assert e.message.contains("slow down")
        }
    }
}
