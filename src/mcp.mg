struct McpServerConfig {
    name: str
    transport: str
    cmd: str
    args: [str]
    url: str
    env: Map<str, str>
    timeout_ms: i64
}

struct McpToolSpec {
    server_name: str
    name: str
    qualified_name: str
    description: str
    input_schema_json: str
}

struct McpCallResult {
    ok: bool
    is_error: bool
    text: str
    raw_json: str
    elapsed_ms: i64
}

fn mcp_find_index(hay: [str], v: str) -> i64 {
    let mut i = 0
    while i < hay.len() {
        if hay[i] == v {
            return i
        }
        i = i + 1
    }
    return -1
}

fn mcp_clamp_timeout(ms: i64) -> i64 {
    if ms <= 0 {
        return 30000
    }
    if ms < 100 {
        return 100
    }
    if ms > 120000 {
        return 120000
    }
    return ms
}

fn mcp_parse_i64(raw: str) -> i64 {
    let s = raw.trim()
    let mut neg = false
    let mut i = 0
    if s.len() > 0 and s.slice(0, 1) == "-" {
        neg = true
        i = 1
    }
    let mut v: i64 = 0
    let digits = "0123456789"
    while i < s.len() {
        let d = digits.find(s.slice(i, i + 1))
        if d < 0 {
            i = s.len()
        } else {
            v = v * 10 + d
            i = i + 1
        }
    }
    if neg {
        return 0 - v
    }
    return v
}

fn mcp_strip_value(raw: str) -> str {
    let s = raw.trim()
    if s.len() == 0 {
        return ""
    }
    if s.slice(0, 1) == "\"" {
        let mut i = 1
        let mut out = ""
        let mut done = false
        while i < s.len() and not done {
            let c = s.slice(i, i + 1)
            if c == "\"" {
                done = true
            } else {
                out = out + c
                i = i + 1
            }
        }
        return out
    }
    let mut cut = s.len()
    let mut j = 0
    let mut stop = false
    while j < s.len() and not stop {
        if s.slice(j, j + 1) == "#" {
            cut = j
            stop = true
        } else {
            j = j + 1
        }
    }
    return s.slice(0, cut).trim()
}

fn mcp_parse_string_array(src: str) -> [str] {
    let mut out: [str] = []
    let mut i = 0
    let mut start = -1
    let mut esc = false
    while i < src.len() {
        let c = src.slice(i, i + 1)
        if start < 0 {
            if c == "\"" {
                start = i + 1
            }
        } else {
            if esc {
                esc = false
            } else if c == "\\" {
                esc = true
            } else if c == "\"" {
                out.push(src.slice(start, i))
                start = -1
            }
        }
        i = i + 1
    }
    return out
}

