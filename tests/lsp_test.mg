import ../src/lsp

test "lsp scaffold compiles" {
    let framed = lsp_encode_frame("{}")
    assert framed.contains("Content-Length:")
}

test "lsp uri encoding round trips spaces and percent" {
    let uri = lsp_path_to_uri("/repo/src/a b.mg")
    assert uri == "file:///repo/src/a%20b.mg"
    assert lsp_uri_to_path(uri) == "/repo/src/a b.mg"
    let pct = lsp_path_to_uri("/repo/50%done.mg")
    assert pct == "file:///repo/50%25done.mg"
    assert lsp_uri_to_path(pct) == "/repo/50%done.mg"
    assert lsp_uri_to_path("file:///tmp/plain.mg") == "/tmp/plain.mg"
    assert lsp_path_to_uri("/tmp/plain.mg") == "file:///tmp/plain.mg"
}

test "lsp detect server maps extensions and rejects unknown" {
    let mg = lsp_detect_server("/repo", "/repo/src/main.mg")?
    assert mg.lang == "magic"
    assert mg.bin == "magic"
    assert mg.args.len() == 2
    assert mg.args[0] == "check"
    assert mg.args[1] == "--json"
    assert mg.root_markers.len() == 1
    assert mg.root_markers[0] == "magic.toml"
    let rs = lsp_detect_server("/repo", "src/lib.rs")?
    assert rs.lang == "rust"
    assert rs.bin == "rust-analyzer"
    assert rs.args.len() == 0
    assert rs.root_markers[0] == "Cargo.toml"
    let go = lsp_detect_server("/repo", "cmd/main.go")?
    assert go.lang == "go"
    assert go.bin == "gopls"
    assert go.root_markers[0] == "go.mod"
    let ts = lsp_detect_server("/repo", "web/app.TSX")?
    assert ts.lang == "typescript"
    assert ts.bin == "typescript-language-server"
    assert ts.args[0] == "--stdio"
    assert ts.root_markers.len() == 2
    let js = lsp_detect_server("/repo", "web/a.js")?
    assert js.lang == "typescript"
    let py = lsp_detect_server("/repo", "pkg/mod.py")?
    assert py.lang == "python"
    assert py.bin == "pyright-langserver"
    assert py.root_markers[0] == "pyproject.toml"
    assert lsp_detect_server("/repo", "Makefile").is_err()
    assert lsp_detect_server("/repo", "").is_err()
    assert lsp_detect_server("/repo", "notes.txt").is_err()
}

test "lsp frame encode and decode single message" {
    let body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}"
    let frame = lsp_encode_frame(body)
    assert frame.starts_with("Content-Length: ")
    assert frame.contains("\r\n\r\n")
    let (frames, tail) = lsp_decode_frames(frame)?
    assert frames.len() == 1
    assert frames[0] == body
    assert tail == ""
}

test "lsp decode multiple frames plus leftover tail" {
    let b1 = "{\"id\":1}"
    let b2 = "{\"id\":22}"
    let good = f"{lsp_encode_frame(b1)}{lsp_encode_frame(b2)}"
    let partial_body = "{\"id\":333}"
    let partial = f"Content-Length: {partial_body.len()}\r\n\r\n{partial_body.slice(0, 4)}"
    let raw = f"{good}{partial}"
    let (frames, tail) = lsp_decode_frames(raw)?
    assert frames.len() == 2
    assert frames[0] == b1
    assert frames[1] == b2
    assert tail == partial
    let empty = lsp_decode_frames("")?
    assert empty.0.len() == 0
    assert empty.1 == ""
    let only_garbage = lsp_decode_frames("Content-Length: 12\r\n")?
    assert only_garbage.0.len() == 0
    assert only_garbage.1 == "Content-Length: 12\r\n"
}

