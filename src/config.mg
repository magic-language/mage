struct ModelRoute {
    name: str
    protocol: str
    provider: str
    model: str
    base_url: str
    api_key_env: str
    billing_mode: str
    cli_bin: str
    max_tokens: i64
    timeout_ms: i64
}

struct RoleRoutes {
    default_route: str
    planner: str
    worker: str
    reviewer: str
    fast: str
    overrides: Map<str, str>
}

struct MageConfig {
    routes: Map<str, ModelRoute>
    roles: RoleRoutes
    default_verify_cmd: str
    max_workers: i64
    budget_micro_usd: i64
    compact_trigger_pct: i64
}

fn default_single_route(api_url: str, api_key_env: str, model: str) -> ModelRoute {
    let proto = cfg_proto_for_url(api_url)
    let prov = cfg_provider_for_protocol(proto)
    let bmode = cfg_billing_for_protocol(proto)
    return ModelRoute(
        name: "default",
        protocol: proto,
        provider: prov,
        model: model,
        base_url: api_url,
        api_key_env: api_key_env,
        billing_mode: bmode,
        cli_bin: "",
        max_tokens: 16384,
        timeout_ms: 120000
    )
}

priv fn cfg_provider_for_protocol(proto: str) -> str {
    if proto == "anthropic_messages" {
        return "anthropic"
    }
    if proto == "openai_codex" {
        return "openai-codex"
    }
    if proto == "github_copilot" {
        return "github-copilot"
    }
    if proto == "gemini" {
        return "google"
    }
    if proto == "openrouter" {
        return "openrouter"
    }
    if proto == "local" {
        return "local"
    }
    if proto == "cli_bridge" {
        return "cli"
    }
    return "openai"
}

priv fn cfg_billing_for_protocol(proto: str) -> str {
    if proto == "cli_bridge" or proto == "openai_codex" or proto == "github_copilot" {
        return "subscription"
    }
    if proto == "local" {
        return "local_free"
    }
    return "api_metered"
}

priv fn cfg_base_url_for_protocol(proto: str) -> str {
    if proto == "anthropic_messages" {
        return "https://api.anthropic.com/v1/messages"
    }
    if proto == "openai_codex" {
        return "https://chatgpt.com/backend-api/codex/responses"
    }
    if proto == "github_copilot" {
        return "https://api.githubcopilot.com/chat/completions"
    }
    if proto == "gemini" {
        return "https://generativelanguage.googleapis.com/v1beta/models"
    }
    if proto == "openai_chat" {
        return "https://api.openai.com/v1/chat/completions"
    }
    if proto == "openrouter" {
        return "https://openrouter.ai/api/v1/chat/completions"
    }
    if proto == "local" {
        return "http://127.0.0.1:11434/v1/chat/completions"
    }
    return "https://api.openai.com/v1/responses"
}

priv fn cfg_key_env_for_protocol(proto: str) -> str {
    if proto == "anthropic_messages" {
        return "ANTHROPIC_API_KEY"
    }
    if proto == "openai_codex" {
        return "OPENAI_CODEX_ACCESS_TOKEN"
    }
    if proto == "github_copilot" {
        return "COPILOT_GITHUB_TOKEN"
    }
    if proto == "gemini" {
        return "GEMINI_API_KEY"
    }
    if proto == "openrouter" {
        return "OPENROUTER_API_KEY"
    }
    return "OPENAI_API_KEY"
}

fn compact_trigger_pct_min() -> i64 {
    return 20
}

fn compact_trigger_pct_max() -> i64 {
    return 95
}

fn clamp_compact_trigger_pct(pct: i64) -> i64 {
    let lo = compact_trigger_pct_min()
    let hi = compact_trigger_pct_max()
    if pct < lo {
        return lo
    }
    if pct > hi {
        return hi
    }
    return pct
}

fn compact_trigger_pct_in_range(pct: i64) -> bool {
    return pct >= compact_trigger_pct_min() and pct <= compact_trigger_pct_max()
}

