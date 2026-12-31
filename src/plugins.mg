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
    errors: [str]
}

fn plugin_registry_empty() -> PluginRegistry {
    return PluginRegistry(tools: [], hooks: [], errors: [])
}

fn plugins_clamp_timeout(v: i64) -> i64 {
    if v < 100 {
        return 100
    }
    if v > 120000 {
        return 120000
    }
    return v
}

fn plugins_valid_ident(name: str) -> bool {
    if name.len() == 0 {
        return false
    }
    let bs = str_to_bytes(name)
    let mut i = 0
    while i < bs.len() {
        let c = bs[i]
        let is_digit = c >= 48 and c <= 57
        let is_upper = c >= 65 and c <= 90
        let is_lower = c >= 97 and c <= 122
        let ok = is_digit or is_upper or is_lower or c == 95 or c == 45
        if not ok {
            return false
        }
        i = i + 1
    }
    return true
}

fn plugins_is_reserved(name: str) -> bool {
    if name == "read" {
        return true
    }
    if name == "write" {
        return true
    }
    if name == "edit" {
        return true
    }
    if name == "search" {
        return true
    }
    if name == "run" {
        return true
    }
    if name == "submit" {
        return true
    }
    if name == "delegate" {
        return true
    }
    if name == "bg_run" {
        return true
    }
    if name == "bg_status" {
        return true
    }
    if name == "bg_kill" {
        return true
    }
    if name == "shell_open" {
        return true
    }
    if name == "shell_exec" {
        return true
    }
    if name == "shell_close" {
        return true
    }
    return false
}

fn plugins_json_bool(j: str, key: str, def: bool) -> Result<bool, str> {
    let mut out = def
    match json_get_raw(j, key) {
        Ok(raw) => {
            if raw == "true" {
                out = true
            } else if raw == "false" {
                out = false
            } else {
                return Err("plugins: invalid boolean for `" + key + "`")
            }
        }
        Err(e) => {
            let _ = e
        }
    }
    return Ok(out)
}

fn plugins_json_unquote(tok: str) -> Result<str, str> {
    if tok.len() < 2 {
        return Err("plugins: args entries must be JSON strings")
    }
    if not tok.starts_with("\"") or not tok.ends_with("\"") {
        return Err("plugins: args entries must be JSON strings")
    }
    let inner = tok.slice(1, tok.len() - 1)
    if not inner.contains("\\") {
        return Ok(inner)
    }
    let bs = str_to_bytes(inner)
    let sb = StrBuf.new(256)
    let mut i = 0
    while i < bs.len() {
        let c = bs[i]
        if c == 92 {
            if i + 1 >= bs.len() {
                return Err("plugins: bad escape in args")
            }
            let n = bs[i + 1]
            if n == 110 {
                sb.push("\n")
            } else if n == 116 {
                sb.push("\t")
            } else if n == 114 {
                sb.push("\r")
            } else if n == 34 {
                sb.push("\"")
            } else if n == 92 {
                sb.push("\\")
            } else if n == 47 {
                sb.push("/")
            } else {
                return Err("plugins: unsupported escape in args")
            }
            i = i + 2
        } else {
            sb.push(inner.slice(i, i + 1))
            i = i + 1
        }
    }
    return Ok(sb.to_str())
}

fn plugins_json_args(j: str) -> Result<[str], str> {
    let mut out: [str] = []
    match json_get_raw(j, "args") {
        Ok(raw) => {
            if not json_valid(raw) {
                return Err("plugins: invalid args JSON")
            }
            match json_array_items(raw) {
                Ok(items) => {
                    let mut i = 0
                    while i < items.len() {
                        let s = match plugins_json_unquote(items[i]) {
                            Ok(v) => {
                                v
                            }
                            Err(e) => {
                                return Err(e)
                            }
                        }
                        out.push(s)
                        i = i + 1
                    }
                }
                Err(e) => {
                    return Err("plugins: invalid args: " + e)
                }
            }
        }
        Err(e) => {
            let _ = e
        }
    }
    return Ok(out)
}