test "lsp decode accepts case-insensitive and extra headers" {
    let body = "{\"ok\":true}"
    let raw = f"content-length: {body.len()}\r\nContent-Type: application/vscode-jsonrpc; charset=utf-8\r\nX-Extra: 1\r\n\r\n{body}"
    let (frames, tail) = lsp_decode_frames(raw)?
    assert frames.len() == 1
    assert frames[0] == body
    assert tail == ""
    let upper = f"CONTENT-LENGTH: {body.len()}\r\n\r\n{body}"
    let (f2, t2) = lsp_decode_frames(upper)?
    assert f2.len() == 1
    assert f2[0] == body
    assert t2 == ""
    let zero = lsp_decode_frames("Content-Length: 0\r\n\r\n")?
    assert zero.0.len() == 1
    assert zero.0[0] == ""
}

test "lsp decode rejects malformed content length headers" {
    assert lsp_decode_frames("Content-Length: -5\r\n\r\n{}").is_err()
    assert lsp_decode_frames("Content-Length: abc\r\n\r\n{}").is_err()
    assert lsp_decode_frames("Content-Length: \r\n\r\n{}").is_err()
    assert lsp_decode_frames("Content-Length: 16777217\r\n\r\n{}").is_err()
    assert lsp_decode_frames("Content-Length: 99999999999\r\n\r\n{}").is_err()
    assert lsp_decode_frames("Content-Type: x\r\n\r\n{}").is_err()
}

test "lsp json-rpc request builders emit valid json" {
    let init = lsp_build_initialize_req(7, "file:///repo")
    assert json_valid(init)
    assert json_get_i64(init, "id")? == 7
    assert json_get_str(init, "method")? == "initialize"
    assert json_get_str(init, "jsonrpc")? == "2.0"
    assert init.contains("file:///repo")
    let src_text = r#"fn "main"() {}"#
    let open = lsp_build_did_open_notif("file:///repo/a b.mg", "magic", src_text)
    assert json_valid(open)
    assert json_get_str(open, "method")? == "textDocument/didOpen"
    assert open.contains("\"languageId\":\"magic\"")
    assert open.contains("file:///repo/a b.mg")
    assert open.contains("textDocument")
    let hover = lsp_build_hover_req(2, "file:///repo/a.mg", 10, 4)
    assert json_valid(hover)
    assert json_get_str(hover, "method")? == "textDocument/hover"
    assert hover.contains("\"line\":10")
    assert hover.contains("\"character\":4")
    let defn = lsp_build_definition_req(3, "file:///repo/a.mg", 1, 0)
    assert json_valid(defn)
    assert json_get_str(defn, "method")? == "textDocument/definition"
    let refs = lsp_build_references_req(4, "file:///repo/a.mg", 1, 0)
    assert json_valid(refs)
    assert json_get_str(refs, "method")? == "textDocument/references"
}

test "lsp parses publish diagnostics notification" {
    let msg = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///repo/src/a.mg\",\"diagnostics\":[{\"range\":{\"start\":{\"line\":2,\"character\":5},\"end\":{\"line\":2,\"character\":9}},\"severity\":1,\"code\":\"E0101\",\"message\":\"bad type\"},{\"range\":{\"start\":{\"line\":9,\"character\":0},\"end\":{\"line\":9,\"character\":1}},\"severity\":2,\"message\":\"unused\"}]}}"
    let diags = lsp_parse_diagnostics_notif(msg)?
    assert diags.len() == 2
    assert diags[0].file == "/repo/src/a.mg"
    assert diags[0].line == 2
    assert diags[0].col == 5
    assert diags[0].severity == 1
    assert diags[0].code == "E0101"
    assert diags[0].message == "bad type"
    assert diags[1].line == 9
    assert diags[1].severity == 2
    assert diags[1].message == "unused"
    let empty = lsp_parse_diagnostics_notif("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///r/a.mg\",\"diagnostics\":[]}}")?
    assert empty.len() == 0
    assert lsp_parse_diagnostics_notif("not json").is_err()
    assert lsp_parse_diagnostics_notif("{\"jsonrpc\":\"2.0\",\"method\":\"x\"}").is_err()
    assert lsp_parse_diagnostics_notif("{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32600,\"message\":\"invalid request\"}}").is_err()
}