priv fn cfg_explicit_key(route: str, field: str) -> str {
    return route + "|" + field
}

priv fn cfg_is_explicit(explicit: Map<str, str>, route: str, field: str) -> bool {
    match explicit.get(cfg_explicit_key(route, field)) {
        Some(_) => return true
        None => return false
    }
}

priv fn cfg_mark_explicit(explicit: Map<str, str>, route: str, field: str) -> Map<str, str> {
    let mut m = explicit
    m.set(cfg_explicit_key(route, field), "1")
    return m
}

fn empty_mage_config() -> MageConfig {
    let empty_routes: Map<str, ModelRoute> = {}
    let empty_ov: Map<str, str> = {}
    return MageConfig(
        routes: empty_routes,
        roles: RoleRoutes(
            default_route: "default",
            planner: "",
            worker: "",
            reviewer: "",
            fast: "",
            overrides: empty_ov
        ),
        default_verify_cmd: "",
        max_workers: 4,
        budget_micro_usd: 500000,
        compact_trigger_pct: 75
    )
}

priv fn cfg_digit_val(ch: str) -> i64 {
    let digits = "0123456789"
    let mut i = 0
    while i < 10 {
        if digits[i..i + 1] == ch {
            return i
        }
        i = i + 1
    }
    return -1
}

priv fn cfg_parse_i64(raw: str) -> Result<i64, str> {
    let s = raw.trim()
    if s.len() == 0 {
        return Err("config: empty integer value")
    }
    let mut idx = 0
    let mut neg = false
    if s[0..1] == "-" {
        neg = true
        idx = 1
    } else if s[0..1] == "+" {
        idx = 1
    }
    if idx >= s.len() {
        return Err(f"config: invalid integer '{raw}'")
    }
    let first = idx
    let limit = if neg { 8 } else { 7 }
    let mut acc: i64 = 0
    while idx < s.len() {
        let ch = s[idx..idx + 1]
        if ch == "_" and idx > first and idx + 1 < s.len() and cfg_digit_val(s[idx - 1..idx]) >= 0 and cfg_digit_val(s[idx + 1..idx + 2]) >= 0 {
            idx += 1
            continue
        }
        let d = cfg_digit_val(ch)
        if d < 0 or (idx == first and d == 0 and idx + 1 < s.len()) {
            return Err(f"config: invalid integer '{raw}'")
        }
        if acc < -922337203685477580 or (acc == -922337203685477580 and d > limit) {
            return Err(f"config: integer overflow in '{raw}'")
        }
        acc = acc * 10 - d
        idx += 1
    }
    return Ok(if neg { acc } else { 0 - acc })
}

priv fn cfg_strip_comment(line: str) -> Result<str, str> {
    let mut in_d = false
    let mut in_s = false
    let mut i = 0
    while i < line.len() {
        let ch = line[i..i + 1]
        if in_d {
            if ch == "\\" {
                i = i + 2
                continue
            }
            if ch == "\"" {
                in_d = false
            }
            i = i + 1
            continue
        }
        if in_s {
            if ch == "'" {
                in_s = false
            }
            i = i + 1
            continue
        }
        if ch == "\"" {
            in_d = true
        } else if ch == "'" {
            in_s = true
        } else if ch == "#" {
            return Ok(line[..i])
        }
        i = i + 1
    }
    if in_d or in_s {
        return Err("config: unclosed quote")
    }
    return Ok(line)
}

priv fn cfg_parse_string(raw: str) -> Result<str, str> {
    let v = raw.trim()
    if v.len() < 2 {
        return Err("config: expected a quoted string")
    }
    let quote = v[..1]
    let end = v.len() - 1
    if (quote != "'" and quote != "\"") or v[end..] != quote {
        return Err("config: expected a quoted string")
    }
    for i in 1..end {
        let b = v.byte_at(i)
        if (b < 32 and b != 9) or b == 127 {
            return Err("config: unescaped control character in string")
        }
    }
    if quote == "'" {
        let inner = v[1..end]
        if inner.contains("'") { return Err("config: extra content after string") }
        return Ok(inner)
    }
    let mut i = 1
    while i < end {
        let b = v.byte_at(i)
        if b == 34 { return Err("config: extra content after string") }
        if b == 92 {
            i += 1
            if i >= end or not [34, 92, 98, 116, 110, 102, 114, 117].contains(v.byte_at(i)) {
                return Err("config: invalid basic string escape")
            }
        }
        i += 1
    }
    let json = v.replace("\t", "\\t")
    if not json_valid(json) {
        return Err("config: invalid basic string")
    }
    return json_parse_str(json)
}