fn plugins_json_timeout(j: str) -> Result<i64, str> {
    let mut out = 15000
    match json_get_i64(j, "timeout_ms") {
        Ok(v) => {
            out = plugins_clamp_timeout(v)
        }
        Err(e) => {
            let _ = e
        }
    }
    return Ok(out)
}

fn plugins_parse_tool(text: str, path: str) -> Result<PluginToolDef, str> {
    if not json_valid(text) {
        return Err("plugins: malformed JSON in " + path)
    }
    let name = match json_get_str(text, "name") {
        Ok(v) => {
            v
        }
        Err(e) => {
            return Err("plugins: tool in " + path + " missing name: " + e)
        }
    }
    if not plugins_valid_ident(name) {
        return Err("plugins: invalid tool name `" + name + "` in " + path)
    }
    if plugins_is_reserved(name) {
        return Err("plugins: tool name `" + name + "` is reserved in " + path)
    }
    let command = match json_get_str(text, "command") {
        Ok(v) => {
            v
        }
        Err(e) => {
            return Err("plugins: tool `" + name + "` missing command: " + e)
        }
    }
    if command.trim().len() == 0 {
        return Err("plugins: tool `" + name + "` has empty command")
    }
    let args = match plugins_json_args(text) {
        Ok(v) => {
            v
        }
        Err(e) => {
            return Err(e)
        }
    }
    let mut description = ""
    match json_get_str(text, "description") {
        Ok(v) => {
            description = v
        }
        Err(e) => {
            let _ = e
        }
    }
    let mut schema_ok = true
    let mut schema_val = "{\"type\":\"object\",\"properties\":{}}"
    match json_get_raw(text, "schema") {
        Ok(v) => {
            if json_valid(v) {
                schema_val = v
            } else {
                schema_ok = false
            }
        }
        Err(e) => {
            let _ = e
        }
    }
    if not schema_ok {
        return Err("plugins: tool `" + name + "` has invalid schema JSON")
    }
    let schema_json = schema_val
    let timeout_ms = match plugins_json_timeout(text) {
        Ok(v) => {
            v
        }
        Err(e) => {
            return Err(e)
        }
    }
    let allow_mutation = match plugins_json_bool(text, "allow_mutation", false) {
        Ok(v) => {
            v
        }
        Err(e) => {
            return Err(e)
        }
    }
    return Ok(PluginToolDef(
        name: name,
        description: description,
        command: command,
        args: args,
        schema_json: schema_json,
        timeout_ms: timeout_ms,
        source_path: path,
        allow_mutation: allow_mutation,
    ))
}

fn plugins_parse_hook(text: str, path: str) -> Result<HookDef, str> {
    if not json_valid(text) {
        return Err("plugins: malformed JSON in " + path)
    }
    let event = match json_get_str(text, "event") {
        Ok(v) => {
            v
        }
        Err(e) => {
            return Err("plugins: hook in " + path + " missing event: " + e)
        }
    }
    let ev_ok = event == "pre_tool" or event == "post_edit" or event == "on_done"
    if not ev_ok {
        return Err("plugins: invalid hook event `" + event + "` in " + path)
    }
    let name = match json_get_str(text, "name") {
        Ok(v) => {
            v
        }
        Err(e) => {
            return Err("plugins: hook in " + path + " missing name: " + e)
        }
    }
    if name.trim().len() == 0 {
        return Err("plugins: hook in " + path + " has empty name")
    }
    let command = match json_get_str(text, "command") {
        Ok(v) => {
            v
        }
        Err(e) => {
            return Err("plugins: hook `" + name + "` missing command: " + e)
        }
    }
    if command.trim().len() == 0 {
        return Err("plugins: hook `" + name + "` has empty command")
    }
    let args = match plugins_json_args(text) {
        Ok(v) => {
            v
        }
        Err(e) => {
            return Err(e)
        }
    }
    let timeout_ms = match plugins_json_timeout(text) {
        Ok(v) => {
            v
        }
        Err(e) => {
            return Err(e)
        }
    }
    let fail_closed = match plugins_json_bool(text, "fail_closed", false) {
        Ok(v) => {
            v
        }
        Err(e) => {
            return Err(e)
        }
    }
    return Ok(HookDef(
        event: event,
        name: name,
        command: command,
        args: args,
        timeout_ms: timeout_ms,
        fail_closed: fail_closed,
    ))
}