test "lsp parses location response shapes and rpc errors" {
    let single = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"uri\":\"file:///repo/src/a.mg\",\"range\":{\"start\":{\"line\":1,\"character\":3},\"end\":{\"line\":1,\"character\":8}}}}"
    let locs = lsp_parse_locations_resp(single)?
    assert locs.len() == 1
    assert locs[0].file == "/repo/src/a.mg"
    assert locs[0].line == 1
    assert locs[0].col == 3
    assert locs[0].end_line == 1
    assert locs[0].end_col == 8
    let arr = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":[{\"uri\":\"file:///r/a.mg\",\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}}},{\"uri\":\"file:///r/b.mg\",\"range\":{\"start\":{\"line\":4,\"character\":2},\"end\":{\"line\":5,\"character\":0}}}]}"
    let many = lsp_parse_locations_resp(arr)?
    assert many.len() == 2
    assert many[1].file == "/r/b.mg"
    assert many[1].line == 4
    assert many[1].end_line == 5
    let link = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":[{\"originSelectionRange\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}},\"targetUri\":\"file:///r/target.mg\",\"targetRange\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":10,\"character\":0}},\"targetSelectionRange\":{\"start\":{\"line\":6,\"character\":1},\"end\":{\"line\":6,\"character\":4}}}]}"
    let links = lsp_parse_locations_resp(link)?
    assert links.len() == 1
    assert links[0].file == "/r/target.mg"
    assert links[0].line == 6
    assert links[0].col == 1
    let null_res = lsp_parse_locations_resp("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":null}")?
    assert null_res.len() == 0
    let err_resp = lsp_parse_locations_resp("{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32602,\"message\":\"bad position\"}}")
    assert err_resp.is_err()
    assert lsp_parse_locations_resp("garbage").is_err()
}

test "lsp parses hover response shapes and rpc errors" {
    let str_res = lsp_parse_hover_resp("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":\"fn add(a: i64) -> i64\"}")?
    assert str_res.found
    assert str_res.contents == "fn add(a: i64) -> i64"
    let obj_res = lsp_parse_hover_resp("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"contents\":{\"kind\":\"markdown\",\"value\":\"**fn** add\"}}}")?
    assert obj_res.found
    assert obj_res.contents == "**fn** add"
    let arr_res = lsp_parse_hover_resp("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"contents\":[\"line one\",{\"language\":\"magic\",\"value\":\"fn add\"}]}}")?
    assert arr_res.found
    assert arr_res.contents == "line one\n\nfn add"
    let null_res = lsp_parse_hover_resp("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":null}")?
    assert not null_res.found
    assert null_res.contents == ""
    let err_res = lsp_parse_hover_resp("{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32601,\"message\":\"no hover\"}}")
    assert err_res.is_err()
    assert lsp_parse_hover_resp("this is not json").is_err()
}

test "lsp live stdio mock server completes initialize hover and definition exchange" with exec {
    let root_uri = lsp_path_to_uri("/repo")
    let doc_uri = lsp_path_to_uri("/repo/src/a b.mg")
    let f_init = lsp_encode_frame(lsp_build_initialize_req(1, root_uri))
    let f_open = lsp_encode_frame(lsp_build_did_open_notif(doc_uri, "magic", "fn add(a: i64) -> i64 { return a }"))
    let f_hover = lsp_encode_frame(lsp_build_hover_req(2, doc_uri, 0, 3))
    let f_def = lsp_encode_frame(lsp_build_definition_req(3, doc_uri, 0, 3))
    let frames_stdin = f"{f_init}{f_open}{f_hover}{f_def}"
    let init_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{\"hoverProvider\":true,\"definitionProvider\":true,\"referencesProvider\":true}}}"
    let hover_body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"contents\":{\"kind\":\"markdown\",\"value\":\"fn add(a: i64) -> i64\"}}}"
    let def_body = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":[{\"uri\":\"file:///repo/src/a%20b.mg\",\"range\":{\"start\":{\"line\":4,\"character\":0},\"end\":{\"line\":4,\"character\":6}}}]}"
    let resp = f"{lsp_encode_frame(init_body)}{lsp_encode_frame(hover_body)}{lsp_encode_frame(def_body)}"
    let script = f"data=$(cat); if [ -z \"$data\" ]; then echo 'no stdin' >&2; exit 9; fi; printf '%s' '{resp}'"
    let out = lsp_run_stdio_exchange("/bin/sh", ["-c", script], "/tmp", frames_stdin, 5000)?
    assert out.len() == 3
    assert out[0] == init_body
    assert out[1] == hover_body
    assert out[2] == def_body
    let hover = lsp_parse_hover_resp(out[1])?
    assert hover.found
    assert hover.contents == "fn add(a: i64) -> i64"
    let locs = lsp_parse_locations_resp(out[2])?
    assert locs.len() == 1
    assert locs[0].file == "/repo/src/a b.mg"
    assert locs[0].line == 4
    assert locs[0].end_col == 6
}

test "lsp live stdio exchange rejects partial trailing frames" with exec {
    let good_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}"
    let partial = "Content-Length: 40\r\n\r\n{\"jsonrpc\":\"2.0\""
    let script = f"cat >/dev/null; printf '%s' '{lsp_encode_frame(good_body)}{partial}'"
    match lsp_run_stdio_exchange("/bin/sh", ["-c", script], "/tmp", lsp_encode_frame("{}"), 5000) {
        Ok(_v) {
            assert false
        }
        Err(e) {
            assert e.contains("trailing bytes")
        }
    }
}

