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

fn mcp_parse_servers_toml(toml_text: str) -> Result<[McpServerConfig], str> {
    let _ = toml_text
    return Ok([])
}

fn mcp_parse_qualified_name(qname: str) -> Result<(str, str), str> {
    return Err(f"mcp: invalid qualified name `{qname}`")
}

fn mcp_build_initialize_req(id: i64) -> str {
    let _ = id
    return "{}"
}

fn mcp_build_list_tools_req(id: i64) -> str {
    let _ = id
    return "{}"
}

fn mcp_build_call_tool_req(id: i64, tool_name: str, args_json: str) -> str {
    let _ = id
    let _ = tool_name
    let _ = args_json
    return "{}"
}

fn mcp_parse_tools_list(server_name: str, resp_json: str) -> Result<[McpToolSpec], str> {
    let _ = server_name
    let _ = resp_json
    return Ok([])
}

fn mcp_parse_call_result(resp_json: str, elapsed_ms: i64) -> Result<McpCallResult, str> {
    let _ = resp_json
    return Ok(McpCallResult(ok: false, is_error: true, text: "", raw_json: "", elapsed_ms: elapsed_ms))
}

fn mcp_discover_tools(cfg: McpServerConfig) -> Result<[McpToolSpec], str> needs { exec, net, clock } {
    let _ = cfg
    return Err("mcp: not implemented")
}

fn mcp_call_tool(cfg: McpServerConfig, tool_name: str, args_json: str) -> Result<McpCallResult, str> needs { exec, net, clock } {
    let _ = cfg
    let _ = tool_name
    let _ = args_json
    return Err("mcp: not implemented")
}