fn plugins_sorted_json_names(dir: str) -> Result<[str], str> needs { fs } {
    let names = match fs_list_dir(dir) {
        Ok(v) => {
            v
        }
        Err(e) => {
            return Err("plugins: cannot list " + dir + ": " + e)
        }
    }
    let mut out: [str] = []
    let mut i = 0
    while i < names.len() {
        let n = names[i]
        if n.ends_with(".json") {
            out.push(n)
        }
        i = i + 1
    }
    let mut a = 0
    while a < out.len() {
        let mut b = a + 1
        while b < out.len() {
            if out[b] < out[a] {
                let tmp = out[a]
                out[a] = out[b]
                out[b] = tmp
            }
            b = b + 1
        }
        a = a + 1
    }
    return Ok(out)
}

fn plugins_has_tool(tools: [PluginToolDef], name: str) -> bool {
    let mut i = 0
    while i < tools.len() {
        if tools[i].name == name {
            return true
        }
        i = i + 1
    }
    return false
}

fn plugins_join_errors(errors: [str]) -> str {
    let sb = StrBuf.new(256)
    let mut i = 0
    while i < errors.len() {
        if i > 0 {
            sb.push("; ")
        }
        sb.push(errors[i])
        i = i + 1
    }
    return sb.to_str()
}

fn plugins_load_dir(repo_dir: str) -> Result<PluginRegistry, str> needs { fs } {
    let tools_dir = repo_dir + "/.mage/tools"
    let hooks_dir = repo_dir + "/.mage/hooks"
    let mut tools: [PluginToolDef] = []
    let mut hooks: [HookDef] = []
    let mut errors: [str] = []
    if fs_is_dir(tools_dir) {
        let names = match plugins_sorted_json_names(tools_dir) {
            Ok(v) => {
                v
            }
            Err(e) => {
                return Err(e)
            }
        }
        let mut i = 0
        while i < names.len() {
            let p = tools_dir + "/" + names[i]
            match fs_read_text(p) {
                Ok(text) => {
                    match plugins_parse_tool(text, p) {
                        Ok(def) => {
                            if plugins_has_tool(tools, def.name) {
                                return Err("plugins: duplicate tool name `" + def.name + "` in " + p)
                            }
                            tools.push(def)
                        }
                        Err(e) => {
                            errors.push(e)
                        }
                    }
                }
                Err(e) => {
                    errors.push("plugins: cannot read " + p + ": " + e)
                }
            }
            i = i + 1
        }
    }
    if fs_is_dir(hooks_dir) {
        let names = match plugins_sorted_json_names(hooks_dir) {
            Ok(v) => {
                v
            }
            Err(e) => {
                return Err(e)
            }
        }
        let mut i = 0
        while i < names.len() {
            let p = hooks_dir + "/" + names[i]
            match fs_read_text(p) {
                Ok(text) => {
                    match plugins_parse_hook(text, p) {
                        Ok(def) => {
                            hooks.push(def)
                        }
                        Err(e) => {
                            errors.push(e)
                        }
                    }
                }
                Err(e) => {
                    errors.push("plugins: cannot read " + p + ": " + e)
                }
            }
            i = i + 1
        }
    }
    if errors.len() > 0 and tools.len() == 0 and hooks.len() == 0 {
        return Err(plugins_join_errors(errors))
    }
    return Ok(PluginRegistry(tools: tools, hooks: hooks, errors: errors))
}

