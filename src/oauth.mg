struct OAuthCred {
    token: str
    account_id: str
    source: str
    expired: bool
    is_oauth: bool
}

fn oauth_empty() -> OAuthCred {
    return OAuthCred(
        token: "",
        account_id: "",
        source: "",
        expired: false,
        is_oauth: false
    )
}

priv fn oauth_env_str(key: str) -> str needs { env } {
    match env_get(key) {
        Some(v) => return v.trim()
        None => return ""
    }
}

priv fn oauth_discovery_disabled() -> bool needs { env } {
    let v = oauth_env_str("MAGE_NO_OAUTH_DISCOVERY").to_lower()
    return v == "1" or v == "true" or v == "yes"
}

priv fn oauth_read_json_file(path: str) -> str needs { fs } {
    if path.trim() == "" {
        return ""
    }
    let exists = match fs_exists(path) {
        Ok(b) => b
        Err(_) => false
    }
    if not exists {
        return ""
    }
    match fs_read_text(path) {
        Ok(raw) {
            let t = raw.trim()
            if t != "" and json_valid(t) {
                return t
            }
            return ""
        }
        Err(_) => return ""
    }
}

priv fn oauth_j_str(obj: str, key: str) -> str {
    if obj == "" or not json_valid(obj) {
        return ""
    }
    match json_get_str(obj, key) {
        Ok(v) => return v.trim()
        Err(_) => return ""
    }
}

priv fn oauth_j_raw(obj: str, key: str) -> str {
    if obj == "" or not json_valid(obj) {
        return ""
    }
    match json_get_raw(obj, key) {
        Ok(v) => return v.trim()
        Err(_) => return ""
    }
}

priv fn oauth_j_i64(obj: str, key: str) -> i64 {
    if obj == "" or not json_valid(obj) {
        return 0
    }
    match json_get_i64(obj, key) {
        Ok(v) => return v
        Err(_) => return 0
    }
}

priv fn oauth_is_expired(expires_ms: i64, now_unix_ms: i64) -> bool {
    if expires_ms <= 0 or now_unix_ms <= 0 {
        return false
    }
    return now_unix_ms >= expires_ms
}

fn is_anthropic_oauth_token(token: str) -> bool {
    return token.trim().starts_with("sk-ant-oat")
}

fn discover_anthropic_oauth_in(home: str, now_unix_ms: i64, allow_env: bool) -> OAuthCred needs { fs, env } {
    let env_tok = if allow_env { oauth_env_str("CLAUDE_CODE_OAUTH_TOKEN") } else { "" }
    return discover_anthropic_oauth_with_env_token(home, now_unix_ms, env_tok)
}

fn discover_anthropic_oauth_with_env_token(home: str, now_unix_ms: i64, env_tok: str) -> OAuthCred needs { fs } {
    if is_anthropic_oauth_token(env_tok) {
        return OAuthCred(
            token: env_tok.trim(),
            account_id: "",
            source: "env:CLAUDE_CODE_OAUTH_TOKEN",
            expired: false,
            is_oauth: true
        )
    }
    let h = home.trim()
    if h == "" {
        return oauth_empty()
    }
    let mut saw_expired = false
    let mut expired_src = ""

    let claude_raw = oauth_read_json_file(f"{h}/.claude/.credentials.json")
    if claude_raw != "" {
        let sub = oauth_j_raw(claude_raw, "claudeAiOauth")
        let tok = oauth_j_str(sub, "accessToken")
        let exp = oauth_j_i64(sub, "expiresAt")
        if is_anthropic_oauth_token(tok) {
            if oauth_is_expired(exp, now_unix_ms) {
                saw_expired = true
                expired_src = "file:~/.claude/.credentials.json"
            } else {
                return OAuthCred(
                    token: tok,
                    account_id: "",
                    source: "file:~/.claude/.credentials.json",
                    expired: false,
                    is_oauth: true
                )
            }
        }
    }

    let pi_raw = oauth_read_json_file(f"{h}/.pi/agent/auth.json")
    if pi_raw != "" {
        let sub = oauth_j_raw(pi_raw, "anthropic")
        let tok = oauth_j_str(sub, "access")
        let exp = oauth_j_i64(sub, "expires")
        if is_anthropic_oauth_token(tok) {
            if oauth_is_expired(exp, now_unix_ms) {
                saw_expired = true
                if expired_src == "" {
                    expired_src = "file:~/.pi/agent/auth.json"
                }
            } else {
                return OAuthCred(
                    token: tok,
                    account_id: "",
                    source: "file:~/.pi/agent/auth.json",
                    expired: false,
                    is_oauth: true
                )
            }
        }
    }

    if saw_expired {
        return OAuthCred(
            token: "",
            account_id: "",
            source: expired_src,
            expired: true,
            is_oauth: true
        )
    }
    return oauth_empty()
}