test "lsp live stdio exchange rejects malformed header and nonzero exit" with exec {
    let bad_header = "cat >/dev/null; printf 'Content-Length: notanumber\\r\\n\\r\\n{}'"
    match lsp_run_stdio_exchange("/bin/sh", ["-c", bad_header], "/tmp", lsp_encode_frame("{}"), 5000) {
        Ok(_v) {
            assert false
        }
        Err(e) {
            assert e.contains("Content-Length")
        }
    }
    let neg_header = "cat >/dev/null; printf 'Content-Length: -12\\r\\n\\r\\n{}'"
    assert lsp_run_stdio_exchange("/bin/sh", ["-c", neg_header], "/tmp", lsp_encode_frame("{}"), 5000).is_err()
    let failing = "cat >/dev/null; echo 'lsp server exploded' >&2; exit 3"
    match lsp_run_stdio_exchange("/bin/sh", ["-c", failing], "/tmp", lsp_encode_frame("{}"), 5000) {
        Ok(_v) {
            assert false
        }
        Err(e) {
            assert e.contains("exited with code 3")
            assert e.contains("lsp server exploded")
        }
    }
}

test "lsp live stdio exchange rejects empty binary and clamps timeout" with exec {
    assert lsp_run_stdio_exchange("", [], "/tmp", "", 5000).is_err()
    assert lsp_run_stdio_exchange("   ", [], "/tmp", "", 5000).is_err()
    let ok_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"contents\":\"ok\"}}"
    let script = f"cat >/dev/null; printf '%s' '{lsp_encode_frame(ok_body)}'"
    let out = lsp_run_stdio_exchange("/bin/sh", ["-c", script], "", lsp_encode_frame("{}"), 1)?
    assert out.len() == 1
    assert out[0] == ok_body
    let hover = lsp_parse_hover_resp(out[0])?
    assert hover.found
    assert hover.contents == "ok"
    let big = lsp_run_stdio_exchange("/bin/sh", ["-c", script], "/tmp", "", 9999999)?
    assert big.len() == 1
}

test "lsp live stdio exchange rejects json-rpc error payloads from server" with exec {
    let err_body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32602,\"message\":\"invalid position\"}}"
    let null_body = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":null}"
    let script = f"cat >/dev/null; printf '%s' '{lsp_encode_frame(err_body)}{lsp_encode_frame(null_body)}'"
    let out = lsp_run_stdio_exchange("/bin/sh", ["-c", script], "/tmp", lsp_encode_frame("{}"), 5000)?
    assert out.len() == 2
    match lsp_parse_hover_resp(out[0]) {
        Ok(_v) {
            assert false
        }
        Err(e) {
            assert e.contains("invalid position")
        }
    }
    assert lsp_parse_locations_resp(out[0]).is_err()
    let hover_null = lsp_parse_hover_resp(out[1])?
    assert not hover_null.found
    let locs_null = lsp_parse_locations_resp(out[1])?
    assert locs_null.len() == 0
}
