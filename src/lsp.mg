struct LspServerSpec {
    lang: str
    bin: str
    args: [str]
    root_markers: [str]
}

struct LspDiagnostic {
    file: str
    line: i64
    col: i64
    severity: i64
    code: str
    message: str
}

struct LspLocation {
    file: str
    line: i64
    col: i64
    end_line: i64
    end_col: i64
    preview: str
}

struct LspHover {
    contents: str
    found: bool
}

priv fn lsp_pct_encode(path: str) -> str {
    let n = path.len()
    let sb = StrBuf.new(n + 16)
    let mut i: i64 = 0
    while i < n {
        let ch = path.slice(i, i + 1)
        if ch == "%" {
            sb.push("%25")
        } else if ch == " " {
            sb.push("%20")
        } else {
            sb.push(ch)
        }
        i += 1
    }
    return sb.to_str()
}

priv fn lsp_pct_decode(s: str) -> str {
    let n = s.len()
    let sb = StrBuf.new(n + 8)
    let mut i: i64 = 0
    while i < n {
        let mut step: i64 = 1
        let mut matched = false
        if i + 3 <= n {
            let tri = s.slice(i, i + 3)
            if tri == "%25" {
                sb.push("%")
                step = 3
                matched = true
            } else if tri == "%20" {
                sb.push(" ")
                step = 3
                matched = true
            }
        }
        if not matched {
            sb.push(s.slice(i, i + 1))
        }
        i += step
    }
    return sb.to_str()
}

fn lsp_path_to_uri(path: str) -> str {
    let trimmed = path.trim()
    let mut bare = trimmed
    if trimmed.starts_with("file://") {
        bare = trimmed.slice(7, trimmed.len())
    }
    return f"file://{lsp_pct_encode(bare)}"
}

fn lsp_uri_to_path(uri: str) -> str {
    let trimmed = uri.trim()
    if trimmed.starts_with("file://") {
        return lsp_pct_decode(trimmed.slice(7, trimmed.len()))
    }
    if trimmed.starts_with("file:") {
        return lsp_pct_decode(trimmed.slice(5, trimmed.len()))
    }
    return lsp_pct_decode(trimmed)
}

priv fn lsp_ext_of(file_path: str) -> str {
    let n = file_path.len()
    let mut i: i64 = n - 1
    let mut dot: i64 = 0 - 1
    let mut done = false
    while i >= 0 and not done {
        let ch = file_path.slice(i, i + 1)
        if ch == "." {
            dot = i
            done = true
        } else if ch == "/" {
            done = true
        } else {
            i -= 1
        }
    }
    if dot < 0 {
        return ""
    }
    return file_path.slice(dot, n).to_lower()
}

fn lsp_detect_server(repo_dir: str, file_path: str) -> Result<LspServerSpec, str> {
    let _ = repo_dir
    let ext = lsp_ext_of(file_path)
    if ext == "" {
        return Err(f"lsp: unsupported file `{file_path}` (no extension)")
    }
    if ext == ".mg" {
        return Ok(LspServerSpec(
            lang: "magic",
            bin: "magic",
            args: ["check", "--json"],
            root_markers: ["magic.toml"]
        ))
    }
    if ext == ".rs" {
        return Ok(LspServerSpec(
            lang: "rust",
            bin: "rust-analyzer",
            args: [],
            root_markers: ["Cargo.toml"]
        ))
    }
    if ext == ".go" {
        return Ok(LspServerSpec(
            lang: "go",
            bin: "gopls",
            args: [],
            root_markers: ["go.mod"]
        ))
    }
    if ext == ".ts" or ext == ".tsx" or ext == ".js" or ext == ".jsx" {
        return Ok(LspServerSpec(
            lang: "typescript",
            bin: "typescript-language-server",
            args: ["--stdio"],
            root_markers: ["package.json", "tsconfig.json"]
        ))
    }
    if ext == ".py" {
        return Ok(LspServerSpec(
            lang: "python",
            bin: "pyright-langserver",
            args: ["--stdio"],
            root_markers: ["pyproject.toml"]
        ))
    }
    return Err(f"lsp: unsupported file `{file_path}`")
}