fn mcp_parse_servers_toml(toml_text: str) -> Result<[McpServerConfig], str> {
    let mut names: [str] = []
    let mut transports: [str] = []
    let mut cmds: [str] = []
    let mut urls: [str] = []
    let mut timeouts: [str] = []
    let mut arg_srv: [str] = []
    let mut arg_val: [str] = []
    let mut env_srv: [str] = []
    let mut env_key: [str] = []
    let mut env_val: [str] = []

    let mut cur = ""
    let mut cur_env = false
    let lines = toml_text.split("\n")
    let mut i = 0
    while i < lines.len() {
        let line = lines[i].trim()
        if line.len() > 0 and not line.starts_with("#") {
            if line.starts_with("[") and line.ends_with("]") {
                let inner = line.slice(1, line.len() - 1).trim()
                cur = ""
                cur_env = false
                if inner.starts_with("mcp.") {
                    let rest = inner.slice(4, inner.len())
                    if rest.ends_with(".env") {
                        let nm = rest.slice(0, rest.len() - 4).trim()
                        if nm.len() == 0 {
                            return Err("mcp: empty server name in [mcp.<name>.env]")
                        }
                        if mcp_find_index(names, nm) < 0 {
                            names.push(nm)
                            transports.push("")
                            cmds.push("")
                            urls.push("")
                            timeouts.push("")
                        }
                        cur = nm
                        cur_env = true
                    } else {
                        let nm = rest.trim()
                        if nm.len() == 0 {
                            return Err("mcp: empty server name in [mcp.<name>]")
                        }
                        if mcp_find_index(names, nm) < 0 {
                            names.push(nm)
                            transports.push("")
                            cmds.push("")
                            urls.push("")
                            timeouts.push("")
                        }
                        cur = nm
                    }
                }
            } else {
                let eq = line.find("=")
                if eq > 0 and cur.len() > 0 {
                    let key = line.slice(0, eq).trim()
                    let rawv = line.slice(eq + 1, line.len())
                    let val = mcp_strip_value(rawv)
                    let idx = mcp_find_index(names, cur)
                    if cur_env {
                        env_srv.push(cur)
                        env_key.push(key)
                        env_val.push(val)
                    } else if key == "transport" {
                        transports[idx] = val.to_lower()
                    } else if key == "cmd" or key == "command" {
                        cmds[idx] = val
                    } else if key == "args" {
                        let arr = mcp_parse_string_array(rawv)
                        let mut k = 0
                        while k < arr.len() {
                            arg_srv.push(cur)
                            arg_val.push(arr[k])
                            k = k + 1
                        }
                    } else if key == "url" {
                        urls[idx] = val
                    } else if key == "timeout_ms" {
                        timeouts[idx] = val
                    }
                }
            }
        }
        i = i + 1
    }

    let mut out: [McpServerConfig] = []
    let mut j = 0
    while j < names.len() {
        let nm = names[j]
        let mut tr = transports[j].to_lower()
        let cmd = cmds[j]
        let url = urls[j]
        if tr.len() == 0 {
            if url.len() > 0 {
                tr = "http"
            } else if cmd.len() > 0 {
                tr = "stdio"
            } else {
                return Err(f"mcp: cannot infer transport for server `{nm}`")
            }
        }
        if tr != "stdio" and tr != "http" {
            return Err(f"mcp: invalid transport `{tr}` for server `{nm}`")
        }
        if tr == "stdio" and cmd.len() == 0 {
            return Err(f"mcp: missing cmd for stdio server `{nm}`")
        }
        if tr == "http" and url.len() == 0 {
            return Err(f"mcp: missing url for http server `{nm}`")
        }
        let mut tmo: i64 = 30000
        if timeouts[j].len() > 0 {
            let parsed = mcp_parse_i64(timeouts[j])
            if parsed > 0 {
                tmo = mcp_clamp_timeout(parsed)
            }
        }
        let mut args: [str] = []
        let mut a = 0
        while a < arg_srv.len() {
            if arg_srv[a] == nm {
                args.push(arg_val[a])
            }
            a = a + 1
        }
        let mut env: Map<str, str> = {}
        let mut e = 0
        while e < env_srv.len() {
            if env_srv[e] == nm {
                env.set(env_key[e], env_val[e])
            }
            e = e + 1
        }
        out.push(McpServerConfig(name: nm, transport: tr, cmd: cmd, args: args, url: url, env: env, timeout_ms: tmo))
        j = j + 1
    }
    return Ok(out)
}

fn mcp_parse_qualified_name(qname: str) -> Result<(str, str), str> {
    let q = qname.trim()
    if not q.starts_with("mcp__") {
        return Err(f"mcp: invalid qualified name `{qname}`: missing mcp__ prefix")
    }
    let rest = q.slice(5, q.len())
    let sep = rest.find("__")
    if sep <= 0 {
        return Err(f"mcp: invalid qualified name `{qname}`: missing server__tool separator")
    }
    let server_name = rest.slice(0, sep)
    let tool_name = rest.slice(sep + 2, rest.len())
    if server_name.len() == 0 {
        return Err(f"mcp: invalid qualified name `{qname}`: empty server name")
    }
    if tool_name.len() == 0 {
        return Err(f"mcp: invalid qualified name `{qname}`: empty tool name")
    }
    return Ok((server_name, tool_name))
}