priv fn cfg_has_nul(text: str) -> bool {
    for i in 0..text.len() {
        if text.byte_at(i) == 0 { return true }
    }
    return false
}

priv fn cfg_parse_key(raw: str) -> Result<str, str> {
    if raw.starts_with("'") or raw.starts_with("\"") {
        return cfg_parse_string(raw)
    }
    if not cfg_valid_path_ident(raw) {
        return Err(f"config: invalid key '{raw}'")
    }
    return Ok(raw)
}

priv fn cfg_validate_unused_value(raw: str) -> Result<void, str> {
    if raw.starts_with("'") or raw.starts_with("\"") {
        let _ = cfg_parse_string(raw)?
        return Ok()
    }
    if raw == "true" or raw == "false" or cfg_parse_i64(raw).is_ok() {
        return Ok()
    }
    return Err(f"config: unsupported or malformed value '{raw}'")
}

priv fn cfg_split_kv(line: str) -> Result<(str, str), str> {
    let mut in_d = false
    let mut in_s = false
    let mut i = 0
    while i < line.len() {
        let ch = line[i..i + 1]
        if in_d {
            if ch == "\\" {
                i = i + 2
                continue
            }
            if ch == "\"" {
                in_d = false
            }
            i = i + 1
            continue
        }
        if in_s {
            if ch == "'" {
                in_s = false
            }
            i = i + 1
            continue
        }
        if ch == "\"" {
            in_d = true
        } else if ch == "'" {
            in_s = true
        } else if ch == "=" {
            let left = line[..i].trim()
            let right = line[i + 1..].trim()
            return Ok((left, right))
        }
        i = i + 1
    }
    if in_d or in_s {
        return Err("config: unclosed quote")
    }
    return Err("config: expected key = value")
}

priv fn cfg_split_first_dot(s: str) -> (str, str) {
    let mut i = 0
    while i < s.len() {
        if s[i..i + 1] == "." {
            return (s[..i], s[i + 1..])
        }
        i = i + 1
    }
    return (s, "")
}

priv fn cfg_valid_ident(s: str) -> bool {
    if s.len() == 0 {
        return false
    }
    let mut i = 0
    while i < s.len() {
        let ch = s[i..i + 1]
        let is_low = ch >= "a" and ch <= "z"
        let is_up = ch >= "A" and ch <= "Z"
        let is_num = cfg_digit_val(ch) >= 0
        if not (is_low or is_up or is_num or ch == "_" or ch == "-") {
            return false
        }
        i = i + 1
    }
    return true
}

priv fn cfg_valid_path_ident(s: str) -> bool {
    if s.len() == 0 {
        return false
    }
    let mut seg = ""
    let mut i = 0
    while i < s.len() {
        let ch = s[i..i + 1]
        if ch == "." {
            if not cfg_valid_ident(seg) {
                return false
            }
            seg = ""
        } else {
            seg = seg + ch
        }
        i = i + 1
    }
    return cfg_valid_ident(seg)
}