fn lsp_encode_frame(json_body: str) -> str {
    return f"Content-Length: {json_body.len()}\r\n\r\n{json_body}"
}

priv fn lsp_all_digits(s: str) -> bool {
    if s.len() == 0 {
        return false
    }
    let n = s.len()
    let mut i: i64 = 0
    while i < n {
        let ch = s.slice(i, i + 1)
        if ch < "0" or ch > "9" {
            return false
        }
        i += 1
    }
    return true
}

priv fn lsp_find_header_end(raw: str, start: i64) -> i64 {
    let n = raw.len()
    let mut i = start
    while i + 4 <= n {
        if raw.slice(i, i + 4) == "\r\n\r\n" {
            return i
        }
        i += 1
    }
    return -1
}

priv fn lsp_parse_content_length(header_block: str) -> Result<i64, str> {
    let lines = header_block.split("\r\n")
    let mut found = false
    let mut value: i64 = 0
    for line in lines {
        let colon = line.find(":")
        if colon > 0 {
            let name = line.slice(0, colon).trim().to_lower()
            if name == "content-length" {
                let val_str = line.slice(colon + 1, line.len()).trim()
                if not lsp_all_digits(val_str) {
                    return Err(f"lsp: invalid Content-Length `{val_str}`")
                }
                match val_str.parse_i64() {
                    Some(v) => {
                        if v > 16777216 {
                            return Err(f"lsp: Content-Length too large: {v}")
                        }
                        value = v
                        found = true
                    }
                    None => {
                        return Err(f"lsp: invalid Content-Length `{val_str}`")
                    }
                }
            }
        }
    }
    if not found {
        return Err("lsp: missing Content-Length header")
    }
    return Ok(value)
}

fn lsp_decode_frames(raw: str) -> Result<([str], str), str> {
    let n = raw.len()
    let mut frames: [str] = []
    let mut pos: i64 = 0
    let mut tail_from: i64 = 0
    let mut stop = false
    while pos < n and not stop {
        let hdr_end = lsp_find_header_end(raw, pos)
        if hdr_end < 0 {
            stop = true
        } else {
            let header_block = raw.slice(pos, hdr_end)
            let clen = match lsp_parse_content_length(header_block) {
                Ok(v) => v
                Err(e) => {
                    return Err(e)
                }
            }
            let body_start = hdr_end + 4
            let body_end = body_start + clen
            if body_end > n {
                stop = true
            } else {
                frames.push(raw.slice(body_start, body_end))
                pos = body_end
                tail_from = pos
            }
        }
    }
    return Ok((frames, raw.slice(tail_from, n)))
}

fn lsp_build_initialize_req(id: i64, root_uri: str) -> str {
    let uri_json = json_escape(root_uri)
    return f"{{\"jsonrpc\":\"2.0\",\"id\":{id},\"method\":\"initialize\",\"params\":{{\"processId\":null,\"rootUri\":{uri_json},\"capabilities\":{{\"textDocument\":{{\"synchronization\":{{\"didSave\":true}},\"hover\":{{\"contentFormat\":[\"markdown\",\"plaintext\"]}},\"definition\":{{\"linkSupport\":true}},\"references\":{{}},\"publishDiagnostics\":{{}}}}}}}}}}"
}

fn lsp_build_did_open_notif(uri: str, lang_id: str, text: str) -> str {
    let uri_json = json_escape(uri)
    let lang_json = json_escape(lang_id)
    let text_json = json_escape(text)
    return f"{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":{uri_json},\"languageId\":{lang_json},\"version\":1,\"text\":{text_json}}}}}}}"
}

fn lsp_send_initialized_notif() -> str {
    return "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}"
}

fn lsp_build_hover_req(id: i64, uri: str, line: i64, col: i64) -> str {
    let uri_json = json_escape(uri)
    return f"{{\"jsonrpc\":\"2.0\",\"id\":{id},\"method\":\"textDocument/hover\",\"params\":{{\"textDocument\":{{\"uri\":{uri_json}}},\"position\":{{\"line\":{line},\"character\":{col}}}}}}}"
}

