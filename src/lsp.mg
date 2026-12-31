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

fn lsp_path_to_uri(path: str) -> str {
    return f"file://{path}"
}

fn lsp_uri_to_path(uri: str) -> str {
    return uri
}

fn lsp_detect_server(repo_dir: str, file_path: str) -> Result<LspServerSpec, str> {
    let _ = repo_dir
    return Err(f"lsp: unsupported file `{file_path}`")
}

fn lsp_encode_frame(json_body: str) -> str {
    return f"Content-Length: {json_body.len()}\r\n\r\n{json_body}"
}

fn lsp_decode_frames(raw: str) -> Result<([str], str), str> {
    return Ok(([], raw))
}

fn lsp_build_initialize_req(id: i64, root_uri: str) -> str {
    let _ = id
    let _ = root_uri
    return "{}"
}

fn lsp_build_did_open_notif(uri: str, lang_id: str, text: str) -> str {
    let _ = uri
    let _ = lang_id
    let _ = text
    return "{}"
}

fn lsp_build_hover_req(id: i64, uri: str, line: i64, col: i64) -> str {
    let _ = id
    let _ = uri
    let _ = line
    let _ = col
    return "{}"
}

fn lsp_build_definition_req(id: i64, uri: str, line: i64, col: i64) -> str {
    let _ = id
    let _ = uri
    let _ = line
    let _ = col
    return "{}"
}

fn lsp_build_references_req(id: i64, uri: str, line: i64, col: i64) -> str {
    let _ = id
    let _ = uri
    let _ = line
    let _ = col
    return "{}"
}

fn lsp_parse_diagnostics_notif(msg_json: str) -> Result<[LspDiagnostic], str> {
    let _ = msg_json
    return Ok([])
}

fn lsp_parse_locations_resp(msg_json: str) -> Result<[LspLocation], str> {
    let _ = msg_json
    return Ok([])
}

fn lsp_parse_hover_resp(msg_json: str) -> Result<LspHover, str> {
    let _ = msg_json
    return Ok(LspHover(contents: "", found: false))
}

fn lsp_run_stdio_exchange(bin: str, args: [str], cwd: str, frames_stdin: str, timeout_ms: i64) -> Result<[str], str> needs { exec } {
    let _ = bin
    let _ = args
    let _ = cwd
    let _ = frames_stdin
    let _ = timeout_ms
    return Err("lsp: not implemented")
}