priv fn cfg_parse_into(base: MageConfig, raw_toml: str) -> Result<MageConfig, str> {
    let lines = raw_toml.lines()
    let mut routes = base.routes
    let mut touched: [str] = []
    let mut explicit: Map<str, str> = {}
    let mut overrides = base.roles.overrides
    let mut default_route = base.roles.default_route
    let mut planner = base.roles.planner
    let mut worker = base.roles.worker
    let mut reviewer = base.roles.reviewer
    let mut fast = base.roles.fast
    let mut verify_cmd = base.default_verify_cmd
    let mut max_workers = base.max_workers
    let mut budget = base.budget_micro_usd
    let mut compact = base.compact_trigger_pct
    let mut sec_kind = "top"
    let mut section = ""
    let mut cur_route = ""
    let mut sections: Set<str> = Set::new()
    let mut keys: Set<str> = Set::new()

    for raw_line in lines {
        let stripped = cfg_strip_comment(raw_line)?
        let line = stripped.trim()
        if line.len() == 0 {
            continue
        }
        if line[0..1] == "[" {
            if line[line.len() - 1..line.len()] != "]" {
                return Err(f"config: malformed section header '{line}'")
            }
            let inner = line[1..line.len() - 1].trim()
            if inner.len() == 0 {
                return Err("config: empty section header")
            }
            if sections.contains(inner) {
                return Err(f"config: duplicate section '[{inner}]'")
            }
            sections.insert(inner)
            section = inner
            if inner == "mage" or inner == "defaults" {
                sec_kind = "settings"
                cur_route = ""
                continue
            }
            if inner == "roles" {
                sec_kind = "roles"
                cur_route = ""
                continue
            }
            if inner == "routes" {
                return Err("config: section [routes] requires a route name")
            }
            let (head, tail) = cfg_split_first_dot(inner)
            if head == "routes" {
                if not cfg_valid_path_ident(tail) {
                    return Err(f"config: invalid route name in section '[{inner}]'")
                }
                sec_kind = "route"
                cur_route = tail
                let mut seen = false
                for t in touched {
                    if t == cur_route {
                        seen = true
                    }
                }
                if not seen {
                    touched.push(cur_route)
                }
                let known = match routes.get(cur_route) {
                    Some(r) => r
                    None => ModelRoute(
                        name: cur_route,
                        protocol: "",
                        provider: "",
                        model: "",
                        base_url: "",
                        api_key_env: "",
                        billing_mode: "",
                        cli_bin: "",
                        max_tokens: 0,
                        timeout_ms: 0
                    )
                }
                routes.set(cur_route, known)
                continue
            }
            if not cfg_valid_path_ident(inner) {
                return Err(f"config: malformed section header '[{inner}]'")
            }
            sec_kind = "unknown"
            cur_route = ""
            continue
        }
        let (raw_key, raw_val) = cfg_split_kv(line)?
        let key = cfg_parse_key(raw_key)?
        let policy = ["default_verify_cmd", "max_workers", "budget_micro_usd", "compact_trigger_pct"].contains(key)
        let key_section = if policy and (sec_kind == "top" or sec_kind == "settings") { "" } else { section }
        let canon = if sec_kind == "roles" and key == "default_route" { "default" } else { key }
        let identity = json_escape(key_section) + ":" + json_escape(canon)
        if keys.contains(identity) {
            return Err(f"config: duplicate key '{key}'")
        }
        keys.insert(identity)
        if sec_kind == "route" {
            let mut cur = match routes.get(cur_route) {
                Some(r) => r
                None => ModelRoute(
                    name: cur_route,
                    protocol: "",
                    provider: "",
                    model: "",
                    base_url: "",
                    api_key_env: "",
                    billing_mode: "",
                    cli_bin: "",
                    max_tokens: 0,
                    timeout_ms: 0
                )
            }
            if key == "protocol" {
                cur.protocol = cfg_parse_string(raw_val)?
                explicit = cfg_mark_explicit(explicit, cur_route, "protocol")
            } else if key == "provider" {
                cur.provider = cfg_parse_string(raw_val)?
                explicit = cfg_mark_explicit(explicit, cur_route, "provider")
            } else if key == "model" {
                cur.model = cfg_parse_string(raw_val)?
            } else if key == "base_url" {
                cur.base_url = cfg_parse_string(raw_val)?
                explicit = cfg_mark_explicit(explicit, cur_route, "base_url")
            } else if key == "api_key_env" {
                cur.api_key_env = cfg_parse_string(raw_val)?
                explicit = cfg_mark_explicit(explicit, cur_route, "api_key_env")
            } else if key == "billing_mode" {
                cur.billing_mode = cfg_parse_string(raw_val)?
                explicit = cfg_mark_explicit(explicit, cur_route, "billing_mode")
            } else if key == "cli_bin" {
                cur.cli_bin = cfg_parse_string(raw_val)?
            } else if key == "max_tokens" {
                let n = cfg_parse_i64(raw_val)?
                if n <= 0 {
                    return Err(f"config: max_tokens must be positive in route '{cur_route}'")
                }
                cur.max_tokens = n
            } else if key == "timeout_ms" {
                let n = cfg_parse_i64(raw_val)?
                if n <= 0 {
                    return Err(f"config: timeout_ms must be positive in route '{cur_route}'")
                }
                cur.timeout_ms = n
            } else {
                cfg_validate_unused_value(raw_val)?
            }
            routes.set(cur_route, cur)
            continue
        }
        if sec_kind == "roles" {
            let val = cfg_parse_string(raw_val)?
            if key == "default" or key == "default_route" {
                default_route = val
            } else if key == "planner" {
                planner = val
            } else if key == "worker" {
                worker = val
            } else if key == "reviewer" {
                reviewer = val
            } else if key == "fast" {
                fast = val
            } else if key != "" {
                overrides.set(key, val)
            }
            continue
        }
        if sec_kind == "settings" or sec_kind == "top" {
            if key == "default_verify_cmd" {
                verify_cmd = cfg_parse_string(raw_val)?
                if verify_cmd.trim() == "" or cfg_has_nul(verify_cmd) {
                    return Err("config: default_verify_cmd must be a nonblank command string")
                }
            } else if key == "max_workers" {
                let n = cfg_parse_i64(raw_val)?
                if n <= 0 {
                    return Err("config: max_workers must be positive")
                }
                max_workers = n
            } else if key == "budget_micro_usd" {
                let n = cfg_parse_i64(raw_val)?
                if n < 0 {
                    return Err("config: budget_micro_usd must be non-negative")
                }
                budget = n
            } else if key == "compact_trigger_pct" {
                let n = cfg_parse_i64(raw_val)?
                if not compact_trigger_pct_in_range(n) {
                    return Err(f"config: compact_trigger_pct must be within {compact_trigger_pct_min()}..{compact_trigger_pct_max()}")
                }
                compact = clamp_compact_trigger_pct(n)
            } else {
                cfg_validate_unused_value(raw_val)?
            }
            continue
        }
        cfg_validate_unused_value(raw_val)?
    }

    for nm in touched {
        let cur = match routes.get(nm) {
            Some(r) => r
            None => continue
        }
        let proto_explicit = cfg_is_explicit(explicit, nm, "protocol")
        let mut proto = cur.protocol
        if proto == "" {
            if cur.cli_bin != "" {
                proto = "cli_bridge"
            } else {
                proto = cfg_proto_for_url(cur.base_url)
            }
        }
        let mut prov = cur.provider
        if not cfg_is_explicit(explicit, nm, "provider") and (prov == "" or proto_explicit) {
            prov = cfg_provider_for_protocol(proto)
        }
        let mut bmode = cur.billing_mode
        if not cfg_is_explicit(explicit, nm, "billing_mode") and (bmode == "" or proto_explicit) {
            bmode = cfg_billing_for_protocol(proto)
        }
        let mut burl = cur.base_url
        if not cfg_is_explicit(explicit, nm, "base_url") and (burl == "" or proto_explicit) {
            burl = cfg_base_url_for_protocol(proto)
        }
        let mut kenv = cur.api_key_env
        if not cfg_is_explicit(explicit, nm, "api_key_env") and (kenv == "" or proto_explicit) {
            kenv = cfg_key_env_for_protocol(proto)
        }
        let mut mtok = cur.max_tokens
        if mtok <= 0 {
            mtok = 16384
        }
        let mut tms = cur.timeout_ms
        if tms <= 0 {
            tms = 120000
        }
        routes.set(nm, ModelRoute(
            name: nm,
            protocol: proto,
            provider: prov,
            model: cur.model,
            base_url: burl,
            api_key_env: kenv,
            billing_mode: bmode,
            cli_bin: cur.cli_bin,
            max_tokens: mtok,
            timeout_ms: tms
        ))
    }

    return Ok(MageConfig(
        routes: routes,
        roles: RoleRoutes(
            default_route: default_route,
            planner: planner,
            worker: worker,
            reviewer: reviewer,
            fast: fast,
            overrides: overrides
        ),
        default_verify_cmd: verify_cmd,
        max_workers: max_workers,
        budget_micro_usd: budget,
        compact_trigger_pct: compact
    ))
}