fn lsp_build_definition_req(id: i64, uri: str, line: i64, col: i64) -> str {
    let uri_json = json_escape(uri)
    return f"{{\"jsonrpc\":\"2.0\",\"id\":{id},\"method\":\"textDocument/definition\",\"params\":{{\"textDocument\":{{\"uri\":{uri_json}}},\"position\":{{\"line\":{line},\"character\":{col}}}}}}}"
}

fn lsp_build_references_req(id: i64, uri: str, line: i64, col: i64) -> str {
    let uri_json = json_escape(uri)
    return f"{{\"jsonrpc\":\"2.0\",\"id\":{id},\"method\":\"textDocument/references\",\"params\":{{\"textDocument\":{{\"uri\":{uri_json}}},\"position\":{{\"line\":{line},\"character\":{col}}},\"context\":{{\"includeDeclaration\":true}}}}}}"
}

priv fn lsp_j_str_or(obj: str, key: str, dflt: str) -> str {
    match json_get_str(obj, key) {
        Ok(v) => return v
        Err(_) => return dflt
    }
}

priv fn lsp_j_i64_or(obj: str, key: str, dflt: i64) -> i64 {
    match json_get_i64(obj, key) {
        Ok(v) => return v
        Err(_) => return dflt
    }
}

priv fn lsp_j_raw_or(obj: str, key: str, dflt: str) -> str {
    match json_get_raw(obj, key) {
        Ok(v) => return v
        Err(_) => return dflt
    }
}

priv fn lsp_json_unescape(inner: str) -> str {
    let n = inner.len()
    let sb = StrBuf.new(n + 8)
    let mut i: i64 = 0
    while i < n {
        let ch = inner.slice(i, i + 1)
        if ch == "\\" and i + 1 < n {
            let nxt = inner.slice(i + 1, i + 2)
            if nxt == "n" {
                sb.push("\n")
            } else if nxt == "t" {
                sb.push("\t")
            } else if nxt == "r" {
                sb.push("\r")
            } else if nxt == "\"" {
                sb.push("\"")
            } else if nxt == "\\" {
                sb.push("\\")
            } else if nxt == "/" {
                sb.push("/")
            } else {
                sb.push(nxt)
            }
            i += 2
        } else {
            sb.push(ch)
            i += 1
        }
    }
    return sb.to_str()
}

priv fn lsp_json_unquote(lit: str) -> str {
    let n = lit.len()
    if n >= 2 and lit.starts_with("\"") and lit.ends_with("\"") {
        return lsp_json_unescape(lit.slice(1, n - 1))
    }
    return lit
}

priv fn lsp_j_code(obj: str, key: str) -> str {
    let mut got = ""
    match json_get_str(obj, key) {
        Ok(v) => {
            got = v
        }
        Err(_) => {
            got = ""
        }
    }
    if got != "" {
        return got
    }
    match json_get_raw(obj, key) {
        Ok(r) => {
            if r == "null" {
                return ""
            }
            if r.len() >= 2 and r.starts_with("\"") and r.ends_with("\"") {
                return lsp_json_unescape(r.slice(1, r.len() - 1))
            }
            return r
        }
        Err(_) => {
            return ""
        }
    }
}

priv fn lsp_rpc_error_message(msg: str) -> str {
    match json_get_raw(msg, "error") {
        Ok(raw) => {
            if raw == "null" or raw.trim() == "" {
                return ""
            }
            match json_get_str(raw, "message") {
                Ok(m) => {
                    if m == "" {
                        return raw
                    }
                    return m
                }
                Err(_) => {
                    return raw
                }
            }
        }
        Err(_) => {
            return ""
        }
    }
}

priv fn lsp_resp_id(msg_json: str) -> i64 {
    let t = msg_json.trim()
    if not json_valid(t) {
        return -1
    }
    let raw = match json_get_raw(t, "id") {
        Ok(v) => v
        Err(_) => {
            return -1
        }
    }
    let rt = raw.trim()
    if rt == "" or rt == "null" {
        return -1
    }
    match rt.parse_i64() {
        Some(v) => {
            return v
        }
        None => {
            return -1
        }
    }
}

