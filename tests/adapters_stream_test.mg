import std/http as http
import ../src/config
import ../src/provider
import ../src/adapters
import ../src/tools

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
        let _ = http_stream_write(conn, "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n")
        let _ = http_stream_write(conn, "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":25}}\n\n")
        let _ = http_stream_write(conn, "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
        http_stream_end(conn)
    } else if mode.starts_with("responses_wire:") {
        let _ = http_stream_start(conn, 200, "text/event-stream")
        for event in mode[15..].split("\n\n") {
            if event != "" {
                let _ = http_stream_write(conn, event + "\n\n")
            }
        }
        http_stream_end(conn)
    } else if mode.starts_with("responses_item_") {
        let status = mode[15..]
        let body = r#"{"type":"response.completed","response":{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"CANARY_TEXT"}]},{"type":"function_call","call_id":"call_1","name":"write","arguments":"{}","status":""# + status + "\"}]}}"
        let _ = http_stream_start(conn, 200, "text/event-stream")
        let _ = http_stream_write(conn, "event: response.in_progress\ndata: " + r#"{"type":"response.in_progress","response":{"status":"in_progress"}}"# + "\n\n")
        let _ = http_stream_write(conn, "event: response.completed\ndata: " + body + "\n\n")
        http_stream_end(conn)
    } else if mode == "responses_bad" or mode == "chat_bad" or mode == "anthropic_bad" or mode == "chat_malformed" {
        let _ = http_stream_start(conn, 200, "text/event-stream")
        if mode == "responses_bad" {
            let _ = http_stream_write(conn, "event: response.completed\ndata: " + r#"{"type":"response.completed","response":{"status":"completed","error":"   ","output":[{"type":"function_call","call_id":"call_1","name":"write","arguments":"{}"}]}}"# + "\n\n")
        } else if mode == "anthropic_bad" {
            let _ = http_stream_write(conn, "event: message_start\ndata: " + r#"{"type":"message_start","message":{"error":false,"usage":{"input_tokens":1}}}"# + "\n\nevent: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
        } else {
            let _ = http_stream_write(conn, "data: " + r#"{"choices":[{"delta":{"content":"partial"},"finish_reason":"stop"}]}"# + "\n\n")
            if mode == "chat_malformed" {
                let _ = http_stream_write(conn, "data: " + r#"{"choices":[{"text":"CANARY_SECRET"# + "\n\n")
            } else {
                let _ = http_stream_write(conn, "data: " + r#"{"choices":[],"error":""}"# + "\n\n")
            }
            let _ = http_stream_write(conn, "data: [DONE]\n\n")
        }
        http_stream_end(conn)
    } else if mode == "chat_json" {
        let json_resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"json fallback\"}}],\"usage\":{\"prompt_tokens\":50,\"completion_tokens\":10}}"
        let _ = http_respond(conn, 200, "application/json", json_resp)
    } else {
        let _ = http_respond(conn, 429, "application/json", "{\"error\":{\"message\":\"slow down\"}}")
    }
    send(report_ch, f"accept={accept_hdr} stream_true={saw_stream_true}")
}

priv fn ka_c_server_source() -> str {
    return "#include <arpa/inet.h>\n#include <netinet/in.h>\n#include <stdio.h>\n#include <stdlib.h>\n#include <string.h>\n#include <sys/socket.h>\n#include <sys/time.h>\n#include <unistd.h>\nstatic int rd_req(int c, char *buf, int cap, int *have) {\n  for (;;) {\n    buf[*have] = 0;\n    char *sep = strstr(buf, \"\\r\\n\\r\\n\");\n    if (sep) {\n      int hlen = (int)(sep - buf) + 4;\n      int cl = 0;\n      char *p = buf;\n      while (p < sep) {\n        if (strncasecmp(p, \"content-length:\", 15) == 0) cl = atoi(p + 15);\n        char *nl = strstr(p, \"\\r\\n\");\n        if (!nl || nl >= sep) break;\n        p = nl + 2;\n      }\n      while (*have < hlen + cl && *have < cap - 1) {\n        ssize_t n = recv(c, buf + *have, (size_t)(cap - 1 - *have), 0);\n        if (n <= 0) return 0;\n        *have += (int)n;\n      }\n      int rem = *have - (hlen + cl);\n      if (rem > 0) memmove(buf, buf + hlen + cl, (size_t)rem);\n      *have = rem > 0 ? rem : 0;\n      return 1;\n    }\n    if (*have >= cap - 1) return 0;\n    ssize_t n = recv(c, buf + *have, (size_t)(cap - 1 - *have), 0);\n    if (n <= 0) return 0;\n    *have += (int)n;\n  }\n}\nint main(int argc, char **argv) {\n  if (argc < 3) return 1;\n  int s = socket(AF_INET, SOCK_STREAM, 0);\n  int one = 1; setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));\n  struct sockaddr_in a; memset(&a, 0, sizeof(a));\n  a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK); a.sin_port = 0;\n  if (bind(s, (struct sockaddr *)&a, sizeof(a)) != 0) return 2;\n  socklen_t al = sizeof(a); getsockname(s, (struct sockaddr *)&a, &al);\n  if (listen(s, 4) != 0) return 3;\n  struct timeval tv; tv.tv_sec = 35; tv.tv_usec = 0;\n  setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));\n  FILE *pf = fopen(argv[1], \"w\"); fprintf(pf, \"%d\", ntohs(a.sin_port)); fclose(pf);\n  const char *ev1 = \"data: {\\\"choices\\\":[{\\\"index\\\":0,\\\"delta\\\":{\\\"role\\\":\\\"assistant\\\",\\\"content\\\":\\\"reuse\\\"}}]}\\n\\n\";\n  const char *ev2 = \"data: {\\\"choices\\\":[{\\\"index\\\":0,\\\"delta\\\":{\\\"content\\\":\\\"d\\\"},\\\"finish_reason\\\":\\\"stop\\\"}],\\\"usage\\\":{\\\"prompt_tokens\\\":11,\\\"completion_tokens\\\":4}}\\n\\n\";\n  const char *evd = \"data: [DONE]\\n\\n\";\n  char resp[2048];\n  int rlen = snprintf(resp, sizeof(resp), \"HTTP/1.1 200 OK\\r\\nContent-Type: text/event-stream\\r\\nTransfer-Encoding: chunked\\r\\nConnection: keep-alive\\r\\n\\r\\n%zx\\r\\n%s\\r\\n%zx\\r\\n%s\\r\\n%zx\\r\\n%s\\r\\n0\\r\\n\\r\\n\", strlen(ev1), ev1, strlen(ev2), ev2, strlen(evd), evd);\n  int accepts = 0, reqs = 0;\n  char buf[16384];\n  while (reqs < 2 && accepts < 4) {\n    int c = accept(s, NULL, NULL);\n    if (c < 0) break;\n    accepts++;\n    setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));\n    int have = 0;\n    while (reqs < 2 && rd_req(c, buf, (int)sizeof(buf), &have)) {\n      reqs++;\n      if (send(c, resp, (size_t)rlen, 0) != rlen) break;\n    }\n    close(c);\n  }\n  close(s);\n  FILE *rf = fopen(argv[2], \"w\"); fprintf(rf, \"accepts=%d requests=%d\", accepts, reqs); fclose(rf);\n  return 0;\n}\n"
}

priv fn ka_client_probe_mg(port: i64) -> str {
    return f"import ./src/config\nimport ./src/provider\nimport ./src/adapters\nfn main() needs {{ net, clock, io }} {{\n    let route = ModelRoute(name: \"r\", protocol: \"openai_chat\", provider: \"openai\", model: \"gpt-4.1\", base_url: \"http://127.0.0.1:{port}/v1/chat/completions\", api_key_env: \"\", billing_mode: \"api_metered\", cli_bin: \"\", max_tokens: 4096, timeout_ms: 10000)\n    let req = TurnRequest(system_prompt: \"hi\", messages: [CanonicalMessage(role: \"user\", content: \"hi\", tool_call_id: \"\", tool_calls: [], continuation: [])], tools: [], max_tokens: 256, timeout_ms: 10000, stream: true, provider_ignore: [], workdir: \".\")\n    let payload = build_adapter_request_body(route, req).unwrap_or(\"{{}}\")\n    let r1 = call_http_adapter(route, req, \"\", payload, 10000, now_ms())\n    let r2 = call_http_adapter(route, req, \"\", payload, 10000, now_ms())\n    match r1 {{\n        Ok(a) => match r2 {{\n            Ok(b) => print(f\"OK:{{a.was_streamed}}:{{a.assistant_text}}:{{b.was_streamed}}:{{b.assistant_text}}\")\n            Err(e) => print(f\"ERR2:{{e.message}}\")\n        }}\n        Err(e) => print(f\"ERR1:{{e.message}}\")\n    }}\n}}\n"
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

test "adapters call_http_adapter reuses keep-alive TCP socket across consecutive SSE turns" with net, fs, exec, env, rand, fake_clock(2500) {
    let tag = f"{rand_u64()}"
    let scratch = f"/tmp/mage_ka_work_{tag}"
    fs_mkdir_all(scratch)?
    defer {
        let _ = exec_run("rm", ["-rf", scratch], "", 5000)
    }
    let (copy_rc, _, _) = exec_run("cp", ["-R", "src", scratch + "/src"], "", 5000)?
    assert copy_rc == 0
    let srv_c = scratch + "/server.c"
    let srv_bin = scratch + "/server"
    let port_file = scratch + "/port.txt"
    let rep_file = scratch + "/report.txt"
    let cli_mg = scratch + "/client.mg"
    let cli_bin = scratch + "/client"
    fs_write_text(srv_c, ka_c_server_source())?
    let (cc_rc, _, _) = exec_run_ex("clang", ["-O1", srv_c, "-o", srv_bin], scratch, {}, "", 15000)?
    assert cc_rc == 0
    let env: Map<str, str> = {}
    let h = exec_spawn(srv_bin, [port_file, rep_file], scratch, env, false, "")?
    defer {
        let _ = exec_kill(h)
        let _ = exec_wait(h, 2000, 4096)
    }
    let mut port: i64 = 0
    let mut tries: i64 = 0
    while port == 0 and tries < 50 {
        if fs_exists(port_file)? {
            let txt = fs_read_text(port_file)?
            if txt.trim() != "" {
                match txt.trim().parse_i64() {
                    Some(p) => port = p
                    None {}
                }
            }
        }
        if port == 0 {
            let _ = exec_run("/bin/sleep", ["0.02"], "", 2000)
        }
        tries += 1
    }
    assert port > 0
    fs_write_text(cli_mg, ka_client_probe_mg(port))?
    let magic_bin = resolve_magic_bin()
    let (mb_rc, _, _) = exec_run_ex(magic_bin, ["build", "--release", "client.mg", "-o", cli_bin], scratch, {}, "", 30000)?
    assert mb_rc == 0
    let (run_rc, run_out, _) = exec_run_ex(cli_bin, [], scratch, {}, "", 15000)?
    assert run_rc == 0
    assert run_out.contains("OK:true:reused:true:reused")
    let mut rep = ""
    let mut waited: i64 = 0
    while not rep.contains("requests=2") and waited < 50 {
        if fs_exists(rep_file)? {
            rep = fs_read_text(rep_file)?
        }
        if not rep.contains("requests=2") {
            let _ = exec_run("/bin/sleep", ["0.02"], "", 2000)
        }
        waited += 1
    }
    assert rep == "accepts=1 requests=2"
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

test "adapters HTTP streams reject invalid envelopes without exposing payloads" with net, fake_clock(3500), async {
    for mode in ["responses_bad", "chat_bad", "anthropic_bad", "chat_malformed"] {
        let srv = http_listen("127.0.0.1:0")?
        let port = http_local_port(srv)?
        let proto = if mode == "responses_bad" { "openai_responses" } else if mode == "anthropic_bad" { "anthropic_messages" } else { "openai_chat" }
        let route = stream_route(proto, "test", f"http://127.0.0.1:{port}")
        let req = stream_request(true)
        let payload = build_adapter_request_body(route, req)?
        let ch: chan<str> = chan(1)
        let mut result = uninit_result()
        scope {
            spawn mock_sse_server(srv, mode, ch)
            result = call_http_adapter(route, req, "", payload, 15000, now_ms())
        }
        let _ = recv(ch)
        http_close(srv)
        match result {
            Ok(_) => assert false
            Err(e) {
                assert e.http_status == 200
                assert not e.message.contains("CANARY_SECRET")
                if mode == "chat_malformed" {
                    assert e.message.contains("sse_malformed_json")
                } else {
                    assert e.message.contains("json envelope")
                }
            }
        }
    }
}

test "Responses HTTP SSE requires completed output items before returning text or tool calls" with net, fake_clock(3750), async {
    for status in ["completed", "failed", "incomplete", "in_progress"] {
        let srv = http_listen("127.0.0.1:0")?
        let port = http_local_port(srv)?
        let route = stream_route("openai_responses", "test", f"http://127.0.0.1:{port}")
        let req = stream_request(true)
        let payload = build_adapter_request_body(route, req)?
        let ch: chan<str> = chan(1)
        let mode = "responses_item_" + status
        let mut result = uninit_result()
        scope {
            spawn mock_sse_server(srv, mode, ch)
            result = call_http_adapter(route, req, "", payload, 15000, now_ms())
        }
        let _ = recv(ch)
        http_close(srv)
        match result {
            Ok(r) {
                assert status == "completed"
                assert r.was_streamed
                assert r.assistant_text == "CANARY_TEXT"
                assert r.tool_calls.len() == 1
                assert r.tool_calls[0].name == "write"
            }
            Err(e) {
                assert status != "completed"
                assert e.http_status == 200
                assert e.message.contains("status")
                assert not e.message.contains("CANARY_TEXT")
            }
        }
    }
}

priv fn responses_wire_event(kind: str, body: str) -> str {
    return "event: " + kind + "\ndata: " + body + "\n\n"
}

priv fn call_responses_wire(wire: str) -> Result<TurnResult, ProviderError> needs { net, async, clock } {
    return call_provider_wire("openai_responses", wire)
}

priv fn call_provider_wire(protocol: str, wire: str) -> Result<TurnResult, ProviderError> needs { net, async, clock } {
    let srv = match http_listen("127.0.0.1:0") {
        Ok(s) => s
        Err(_) => return uninit_result()
    }
    defer http_close(srv)
    let port = http_local_port(srv).unwrap_or(0)
    let url = ["http:", "", f"127.0.0.1:{port}"].join("/")
    let route = stream_route(protocol, "test", url)
    let req = stream_request(true)
    let payload = build_adapter_request_body(route, req).unwrap_or("")
    let ch: chan<str> = chan(1)
    let mut result = uninit_result()
    scope {
        spawn mock_sse_server(srv, "responses_wire:" + wire, ch)
        result = call_http_adapter(route, req, "", payload, 15000, now_ms())
    }
    let _ = recv(ch)
    return result
}

test "Responses SSE rejects contradictory output item events before a matching completion" with net, fake_clock(3800), async {
    let item = r#"{"type":"function_call","id":"item_1","call_id":"call_1","name":"write","arguments":"{}","status":"completed"}"#
    let completed = responses_wire_event("response.completed", r#"{"type":"response.completed","response":{"status":"completed","output":["# + item + "]}}")
    let added = responses_wire_event("response.output_item.added", r#"{"type":"response.output_item.added","item":{"type":"function_call","id":"item_1","call_id":"call_1","status":"in_progress"}}"#)
    let done = responses_wire_event("response.output_item.done", r#"{"type":"response.output_item.done","item":"# + item + "}")
    let valid = call_responses_wire(added + done + completed)?
    assert valid.was_streamed
    assert valid.tool_calls.len() == 1
    assert valid.tool_calls[0].id == "call_1"
    for marker in [r#""status":"failed""#, r#""status":"incomplete""#, r#""status":"in_progress""#, r#""status":"cancelled""#, r#""status":"canceled""#, r#""status":"completed","error":false"#] {
        let bad = responses_wire_event("response.output_item.done", r#"{"type":"response.output_item.done","item":{"type":"function_call","id":"item_1","call_id":"call_1","name":"write","arguments":"{}","# + marker + "}}")
        match call_responses_wire(added + bad + done + completed) {
            Ok(_) => assert false
            Err(e) {
                assert e.http_status == 200
                assert e.message.contains("status") or e.message.contains("json envelope contains an error")
            }
        }
    }
    for bad in [responses_wire_event("response.output_item.added", r#"{"item":{"id":"item_1","error":{}}}"#), responses_wire_event("response.output_item.failed", r#"{"item":{"id":"item_1"}}"#), responses_wire_event("error", r#"{}"#)] {
        match call_responses_wire(bad + done + completed) {
            Ok(_) => assert false
            Err(e) => assert e.http_status == 200
        }
    }
}

test "Responses SSE rejects outer and inner failure flags" with net, fake_clock(3850), async {
    for marker in [r#""is_error":true"#, r#""success":false"#, r#""ok":false"#] {
        for body in [r#"{"type":"response.completed","response":{"status":"completed","output":[]},"# + marker + "}", r#"{"type":"response.completed","response":{"status":"completed","output":[],"# + marker + "}}"] {
            match call_responses_wire(responses_wire_event("response.completed", body)) {
                Ok(_) => assert false
                Err(e) {
                    assert e.http_status == 200
                    assert e.message.contains("failure flag")
                }
            }
        }
    }
}

priv fn response_data(body: str) -> str {
    return "data: " + body + "\n\n"
}

priv fn response_item_data(kind: str, index: i64, item: str) -> str {
    return response_data(f"{{\"type\":\"response.output_item.{kind}\",\"output_index\":{index},\"item\":{item}}}")
}

priv fn response_completion_data(output: str) -> str {
    return response_data(r#"{"type":"response.completed","response":{"status":"completed","output":["# + output + "]}}")
}

test "buffered and live Responses streams reconcile item identity metadata and final content" with net, fake_clock(3900), async {
    let item = r#"{"type":"function_call","id":"i","call_id":"c","name":"write","arguments":"{}"}"#
    let msg = r#"{"type":"message","id":"m","content":[{"type":"output_text","text":"ok"}]}"#
    let added = response_item_data("added", 0, r#"{"type":"function_call","id":"i","call_id":"c","name":"write","arguments":"{"}"#)
    let delta = response_data(r#"{"type":"response.function_call_arguments.delta","item_id":"i","output_index":0,"delta":"}"}"#)
    let args = response_data(r#"{"type":"response.function_call_arguments.done","item_id":"i","output_index":0,"arguments":"{}"}"#)
    let text = response_data(r#"{"type":"response.output_text.done","item_id":"m","output_index":1,"content_index":0,"text":"ok"}"#)
    let done = response_item_data("done", 0, item)
    let done_msg = response_item_data("done", 1, msg)
    let completed = response_completion_data(item + "," + msg)
    let id_only = response_data(r#"{"type":"response.function_call_arguments.done","item_id":"i","arguments":"{}"}"#)
    let index_only = response_item_data("added", 0, r#"{"type":"function_call","call_id":"c"}"#)
    for wire in [completed, added + delta + args + done + text + done_msg + completed, done_msg + text + done + completed, id_only + index_only + done + completed] {
        let buffered = parse_adapter_response_body("openai_responses", "test", "model", wire, 100)?
        let streamed = call_responses_wire(wire)?
        assert buffered.assistant_text == "ok" and streamed.assistant_text == "ok"
        assert buffered.tool_calls.len() == 1 and streamed.tool_calls.len() == 1
        assert buffered.tool_calls[0].id == "c" and streamed.tool_calls[0].input_json == "{}"
    }
    let wrong_args = item.replace(r#""{}""#, r#""{\"x\":1}""#)
    let wrong_text = msg.replace(r#""ok""#, r#""CANARY""#)
    for wire in [
        response_item_data("added", 0, r#"{"type":"message","id":"i"}"#) + done + completed,
        response_item_data("added", 0, r#"{"type":"message"}"#) + completed,
        response_item_data("added", 1, r#"{"type":"function_call","id":"i"}"#) + completed,
        response_item_data("done", 0, item.replace(r#""i""#, r#""other""#)) + completed,
        response_item_data("done", 0, item.replace(r#""c""#, r#""other""#)) + completed,
        response_item_data("done", 0, item.replace(r#""write""#, r#""other""#)) + completed,
        response_item_data("done", 0, wrong_args) + completed,
        done + done + completed,
        done + response_item_data("done", 0, wrong_args) + completed,
        args.replace(r#""{}""#, r#""{\"x\":1}""#) + done + completed,
        text.replace(r#""ok""#, r#""CANARY""#) + completed,
        response_item_data("done", 1, wrong_text) + text + completed,
        done + response_completion_data(msg + "," + item),
        done + response_completion_data(msg),
        response_completion_data(item + "," + item),
        response_completion_data(item + "," + item.replace(r#""i""#, r#""other""#))
    ] {
        assert parse_adapter_response_body("openai_responses", "test", "model", wire, 100).is_err()
        match call_responses_wire(wire) {
            Ok(_) => assert false
            Err(e) {
                assert e.http_status == 200
                assert not e.message.contains("CANARY")
            }
        }
    }
}

test "Responses reconcile call-only records and streamed content before exposing tools" with net, fake_clock(3920), async {
    let call = r#"{"type":"function_call","id":"i","call_id":"c","name":"write","arguments":"{}"}"#
    let msg = r#"{"type":"message","id":"m","content":[{"type":"output_text","text":"ok"}]}"#
    let completion = response_completion_data(call + "," + msg)
    let done = response_data(r#"{"type":"response.output_item.done","item":{"type":"function_call","call_id":"c","name":"write","arguments":"{}"}}"#)
    let args = response_data(r#"{"type":"response.function_call_arguments.delta","call_id":"c","delta":"{}"}"#)
    let part = response_data(r#"{"type":"response.content_part.done","item_id":"m","output_index":1,"content_index":0,"part":{"type":"output_text","text":"ok"}}"#)
    let text = response_data(r#"{"type":"response.output_text.delta","output_index":1,"content_index":0,"delta":"o"}"#)
    for wire in [args + done + text + part + completion, done + response_completion_data(call.replace(r#""id":"i","call_id":"c""#, r#""id":"c""#))] {
        assert parse_adapter_response_body("openai_responses", "test", "model", wire, 100)?.tool_calls[0].id == "c"
        assert call_responses_wire(wire)?.tool_calls[0].id == "c"
    }
    for wire in [
        done + done + completion,
        done.replace("{}", "[]") + completion,
        args.replace("{}", "[]") + completion,
        response_data(r#"{"type":"response.content_part.done","item_id":"m","output_index":1,"content_index":0,"part":{"type":"output_text","text":"wrong"}}"#) + completion,
        response_data(r#"{"type":"response.content_part.done","item_id":"i","output_index":0,"content_index":0,"part":{"type":"output_text","text":"ok"}}"#) + completion,
        response_data(r#"{"type":"response.output_text.delta","output_index":1,"content_index":0,"delta":"wrong"}"#) + completion,
        response_data(r#"{"type":"response.output_text.delta","output_index":0,"content_index":0,"delta":"o"}"#) + completion,
        response_completion_data(call + "," + call.replace(r#""id":"i","call_id":"c""#, r#""id":"c""#)),
        response_data(r#"{"type":"response.function_call_arguments.done","call_id":"c","arguments":"{}","arguments":"[]"}"#) + completion,
        response_data(r#"{"type":"response.completed","response":{"status":"completed","output":[],"output":[]}}"#)
    ] {
        if parse_adapter_response_body("openai_responses", "test", "model", wire, 100).is_ok() {
            let unexpected: Result<void, str> = Err(wire)
            unexpected?
        }
        assert call_responses_wire(wire).is_err()
    }
}
test "Responses streams reject duplicate failure fields on frames and final response wrappers" with net, fake_clock(3930), async {
    let final_body = r#"{"type":"response.completed","response":{"status":"completed","output":[]}}"#
    for duplicate in [r#""status":"completed","status":"completed""#, r#""type":"response.completed","type":"response.completed""#, r#""error":null,"error":null"#, r#""ok":true,"ok":true"#, r#""success":true,"success":true"#, r#""is_error":false,"is_error":false"#, r#""status":"failed","status":"completed""#] {
        let outer = if duplicate.starts_with(r#""type""#) { r#"{"response":{"status":"completed","output":[]},"# + duplicate + "}" } else { final_body[..final_body.len() - 1] + "," + duplicate + "}" }
        let nested = if duplicate.starts_with(r#""status""#) { r#"{"type":"response.completed","response":{"output":[],"# + duplicate + "}}" } else { final_body[..final_body.len() - 2] + "," + duplicate + "}}" }
        for body in [outer, nested] {
            assert parse_adapter_response_body("openai_responses", "test", "model", body, 100).is_err()
            let wire = response_data(body)
            assert parse_adapter_response_body("openai_responses", "test", "model", wire, 100).is_err()
            assert call_responses_wire(wire).is_err()
        }
    }
}

test "Chat and Anthropic SSE reject failure markers without inspecting tool payloads" with net, fake_clock(3950), async {
    let chat = r#"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"write","arguments":"{\"type\":\"error\",\"status\":\"failed\",\"error\":1}"}}]},"finish_reason":"tool_calls"}]}"#
    let anth = r#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"c","name":"write","input":{"type":"error","status":"failed","error":1}}}"#
    let anth_start = response_data(r#"{"type":"message_start","message":{"usage":{"input_tokens":1}}}"#)
    let anth_end = response_data(r#"{"type":"content_block_stop","index":0}"#) + response_data(r#"{"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#) + response_data(r#"{"type":"message_stop"}"#)
    for proto in ["openai_chat", "anthropic_messages"] {
        let is_chat = proto == "openai_chat"
        let good = if is_chat { chat } else { anth }
        let start = if is_chat { "" } else { anth_start }
        let finish = if is_chat { response_data("[DONE]") } else { anth_end }
        let accepted = call_provider_wire(proto, start + response_data(good) + finish)?
        assert accepted.was_streamed and accepted.tool_calls.len() == 1
        assert accepted.tool_calls[0].input_json.contains(r#""status":"failed""#)
        for marker in [r#""type":"error""#, r#""status":"failed""#, r#""status":"error""#, r#""status":"cancelled""#, r#""status":"canceled""#, r#""status":"incomplete""#, r#""is_error":true"#, r#""success":false"#, r#""ok":false"#, r#""error":0"#, r#""type":"good","type":"good""#, r#""status":"completed","status":"completed""#, r#""ok":true,"ok":true"#, r#""success":true,"success":true"#, r#""is_error":false,"is_error":false"#, r#""error":null,"error":null"#] {
            let nested = if is_chat { good.replace(r#"{"tool_calls""#, "{" + marker + r#", "tool_calls""#) } else { good.replace(r#"{"type":"tool_use""#, "{" + marker + r#", "type":"tool_use""#) }
            let outer = good[..good.len() - 1] + "," + marker + "}"
            let provider = good[..good.len() - 1] + r#", "provider":{"# + marker + "}}"
            let choice = if is_chat { good.replace(r#"[{"index":0,"delta""#, "[{" + marker + r#", "index":0,"delta""#) } else { nested }
            for body in [nested, outer, provider, choice] {
                assert json_valid(body)
                match call_provider_wire(proto, start + response_data(body) + finish) {
                    Ok(_) => assert false
                    Err(e) => assert e.http_status == 200
                }
            }
            if not is_chat {
                let bad_delta = response_data(r#"{"type":"message_delta","delta":{"stop_reason":"tool_use","# + marker + "}}")
                assert call_provider_wire(proto, start + response_data(good) + bad_delta + finish).is_err()
            }
        }
        if is_chat {
            match call_provider_wire(proto, response_data(good) + finish + finish) {
                Ok(_) => assert false
                Err(e) => assert e.message.contains("sse_duplicate_done")
            }
        }
    }
}

test "Anthropic SSE tracks active block indices and accepts only matching deltas" with net, fake_clock(3960), async {
    let proto = "anthropic_messages"
    let start = response_data(r#"{"type":"message_start","message":{}}"#)
    let text = response_data(r#"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":"hello"}}"#)
    let tool = response_data(r#"{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","call_id":"c","name":"sample","input":{}}}"#)
    let text_delta = response_data(r#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":" there"}}"#)
    let tool_delta = response_data(r#"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"sample\":1}"}}"#)
    let close_text = response_data(r#"{"type":"content_block_stop","index":0}"#)
    let close_tool = response_data(r#"{"type":"content_block_stop","index":1}"#)
    let finish = response_data(r#"{"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#) + response_data(r#"{"type":"message_stop"}"#)
    let good = start + text + text_delta + close_text + tool + tool_delta + close_tool
    let accepted = call_provider_wire(proto, good + finish)?
    assert accepted.assistant_text == "hello there" and accepted.tool_calls.len() == 1
    assert accepted.tool_calls[0].id == "c" and accepted.tool_calls[0].input_json == r#"{"sample":1}"#
    let tool_at_zero = tool.replace(r#""index":1"#, r#""index":0"#)
    let text_at_one = text_delta.replace(r#""index":0"#, r#""index":1"#)
    let tool_at_text = tool_delta.replace(r#""index":1"#, r#""index":0"#)
    let signature_at_tool = response_data(r#"{"type":"content_block_delta","index":1,"delta":{"type":"signature_delta","signature":"sample"}}"#)
    let missing_block = response_data(r#"{"type":"content_block_start","index":0}"#)
    let missing_delta = response_data(r#"{"type":"content_block_delta","index":0}"#)
    for frames in [text + text, text + close_text + tool_at_zero, tool + close_tool + tool, tool + text_at_one + close_tool, text + tool_at_text + close_text, tool + signature_at_tool + close_tool, text_delta + text + close_text, good + tool_delta, missing_block + good, text + missing_delta + close_text] {
        assert call_provider_wire(proto, start + frames + finish).is_err()
    }
    for reason in ["refusal", "incomplete", "cancelled", "safety", "unknown"] {
        assert call_provider_wire(proto, good + finish.replace("tool_use", reason)).is_err()
    }
}

test "Chat SSE pins tool identity and name across continuation frames" with net, fake_clock(3970), async {
    let proto = "openai_chat"
    let finish = response_data(r#"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#) + response_data("[DONE]")
    let first = r#"{"choices":[{"delta":{"content":"ok","tool_calls":[{"index":0,"id":"c","function":{"name":"sample","arguments":"{"}}]}}]}"#
    let continuation = r#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"sample","arguments":"}"}}]}}]}"#
    for key in ["id", "call_id"] {
        let initial = response_data(first.replace(r#""id""#, json_escape(key)))
        for id in ["c", ""] {
            let next = continuation.replace(r#""id":"c""#, json_escape(key) + ":" + json_escape(id))
            let accepted = call_provider_wire(proto, initial + response_data(next) + finish)?
            assert accepted.assistant_text == "ok" and accepted.tool_calls.len() == 1
            assert accepted.tool_calls[0].id == "c" and accepted.tool_calls[0].input_json == "{}"
        }
        for next_key in ["id", "call_id"] {
            let bad = continuation.replace(r#""id":"c""#, json_escape(next_key) + r#": "d""#)
            assert call_provider_wire(proto, initial + response_data(bad) + finish).is_err()
        }
        let wrong_name = continuation.replace(r#""name":"sample""#, r#""name":"other""#)
        assert call_provider_wire(proto, initial + response_data(wrong_name) + finish).is_err()
        for reason in ["content_filter", "refusal", "error", "failed", "recitation", "blocklist", "prohibited_content", "unknown"] {
            assert call_provider_wire(proto, initial + response_data(continuation) + finish.replace("tool_calls", reason)).is_err()
        }
    }
}

test "Responses SSE reconciles added parts and completed items in progress frames" with net, fake_clock(3980), async {
    let done = r#"{"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","id":"i","call_id":"c","name":"sample","arguments":"{}"}]}}"#
    let added = r#"{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"i","call_id":"c","name":"sample","arguments":"{}","status":"completed"}}"#
    let snapshot = r#"{"type":"response.in_progress","response":{"status":"in_progress","output":[{"type":"function_call","id":"i","call_id":"c","name":"sample","arguments":"{}","status":"completed"}]}}"#
    for good in [added, snapshot] {
        let wire = response_data(good) + response_data(done)
        assert parse_adapter_response_body("openai_responses", "test", "model", wire, 100)?.tool_calls.len() == 1
        assert call_responses_wire(wire)?.tool_calls.len() == 1
    }
    let part = r#"{"type":"response.content_part.added","item_id":"i","output_index":0,"content_index":0,"part":{"type":"output_text","text":""}}"#
    for bad in [added.replace("{}", r#"{\"sample\":1}"#), snapshot.replace("{}", r#"{\"sample\":1}"#), part] {
        let wire = response_data(bad) + response_data(done)
        assert parse_adapter_response_body("openai_responses", "test", "model", wire, 100).is_err()
        assert call_responses_wire(wire).is_err()
    }
    let schema = r#"{"type":"response.completed","response":{"status":"completed","tools":[{"type":"function","name":"sample","parameters":{"properties":{"status":{"type":"string"},"error":{"type":"number"}}}}],"output":[{"type":"message","content":[{"type":"output_text","text":"ok"}]}]}}"#
    let wire = response_data(schema)
    assert parse_adapter_response_body("openai_responses", "test", "model", wire, 100)?.assistant_text == "ok"
    assert call_responses_wire(wire)?.assistant_text == "ok"
}

test "provider HTTP SSE rejects failure events and conflicting terminal state" with net, fake_clock(3990), async {
    let chat = response_data(r#"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"sample","arguments":"{}"}}]}}]}"#)
    let chat_stop = response_data(r#"{"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}"#)
    let done = response_data("[DONE]")
    let anth = response_data(r#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"c","name":"sample","input":{}}}"#)
    let close = response_data(r#"{"type":"content_block_stop","index":0}"#)
    let anth_stop = response_data(r#"{"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#)
    let message_stop = response_data(r#"{"type":"message_stop"}"#)
    for marker in ["response.failed", "response.timed_out", "response.cancelled", "response.incomplete"] {
        let event = f"event: {marker}\ndata: {{}}\n\n"
        assert call_provider_wire("openai_chat", chat + event + chat_stop + done).is_err()
        assert call_provider_wire("anthropic_messages", anth + close + event + anth_stop + message_stop).is_err()
    }
    let late_content = response_data(r#"{"choices":[{"index":0,"delta":{"content":[{"type":"text","text":"late"}]}}]}"#)
    for bad in [chat + chat_stop.replace("tool_calls", "length") + chat_stop, chat_stop + chat, chat + chat_stop + late_content, chat + chat_stop.replace(r#""index":0"#, r#""index":1"#), chat.replace(r#""index":0,"id"#, r#""index":-1,"id"#) + chat_stop, chat.replace(r#""index":0,"id"#, r#""index":"junk","id"#) + chat_stop] {
        assert call_provider_wire("openai_chat", bad + done).is_err()
    }
    for bad in [anth + anth_stop + message_stop, anth + close + anth_stop.replace("tool_use", "max_tokens") + anth_stop + message_stop, anth_stop + anth + close + message_stop, anth + close + "event: message_stop\n" + response_data(r#"{"type":"message_delta","delta":{"stop_reason":"refusal"}}"#)] {
        assert call_provider_wire("anthropic_messages", bad).is_err()
    }
    assert call_provider_wire("openai_chat", chat + chat_stop + done)?.tool_calls.len() == 1
    assert call_provider_wire("anthropic_messages", anth + close + anth_stop + message_stop)?.tool_calls.len() == 1
}

test "Responses reconciles object arguments and queued snapshots and preserves initial text" with net, fake_clock(3995), async {
    let done = r#"{"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","id":"i","call_id":"c","name":"sample","arguments":{"path":"ok"}}]}}"#
    let added = r#"{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"i","call_id":"c","name":"sample","arguments":{"path":"ok"}}}"#
    let progress = r#"{"type":"response.in_progress","response":{"status":"in_progress","output":[{"type":"function_call","id":"i","call_id":"c","name":"sample","arguments":{"path":"ok"}}]}}"#
    for first in [added, progress, progress.replace("in_progress", "queued")] {
        let good = response_data(first) + response_data(done)
        let bad = response_data(first.replace("\"ok\"", "\"different\"")) + response_data(done)
        assert parse_adapter_response_body("openai_responses", "test", "model", good, 100)?.tool_calls.len() == 1
        assert call_responses_wire(good)?.tool_calls.len() == 1
        assert parse_adapter_response_body("openai_responses", "test", "model", bad, 100).is_err()
        assert call_responses_wire(bad).is_err()
    }
    let part = response_data(r#"{"type":"response.content_part.added","item_id":"i","output_index":0,"content_index":0,"part":{"type":"output_text","text":"o"}}"#)
    let delta = response_data(r#"{"type":"response.output_text.delta","item_id":"i","output_index":0,"content_index":0,"delta":"k"}"#)
    let final_text = response_data(r#"{"type":"response.completed","response":{"status":"completed","output":[{"type":"message","id":"i","content":[{"type":"output_text","text":"ok"}]}]}}"#)
    assert parse_adapter_response_body("openai_responses", "test", "model", part + delta + final_text, 100)?.assistant_text == "ok"
    assert call_responses_wire(part + delta + final_text)?.assistant_text == "ok"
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
            assert e.message == "http_status_429"
        }
    }
}

test "D1 Responses streams reject nested failures, refusal identities, and repeated text deltas" with net, fake_clock(4100), async {
    let call = r#"{"type":"function_call","id":"i","call_id":"c","name":"write","arguments":"{}"}"#
    let message = r#"{"type":"message","id":"m","content":[{"type":"output_text","text":"ok"}]}"#
    let done = response_completion_data(call + "," + message)
    let initial = response_data(r#"{"type":"response.content_part.added","output_index":1,"item_id":"m","content_index":0,"part":{"type":"output_text","text":"o"}}"#)
    let delta = response_data(r#"{"type":"response.output_text.delta","output_index":1,"item_id":"m","content_index":0,"delta":"k"}"#)
    assert call_responses_wire(initial + delta + done)?.assistant_text == "ok"
    assert parse_adapter_response_body("openai_responses", "openai", "model", initial + delta + done, 100)?.tool_calls.len() == 1
    let repeated = delta.replace(r#""delta":"k""#, r#""delta":"o""#)
    let refusal = r#"{"type":"response.refusal.done","output_index":0,"item_id":"i","content_index":0,"refusal":"no"}"#
    for wire in [initial + repeated + done, repeated + repeated + done, response_data(refusal) + done, response_data(refusal.replace("refusal.done", "refusal.delta")) + done, response_data(refusal.replace(r#""item_id":"i""#, r#""item_id":"other""#)) + done, done.replace(r#""status":"completed""#, r#""status":"completed","events":[{"type":"response.failed"}]"#)] {
        assert parse_adapter_response_body("openai_responses", "openai", "model", wire, 100).is_err()
        assert call_responses_wire(wire).is_err()
    }
}

test "D1 Chat and Anthropic live streams reject index, ID, reason, and input conflicts" with net, fake_clock(4200), async {
    let call = r#"{"index":0,"id":"c","function":{"name":"write","arguments":"{}"}}"#
    let chat = r#"{"choices":[{"delta":{"tool_calls":["# + call + r#"]},"finish_reason":"tool_calls","native_finish_reason":"tool_calls"}]}"#
    let done = response_data("[DONE]")
    for proto in ["openai_chat", "openrouter"] {
        assert call_provider_wire(proto, response_data(chat) + done)?.tool_calls.len() == 1
        for body in [chat.replace(call, call + "," + call), chat.replace(call, call + "," + call.replace("index\":0", "index\":1")), chat.replace(r#""native_finish_reason":"tool_calls""#, r#""native_finish_reason":"content_filter""#)] {
            assert call_provider_wire(proto, response_data(body) + done).is_err()
        }
        for kind in ["refusal", "content_filter", "response.truncated", "command.length", "max_tokens", "response.cancelled"] {
            assert call_provider_wire(proto, responses_wire_event(kind, "{}") + response_data(chat) + done).is_err()
        }
    }
    let begin = response_data(r#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"c","name":"write","input":{"path":"a"}}}"#)
    let close = response_data(r#"{"type":"content_block_stop","index":0}"#)
    let chunk = response_data(r#"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"path\":\"b\"}"}}"#)
    let finish = response_data(r#"{"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#) + response_data(r#"{"type":"message_stop"}"#)
    let proto = "anthropic_messages"
    assert call_provider_wire(proto, begin + close + finish)?.tool_calls[0].input_json == r#"{"path":"a"}"#
    assert call_provider_wire(proto, begin.replace(r#"{"path":"a"}"#, "{}") + chunk + close + finish)?.tool_calls[0].input_json == r#"{"path":"b"}"#
    assert call_provider_wire(proto, begin + chunk + close + finish).is_err()
    assert call_provider_wire(proto, begin + close + (begin + close).replace(r#""index":0"#, r#""index":1"#) + finish).is_err()
}

test "v0520 D1 SSE validates object arguments, native reason transitions, refusal empty data, and arrival order" with net, fake_clock(4300), async {
    let done = response_data("[DONE]")
    let obj_frame = response_data(r#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"write","arguments":{"path":"a"}}}]},"finish_reason":"tool_calls"}]}"#)
    let obj_parsed = call_provider_wire("openai_chat", obj_frame + done)?
    assert obj_parsed.tool_calls.len() == 1 and obj_parsed.tool_calls[0].input_json == r#"{"path":"a"}"#
    let str_frame = response_data(r#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"write","arguments":"{\"path\":\"a\"}"}}]}}]}"#)
    assert call_provider_wire("openai_chat", str_frame + obj_frame + done).is_err()
    let unnamed_frame = response_data(r#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"write","arguments":"{}"}},{"index":1,"id":"c"}]},"finish_reason":"tool_calls"}]}"#)
    assert call_provider_wire("openai_chat", unnamed_frame + done).is_err()
    let n1 = response_data(r#"{"choices":[{"delta":{"content":"hi"},"native_finish_reason":"stop"}]}"#)
    let n2 = response_data(r#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"write","arguments":"{}"}}]},"finish_reason":"tool_calls","native_finish_reason":"tool_calls"}]}"#)
    assert call_provider_wire("openrouter", n1 + n2 + done).is_err()
    let call = r#"{"type":"function_call","id":"i","call_id":"c","name":"write","arguments":"{}"}"#
    let msg = r#"{"type":"message","id":"m","content":[{"type":"output_text","text":"ok"}]}"#
    let complete = response_completion_data(call + "," + msg)
    let d_o = response_data(r#"{"type":"response.output_text.delta","output_index":1,"item_id":"m","content_index":0,"delta":"o"}"#)
    let snap_o = response_data(r#"{"type":"response.content_part.added","output_index":1,"item_id":"m","content_index":0,"part":{"type":"output_text","text":"o"}}"#)
    let snap_ok = response_data(r#"{"type":"response.content_part.added","output_index":1,"item_id":"m","content_index":0,"part":{"type":"output_text","text":"ok"}}"#)
    let d_k = response_data(r#"{"type":"response.output_text.delta","output_index":1,"item_id":"m","content_index":0,"delta":"k"}"#)
    let text_done = response_data(r#"{"type":"response.output_text.done","output_index":1,"item_id":"m","content_index":0,"text":"o"}"#)
    assert call_responses_wire(d_o + snap_o + d_k + complete)?.assistant_text == "ok"
    assert parse_adapter_response_body("openai_responses", "openai", "model", d_o + snap_o + d_k + complete, 100)?.assistant_text == "ok"
    let empty_refusal = "event: response.refusal.done\ndata:\n\n"
    let incomplete_sse = complete.replace(r#""status":"completed""#, r#""status":"completed","incomplete_details":{"reason":"max_output_tokens"}"#)
    let arg_init = response_data(r#"{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"i","call_id":"c","name":"write","arguments":"{"}}"#)
    let arg_dup = response_data(r#"{"type":"response.function_call_arguments.delta","output_index":0,"item_id":"i","delta":"{"}"#)
    let arg_end = response_data(r#"{"type":"response.function_call_arguments.delta","output_index":0,"item_id":"i","delta":"}"}"#)
    for bad_wire in [empty_refusal + complete, incomplete_sse, snap_ok + snap_o + complete, d_o + text_done + d_k + complete, arg_init + arg_dup + arg_end + complete] {
        assert parse_adapter_response_body("openai_responses", "openai", "model", bad_wire, 100).is_err()
        assert call_responses_wire(bad_wire).is_err()
    }
}

test "Responses stream distinguishes omitted payloads and explicit empty snapshots" with net, fake_clock(3800), async {
    let call = r#"{"type":"function_call","id":"i","call_id":"c","name":"write","arguments":"{}"}"#
    let msg = r#"{"type":"message","id":"m","content":[{"type":"output_text","text":"ok"}]}"#
    let complete = response_completion_data(call + "," + msg)
    let empty = response_data(r#"{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"i","call_id":"c","name":"write","arguments":""}}"#)
    let prefix = response_data(r#"{"type":"response.function_call_arguments.delta","output_index":0,"item_id":"i","delta":"{"}"#)
    let suffix = response_data(r#"{"type":"response.function_call_arguments.delta","output_index":0,"item_id":"i","delta":"}"}"#)
    let empty_text = response_data(r#"{"type":"response.content_part.added","output_index":1,"item_id":"m","content_index":0,"part":{"type":"output_text","text":""}}"#)
    let text = response_data(r#"{"type":"response.output_text.delta","output_index":1,"item_id":"m","content_index":0,"delta":"ok"}"#)
    let missing_args = response_data(r#"{"type":"response.function_call_arguments.done","output_index":0,"item_id":"i"}"#)
    let missing_text = response_data(r#"{"type":"response.output_text.done","output_index":1,"item_id":"m","content_index":0}"#)
    let queued = response_data(r#"{"type":"response.queued","response":{"status":"queued"}}"#)
    let control = queued + empty + prefix + suffix + empty_text + text + complete
    assert call_responses_wire(control)?.tool_calls.len() == 1
    assert parse_adapter_response_body("openai_responses", "test", "model", control, 100)?.assistant_text == "ok"
    let snapshot_prefix = empty.replace(r#""arguments":"""#, r#""arguments":"{""#)
    for wire in [prefix + empty + suffix + complete, snapshot_prefix + empty + complete, text + empty_text + complete, missing_args + complete, missing_text + complete, complete.replace(r#""response":{ "#.trim(), r#""events":[{"type":"response.queued"}],"response":{"#), complete.replace(r#""response":{"#, r#""events":[{"type":"response.in_progress"}],"response":{"#)] {
        assert call_responses_wire(wire).is_err()
        assert parse_adapter_response_body("openai_responses", "test", "model", wire, 100).is_err()
    }
    for bad in [r#""[ ]""#, r#""{""#, "[]", "null"] {
        let sibling = call.replace(r#""id":"i","call_id":"c""#, r#""id":"j","call_id":"d""#).replace(r#""{}""#, bad)
        assert call_responses_wire(response_completion_data(call + "," + sibling)).is_err()
    }
}

test "Chat SSE reconciles a complete message and rejects contradictions or omissions" with net, fake_clock(3800), async {
    let delta = response_data(r#"{"choices":[{"delta":{"content":"ok","tool_calls":[{"index":0,"id":"a","function":{"name":"write","arguments":"{\"path\":\"a\"}"}}]}}]}"#)
    let snapshot = r#"{"choices":[{"finish_reason":"tool_calls","message":{"content":"ok","tool_calls":[{"id":"a","function":{"name":"write","arguments":{"path":"a"}}}]}}]}"#
    let done = "data: [DONE]\n\n"
    for protocol in ["openai_chat", "openrouter"] {
        let result = call_provider_wire(protocol, delta + response_data(snapshot) + done)?
        assert result.tool_calls.len() == 1 and result.assistant_text == "ok"
        for bad in [snapshot.replace(r#""path":"a""#, r#""path":"b""#), snapshot.replace(r#", "#.trim() + r#""arguments":{"path":"a"}"#, ""), snapshot.replace(r#""content":"ok""#, r#""content":"different""#), snapshot.replace(r#""id":"a""#, r#""id":"a","call_id":"b""#)] {
            assert call_provider_wire(protocol, delta + response_data(bad) + done).is_err()
        }
    }
}

test "Responses rejects malformed done items and named sentinel frames on both stream paths" with net, fake_clock(4400), async {
    let item = r#"{"type":"function_call","id":"i","call_id":"c","name":"write","arguments":"{}"}"#
    let complete = response_completion_data(item)
    let prefix = r#"{"type":"response.output_item.done","output_index":0,"item":"#
    let good = response_data(prefix + item + "}") + complete + response_data("[DONE]")
    assert call_responses_wire(good)?.tool_calls.len() == 1
    assert parse_adapter_response_body("openai_responses", "test", "model", good, 100)?.tool_calls.len() == 1
    let delta = response_data(r#"{"type":"response.function_call_arguments.delta","output_index":0,"delta":"{}"}"#)
    for bad in ["{}", "null", item.replace(r#","arguments":"{}""#, ""), item.replace(r#""arguments":"{}""#, r#""arguments":{}"#), item.replace(r#""name":"write""#, r#""name":" ""#)] {
        for continuation in [complete, delta + complete] {
            let wire = response_data(prefix + bad + "}") + continuation
            assert call_responses_wire(wire).is_err()
            assert parse_adapter_response_body("openai_responses", "test", "model", wire, 100).is_err()
        }
    }
    for kind in ["response.completed", "response.function_call_arguments.done", "response.output_text.done", "response.output_item.done", "response.output_item.added", "response.function_call_arguments.delta"] {
        for wire in [responses_wire_event(kind, "") + complete, complete + responses_wire_event(kind, "[DONE]")] {
            assert call_responses_wire(wire).is_err()
            assert parse_adapter_response_body("openai_responses", "test", "model", wire, 100).is_err()
        }
    }
}

test "Chat and Anthropic live streams reject incomplete records and contradictory snapshots or identities" with net, fake_clock(4450), async {
    let chat = response_data(r#"{"choices":[{"delta":{"tool_calls":[{"id":"c","function":{"name":"write","arguments":"{\"incomplete_details\":true}"}}]}}]}"#)
    let chat_end = response_data(r#"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#) + response_data("[DONE]")
    let anth = response_data(r#"{"type":"message_start","message":{"content":[]}}"#) + response_data(r#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"c","name":"write","input":{}}}"#)
    let anth_delta = r#"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"incomplete_details\":true}""#
    let anth_end = response_data(r#"{"type":"content_block_stop","index":0}"#) + response_data(r#"{"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#) + response_data(r#"{"type":"message_stop"}"#)
    assert call_provider_wire("openai_chat", chat + chat_end)?.tool_calls.len() == 1
    assert call_provider_wire("anthropic_messages", anth + response_data(anth_delta + r#","id":"c"}}"#) + anth_end)?.tool_calls.len() == 1
    for snapshot in ["{}", r#"{"role":"assistant"}"#, r#"{"tool_calls":[]}"#] {
        assert call_provider_wire("openai_chat", chat + response_data(r#"{"choices":[{"message":"# + snapshot + r#","finish_reason":"tool_calls"}]}"#) + response_data("[DONE]")).is_err()
    }
    for identity in [r#","id":"d""#, r#","call_id":"d""#, r#","id":null"#] {
        assert call_provider_wire("anthropic_messages", anth + response_data(anth_delta + identity + "}}") + anth_end).is_err()
        assert call_provider_wire("anthropic_messages", anth + response_data(anth_delta + "}" + identity + "}") + anth_end).is_err()
    }
    for details in [r#"{"reason":"content_filter"}"#, r#"{"reason":"max_output_tokens"}"#, "0", "false", r#""blocked""#] {
        let frame = response_data(r#"{"events":[{"type":"response.completed","response":{"status":"completed","incomplete_details":"# + details + "}}]}")
        assert call_provider_wire("openai_chat", chat + frame + chat_end).is_err()
        assert call_provider_wire("anthropic_messages", anth + frame + response_data(anth_delta + "}}") + anth_end).is_err()
    }
}

test "Chat and Anthropic streams reject mixed Gemini markers and preserve named tool input" with net, fake_clock(4500), async {
    let chat = response_data(r#"{"choices":[{"delta":{"tool_calls":[{"id":"c","function":{"name":"write","arguments":"{\"error\":\"tool data\",\"promptFeedback\":{\"blockReason\":\"SAFETY\"}}"}}]}}]}"#)
    let chat_end = response_data(r#"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#) + response_data("[DONE]")
    let anth = response_data(r#"{"type":"message_start","message":{"content":[]}}"#)
    let input = r#"{"error":"tool data","candidates":[{"finishReason":"SAFETY","safetyRatings":[{"blocked":true}]}]}"#
    let named = "event: content_block_start\n" + response_data(r#"{"index":0,"content_block":{"type":"tool_use","id":"c","name":"write","input":"# + input + "}}")
    let typed = named.replace(r#"{"index":0"#, r#"{"type":"content_block_start","index":0"#)
    let anth_end = response_data(r#"{"type":"content_block_stop","index":0}"#) + response_data(r#"{"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#) + response_data(r#"{"type":"message_stop"}"#)
    let clear = response_data(r#"{"records":[{"promptFeedback":{"blockReason":"BLOCK_REASON_UNSPECIFIED"},"candidates":[{"finishReason":"STOP","safetyRatings":[{"blocked":false}]}]}]}"#)
    assert call_provider_wire("openai_chat", chat + clear + chat_end)?.tool_calls[0].input_json.contains("tool data")
    for start in [named, typed] {
        assert call_provider_wire("anthropic_messages", anth + start + clear + anth_end)?.tool_calls[0].input_json == input
        assert call_provider_wire("anthropic_messages", anth + start.replace(r#""name":"write""#, r#""name":"write","error":"provider failure""#) + anth_end).is_err()
    }
    for marker in [r#""promptFeedback":{"blockReason":"SAFETY"}"#, r#""safetyRatings":[{"blocked":true}]"#, r#""candidates":[{"finishReason":"MAX_TOKENS"}]"#, r#""candidates":[{"finishReason":"SAFETY"}]"#] {
        let frame = response_data(r#"{"records":[{"response":{"# + marker + "}}]}")
        assert call_provider_wire("openai_chat", chat + frame + chat_end).is_err()
        assert call_provider_wire("anthropic_messages", anth + named + frame + anth_end).is_err()
    }
}

test "D1 Chat and Anthropic SSE reject each other's truncation markers" with net, fake_clock(4600), async {
    let input = r#"{"stop_reason":"max_tokens","finish_reason":"length","refusal":["tool input"]}"#
    let chat = r#"{"choices":[{"delta":{"tool_calls":[{"id":"c","function":{"name":"write","arguments":"# + json_escape(input) + r#"}}]},"finish_reason":"tool_calls"}]"#
    let chat_end = response_data("[DONE]")
    assert call_provider_wire("openai_chat", response_data(chat + "}") + chat_end)?.tool_calls[0].input_json == input
    assert call_provider_wire("openai_chat", response_data(chat + r#","stop_reason":"max_tokens"}"#) + chat_end).is_err()
    let anth = responses_wire_event("content_block_start", r#"{"index":0,"content_block":{"type":"tool_use","id":"c","name":"write","input":"# + input + "}}")
    let anth_end = responses_wire_event("content_block_stop", r#"{"index":0}"#) + responses_wire_event("message_delta", r#"{"delta":{"stop_reason":"tool_use"}}"#)
    assert call_provider_wire("anthropic_messages", anth + anth_end + responses_wire_event("message_stop", "{}"))?.tool_calls[0].input_json == input
    assert call_provider_wire("anthropic_messages", anth + anth_end + responses_wire_event("message_stop", r#"{"choices":[{"finish_reason":"length"}]}"#)).is_err()
}

test "D1 Responses SSE validates failure markers on early events and on completion" with net, fake_clock(4700), async {
    let input = r#"{"promptFeedback":{"blockReason":"SAFETY"},"finish_reason":"length","refusal":{"reason":"tool data"}}"#
    let call = r#"{"type":"function_call","id":"i","call_id":"c","name":"write","arguments":"# + input + "}"
    let created = response_data(r#"{"type":"response.created","response":{"status":"in_progress"}}"#)
    let added = responses_wire_event("response.output_item.added", r#"{"output_index":0,"item":"# + call + "}")
    let complete = response_completion_data(call)
    let accepted = created + added + complete
    assert call_responses_wire(accepted)?.tool_calls[0].input_json == input
    assert parse_adapter_response_body("openai_responses", "test", "model", accepted, 100)?.tool_calls[0].input_json == input
    for marker in [r#""promptFeedback":{"blockReason":"SAFETY"}"#, r#""safetyRatings":[{"blocked":true}]"#, r#""candidates":[{"finishReason":"MAX_TOKENS"}]"#, r#""finish_reason":"content_filter""#, r#""stop_reason":"max_tokens""#, r#""incomplete_details":{}"#, r#""refusal":["denied"]"#] {
        let early = response_data(r#"{"type":"response.created","response":{"status":"in_progress"},"# + marker + "}")
        let terminal = complete.replace(r#""status":"completed""#, r#""status":"completed","# + marker)
        for wire in [early + complete, created + terminal] {
            assert parse_adapter_response_body("openai_responses", "test", "model", wire, 100).is_err()
            assert call_responses_wire(wire).is_err()
        }
    }
}

priv fn gemini_legacy_server(srv: i64, path: str, stream: bool) needs { net } {
    let signed = r#"{"functionCall": {"name":"read","args":{"path":"sample.txt"}},"thoughtSignature":"signature-fixture=="}"#
    let thought = r#"{"thought":true,"text":"Checking private context","thought_signature":"thought-fixture=="}"#
    let first = r#"{"candidates":[{"index":0,"content":{"parts":["# + thought + r#"]}}],"usageMetadata":{"promptTokenCount":1500,"thoughtsTokenCount":850}}"#
    let last = r#"{"candidates":[{"index":0,"content":{"parts":["# + signed + r#"]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":1500,"candidatesTokenCount":25,"totalTokenCount":2375}}"#
    for i in range(2) {
        let conn = match http_accept_timeout(srv, 3000).unwrap_or(None) {
            Some(c) => c
            None => return
        }
        let body = http_req_body(conn)
        let native = http_req_path(conn) == path and http_req_header(conn, "x-goog-api-key") == "gemini-test-key" and json_valid(body) and body.contains("\"systemInstruction\"") and body.contains("\"maxOutputTokens\":1024") and body.contains("\"functionDeclarations\"")
        let replay = body.contains("\"role\":\"model\",\"parts\":[" + thought + "," + signed + "]") and body.contains(r#""functionResponse":{"name":"read","response":{"content":"sample body"}}"#)
        if not native or (i == 1 and not replay) {
            let _ = http_respond(conn, 400, "application/json", r#"{"error":{"message":"Gemini request or thought signature is missing"}}"#)
        } else if i == 1 {
            let _ = http_respond(conn, 200, "application/json", r#"{"candidates":[{"content":{"parts":[{"text":"Done"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":1500,"candidatesTokenCount":25,"thinkingTokenCount":850}}"#)
        } else if stream {
            let _ = http_stream_start(conn, 200, "text/event-stream")
            let _ = http_stream_write(conn, response_data(first))
            let _ = http_stream_write(conn, response_data(last))
            http_stream_end(conn)
        } else {
            let combined = last.replace(signed, thought + "," + signed).replace(r#""candidatesTokenCount":25"#, r#""candidatesTokenCount":25,"thoughtsTokenCount":850"#)
            let _ = http_respond(conn, 200, "application/json", combined)
        }
    }
}

test "Legacy provider uses native Gemini endpoints and replays signed parts on the next turn" with net, async, fake_clock(5000) {
    for stream in [false, true] {
        let srv = http_listen("127.0.0.1:0")?
        defer http_close(srv)
        let port = http_local_port(srv)?
        let method = if stream { "streamGenerateContent" } else { "generateContent" }
        let path = f"/v1beta/models/gemini-2.5-pro:{method}"
        let url = f"http://127.0.0.1:{port}{path}" + if stream { "?alt=sse" } else { "" }
        let messages = [make_user_text_message("Read sample.txt")]
        assert is_openai_endpoint(url)
        scope {
            spawn gemini_legacy_server(srv, path, stream)
            let first = call_provider_ex(url, "gemini-test-key", "gemini-2.5-pro", messages, 1024, 4000)?
            assert first.provider_name == "google"
            assert first.was_streamed == stream
            assert first.assistant_text == ""
            assert first.usage.output_tokens == 875
            assert first.continuation.len() == 2
            assert first.tool_calls.len() == 1
            let result = make_openai_tool_result_message(first.tool_calls[0].id, "sample body")
            let second = call_provider_ex(url, "gemini-test-key", "gemini-2.5-pro", [messages[0], first.raw_content_json, result], 1024, 4000)?
            assert second.assistant_text == "Done"
            assert second.usage.output_tokens == 875
        }
    }
}

test "Gemini streaming usage is cumulative and unfinished streams do not release tools" {
    let head = r#"{"candidates":[{"content":{"parts":[{"text":"Done"}]}}],"usageMetadata":{"promptTokenCount":1500,"candidatesTokenCount":15,"thoughtsTokenCount":800}}"#
    let tail = r#"{"candidates":[{"content":{"parts":[{"text":" now"}]},"finishReason":"STOP"}],"usageMetadata":{"candidatesTokenCount":25,"thoughtsTokenCount":850,"thinkingTokenCount":850,"totalTokenCount":2375}}"#
    for body in ["[" + head + "," + tail + "]", response_data(head) + response_data(tail)] {
        let turn = parse_adapter_response_body("gemini", "google", "gemini-2.5-pro", body, 200)?
        assert turn.was_streamed
        assert turn.assistant_text == "Done now"
        assert turn.usage.input_tokens == 1500
        assert turn.usage.output_tokens == 875
        assert turn.decode_tps == 4375
    }
    let partial = response_data(r#"{"candidates":[{"content":{"parts":[{"functionCall":{"name":"read","args":{}},"thoughtSignature":"signed"}]}}]}"#)
    assert parse_adapter_response_body("gemini", "google", "gemini-2.5-pro", partial, 200).is_err()
    assert parse_adapter_response_body("gemini", "google", "gemini-2.5-pro", partial + responses_wire_event("error", "{}"), 200).is_err()
}

priv fn timed_responses_server(srv: i64, leading: str, delta: str, completion: str, decode_ms: i64, stream: bool) needs { net, clock } {
    let conn = match http_accept(srv) {
        Ok(c) => c
        Err(_) => return
    }
    if not stream {
        sleep_ms(200)
        let _ = http_respond(conn, 200, "application/json", completion)
        return
    }
    let _ = http_stream_start(conn, 200, "text/event-stream")
    let _ = http_stream_write(conn, leading)
    sleep_ms(120)
    if decode_ms == 0 {
        let _ = http_stream_write(conn, delta + response_data(completion))
    } else {
        if delta != "" { let _ = http_stream_write(conn, delta) }
        sleep_ms(decode_ms)
        let _ = http_stream_write(conn, response_data(completion))
    }
    http_stream_end(conn)
}

priv fn timed_adapter_client(url: str, report: chan<Result<TurnResult, ProviderError>>) needs { net, clock, async } {
    let route = stream_route("openai_responses", "openai", url)
    let req = stream_request(true)
    let payload = build_adapter_request_body(route, req).unwrap_or("")
    send(report, call_http_adapter(route, req, "", payload, 5000, now_ms()))
}

priv fn timed_legacy_client(url: str, report: chan<Result<ProviderResponse, ProviderError>>) needs { net, clock, async } {
    send(report, call_provider_raw_chat(url, "", "gpt-5", "sys", "prompt", 1024, 5000, []))
}

test "Responses TTFT starts on text, argument, and reasoning deltas" with net, async, fake_clock(6000) {
    for kind in ["output_text", "function_call_arguments", "reasoning_summary_text"] {
        let srv = http_listen("127.0.0.1:0")?
        defer http_close(srv)
        let port = http_local_port(srv)?
        let url = f"http://127.0.0.1:{port}/v1/responses"
        let (added_item, final_item, value) = if kind == "output_text" {
            (r#"{"type":"message","id":"i","content":[]}"#, r#"{"type":"message","id":"i","content":[{"type":"output_text","text":"ok"}]}"#, "ok")
        } else if kind == "function_call_arguments" {
            (r#"{"type":"function_call","id":"i","call_id":"c","name":"read","arguments":""}"#, r#"{"type":"function_call","id":"i","call_id":"c","name":"read","arguments":"{}"}"#, "{}")
        } else {
            (r#"{"type":"reasoning","id":"i"}"#, r#"{"type":"reasoning","id":"i","summary":[{"type":"summary_text","text":"summary"}]}"#, "summary")
        }
        let added = response_data(r#"{"type":"response.output_item.added","output_index":0,"item":"# + added_item + "}")
        let delta = responses_wire_event(f"response.{kind}.delta", r#"{"output_index":0,"item_id":"i","delta":"# + json_escape(value) + "}")
        let completion = r#"{"type":"response.completed","response":{"status":"completed","output":["# + final_item + r#"],"usage":{"output_tokens":240,"output_tokens_details":{"reasoning_tokens":140}}}}"#
        let report: chan<Result<TurnResult, ProviderError>> = chan(1)
        scope {
            spawn timed_responses_server(srv, added, delta, completion, 80, true)
            spawn timed_adapter_client(url, report)
        }
        let turn = recv(report)?
        assert turn.was_streamed
        assert turn.ttft_ms >= 100
        assert turn.total_ms - turn.ttft_ms >= 50
        assert turn.usage.output_tokens == 240
        assert turn.decode_tps == 240000 / (turn.total_ms - turn.ttft_ms)
    }
}

test "Responses uses total elapsed time for burst and untimed turns in the legacy provider" with net, async, fake_clock(7000) {
    let item = r#"{"type":"message","id":"i","content":[{"type":"output_text","text":"ok"}]}"#
    let usage = r#""usage":{"output_tokens":240}"#
    let json = r#"{"status":"completed","output":["# + item + "]," + usage + "}"
    let completion = r#"{"type":"response.completed","response":"# + json + "}"
    let added = response_data(r#"{"type":"response.output_item.added","output_index":0,"item":{"type":"message","id":"i","content":[]}}"#)
    let delta = response_data(r#"{"type":"response.output_text.delta","output_index":0,"item_id":"i","delta":"ok"}"#)
    for shape in ["burst", "no_delta", "json"] {
        let srv = http_listen("127.0.0.1:0")?
        defer http_close(srv)
        let port = http_local_port(srv)?
        let url = f"http://127.0.0.1:{port}/v1/responses"
        let stream = shape != "json"
        let wire = if stream { completion } else { json }
        let generated = if shape == "burst" { delta } else { "" }
        let decode_after_delta = if shape == "burst" { 0 } else { 80 }
        let report: chan<Result<ProviderResponse, ProviderError>> = chan(1)
        scope {
            spawn timed_responses_server(srv, added, generated, wire, decode_after_delta, stream)
            spawn timed_legacy_client(url, report)
        }
        let turn = recv(report)?
        let total = turn.total_ms
        assert turn.was_streamed == stream
        assert total > 100
        assert turn.ttft_ms >= 100
        if shape != "burst" {
            assert turn.ttft_ms == total
            assert turn.decode_ms == total
        } else {
            let measured_decode = total - turn.ttft_ms
            assert turn.decode_ms == if measured_decode < 10 { total } else { measured_decode }
        }
        assert turn.decode_tps == 240000 / turn.decode_ms
    }
}

test "Decode time falls back for untimed and large burst-flushed turns" {
    assert effective_decode_ms(4096, -1, 200) == 200
    assert effective_decode_ms(4096, 0, 200) == 200
    assert effective_decode_ms(64, 9, 101) == 101
    assert effective_decode_ms(64, 10, 101) == 10
    assert effective_decode_ms(63, 9, 101) == 9
    assert effective_decode_ms(64, 9, 100) == 9
    assert effective_decode_ms(0, -1, 0) == 1
}

priv fn anthropic_header_server(srv: i64, headers: chan<str>) needs { net, async } {
    let conn = match http_accept(srv) {
        Ok(c) => c
        Err(_) => return
    }
    send(headers, http_req_header(conn, "anthropic-beta"))
    let _ = http_respond(conn, 200, "application/json", r#"{"stop_reason":"end_turn","content":[{"type":"text","text":"ok"}]}"#)
}

test "Anthropic sends prompt caching beta with API keys and OAuth" with net, async, fake_clock(8000) {
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let route = stream_route("anthropic_messages", "anthropic", f"http://127.0.0.1:{port}/v1/messages")
    let req = stream_request(false)
    let body = build_adapter_request_body(route, req)?
    let headers: chan<str> = chan(1)
    for key in ["sk-ant-api-fixture", "sk-ant-oat-fixture"] {
        scope {
            spawn anthropic_header_server(srv, headers)
            assert call_http_adapter(route, req, key, body, 5000, now_ms())?.assistant_text == "ok"
        }
        let expected = if key == "sk-ant-oat-fixture" { "oauth-2025-04-20,prompt-caching-2024-07-31" } else { "prompt-caching-2024-07-31" }
        assert recv(headers) == expected
    }
}
