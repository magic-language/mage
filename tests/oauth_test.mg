import ../src/oauth
import ../src/config
import ../src/adapters
import ../src/provider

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