fn discover_codex_oauth_in(home: str, now_unix_ms: i64, allow_env: bool) -> OAuthCred needs { fs, env } {
    if allow_env {
        let env_tok = oauth_env_str("OPENAI_CODEX_ACCESS_TOKEN")
        if env_tok != "" {
            let env_acct = oauth_env_str("OPENAI_CODEX_ACCOUNT_ID")
            return OAuthCred(
                token: env_tok,
                account_id: env_acct,
                source: "env:OPENAI_CODEX_ACCESS_TOKEN",
                expired: false,
                is_oauth: true
            )
        }
    }
    let h = home.trim()
    if h == "" {
        return oauth_empty()
    }
    let mut saw_expired = false
    let mut expired_src = ""

    let codex_raw = oauth_read_json_file(f"{h}/.codex/auth.json")
    if codex_raw != "" {
        let toks = oauth_j_raw(codex_raw, "tokens")
        let tok = oauth_j_str(toks, "access_token")
        let acct = oauth_j_str(toks, "account_id")
        if tok != "" {
            return OAuthCred(
                token: tok,
                account_id: acct,
                source: "file:~/.codex/auth.json",
                expired: false,
                is_oauth: true
            )
        }
    }

    let pi_raw = oauth_read_json_file(f"{h}/.pi/agent/auth.json")
    if pi_raw != "" {
        let sub = oauth_j_raw(pi_raw, "openai-codex")
        let tok = oauth_j_str(sub, "access")
        let acct = oauth_j_str(sub, "accountId")
        let exp = oauth_j_i64(sub, "expires")
        if tok != "" {
            if oauth_is_expired(exp, now_unix_ms) {
                saw_expired = true
                expired_src = "file:~/.pi/agent/auth.json"
            } else {
                return OAuthCred(
                    token: tok,
                    account_id: acct,
                    source: "file:~/.pi/agent/auth.json",
                    expired: false,
                    is_oauth: true
                )
            }
        }
    }

    if saw_expired {
        return OAuthCred(
            token: "",
            account_id: "",
            source: expired_src,
            expired: true,
            is_oauth: true
        )
    }
    return oauth_empty()
}

fn discover_copilot_oauth_in(home: str, now_unix_ms: i64, allow_env: bool) -> OAuthCred needs { fs, env } {
    if allow_env {
        let env_tok = oauth_env_str("COPILOT_GITHUB_TOKEN")
        if env_tok != "" {
            return OAuthCred(
                token: env_tok,
                account_id: "",
                source: "env:COPILOT_GITHUB_TOKEN",
                expired: false,
                is_oauth: true
            )
        }
    }
    let h = home.trim()
    if h == "" {
        return oauth_empty()
    }
    let pi_raw = oauth_read_json_file(f"{h}/.pi/agent/auth.json")
    if pi_raw != "" {
        let sub = oauth_j_raw(pi_raw, "github-copilot")
        let tok = oauth_j_str(sub, "access")
        let exp = oauth_j_i64(sub, "expires")
        if tok != "" {
            if oauth_is_expired(exp, now_unix_ms) {
                return OAuthCred(
                    token: "",
                    account_id: "",
                    source: "file:~/.pi/agent/auth.json",
                    expired: true,
                    is_oauth: true
                )
            }
            return OAuthCred(
                token: tok,
                account_id: "",
                source: "file:~/.pi/agent/auth.json",
                expired: false,
                is_oauth: true
            )
        }
    }
    return oauth_empty()
}

fn discover_oauth_for_protocol(proto: str) -> OAuthCred needs { fs, env, clock } {
    if oauth_discovery_disabled() {
        return oauth_empty()
    }
    let home = oauth_env_str("HOME")
    let now_u = now_ms()
    if proto == "anthropic_messages" {
        return discover_anthropic_oauth_in(home, now_u, true)
    }
    if proto == "openai_codex" {
        return discover_codex_oauth_in(home, now_u, true)
    }
    if proto == "github_copilot" {
        return discover_copilot_oauth_in(home, now_u, true)
    }
    return oauth_empty()
}

fn discover_default_subscription_in(home: str, now_unix_ms: i64, allow_env: bool) -> str needs { fs, env } {
    let codex = discover_codex_oauth_in(home, now_unix_ms, allow_env)
    if codex.token != "" {
        return "openai_codex"
    }
    let anth = discover_anthropic_oauth_in(home, now_unix_ms, allow_env)
    if anth.token != "" {
        return "anthropic_messages"
    }
    let cop = discover_copilot_oauth_in(home, now_unix_ms, allow_env)
    if cop.token != "" {
        return "github_copilot"
    }
    return ""
}

fn discover_default_subscription() -> str needs { fs, env, clock } {
    if oauth_discovery_disabled() {
        return ""
    }
    return discover_default_subscription_in(oauth_env_str("HOME"), now_ms(), true)
}