fn lsp_correlate(frames: [str], want_id: i64) -> Result<str, str> {
    let mut matched = ""
    let mut skipped = 0
    let mut i = 0
    while i < frames.len() {
        let t = frames[i].trim()
        if t != "" and json_valid(t) {
            if lsp_resp_id(t) == want_id {
                matched = t
            } else {
                skipped += 1
            }
        } else {
            skipped += 1
        }
        i += 1
    }
    if matched == "" {
        if skipped > 0 {
            return Err(f"lsp: no response matching id {want_id} ({skipped} skipped frames)")
        }
        return Err(f"lsp: no response matching id {want_id}")
    }
    let em = lsp_rpc_error_message(matched)
    if em != "" {
        return Err(f"lsp: rpc error: {em}")
    }
    return Ok(matched)
}

priv fn lsp_notif_doc_uri(msg_json: str) -> str {
    let t = msg_json.trim()
    if not json_valid(t) {
        return ""
    }
    let params = lsp_j_raw_or(t, "params", "")
    if params == "" {
        return ""
    }
    return lsp_j_str_or(params, "uri", "")
}

fn lsp_correlate_diagnostics(frames: [str], doc_uri: str) -> Result<[LspDiagnostic], str> {
    let mut out: [LspDiagnostic] = []
    let want_path = lsp_uri_to_path(doc_uri)
    let mut seen = false
    let mut i = 0
    while i < frames.len() {
        let t = frames[i].trim()
        let uri = lsp_notif_doc_uri(t)
        if uri != "" and lsp_uri_to_path(uri) == want_path {
            match lsp_parse_diagnostics_notif(t) {
                Ok(diags) => {
                    seen = true
                    for d in diags {
                        out.push(d)
                    }
                }
                Err(e) => {
                    return Err(e)
                }
            }
        }
        i += 1
    }
    if not seen {
        return Err(f"lsp: no publishDiagnostics notification for `{want_path}`")
    }
    return Ok(out)
}
priv fn lsp_parse_location_obj(obj: str) -> LspLocation {
    let mut uri = lsp_j_str_or(obj, "uri", "")
    if uri == "" {
        uri = lsp_j_str_or(obj, "targetUri", "")
    }
    let mut range = ""
    if uri != "" {
        range = lsp_j_raw_or(obj, "range", "")
    }
    if range == "" {
        range = lsp_j_raw_or(obj, "targetSelectionRange", "")
    }
    if range == "" {
        range = lsp_j_raw_or(obj, "targetRange", "")
    }
    let mut line: i64 = 0
    let mut col: i64 = 0
    let mut end_line: i64 = 0
    let mut end_col: i64 = 0
    if range != "" {
        let start = lsp_j_raw_or(range, "start", "")
        if start != "" {
            line = lsp_j_i64_or(start, "line", 0)
            col = lsp_j_i64_or(start, "character", 0)
        }
        let end = lsp_j_raw_or(range, "end", "")
        if end != "" {
            end_line = lsp_j_i64_or(end, "line", 0)
            end_col = lsp_j_i64_or(end, "character", 0)
        }
    }
    return LspLocation(
        file: lsp_uri_to_path(uri),
        line: line,
        col: col,
        end_line: end_line,
        end_col: end_col,
        preview: ""
    )
}