fn parse_config_toml(raw_toml: str) -> Result<MageConfig, str> {
    return cfg_parse_into(empty_mage_config(), raw_toml)
}

priv fn cfg_env_or(key: str, fallback: str) -> str needs { env } {
    match env_get(key) {
        Some(v) => {
            if v.trim() != "" {
                return v.trim()
            }
            return fallback
        }
        None => return fallback
    }
}

priv fn cfg_path_exists(path: str) -> Result<bool, str> needs { fs } {
    match fs_exists(path) {
        Ok(exists) {
            if exists { return Ok(true) }
        }
        Err(e) => return Err(f"config {path}: cannot inspect file: {e}")
    }
    let mut slash = -1
    for i in 0..path.len() {
        if path.byte_at(i) == 47 { slash = i }
    }
    let name = path[slash + 1..]
    let parent = if slash < 0 { "." } else if slash == 0 { "/" } else { path[..slash] }
    if name == "" or not cfg_path_exists(parent)? { return Ok(false) }
    let entries = match fs_list_dir(parent) {
        Ok(names) => names
        Err(e) => return Err(f"config {path}: cannot inspect parent directory: {e}")
    }
    if entries.contains(name) {
        return Err(f"config {path}: directory entry exists but its target is missing")
    }
    return Ok(false)
}

