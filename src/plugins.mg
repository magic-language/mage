struct PluginToolDef {
    name: str
    description: str
    command: str
    args: [str]
    schema_json: str
    timeout_ms: i64
    source_path: str
    allow_mutation: bool
}

struct HookDef {
    event: str
    name: str
    command: str
    args: [str]
    timeout_ms: i64
    fail_closed: bool
}

struct HookOutcome {
    ok: bool
    blocked: bool
    exit_code: i64
    stdout: str
    stderr: str
    hook_name: str
}

struct PluginRegistry {
    tools: [PluginToolDef]
    hooks: [HookDef]
}

fn plugin_registry_empty() -> PluginRegistry {
    return PluginRegistry(tools: [], hooks: [])
}

fn plugins_load_dir(repo_dir: str) -> Result<PluginRegistry, str> needs { fs } {
    let _ = repo_dir
    return Ok(plugin_registry_empty())
}

fn plugins_find_tool(reg: PluginRegistry, name: str) -> Result<PluginToolDef, str> {
    let _ = reg
    return Err(f"plugins: unknown tool `{name}`")
}

fn plugins_tool_to_schema_json(t: PluginToolDef) -> str {
    let _ = t
    return "{}"
}

fn plugins_exec_tool(t: PluginToolDef, args_json: str, cwd: str) -> Result<(bool, str), str> needs { exec } {
    let _ = t
    let _ = args_json
    let _ = cwd
    return Err("plugins: not implemented")
}

fn plugins_run_hooks(reg: PluginRegistry, event: str, payload_json: str, cwd: str) -> Result<[HookOutcome], str> needs { exec } {
    let _ = reg
    let _ = event
    let _ = payload_json
    let _ = cwd
    return Ok([])
}