fn mcp_build_initialize_req(id: i64) -> str {
    return "{\"jsonrpc\":\"2.0\",\"id\":" + f"{id}" + ",\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{},\"clientInfo\":{\"name\":\"magic\",\"version\":\"0.1.0\"}}}"
}

fn mcp_build_list_tools_req(id: i64) -> str {
    return "{\"jsonrpc\":\"2.0\",\"id\":" + f"{id}" + ",\"method\":\"tools/list\",\"params\":{}}"
}

fn mcp_build_call_tool_req(id: i64, tool_name: str, args_json: str) -> str {
    let mut args = args_json.trim()
    if args.len() == 0 {
        args = "{}"
    }
    if not args.starts_with("{") and not args.starts_with("[") {
        args = "{}"
    }
    return "{\"jsonrpc\":\"2.0\",\"id\":" + f"{id}" + ",\"method\":\"tools/call\",\"params\":{\"name\":" + json_escape(tool_name) + ",\"arguments\":" + args + "}}"
}

fn mcp_has_rpc_error(j: str) -> bool {
    let raw = json_get_raw(j, "error").unwrap_or("")
    let t = raw.trim()
    if t.len() == 0 {
        return false
    }
    if t == "null" {
        return false
    }
    return true
}

fn mcp_parse_tools_list(server_name: str, resp_json: str) -> Result<[McpToolSpec], str> {
    if not json_valid(resp_json) {
        return Err(f"mcp: invalid JSON from server `{server_name}`")
    }
    if mcp_has_rpc_error(resp_json) {
        let raw = json_get_raw(resp_json, "error").unwrap_or("{}")
        return Err(f"mcp: server `{server_name}` returned JSON-RPC error: {raw}")
    }
    let result = json_get_raw(resp_json, "result")?
    let tools_raw = json_get_raw(result, "tools").unwrap_or("[]")
    let items = json_array_items(tools_raw)?
    let mut out: [McpToolSpec] = []
    let mut i = 0
    while i < items.len() {
        let it = items[i]
        let name = json_get_str(it, "name").unwrap_or("")
        if name.len() > 0 {
            let desc = json_get_str(it, "description").unwrap_or("")
            let schema_raw = json_get_raw(it, "inputSchema").unwrap_or("{}")
            let mut schema = schema_raw.trim()
            if schema.len() == 0 or schema == "null" {
                schema = "{}"
            }
            out.push(McpToolSpec(server_name: server_name, name: name, qualified_name: "mcp__" + server_name + "__" + name, description: desc, input_schema_json: schema))
        }
        i = i + 1
    }
    return Ok(out)
}

fn mcp_parse_call_result(resp_json: str, elapsed_ms: i64) -> Result<McpCallResult, str> {
    if not json_valid(resp_json) {
        return Err("mcp: invalid JSON call response")
    }
    if mcp_has_rpc_error(resp_json) {
        let raw = json_get_raw(resp_json, "error").unwrap_or("{}")
        return Err(f"mcp: JSON-RPC error: {raw}")
    }
    let result = json_get_raw(resp_json, "result")?
    let is_err_raw = json_get_raw(result, "isError").unwrap_or("false")
    let is_error = is_err_raw.trim() == "true"
    let content_raw = json_get_raw(result, "content").unwrap_or("[]")
    let blocks = json_array_items(content_raw)?
    let mut buf = StrBuf.new(128)
    let mut count = 0
    let mut i = 0
    while i < blocks.len() {
        let b = blocks[i]
        let btype = json_get_str(b, "type").unwrap_or("text")
        if btype == "text" {
            let t = json_get_str(b, "text").unwrap_or("")
            if count > 0 {
                buf.push("\n")
            }
            buf.push(t)
            count = count + 1
        }
        i = i + 1
    }
    let text = buf.to_str()
    return Ok(McpCallResult(ok: not is_error, is_error: is_error, text: text, raw_json: resp_json, elapsed_ms: elapsed_ms))
}