priv fn cfg_read_layer(base: MageConfig, path: str) -> Result<MageConfig, str> needs { fs } {
    if fs_is_dir(path) {
        return Err(f"config {path}: expected a file, found a directory")
    }
    let raw = match fs_read_text(path) {
        Ok(text) => text
        Err(e) => return Err(f"config {path}: cannot read file: {e}")
    }
    match cfg_parse_into(base, raw) {
        Ok(cfg) => return Ok(cfg)
        Err(e) => return Err(f"config {path}: {e}")
    }
}

fn load_mage_config_with_user(repo_dir: str, user_path: str) -> Result<MageConfig, str> needs { fs, env } {
    let mut cfg = empty_mage_config()
    if user_path != "" {
        if not cfg_path_exists(user_path)? {
            return Err(f"config {user_path}: explicitly named file does not exist")
        }
        cfg = cfg_read_layer(cfg, user_path)?
    }
    let preferred = f"{repo_dir}/.mage/config.toml"
    let fallback = f"{repo_dir}/mage.toml"
    if cfg_path_exists(preferred)? {
        cfg = cfg_read_layer(cfg, preferred)?
    } else if cfg_path_exists(fallback)? {
        cfg = cfg_read_layer(cfg, fallback)?
    }
    let api_url = cfg_env_or("MAGE_API_URL", "")
    let model = cfg_env_or("MAGE_MODEL", "gpt-5")
    let routes_has_default = match cfg.routes.get("default") {
        Some(_) => true
        None => false
    }
    if not routes_has_default and api_url != "" {
        let r = default_single_route(api_url, cfg_key_env_for_protocol(cfg_proto_for_url(api_url)), model)
        let mut routes = cfg.routes
        routes.set("default", r)
        let mut default_route = cfg.roles.default_route
        if default_route == "" {
            default_route = "default"
        }
        cfg = MageConfig(
            routes: routes,
            roles: RoleRoutes(
                default_route: default_route,
                planner: cfg.roles.planner,
                worker: cfg.roles.worker,
                reviewer: cfg.roles.reviewer,
                fast: cfg.roles.fast,
                overrides: cfg.roles.overrides
            ),
            default_verify_cmd: cfg.default_verify_cmd,
            max_workers: cfg.max_workers,
            budget_micro_usd: cfg.budget_micro_usd,
            compact_trigger_pct: cfg.compact_trigger_pct
        )
    }
    return Ok(cfg)
}