fn lsp_parse_diagnostics_notif(msg_json: str) -> Result<[LspDiagnostic], str> {
    let t = msg_json.trim()
    if not json_valid(t) {
        return Err("lsp: invalid diagnostics notification json")
    }
    let em = lsp_rpc_error_message(t)
    if em != "" {
        return Err(f"lsp: rpc error: {em}")
    }
    let params = lsp_j_raw_or(t, "params", "")
    if params == "" {
        return Err("lsp: missing params in diagnostics notification")
    }
    let file_path = lsp_uri_to_path(lsp_j_str_or(params, "uri", ""))
    let diags_raw = lsp_j_raw_or(params, "diagnostics", "[]")
    let items = match json_array_items(diags_raw) {
        Ok(v) => v
        Err(e) => {
            return Err(f"lsp: diagnostics is not an array: {e}")
        }
    }
    let mut out: [LspDiagnostic] = []
    for it in items {
        let range = lsp_j_raw_or(it, "range", "")
        let mut line: i64 = 0
        let mut col: i64 = 0
        if range != "" {
            let start = lsp_j_raw_or(range, "start", "")
            if start != "" {
                line = lsp_j_i64_or(start, "line", 0)
                col = lsp_j_i64_or(start, "character", 0)
            }
        }
        out.push(LspDiagnostic(
            file: file_path,
            line: line,
            col: col,
            severity: lsp_j_i64_or(it, "severity", 0),
            code: lsp_j_code(it, "code"),
            message: lsp_j_str_or(it, "message", "")
        ))
    }
    return Ok(out)
}

fn lsp_parse_locations_resp(msg_json: str) -> Result<[LspLocation], str> {
    let t = msg_json.trim()
    if not json_valid(t) {
        return Err("lsp: invalid locations response json")
    }
    let em = lsp_rpc_error_message(t)
    if em != "" {
        return Err(f"lsp: rpc error: {em}")
    }
    let res = match json_get_raw(t, "result") {
        Ok(r) => r
        Err(_) => {
            return Err("lsp: missing result in locations response")
        }
    }
    let trimmed_res = res.trim()
    if trimmed_res == "" or trimmed_res == "null" {
        return Ok([])
    }
    let mut out: [LspLocation] = []
    if trimmed_res.starts_with("[") {
        let items = match json_array_items(trimmed_res) {
            Ok(v) => v
            Err(e) => {
                return Err(f"lsp: invalid locations array: {e}")
            }
        }
        for it in items {
            if it.trim().starts_with("{") {
                out.push(lsp_parse_location_obj(it))
            } else {
                return Err("lsp: location entry is not an object")
            }
        }
        return Ok(out)
    }
    if trimmed_res.starts_with("{") {
        out.push(lsp_parse_location_obj(trimmed_res))
        return Ok(out)
    }
    return Err("lsp: unsupported locations result shape")
}

fn lsp_validate_initialize(frames: [str], want_id: i64) -> Result<str, str> {
    let t = lsp_correlate(frames, want_id)?
    let res = match json_get_raw(t, "result") {
        Ok(r) => r
        Err(_) => {
            return Err("lsp: missing result in initialize response")
        }
    }
    if not res.trim().starts_with("{") {
        return Err("lsp: invalid initialize response result")
    }
    return Ok(t)
}

priv fn lsp_hover_piece(piece_json: str) -> str {
    let t = piece_json.trim()
    if t.len() >= 2 and t.starts_with("\"") and t.ends_with("\"") {
        return lsp_json_unquote(t)
    }
    if t.starts_with("{") {
        let v = lsp_j_str_or(t, "value", "")
        if v != "" {
            return v
        }
        let markup = lsp_j_raw_or(t, "value", "")
        if markup != "" {
            return lsp_json_unquote(markup)
        }
    }
    return ""
}