fn plugins_load_dir_strict(repo_dir: str) -> Result<PluginRegistry, str> needs { fs } {
    let reg = plugins_load_dir(repo_dir)?
    if reg.errors.len() > 0 {
        return Err(plugins_join_errors(reg.errors))
    }
    return Ok(reg)
}

fn plugins_registry_errors(reg: PluginRegistry) -> [str] {
    return reg.errors
}

fn plugins_find_tool(reg: PluginRegistry, name: str) -> Result<PluginToolDef, str> {
    let mut i = 0
    while i < reg.tools.len() {
        if reg.tools[i].name == name {
            return Ok(reg.tools[i])
        }
        i = i + 1
    }
    return Err("plugins: unknown tool `" + name + "`")
}

fn plugins_tool_to_schema_json(t: PluginToolDef) -> str {
    return "{\"type\":\"function\",\"function\":{\"name\":" + json_escape(t.name) + ",\"description\":" + json_escape(t.description) + ",\"parameters\":" + t.schema_json + "}}"
}

fn plugins_bound(text: str, max_bytes: i64) -> str {
    let bs = str_to_bytes(text)
    if i64(bs.len()) <= max_bytes {
        return text
    }
    return text.slice(0, i64(max_bytes)) + "... (truncated)"
}

fn plugins_bound_combined(out: str, err: str, max_bytes: i64) -> str {
    let mut combined = out
    if err.len() > 0 {
        if out.len() > 0 {
            combined = out + "\n" + err
        } else {
            combined = err
        }
    }
    return plugins_bound(combined, max_bytes)
}

fn plugins_exec_tool(t: PluginToolDef, args_json: str, cwd: str) -> Result<(bool, str), str> needs { exec } {
    let timeout_ms = plugins_clamp_timeout(t.timeout_ms)
    let mut envm: Map<str, str> = {}
    envm.set("MAGE_TOOL_NAME", t.name)
    envm.set("MAGE_REPO_DIR", cwd)
    let res = match exec_run_ex(t.command, t.args, cwd, envm, args_json, timeout_ms) {
        Ok(v) => {
            v
        }
        Err(e) => {
            return Err("plugins: exec failed for `" + t.name + "`: " + e)
        }
    }
    let code = res.0
    let out = res.1
    let err = res.2
    let bounded = plugins_bound_combined(out, err, 16384)
    return Ok((code == 0, bounded))
}

fn plugins_run_hooks(reg: PluginRegistry, event: str, payload_json: str, cwd: str) -> Result<[HookOutcome], str> needs { exec } {
    let ev_ok = event == "pre_tool" or event == "post_edit" or event == "on_done"
    if not ev_ok {
        return Err("plugins: invalid hook event `" + event + "`")
    }
    let mut outcomes: [HookOutcome] = []
    let mut i = 0
    while i < reg.hooks.len() {
        let h = reg.hooks[i]
        if h.event == event {
            let timeout_ms = plugins_clamp_timeout(h.timeout_ms)
            let mut envm: Map<str, str> = {}
            envm.set("MAGE_HOOK_EVENT", event)
            envm.set("MAGE_HOOK_NAME", h.name)
            let mut code = -1
            let mut out_raw = ""
            let mut err_raw = ""
            match exec_run_ex(h.command, h.args, cwd, envm, payload_json, timeout_ms) {
                Ok(v) => {
                    code = v.0
                    out_raw = v.1
                    err_raw = v.2
                }
                Err(e) => {
                    let _ = e
                }
            }
            let out_b = plugins_bound(out_raw, 8192)
            let err_b = plugins_bound(err_raw, 8192)
            let passed = code == 0
            let blocked = (not passed) and h.fail_closed
            outcomes.push(HookOutcome(
                ok: passed,
                blocked: blocked,
                exit_code: code,
                stdout: out_b,
                stderr: err_b,
                hook_name: h.name,
            ))
            if blocked {
                return Ok(outcomes)
            }
        }
        i = i + 1
    }
    return Ok(outcomes)
}