fn mcp_build_initialized_notif() -> str {
    return "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"
}

fn mcp_validate_initialize_json(server_name: str, init_json: str) -> Result<str, str> {
    let t = init_json.trim()
    if not json_valid(t) {
        return Err(f"mcp: server `{server_name}` returned invalid initialize JSON")
    }
    if mcp_has_rpc_error(t) {
        let raw = json_get_raw(t, "error").unwrap_or("{}")
        return Err(f"mcp: server `{server_name}` initialize returned JSON-RPC error: {raw}")
    }
    let result = match json_get_raw(t, "result") {
        Ok(r) => r
        Err(_) => {
            return Err(f"mcp: server `{server_name}` initialize response missing result")
        }
    }
    if not result.trim().starts_with("{") {
        return Err(f"mcp: server `{server_name}` initialize response has non-object result")
    }
    return Ok(t)
}

priv fn mcp_extract_session_header(hdrs: Map<str, str>) -> str {
    let direct = hdrs.get("mcp-session-id").unwrap_or("")
    if direct.len() > 0 {
        return direct
    }
    let alt = hdrs.get("Mcp-Session-Id").unwrap_or("")
    if alt.len() > 0 {
        return alt
    }
    let lower_alt = hdrs.get("mcp-session-id ").unwrap_or("")
    if lower_alt.len() > 0 {
        return lower_alt
    }
    return ""
}

fn mcp_stdio_collect(cfg: McpServerConfig, stdin_text: str, want_id: i64) -> Result<(str, str), str> needs { exec } {
    let tmo = mcp_clamp_timeout(cfg.timeout_ms)
    let res = exec_run_ex(cfg.cmd, cfg.args, "", cfg.env, stdin_text, tmo)?
    let code = res.0
    let out = res.1
    let errout = res.2
    if code != 0 {
        let detail = errout.trim()
        return Err(f"mcp: stdio server `{cfg.name}` exited with code {code}: {detail}")
    }
    let lines = out.split("\n")
    let mut init_raw = ""
    let mut want_raw = ""
    let mut i = 0
    while i < lines.len() {
        let l = lines[i].trim()
        if l.len() > 0 and json_valid(l) {
            let rid = json_get_i64(l, "id").unwrap_or(-1)
            if rid == want_id {
                want_raw = l
            } else if rid == 1 and init_raw == "" {
                init_raw = l
            }
        }
        i = i + 1
    }
    if init_raw.len() > 0 {
        match mcp_validate_initialize_json(cfg.name, init_raw) {
            Ok(_v) => {}
            Err(e) => {
                return Err(e)
            }
        }
    }
    if want_raw.len() == 0 {
        return Err(f"mcp: stdio server `{cfg.name}` returned no JSON-RPC response with id {want_id}")
    }
    return Ok((init_raw, want_raw))
}

fn mcp_stdio_exchange(cfg: McpServerConfig, stdin_text: str, want_id: i64) -> Result<str, str> needs { exec } {
    let pair = mcp_stdio_collect(cfg, stdin_text, want_id)?
    return Ok(pair.1)
}

fn mcp_http_post_ext(cfg: McpServerConfig, body: str, session_id: str) -> Result<(i64, str, str), str> needs { net } {
    let tmo = mcp_clamp_timeout(cfg.timeout_ms)
    let mut hdrs: Map<str, str> = {}
    hdrs.set("Content-Type", "application/json")
    hdrs.set("Accept", "application/json")
    if session_id.len() > 0 {
        hdrs.set("Mcp-Session-Id", session_id)
    }
    let res = http_request_timeout("POST", cfg.url, hdrs, body, tmo)?
    let status = res.0
    let resp_hdrs = res.1
    let text = res.2
    let mut sid = mcp_extract_session_header(resp_hdrs)
    if sid.len() == 0 {
        sid = session_id
    }
    return Ok((status, sid, text))
}