fn lsp_parse_hover_resp(msg_json: str) -> Result<LspHover, str> {
    let t = msg_json.trim()
    if not json_valid(t) {
        return Err("lsp: invalid hover response json")
    }
    let em = lsp_rpc_error_message(t)
    if em != "" {
        return Err(f"lsp: rpc error: {em}")
    }
    let res = match json_get_raw(t, "result") {
        Ok(r) => r
        Err(_) => {
            return Err("lsp: missing result in hover response")
        }
    }
    let trimmed_res = res.trim()
    if trimmed_res == "" or trimmed_res == "null" {
        return Ok(LspHover(contents: "", found: false))
    }
    let mut contents = ""
    if trimmed_res.starts_with("\"") {
        contents = lsp_json_unquote(trimmed_res)
    } else if trimmed_res.starts_with("[") {
        let items = match json_array_items(trimmed_res) {
            Ok(v) => v
            Err(e) => {
                return Err(f"lsp: invalid hover contents array: {e}")
            }
        }
        let sb = StrBuf.new(128)
        let mut first = true
        for it in items {
            let piece = lsp_hover_piece(it)
            if piece != "" {
                if not first {
                    sb.push("\n\n")
                }
                sb.push(piece)
                first = false
            }
        }
        contents = sb.to_str()
    } else if trimmed_res.starts_with("{") {
        let inner = lsp_j_raw_or(trimmed_res, "contents", "")
        if inner == "" {
            contents = lsp_hover_piece(trimmed_res)
        } else {
            let inner_trim = inner.trim()
            if inner_trim.starts_with("[") {
                let items = match json_array_items(inner_trim) {
                    Ok(v) => v
                    Err(e) => {
                        return Err(f"lsp: invalid hover contents array: {e}")
                    }
                }
                let sb = StrBuf.new(128)
                let mut first = true
                for it in items {
                    let piece = lsp_hover_piece(it)
                    if piece != "" {
                        if not first {
                            sb.push("\n\n")
                        }
                        sb.push(piece)
                        first = false
                    }
                }
                contents = sb.to_str()
            } else {
                contents = lsp_hover_piece(inner_trim)
            }
        }
    } else {
        return Err("lsp: unsupported hover result shape")
    }
    if contents == "" {
        return Ok(LspHover(contents: "", found: false))
    }
    return Ok(LspHover(contents: contents, found: true))
}

fn lsp_run_stdio_exchange(bin: str, args: [str], cwd: str, frames_stdin: str, timeout_ms: i64) -> Result<[str], str> needs { exec } {
    let trimmed_bin = bin.trim()
    if trimmed_bin == "" {
        return Err("lsp: empty server binary")
    }
    let eff_timeout = clamp(timeout_ms, 100, 120000)
    let workdir = if cwd.trim() == "" { "." } else { cwd.trim() }
    let env_map: Map<str, str> = {}
    let run_res = exec_run_ex(trimmed_bin, args, workdir, env_map, frames_stdin, eff_timeout)
    match run_res {
        Err(e) => {
            return Err(f"lsp: exec failed: {e}")
        }
        Ok(tup) => {
            let (exit_code, stdout, stderr) = tup
            if exit_code != 0 {
                let clip = if stderr.trim() != "" { stderr.trim() } else { stdout.trim() }
                let short = if clip.len() > 200 { clip.slice(0, 200) } else { clip }
                return Err(f"lsp: server exited with code {exit_code}: {short}")
            }
            match lsp_decode_frames(stdout) {
                Err(e) => {
                    return Err(e)
                }
                Ok(pair) => {
                    let (frames, tail) = pair
                    if tail != "" {
                        return Err(f"lsp: {tail.len()} unparsed trailing bytes after last frame")
                    }
                    return Ok(frames)
                }
            }
        }
    }
}

priv fn lsp_signature_bits(sig: str) -> (bool, bool) {
    let mut want_init = false
    let mut need_id = false
    let mut i = 0
    while i < sig.len() {
        let ch = sig.slice(i, i + 1)
        if ch == "i" {
            want_init = true
        } else if ch == "r" {
            need_id = true
        }
        i += 1
    }
    return (want_init, need_id)
}

fn lsp_run_protocol_exchange(bin: str, args: [str], cwd: str, frames_stdin: str, timeout_ms: i64, sig: str) -> Result<[str], str> needs { exec } {
    let bits = lsp_signature_bits(sig)
    let want_init = bits.0
    let need_id = bits.1
    let frames = lsp_run_stdio_exchange(bin, args, cwd, frames_stdin, timeout_ms)?
    if want_init {
        let init_ok = if need_id {
            lsp_validate_initialize(frames, 1)
        } else {
            lsp_validate_initialize(frames, 0)
        }
        match init_ok {
            Ok(_v) => {}
            Err(e) => {
                return Err(e)
            }
        }
    }
    return Ok(frames)
}