fn load_mage_config(repo_dir: str) -> Result<MageConfig, str> needs { fs, env } {
    let explicit_path = cfg_env_or("MAGE_CONFIG", "")
    if explicit_path != "" {
        return load_mage_config_with_user(repo_dir, explicit_path)
    }
    let home = cfg_env_or("HOME", "")
    if home != "" {
        let path = f"{home}/.config/mage/config.toml"
        if cfg_path_exists(path)? {
            return load_mage_config_with_user(repo_dir, path)
        }
    }
    return load_mage_config_with_user(repo_dir, "")
}

priv fn cfg_proto_for_url(api_url: str) -> str {
    let low_url = api_url.to_lower()
    if low_url.contains("chatgpt.com/backend-api/codex") {
        return "openai_codex"
    }
    if low_url.contains("githubcopilot.com") {
        return "github_copilot"
    }
    if low_url.contains("anthropic") or low_url.ends_with("/messages") {
        return "anthropic_messages"
    }
    if low_url.contains("generativelanguage.googleapis.com") or low_url.contains(":generatecontent") or low_url.contains("/v1beta/models") {
        return "gemini"
    }
    if low_url.contains("/responses") {
        return "openai_responses"
    }
    if low_url.contains("openrouter.ai") {
        return "openrouter"
    }
    if low_url.contains("127.0.0.1") or low_url.contains("localhost") {
        return "local"
    }
    return "openai_chat"
}

priv fn cfg_route_for_override(ov: str) -> ModelRoute {
    let mut idx = 0
    let mut colon = -1
    while idx < ov.len() {
        if ov[idx..idx + 1] == ":" {
            colon = idx
            break
        }
        idx = idx + 1
    }
    if colon > 0 {
        let proto = ov[..colon].trim()
        let model = ov[colon + 1..].trim()
        let base = cfg_base_url_for_protocol(proto)
        return ModelRoute(
            name: ov,
            protocol: proto,
            provider: cfg_provider_for_protocol(proto),
            model: model,
            base_url: base,
            api_key_env: cfg_key_env_for_protocol(proto),
            billing_mode: cfg_billing_for_protocol(proto),
            cli_bin: "",
            max_tokens: 16384,
            timeout_ms: 120000
        )
    }
    return default_single_route("https://api.openai.com/v1/responses", "OPENAI_API_KEY", ov)
}

fn resolve_role_route(cfg: MageConfig, role: str, cli_override: str) -> ModelRoute {
    let ov = cli_override.trim()
    if ov != "" {
        match cfg.routes.get(ov) {
            Some(r) => return r
            None {}
        }
        return cfg_route_for_override(ov)
    }
    let mut role_name = ""
    if role == "planner" {
        role_name = cfg.roles.planner
    } else if role == "worker" {
        role_name = cfg.roles.worker
    } else if role == "reviewer" {
        role_name = cfg.roles.reviewer
    } else if role == "fast" {
        role_name = cfg.roles.fast
    } else if role == "default" {
        role_name = cfg.roles.default_route
    }
    if role_name.trim() == "" and role.trim() != "" {
        match cfg.roles.overrides.get(role.trim()) {
            Some(v) => role_name = v
            None {}
        }
    }
    if role_name.trim() != "" {
        match cfg.routes.get(role_name.trim()) {
            Some(r) => return r
            None {}
        }
    }
    match cfg.routes.get(cfg.roles.default_route) {
        Some(r) => return r
        None {}
    }
    return default_single_route("https://api.openai.com/v1/responses", "OPENAI_API_KEY", "gpt-5")
}