fn mcp_http_post(cfg: McpServerConfig, body: str) -> Result<(i64, str), str> needs { net } {
    let res = mcp_http_post_ext(cfg, body, "")?
    return Ok((res.0, res.2))
}

fn mcp_http_handshake(cfg: McpServerConfig) -> Result<str, str> needs { net } {
    let init_res = mcp_http_post_ext(cfg, mcp_build_initialize_req(1), "")?
    let init_status = init_res.0
    let session_id = init_res.1
    let init_text = init_res.2
    if init_status < 200 or init_status >= 300 {
        return Err(f"mcp: http server `{cfg.name}` initialize failed with status {init_status}")
    }
    match mcp_validate_initialize_json(cfg.name, init_text) {
        Ok(_v) => {}
        Err(e) => {
            return Err(e)
        }
    }
    let notif_res = mcp_http_post_ext(cfg, mcp_build_initialized_notif(), session_id)
    match notif_res {
        Ok(_v) => {}
        Err(_) => {}
    }
    return Ok(session_id)
}

fn mcp_discover_tools(cfg: McpServerConfig) -> Result<[McpToolSpec], str> needs { exec, net, clock } {
    if cfg.transport == "stdio" {
        let mut stdin_text = mcp_build_initialize_req(1)
        stdin_text = stdin_text + "\n"
        stdin_text = stdin_text + mcp_build_initialized_notif() + "\n"
        stdin_text = stdin_text + mcp_build_list_tools_req(2) + "\n"
        let resp = mcp_stdio_exchange(cfg, stdin_text, 2)?
        return mcp_parse_tools_list(cfg.name, resp)
    }
    if cfg.transport == "http" {
        let session_id = mcp_http_handshake(cfg)?
        let list_body = mcp_build_list_tools_req(2)
        let list_res = mcp_http_post_ext(cfg, list_body, session_id)?
        let list_status = list_res.0
        let list_text = list_res.2
        if list_status < 200 or list_status >= 300 {
            return Err(f"mcp: http server `{cfg.name}` tools/list failed with status {list_status}")
        }
        return mcp_parse_tools_list(cfg.name, list_text)
    }
    return Err(f"mcp: unsupported transport `{cfg.transport}`")
}

fn mcp_call_tool(cfg: McpServerConfig, tool_name: str, args_json: str) -> Result<McpCallResult, str> needs { exec, net, clock } {
    let started = clock_us()
    if cfg.transport == "stdio" {
        let mut stdin_text = mcp_build_initialize_req(1)
        stdin_text = stdin_text + "\n"
        stdin_text = stdin_text + mcp_build_initialized_notif() + "\n"
        stdin_text = stdin_text + mcp_build_call_tool_req(3, tool_name, args_json) + "\n"
        let resp = mcp_stdio_exchange(cfg, stdin_text, 3)?
        let elapsed = (clock_us() - started) / 1000
        return mcp_parse_call_result(resp, elapsed)
    }
    if cfg.transport == "http" {
        let session_id = mcp_http_handshake(cfg)?
        let body = mcp_build_call_tool_req(3, tool_name, args_json)
        let res = mcp_http_post_ext(cfg, body, session_id)?
        let status = res.0
        let text = res.2
        if status < 200 or status >= 300 {
            return Err(f"mcp: http server `{cfg.name}` tools/call failed with status {status}")
        }
        let elapsed = (clock_us() - started) / 1000
        return mcp_parse_call_result(text, elapsed)
    }
    return Err(f"mcp: unsupported transport `{cfg.transport}`")
}
