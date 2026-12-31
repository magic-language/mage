import ../src/mcp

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
