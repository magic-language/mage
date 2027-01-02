fn file_sha256(content: str) -> str {
    return sha256_hex(content)
}

fn file_rev(content: str) -> str {
    let h = sha256_hex(content)
    return h[..12]
}

fn line_hash2(line: str) -> str {
    let h = sha256_hex(line)
    return h[..2]
}

fn resolve_magic_bin() -> str needs { env } {
    match env_get("MAGIC_BIN") {
        Some(p) {
            let trimmed = p.trim()
            if trimmed != "" {
                return trimmed
            }
        }
        None {}
    }
    return "magic"
}

priv fn strip_trailing_slashes(p: str) -> str {
    let mut end = p.len()
    while end > 1 and p.byte_at(end - 1) == 47 {
        end -= 1
    }
    return p[..end]
}

priv fn parent_dir_of_path(path: str) -> str {
    let mut last_slash: i64 = -1
    let mut i: i64 = 0
    while i < path.len() {
        if path.byte_at(i) == 47 {
            last_slash = i
        }
        i += 1
    }
    if last_slash <= 0 {
        return ""
    }
    return path[..last_slash]
}

fn normalize_rel_path(rel_path: str) -> Result<str, str> {
    let rel = rel_path.trim()
    if rel == "" {
        return Err("path_sandbox: empty path")
    }
    if rel.starts_with("/") or rel.starts_with("\\") or rel.starts_with("~") {
        return Err("path_sandbox: absolute_path_rejected")
    }
    if rel.contains("\\") {
        return Err("path_sandbox: backslash_rejected")
    }
    let mut i: i64 = 0
    while i < rel.len() {
        if rel.byte_at(i) == 0 {
            return Err("path_sandbox: nul_byte_rejected")
        }
        i += 1
    }
    let mut clean_parts: [str] = []
    for seg in rel.split("/") {
        if seg == "" or seg == "." {
            continue
        }
        if seg == ".." {
            return Err("path_sandbox: path_traversal_rejected")
        }
        clean_parts.push(seg)
    }
    if clean_parts.len() == 0 {
        return Err("path_sandbox: path_resolves_to_workdir_root")
    }
    return Ok(str_join(clean_parts, "/"))
}

fn safe_resolve_path(workdir: str, rel_path: str) -> Result<str, str> {
    let base = strip_trailing_slashes(workdir.trim())
    if base == "" {
        return Err("path_sandbox: empty workdir")
    }
    let joined = normalize_rel_path(rel_path)?
    return Ok(f"{base}/{joined}")
}

priv fn collapse_path_raw(raw: str) -> str {
    let trimmed = strip_trailing_slashes(raw.trim())
    if trimmed == "" or trimmed == "/" {
        return trimmed
    }
    let mut parts: [str] = []
    for seg in trimmed.split("/") {
        if seg == "" or seg == "." {
            continue
        }
        if seg == ".." {
            let cur_n = parts.len()
            if cur_n > 0 {
                parts = parts[..cur_n - 1]
            }
            continue
        }
        parts.push(seg)
    }
    if parts.len() == 0 {
        return "/"
    }
    let sb = StrBuf.new(trimmed.len() + 2)
    for seg in parts {
        sb.push("/")
        sb.push(seg)
    }
    return sb.to_str()
}

priv fn raw_path_is_abs(raw: str) -> bool {
    let t = raw.trim()
    if t.starts_with("/") {
        return true
    }
    if t == ".." or t.starts_with("../") or t.contains("/../") or t.ends_with("/..") {
        return true
    }
    return false
}

priv fn resolve_read_allow_path(workdir: str, rel_path: str, read_roots: [str]) -> Result<str, str> needs { fs } {
    let t = rel_path.trim()
    if t == "" {
        return safe_resolve_path(workdir, rel_path)
    }
    if read_roots.len() > 0 and t.starts_with("/") and not t.contains("\n") {
        let cand = collapse_path_raw(t)
        for rr in read_roots {
            let clean_root = collapse_path_raw(rr)
            if clean_root == "" or clean_root == "/" {
                continue
            }
            if cand == clean_root or cand.starts_with(clean_root + "/") {
                return Ok(cand)
            }
        }
        let cand_exists = match fs_exists(cand) {
            Ok(v) => v,
            Err(_) => false
        }
        if cand_exists {
            let roots_str = str_join(read_roots, ",")
            return Err(f"path_sandbox: absolute_path_not_allowlisted: {t} (allowlisted read_roots: {roots_str})")
        }
    }
    return safe_resolve_path(workdir, rel_path)
}

priv fn read_candidate_paths(workdir: str, path: str, read_roots: [str]) -> [str] {
    let mut out: [str] = []
    let base = strip_trailing_slashes(workdir.trim())
    if base != "" {
        out.push(base)
    }
    let t = path.trim()
    if read_roots.len() > 0 and t != "" {
        let mut anchor = ""
        if raw_path_is_abs(t) {
            let cand = collapse_path_raw(t)
            if cand != "/" and cand.ends_with(t) {
                anchor = cand[..cand.len() - t.len()]
            }
        } else {
            anchor = t
        }
        if anchor != "" {
            for rr in read_roots {
                let clean_root = collapse_path_raw(rr)
                if clean_root == "" or clean_root == "/" {
                    continue
                }
                if clean_root.ends_with(anchor) {
                    let prefix = clean_root[..clean_root.len() - anchor.len()]
                    let mut pref = prefix
                    if pref == "" {
                        pref = "/"
                    } else if pref.ends_with("/") and pref.len() > 1 {
                        pref = pref[..pref.len() - 1]
                    }
                    if pref != "" {
                        let mut seen = false
                        for ex in out {
                            if ex == pref {
                                seen = true
                            }
                        }
                        if not seen {
                            out.push(pref)
                        }
                    }
                }
            }
        }
    }
    return out
}

fn path_matches_owned(rel_path: str, owned_files: [str]) -> bool {
    if owned_files.len() == 0 {
        return true
    }
    let norm = match normalize_rel_path(rel_path) {
        Ok(p) => p
        Err(_) => return false
    }
    for own in owned_files {
        let trimmed = own.trim()
        if trimmed == "" {
            continue
        }
        if trimmed.ends_with("/") {
            let mut prefix = trimmed
            while prefix.starts_with("./") {
                prefix = prefix[2..]
            }
            if norm.starts_with(prefix) {
                return true
            }
        } else {
            match normalize_rel_path(trimmed) {
                Ok(own_norm) {
                    if norm == own_norm {
                        return true
                    }
                }
                Err(_) {}
            }
        }
    }
    return false
}

fn truncate_command_output(raw: str, max_chars: i64) -> (str, bool, i64) {
    let limit = if max_chars < 300 { 300 } else { max_chars }
    let total = raw.len()
    if total <= limit {
        return (raw, false, 0)
    }
    let head_len = limit / 3
    let tail_len = limit - head_len
    let omitted = total - head_len - tail_len
    let head = raw[..head_len]
    let tail = raw[total - tail_len..]
    let sb = StrBuf.new(limit + 128)
    sb.push(head)
    sb.push("\n... [truncated ")
    sb.push_i64(omitted)
    sb.push(" chars; head=")
    sb.push_i64(head_len)
    sb.push(" tail=")
    sb.push_i64(tail_len)
    sb.push("] ...\n")
    sb.push(tail)
    return (sb.to_str(), true, omitted)
}

priv fn parse_octal_mode(raw: str) -> Result<i64, str> {
    let s = raw.trim()
    if s == "" or s.len() > 4 {
        return Err(f"invalid octal mode: {raw}")
    }
    let mut val: i64 = 0
    for i in 0..s.len() {
        let b = s.byte_at(i)
        if b < 48 or b > 55 {
            return Err(f"invalid octal mode: {raw}")
        }
        val = val * 8 + (b - 48)
    }
    return Ok(val)
}

priv fn tools_path_basename(p: str) -> str {
    let mut slash: i64 = -1
    for i in 0..p.len() {
        if p.byte_at(i) == 47 {
            slash = i
        }
    }
    if slash >= 0 and slash + 1 < p.len() {
        return p[slash + 1..]
    }
    return p
}

priv fn atomic_write_file(full_path: str, content: str) -> Result<void, str> needs { fs, exec } {
    let parent = parent_dir_of_path(full_path)
    if parent != "" {
        fs_mkdir_all(parent)?
    }
    let exists = fs_exists(full_path)?
    if not exists {
        let _ = fs_write_atomic(full_path, str_to_bytes(content))?
        return Ok()
    }
    let env_map: Map<str, str> = {}
    let (rc, info_out, info_err) = exec_run_ex("sh", ["-c", "printf '%s:%s' \"$(stat -c '%a' -- \"$1\")\" \"$$\"", "sh", full_path], "", env_map, "", 5000)?
    if rc != 0 {
        return Err(f"stat failed for {full_path}: {info_err.trim()}")
    }
    let colon = info_out.find(":")
    if colon <= 0 {
        return Err(f"unexpected stat output for {full_path}: {info_out}")
    }
    let mode = parse_octal_mode(info_out[..colon])?
    let pid_tag = info_out[colon + 1..].trim()
    let dir = if parent != "" { parent } else { "." }
    let base = tools_path_basename(full_path)
    let mut tmp = ""
    let mut attempt: i64 = 0
    while attempt < 64 {
        let cand = f"{dir}/.{base}.mage_tmp_{pid_tag}_{attempt}"
        if not fs_exists(cand)? {
            tmp = cand
            break
        }
        attempt += 1
    }
    if tmp == "" {
        return Err(f"could not allocate temp file for {full_path}")
    }
    let _ = fs_create_private(tmp, str_to_bytes(content))?
    if mode != 384 {
        match fs_chmod(tmp, mode) {
            Ok(_) {}
            Err(e) {
                let _ = fs_remove(tmp)
                return Err(e)
            }
        }
    }
    match fs_rename(tmp, full_path) {
        Ok(_) => return Ok()
        Err(e) {
            let _ = fs_remove(tmp)
            return Err(e)
        }
    }
}

priv fn count_lines_before(text: str, byte_offset: i64) -> i64 {
    let mut line_no: i64 = 1
    let mut i: i64 = 0
    let limit = min(byte_offset, text.len())
    while i < limit {
        if text.byte_at(i) == 10 {
            line_no += 1
        }
        i += 1
    }
    return line_no
}

priv fn format_concise_diff(rel_path: str, start_line: i64, old_text: str, new_text: str, max_chars: i64) -> str {
    let sb = StrBuf.new(512)
    sb.push("--- a/")
    sb.push(rel_path)
    sb.push("\n+++ b/")
    sb.push(rel_path)
    sb.push("\n@@ line ")
    sb.push_i64(start_line)
    sb.push(" @@\n")
    let mut ln = start_line
    for line in old_text.lines() {
        sb.push("-")
        sb.push_i64(ln)
        sb.push("| ")
        sb.push(line)
        sb.push("\n")
        ln += 1
        if sb.len() >= max_chars {
            break
        }
    }
    ln = start_line
    for line in new_text.lines() {
        if sb.len() >= max_chars {
            break
        }
        sb.push("+")
        sb.push_i64(ln)
        sb.push("| ")
        sb.push(line)
        sb.push("\n")
        ln += 1
    }
    let raw = sb.to_str()
    if raw.len() > max_chars {
        return raw[..max_chars] + "\n... [diff truncated]"
    }
    return raw
}

priv fn format_source_excerpt(all_lines: [str], target_line: i64) -> str {
    let total = all_lines.len()
    if total == 0 or target_line < 1 or target_line > total {
        return ""
    }
    let start_ln = max(target_line - 1, 1)
    let end_ln = min(target_line + 1, total)
    let sb = StrBuf.new(256)
    let mut ln = start_ln
    while ln <= end_ln {
        let content = all_lines[ln - 1]
        let h2 = line_hash2(content)
        let marker = if ln == target_line { ">" } else { " " }
        sb.push(f"\n    {marker} {ln}:{h2}| {content}")
        ln += 1
    }
    return sb.to_str()
}

priv fn extract_line_number_from_text(msg: str) -> i64 {
    let idx = msg.find("line ")
    if idx < 0 {
        return 0
    }
    let start = idx + 5
    let mut end = start
    while end < msg.len() {
        let b = msg.byte_at(end)
        if b < 48 or b > 57 {
            break
        }
        end += 1
    }
    if end <= start {
        return 0
    }
    return match msg[start..end].parse_i64() {
        Some(n) => n
        None => 0
    }
}

fn format_magic_check_json_with_source(raw_json: str, stderr_text: str, source_text: str) -> (bool, str) {
    let trimmed = raw_json.trim()
    if trimmed == "" or not json_valid(trimmed) {
        let fb = if stderr_text.trim() != "" { stderr_text.trim() } else { trimmed }
        let clipped = if fb.len() > 1200 { fb[..1200] + "..." } else { fb }
        return (false, f"check_status=failed\n{clipped}")
    }
    let is_ok = match json_get_bool(trimmed, "ok") {
        Ok(b) => b
        Err(_) => false
    }
    let mut proofs_ok = true
    if is_ok {
        let mut proof_count: i64 = 0
        let mut total_obs: i64 = 0
        match json_get_raw(trimmed, "proofs") {
            Ok(pr) {
                match json_array_items(pr) {
                    Ok(items) {
                        proof_count = items.len()
                        for item in items {
                            let obs = match json_get_i64(item, "obligations") { Ok(n) => n, Err(_) => 0 }
                            total_obs += obs
                            if json_get_bool(item, "passed") == Ok(false) { proofs_ok = false }
                        }
                    }
                    Err(_) {}
                }
            }
            Err(_) {}
        }
        let mut warn_count: i64 = 0
        let warn_buf = StrBuf.new(128)
        match json_get_raw(trimmed, "warnings") {
            Ok(wr) {
                match json_array_items(wr) {
                    Ok(items) {
                        warn_count = items.len()
                        for item in items {
                            let msg = match json_get_str(item, "message") { Ok(s) => s, Err(_) => item }
                            warn_buf.push("\n  warn: ")
                            warn_buf.push(msg)
                        }
                    }
                    Err(_) {}
                }
            }
            Err(_) {}
        }
        let hdr = f"check_status=ok proofs={proof_count} obligations={total_obs} warnings={warn_count}"
        if proofs_ok {
            if warn_count > 0 {
                return (true, f"{hdr}{warn_buf.to_str()}")
            }
            return (true, hdr)
        }
    }

    let all_lines = if source_text != "" { source_text.lines() } else { [] }
    let sb = StrBuf.new(1024)
    sb.push("check_status=failed")
    let mut found_detail = false
    match json_get_raw(trimmed, "diagnostics") {
        Ok(dr) {
            match json_array_items(dr) {
                Ok(items) {
                    for item in items {
                        let line = match json_get_i64(item, "line") { Ok(n) => n, Err(_) => 0 }
                        let fn_name = match json_get_str(item, "fn") { Ok(s) => s, Err(_) => "" }
                        let code = match json_get_str(item, "code") { Ok(s) => s, Err(_) => "error" }
                        let msg = match json_get_str(item, "message") { Ok(s) => s, Err(_) => item }
                        let hint = match json_get_str(item, "hint") { Ok(s) => s, Err(_) => "" }
                        sb.push("\n  line ")
                        sb.push_i64(line)
                        if fn_name != "" {
                            sb.push(" fn=")
                            sb.push(fn_name)
                        }
                        sb.push(" [")
                        sb.push(code)
                        sb.push("]: ")
                        sb.push(msg)
                        if hint != "" {
                            sb.push("\n    hint: ")
                            sb.push(hint)
                        }
                        if line >= 1 and all_lines.len() > 0 {
                            sb.push(format_source_excerpt(all_lines, line))
                        }
                        found_detail = true
                    }
                }
                Err(_) {}
            }
        }
        Err(_) {}
    }
    match json_get_str(trimmed, "error") {
        Ok(err_str) {
            if err_str != "" {
                let stage = match json_get_str(trimmed, "stage") { Ok(s) => s, Err(_) => "error" }
                sb.push(f"\n  [{stage}]: {err_str}")
                let err_line = extract_line_number_from_text(err_str)
                if err_line >= 1 and all_lines.len() > 0 {
                    sb.push(format_source_excerpt(all_lines, err_line))
                }
                found_detail = true
            }
        }
        Err(_) {}
    }
    match json_get_raw(trimmed, "proofs") {
        Ok(pr) {
            match json_array_items(pr) {
                Ok(items) {
                    for item in items {
                        let passed = match json_get_bool(item, "passed") { Ok(b) => b, Err(_) => true }
                        if not passed {
                            let fn_name = match json_get_str(item, "fn") { Ok(s) => s, Err(_) => "?" }
                            let reason = match json_get_str(item, "reason") { Ok(s) => s, Err(_) => "proof failed" }
                            let cex = match json_get_raw(item, "counterexample") { Ok(s) => s, Err(_) => "{}" }
                            sb.push("\n  proof_failed fn=")
                            sb.push(fn_name)
                            sb.push(": ")
                            sb.push(reason)
                            sb.push(" counterexample=")
                            sb.push(cex)
                            let p_line = extract_line_number_from_text(reason)
                            if p_line >= 1 and all_lines.len() > 0 {
                                sb.push(format_source_excerpt(all_lines, p_line))
                            }
                            found_detail = true
                        }
                    }
                }
                Err(_) {}
            }
        }
        Err(_) {}
    }
    if not found_detail {
        let clip = if trimmed.len() > 1000 { trimmed[..1000] + "..." } else { trimmed }
        sb.push("\n  ")
        sb.push(clip)
    }
    let out = sb.to_str()
    if out.len() > 3600 {
        return (false, out[..3600] + "\n... [check output truncated]")
    }
    return (false, out)
}

fn format_magic_check_json(raw_json: str, stderr_text: str) -> (bool, str) {
    return format_magic_check_json_with_source(raw_json, stderr_text, "")
}

fn run_inline_magic_check_ex(workdir: str, rel_path: str) -> (bool, bool, i64, str) needs { exec, env, fs } {
    return run_inline_magic_check_timeout(workdir, rel_path, 10000)
}

fn run_inline_magic_check_timeout(workdir: str, rel_path: str, timeout_ms: i64) -> (bool, bool, i64, str) needs { exec, env, fs } {
    if not rel_path.ends_with(".mg") {
        return (false, true, 0, "")
    }
    let magic_bin = resolve_magic_bin()
    let env_map: Map<str, str> = {}
    let source_text = match safe_resolve_path(workdir, rel_path) {
        Ok(full) => match fs_read_text(full) {
            Ok(s) => s
            Err(_) => ""
        }
        Err(_) => ""
    }
    let run_res = exec_run_ex(magic_bin, ["check", "--json", rel_path], workdir, env_map, "", timeout_ms)
    match run_res {
        Err(e) => return (true, false, -1, f"check_status=error ({e})")
        Ok(tup) {
            let (rc, stdout, stderr) = tup
            let (ok, summary) = format_magic_check_json_with_source(stdout, stderr, source_text)
            if rc != 0 { return (true, false, rc, f"check_status=failed (exit={rc})\n{summary}") }
            return (true, ok, rc, summary)
        }
    }
}

fn preload_file_priority(rel_path: str) -> i64 {
    let low = rel_path.trim().to_lower()
    let is_test = low.starts_with("tests/") or low.contains("/tests/") or low.starts_with("test/") or low.contains("/test/") or low.ends_with("_test.mg") or low.ends_with("_tests.mg")
    if is_test {
        return 2
    }
    if low.starts_with("src/") {
        return 0
    }
    return 1
}

priv fn str_vec_contains_path(xs: [str], target: str) -> bool {
    for item in xs {
        if item == target {
            return true
        }
    }
    return false
}

fn preload_owned_files(workdir: str, owned_files: [str], mut known_revs: Map<str, str>) -> str needs { fs } {
    if owned_files.len() == 0 {
        return ""
    }
    let max_preload_bytes: i64 = 32768
    let mut tier0: [str] = []
    let mut tier1: [str] = []
    let mut tier2: [str] = []
    let mut seen: [str] = []
    for raw_path in owned_files {
        let trimmed = raw_path.trim()
        if trimmed == "" or trimmed.ends_with("/") {
            continue
        }
        let norm = match normalize_rel_path(trimmed) {
            Ok(p) => p
            Err(_) => continue
        }
        if str_vec_contains_path(seen, norm) {
            continue
        }
        seen.push(norm)
        let prio = preload_file_priority(norm)
        if prio == 0 {
            tier0.push(norm)
        } else if prio == 1 {
            tier1.push(norm)
        } else {
            tier2.push(norm)
        }
    }
    let mut ordered: [str] = []
    for p in tier0 {
        ordered.push(p)
    }
    for p in tier1 {
        ordered.push(p)
    }
    for p in tier2 {
        ordered.push(p)
    }

    let sb = StrBuf.new(2048)
    let mut preloaded_any = false
    let mut total_preloaded_bytes: i64 = 0
    let mut omitted: [str] = []
    for norm in ordered {
        let full = match safe_resolve_path(workdir, norm) {
            Ok(p) => p
            Err(_) => continue
        }
        let exists = match fs_exists(full) {
            Ok(b) => b
            Err(_) => false
        }
        if not exists or fs_is_dir(full) {
            continue
        }
        let content = match fs_read_text(full) {
            Ok(c) => c
            Err(_) => continue
        }
        let all_lines = content.lines()
        let total_lines = all_lines.len()
        if content.len() > max_preload_bytes {
            omitted.push(f"- {norm} ({total_lines} lines, {content.len()} bytes)")
            continue
        }
        let full_sha = file_sha256(content)
        let rev = full_sha[..12]
        let file_sb = StrBuf.new(content.len() + total_lines * 8 + 160)
        file_sb.push(f"=== FILE: {norm} rev={rev} file_sha256={full_sha} lines=1-{total_lines}/{total_lines} ===\n")
        let mut idx: i64 = 0
        while idx < total_lines {
            let line_no = idx + 1
            let h2 = line_hash2(all_lines[idx])
            file_sb.push(f"{line_no}:{h2}| {all_lines[idx]}\n")
            idx += 1
        }
        file_sb.push(f"=== END FILE: {norm} ===\n")
        let block = file_sb.to_str()
        if total_preloaded_bytes + block.len() > max_preload_bytes {
            omitted.push(f"- {norm} ({total_lines} lines, {content.len()} bytes)")
            continue
        }
        known_revs.set(norm, rev)
        if not preloaded_any {
            sb.push("\n\nPreloaded owned files (revisions are automatically tracked for edit/write):\n")
            preloaded_any = true
        } else {
            sb.push("\n")
        }
        sb.push(block)
        total_preloaded_bytes += block.len()
    }
    if omitted.len() > 0 {
        if preloaded_any {
            sb.push("\n")
        } else {
            sb.push("\n\n")
        }
        sb.push("Remaining owned files not preloaded (32 KB preload cap; all remain writable, use `read` with line ranges on demand):\n")
        for item in omitted {
            sb.push(item)
            sb.push("\n")
        }
    }
    return sb.to_str()
}

fn run_inline_magic_check(workdir: str, rel_path: str) -> (bool, bool, str) needs { exec, env, fs } {
    let (did, ok, _, summary) = run_inline_magic_check_ex(workdir, rel_path)
    return (did, ok, summary)
}

fn parse_hashline_anchor(anchor: str) -> Result<(i64, str), str> {
    let clean = anchor.trim()
    let mut line_part = ""
    let mut raw_hash = ""
    if clean.starts_with("L") or clean.starts_with("l") {
        let hash_pos = clean.find("#")
        if hash_pos <= 1 {
            return Err(f"hashline: invalid anchor `{anchor}` (expected <line>:<2-hex> or L<line>#<2-hex>)")
        }
        line_part = clean[1..hash_pos].trim()
        raw_hash = clean[hash_pos + 1..].trim()
    } else {
        let colon = clean.find(":")
        if colon <= 0 {
            return Err(f"hashline: invalid anchor `{anchor}` (expected <line>:<2-hex> or L<line>#<2-hex>)")
        }
        line_part = clean[..colon].trim()
        raw_hash = clean[colon + 1..].trim()
    }
    let mut hash_part = raw_hash.to_lower()
    let pipe = hash_part.find("|")
    if pipe >= 0 {
        hash_part = hash_part[..pipe].trim()
    }
    let line_no = match line_part.parse_i64() {
        Some(n) => n
        None => return Err(f"hashline: invalid line number in anchor `{anchor}`")
    }
    if line_no < 1 {
        return Err(f"hashline: line number must be >= 1 in anchor `{anchor}`")
    }
    if hash_part.len() != 2 {
        return Err(f"hashline: hash must be 2 hex chars in anchor `{anchor}`")
    }
    return Ok((line_no, hash_part))
}

fn format_refreshed_anchors(content: str, center_start: i64, center_end: i64, radius: i64) -> str {
    let all_lines = content.lines()
    let total = all_lines.len()
    if total == 0 {
        return ""
    }
    let rad = if radius < 0 { 0 } else { radius }
    let span_start = min(center_start, center_end)
    let span_end = max(center_start, center_end)
    let mut lo = span_start - rad
    if lo < 1 {
        lo = 1
    }
    let mut hi = span_end + rad
    if hi > total {
        hi = total
    }
    if lo > hi {
        return ""
    }
    let sb = StrBuf.new((hi - lo + 1) * 48 + 96)
    sb.push("anchors_refreshed (reuse these anchors directly, no re-read needed):\n")
    let mut ln = lo
    while ln <= hi {
        let text = all_lines[ln - 1]
        let h2 = line_hash2(text)
        sb.push(f"L{ln}#{h2}| {text}\n")
        ln += 1
    }
    return sb.to_str()
    return sb.to_str()
}

struct SoftCheckDecision {
    decision: str
    reason: str
    extend_s: i64
}

priv fn soft_check_clamp_extend(raw: i64) -> i64 {
    return clamp(raw, 30, 300)
}

priv fn soft_check_safe_default(reason: str) -> SoftCheckDecision {
    return SoftCheckDecision(decision: "CONTINUE", reason: reason, extend_s: 90)
}

priv fn soft_check_extract_json_block(text: str) -> str {
    let trimmed = text.trim()
    if trimmed == "" {
        return ""
    }
    let first = trimmed.find("{")
    if first < 0 {
        return ""
    }
    let mut last: i64 = -1
    let mut i = trimmed.len() - 1
    while i >= 0 {
        if trimmed.byte_at(i) == 125 {
            last = i
            break
        }
        i -= 1
    }
    if last < 0 or last < first {
        return ""
    }
    return trimmed[first..last + 1]
}

fn parse_soft_check_decision(text: str) -> SoftCheckDecision {
    let block = soft_check_extract_json_block(text)
    if block == "" or not json_valid(block) {
        return soft_check_safe_default("unparseable_soft_check_decision")
    }
    let raw_decision = match json_get_str(block, "decision") {
        Ok(s) => s.trim().to_upper()
        Err(_) => return soft_check_safe_default("missing_decision_field")
    }
    let mut decision = ""
    if raw_decision == "CONTINUE" {
        decision = "CONTINUE"
    } else if raw_decision == "WRAP_UP" {
        decision = "WRAP_UP"
    } else if raw_decision == "ABORT_STUCK" {
        decision = "ABORT_STUCK"
    } else if raw_decision == "WRAPUP" or raw_decision == "WRAP UP" {
        decision = "WRAP_UP"
    } else if raw_decision == "ABORTSTUCK" or raw_decision == "ABORT STUCK" {
        decision = "ABORT_STUCK"
    } else {
        return soft_check_safe_default(f"unknown_decision:{raw_decision}")
    }
    let reason = match json_get_str(block, "reason") {
        Ok(s) => s.trim()
        Err(_) => ""
    }
    let mut extend_s: i64 = 90
    match json_get_i64(block, "extend_s") {
        Ok(n) => {
            extend_s = soft_check_clamp_extend(n)
        }
        Err(_) => {
            extend_s = if decision == "CONTINUE" { 90 } else { 60 }
        }
    }
    return SoftCheckDecision(decision: decision, reason: reason, extend_s: extend_s)
}

priv fn soft_check_fallback_tuple(text: str) -> (str, str, i64) {
    let d = parse_soft_check_decision(text)
    return (d.decision, d.reason, d.extend_s)
}

fn tool_read(workdir: str, rel_path: str, start_line: i64, max_lines: i64) -> Result<str, str> needs { fs } {
    let none_roots: [str] = []
    return tool_read_ex(workdir, rel_path, start_line, max_lines, none_roots)
}

fn tool_read_ex(workdir: str, rel_path: str, start_line: i64, max_lines: i64, read_roots: [str]) -> Result<str, str> needs { fs } {
    let full = resolve_read_allow_path(workdir, rel_path, read_roots)?
    let content = fs_read_text(full)?
    let full_sha = file_sha256(content)
    let rev = full_sha[..12]
    let all_lines = content.lines()
    let total_lines = all_lines.len()
    let start = if start_line < 1 { 1 } else { start_line }
    let req_max = if max_lines <= 0 { 400 } else { max_lines }
    let limit = clamp(req_max, 1, 400)
    let max_chars: i64 = 24576

    let body = StrBuf.new(2048)
    let mut shown: i64 = 0
    let mut truncated_chars = false
    let mut idx = start - 1
    while idx < total_lines and shown < limit {
        let line_no = idx + 1
        let h2 = line_hash2(all_lines[idx])
        let formatted = f"{line_no}:{h2}| {all_lines[idx]}\n"
        if body.len() + formatted.len() > max_chars and shown > 0 {
            truncated_chars = true
            break
        }
        body.push(formatted)
        shown += 1
        idx += 1
    }
    let end_line = if shown == 0 { start - 1 } else { start + shown - 1 }
    let sb = StrBuf.new(body.len() + 320)
    sb.push("path=")
    sb.push(rel_path)
    sb.push(" rev=")
    sb.push(rev)
    sb.push(" file_sha256=")
    sb.push(full_sha)
    sb.push(" lines=")
    sb.push_i64(start)
    sb.push("-")
    sb.push_i64(end_line)
    sb.push("/")
    sb.push_i64(total_lines)
    if truncated_chars or end_line < total_lines {
        sb.push(" truncated=true")
    }
    sb.push("\n")
    sb.push(body.to_str())
    return Ok(sb.to_str())
}

fn tool_list_dir(workdir: str, rel_path: str) -> Result<str, str> needs { fs } {
    let none_roots: [str] = []
    return tool_list_dir_ex(workdir, rel_path, none_roots)
}

fn tool_list_dir_ex(workdir: str, rel_path: str, read_roots: [str]) -> Result<str, str> needs { fs } {
    let base = strip_trailing_slashes(workdir.trim())
    let mut target = base
    if rel_path.trim() != "" and rel_path.trim() != "." {
        let mut resolved: Result<str, str> = Err("list_dir: unresolved path")
        for cbase in read_candidate_paths(workdir, rel_path, read_roots) {
            match safe_resolve_path(cbase, rel_path) {
                Ok(full) {
                    resolved = Ok(full)
                    if fs_is_dir(full) {
                        break
                    }
                }
                Err(e) {
                    resolved = Err(e)
                }
            }
        }
        target = resolved?
    }
    let entries = fs_list_dir(target)?
    let sb = StrBuf.new(512)
    sb.push("dir=")
    sb.push(if rel_path.trim() == "" { "." } else { rel_path.trim() })
    sb.push(" entries=")
    sb.push_i64(entries.len())
    sb.push("\n")
    for name in entries {
        if name == ".git" or name == "target" or name == ".mage" {
            continue
        }
        let child = f"{target}/{name}"
        if fs_is_dir(child) {
            sb.push(f"{name}/\n")
        } else {
            sb.push(f"{name}\n")
        }
    }
    return Ok(sb.to_str())
}

fn tool_search_ex(workdir: str, pattern: str, max_matches: i64) -> Result<(str, i64, i64, i64), str> needs { fs } {
    return tool_search_ex_ctx(workdir, pattern, max_matches, 0)
}

priv fn search_lines_with_context(
    rel_file: str,
    lines: [str],
    pattern: str,
    ctx: i64,
    remaining_matches: i64,
    remaining_chars: i64
) -> (str, i64, bool) {
    let total_lines = lines.len()
    let mut match_indices: [i64] = []
    let mut hit_cap = false
    let mut i: i64 = 0
    while i < total_lines {
        if lines[i].contains(pattern) {
            if match_indices.len() >= remaining_matches {
                hit_cap = true
                break
            }
            match_indices.push(i)
        }
        i += 1
    }
    if match_indices.len() == 0 {
        return ("", 0, hit_cap)
    }
    let out = StrBuf.new(1024)
    let mut emitted_matches: i64 = 0
    if ctx <= 0 {
        for m_idx in match_indices {
            let line = lines[m_idx]
            let clipped = if line.len() > 240 { line[..240] + "..." } else { line }
            let h2 = line_hash2(line)
            let row = f"{rel_file}:{m_idx + 1}:{h2}: {clipped}\n"
            if out.len() + row.len() > remaining_chars {
                hit_cap = true
                break
            }
            out.push(row)
            emitted_matches += 1
        }
        return (out.to_str(), emitted_matches, hit_cap)
    }
    let mut last_emitted: i64 = -1
    let mut mp: i64 = 0
    let mut mi: i64 = 0
    while mi < match_indices.len() {
        let m_idx = match_indices[mi]
        let lo = max(m_idx - ctx, 0)
        let hi = min(m_idx + ctx, total_lines - 1)
        if last_emitted >= 0 and lo > last_emitted + 1 {
            if out.len() + 3 > remaining_chars {
                hit_cap = true
                break
            }
            out.push("--\n")
        }
        let mut j = if last_emitted >= lo { last_emitted + 1 } else { lo }
        let mut char_full = false
        while j <= hi {
            while mp < match_indices.len() and match_indices[mp] < j {
                mp += 1
            }
            let is_match = mp < match_indices.len() and match_indices[mp] == j
            let line = lines[j]
            let clipped = if line.len() > 240 { line[..240] + "..." } else { line }
            let h2 = line_hash2(line)
            let sep = if is_match { ":" } else { "-" }
            let row = f"{rel_file}:{j + 1}:{h2}{sep} {clipped}\n"
            if out.len() + row.len() > remaining_chars {
                hit_cap = true
                char_full = true
                break
            }
            out.push(row)
            if is_match {
                emitted_matches += 1
            }
            last_emitted = j
            j += 1
        }
        if char_full {
            break
        }
        mi += 1
    }
    return (out.to_str(), emitted_matches, hit_cap)
}

priv fn tool_search_ex_ctx(workdir: str, pattern: str, max_matches: i64, context_lines: i64) -> Result<(str, i64, i64, i64), str> needs { fs } {
    if pattern == "" {
        return Err("search: empty pattern")
    }
    let base = strip_trailing_slashes(workdir.trim())
    if base == "" or not fs_is_dir(base) {
        return Err("search: invalid workdir")
    }
    let cap_matches = clamp(if max_matches <= 0 { 50 } else { max_matches }, 1, 100)
    let eff_ctx = clamp(context_lines, 0, 10)
    let max_chars: i64 = 16384

    let mut stack: [str] = [""]
    let out = StrBuf.new(2048)
    let mut matches: i64 = 0
    let mut files_scanned: i64 = 0
    let mut bytes_scanned: i64 = 0
    let mut hit_cap = false

    while stack.len() > 0 and not hit_cap {
        let last_idx = stack.len() - 1
        let cur_rel = stack[last_idx]
        stack = stack[..last_idx]
        let cur_full = if cur_rel == "" { base } else { f"{base}/{cur_rel}" }
        let entries = match fs_list_dir(cur_full) {
            Ok(xs) => xs
            Err(_) => continue
        }
        let mut subdirs: [str] = []
        for name in entries {
            if name == ".git" or name == "target" or name == ".mage" or name == "node_modules" {
                continue
            }
            let child_rel = if cur_rel == "" { name } else { f"{cur_rel}/{name}" }
            let child_full = f"{base}/{child_rel}"
            if fs_is_dir(child_full) {
                subdirs.push(child_rel)
            } else {
                files_scanned += 1
                let text = match fs_read_text(child_full) {
                    Ok(t) => t
                    Err(_) => continue
                }
                bytes_scanned += text.len()
                let rem_matches = cap_matches - matches
                let rem_chars = max_chars - out.len()
                if rem_matches <= 0 or rem_chars <= 0 {
                    hit_cap = true
                    break
                }
                let (chunk, added, capped) = search_lines_with_context(child_rel, text.lines(), pattern, eff_ctx, rem_matches, rem_chars)
                if chunk != "" {
                    if eff_ctx > 0 and out.len() > 0 and out.len() + 3 + chunk.len() <= max_chars {
                        out.push("--\n")
                    }
                    out.push(chunk)
                }
                matches += added
                if capped or matches >= cap_matches {
                    if capped {
                        hit_cap = true
                        break
                    }
                }
            }
        }
        let mut k = subdirs.len() - 1
        while k >= 0 {
            stack.push(subdirs[k])
            k -= 1
        }
    }

    let hdr = StrBuf.new(out.len() + 160)
    hdr.push("matches=")
    hdr.push_i64(matches)
    hdr.push(" files_scanned=")
    hdr.push_i64(files_scanned)
    hdr.push(" bytes_scanned=")
    hdr.push_i64(bytes_scanned)
    if hit_cap {
        hdr.push(" truncated=true")
    }
    hdr.push("\n")
    hdr.push(out.to_str())
    return Ok((hdr.to_str(), matches, files_scanned, bytes_scanned))
}

fn tool_search(workdir: str, pattern: str, max_matches: i64) -> Result<str, str> needs { fs } {
    let (out, _, _, _) = tool_search_ex(workdir, pattern, max_matches)?
    return Ok(out)
}

priv fn parse_leading_i64_token(line: str) -> i64 {
    let tr = line.trim()
    let sp = tr.find(" ")
    let tok = if sp > 0 { tr[..sp] } else { tr }
    return match tok.parse_i64() {
        Some(n) => max(n, 0)
        None => 0
    }
}

priv fn strip_leading_dot_slash(p: str) -> str {
    if p.starts_with("./") {
        return p[2..]
    }
    return p
}

priv fn tools_simple_glob_match(pat: str, text: str) -> bool {
    let p = pat.trim().to_lower()
    if p == "" or p == "*" {
        return true
    }
    let t = text.to_lower()
    if not p.contains("*") and not p.contains("?") {
        return t.contains(p)
    }
    if p.starts_with("*.") and not p[2..].contains("*") and not p[2..].contains("?") {
        return t.ends_with(p[1..])
    }
    let parts = p.split("*")
    let mut pos: i64 = 0
    for part in parts {
        if part == "" {
            continue
        }
        let rest = t[pos..]
        let idx = rest.find(part)
        if idx < 0 {
            return false
        }
        pos = pos + idx + part.len()
    }
    return true
}

priv fn parse_rg_result_line(raw_line: str) -> (bool, bool, str, str, str) {
    let n = raw_line.len()
    let mut i: i64 = 1
    while i < n {
        let b = raw_line.byte_at(i)
        if b == 58 or b == 45 {
            let mut j = i + 1
            while j < n {
                let d = raw_line.byte_at(j)
                if d >= 48 and d <= 57 {
                    j += 1
                } else {
                    break
                }
            }
            if j > i + 1 and j < n and raw_line.byte_at(j) == b {
                let rel_file = strip_leading_dot_slash(raw_line[..i])
                let line_str = raw_line[i + 1..j]
                let text_part = raw_line[j + 1..]
                let is_match = b == 58
                return (true, is_match, rel_file, line_str, text_part)
            }
        }
        i += 1
    }
    return (false, false, "", "", "")
}

priv fn search_single_file_fallback(
    base: str,
    rel_file: str,
    pattern: str,
    cap_matches: i64,
    max_chars: i64,
    context_lines: i64,
    single_file_rev: str
) -> Result<(str, i64, i64, i64), str> needs { fs } {
    let full = f"{base}/{rel_file}"
    let text = fs_read_text(full)?
    let rev = if single_file_rev != "" { single_file_rev } else { file_rev(text) }
    let eff_ctx = clamp(context_lines, 0, 10)
    let (body, matches, hit_cap) = search_lines_with_context(rel_file, text.lines(), pattern, eff_ctx, cap_matches, max_chars)
    let hdr = StrBuf.new(body.len() + 192)
    hdr.push("matches=")
    hdr.push_i64(matches)
    hdr.push(" files_scanned=1 bytes_scanned=")
    hdr.push_i64(text.len())
    if rev != "" {
        hdr.push(" rev=")
        hdr.push(rev)
    }
    if hit_cap {
        hdr.push(" truncated=true")
    }
    hdr.push("\n")
    hdr.push(body)
    return Ok((hdr.to_str(), matches, 1, text.len()))
}

fn tool_search_fast(workdir: str, pattern: str, path_filter: str, glob_filter: str, max_matches: i64) -> Result<(str, i64, i64, i64), str> needs { fs, exec } {
    let none_roots: [str] = []
    return tool_search_fast_ex(workdir, pattern, path_filter, glob_filter, max_matches, none_roots, 0)
}

fn tool_search_fast_ex(workdir: str, pattern: str, path_filter: str, glob_filter: str, max_matches: i64, read_roots: [str], context_lines: i64) -> Result<(str, i64, i64, i64), str> needs { fs, exec } {
    if pattern == "" {
        return Err("search: empty pattern")
    }
    let mut base = strip_trailing_slashes(workdir.trim())
    if base == "" or not fs_is_dir(base) {
        return Err("search: invalid workdir")
    }
    let pf = path_filter.trim()
    let mut target_arg = "."
    let mut target_full = base
    let mut target_rel = ""
    if pf != "" and pf != "." {
        let mut picked_base = base
        let mut rel_under_root = ""
        let mut used_root = false
        if read_roots.len() > 0 and pf.starts_with("/") {
            let cand = collapse_path_raw(pf)
            for rr in read_roots {
                let clean_root = collapse_path_raw(rr)
                if clean_root == "" or clean_root == "/" {
                    continue
                }
                if cand == clean_root {
                    picked_base = clean_root
                    rel_under_root = "."
                    used_root = true
                    break
                }
                if cand.starts_with(clean_root + "/") {
                    picked_base = clean_root
                    rel_under_root = cand[clean_root.len() + 1..]
                    used_root = true
                    break
                }
            }
        }
        if used_root {
            target_full = collapse_path_raw(f"{picked_base}/{rel_under_root}")
            if rel_under_root == "." {
                target_rel = ""
                target_arg = "."
            } else {
                target_rel = rel_under_root
                target_arg = rel_under_root
            }
            base = picked_base
        } else {
            target_full = safe_resolve_path(picked_base, pf)?
            target_rel = normalize_rel_path(pf)?
            target_arg = target_rel
        }
    }
    let gf = glob_filter.trim()
    let mut gi: i64 = 0
    while gi < gf.len() {
        if gf.byte_at(gi) == 0 {
            return Err("search: invalid glob_filter")
        }
        gi += 1
    }
    let cap_matches = clamp(if max_matches <= 0 { 50 } else { max_matches }, 1, 100)
    let eff_ctx = clamp(context_lines, 0, 10)
    let max_bytes: i64 = 16384

    let mut single_file_rev = ""
    if pf != "" and pf != "." and not fs_is_dir(target_full) {
        match fs_exists(target_full) {
            Ok(is_file) {
                if is_file {
                    match fs_read_text(target_full) {
                        Ok(file_txt) => single_file_rev = file_rev(file_txt)
                        Err(_) {}
                    }
                }
            }
            Err(_) {}
        }
    }

    let mut rg_args: [str] = [
        "--no-heading",
        "--line-number",
        "--with-filename",
        "--color=never",
        "--max-count",
        f"{cap_matches}",
        "--max-filesize=2M",
        "--glob",
        "!.git",
        "--glob",
        "!target",
        "--glob",
        "!.mage",
        "--stats"
    ]
    if eff_ctx > 0 {
        rg_args.push("-C")
        rg_args.push(f"{eff_ctx}")
    }
    if gf != "" {
        rg_args.push("-g")
        rg_args.push(gf)
    }
    rg_args.push("--")
    rg_args.push(pattern)
    rg_args.push(target_arg)

    let env_map: Map<str, str> = {}
    match exec_run_ex("/usr/bin/rg", rg_args, base, env_map, "", 10000) {
        Ok(tup) {
            let (rc, stdout, _stderr) = tup
            if rc == 0 or rc == 1 {
                let all_lines = stdout.lines()
                let total_lines = all_lines.len()
                let mut files_scanned: i64 = 0
                let mut bytes_scanned: i64 = 0
                let mut match_end = total_lines

                let mut last_non_empty = total_lines - 1
                while last_non_empty >= 0 and all_lines[last_non_empty].trim() == "" {
                    last_non_empty -= 1
                }
                if last_non_empty >= 0 and all_lines[last_non_empty].trim().ends_with("seconds total") {
                    let mut k = last_non_empty
                    while k >= 0 and k >= last_non_empty - 12 {
                        let tr = all_lines[k].trim()
                        if tr.ends_with(" files searched") {
                            files_scanned = parse_leading_i64_token(tr)
                        } else if tr.ends_with(" bytes searched") {
                            bytes_scanned = parse_leading_i64_token(tr)
                        } else if tr.ends_with(" matches") {
                            match_end = k
                            if match_end > 0 and all_lines[match_end - 1].trim() == "" {
                                match_end -= 1
                            }
                            break
                        }
                        k -= 1
                    }
                }
                if rc == 1 {
                    match_end = 0
                }

                let out = StrBuf.new(2048)
                let mut matches: i64 = 0
                let mut hit_cap = false
                let mut hit_match_cap = false
                let mut idx: i64 = 0
                while idx < match_end {
                    let raw_line = all_lines[idx]
                    idx += 1
                    if raw_line == "" {
                        continue
                    }
                    if raw_line == "--" {
                        if hit_match_cap {
                            hit_cap = true
                            break
                        }
                        if eff_ctx > 0 {
                            if out.len() + 3 > max_bytes {
                                hit_cap = true
                                break
                            }
                            out.push("--\n")
                        }
                        continue
                    }
                    let (parsed_ok, is_match, rel_file, line_str, text_part) = parse_rg_result_line(raw_line)
                    if not parsed_ok {
                        continue
                    }
                    if hit_match_cap and is_match {
                        hit_cap = true
                        break
                    }
                    let clipped = if text_part.len() > 240 { text_part[..240] + "..." } else { text_part }
                    let h2 = line_hash2(text_part)
                    let sep = if is_match { ":" } else { "-" }
                    let row = f"{rel_file}:{line_str}:{h2}{sep} {clipped}\n"
                    if out.len() + row.len() > max_bytes {
                        hit_cap = true
                        break
                    }
                    out.push(row)
                    if is_match {
                        matches += 1
                        if matches >= cap_matches {
                            if eff_ctx == 0 {
                                if idx < match_end {
                                    hit_cap = true
                                }
                                break
                            }
                            hit_match_cap = true
                        }
                    }
                }
                let hdr = StrBuf.new(out.len() + 192)
                hdr.push("matches=")
                hdr.push_i64(matches)
                hdr.push(" files_scanned=")
                hdr.push_i64(files_scanned)
                hdr.push(" bytes_scanned=")
                hdr.push_i64(bytes_scanned)
                if single_file_rev != "" {
                    hdr.push(" rev=")
                    hdr.push(single_file_rev)
                }
                if hit_cap {
                    hdr.push(" truncated=true")
                }
                hdr.push("\n")
                hdr.push(out.to_str())
                return Ok((hdr.to_str(), matches, files_scanned, bytes_scanned))
            }
        }
        Err(_) {}
    }

    if target_rel != "" and not fs_is_dir(target_full) {
        return search_single_file_fallback(base, target_rel, pattern, cap_matches, max_bytes, eff_ctx, single_file_rev)
    }
    return tool_search_ex_ctx(target_full, pattern, cap_matches, eff_ctx)
}

fn tool_find_files(workdir: str, pattern: str, max_files: i64) -> Result<str, str> needs { fs, exec } {
    let none_roots: [str] = []
    return tool_find_files_ex(workdir, pattern, max_files, none_roots)
}

fn tool_find_files_ex(workdir: str, pattern: str, max_files: i64, read_roots: [str]) -> Result<str, str> needs { fs, exec } {
    let mut base = strip_trailing_slashes(workdir.trim())
    if base == "" or not fs_is_dir(base) {
        return Err("find_files: invalid workdir")
    }
    let pat_trim = pattern.trim()
    let mut pat = pat_trim
    if read_roots.len() > 0 and pat_trim.starts_with("/") {
        let cand = collapse_path_raw(pat_trim)
        let mut matched_root = ""
        for rr in read_roots {
            let clean_root = collapse_path_raw(rr)
            if clean_root == "" or clean_root == "/" {
                continue
            }
            if cand == clean_root or cand.starts_with(clean_root + "/") {
                matched_root = clean_root
                break
            }
        }
        if matched_root != "" {
            base = matched_root
            if cand == matched_root {
                pat = ""
            } else {
                pat = cand[matched_root.len() + 1..]
            }
        }
    }
    let cap = clamp(if max_files <= 0 { 200 } else { max_files }, 1, 500)
    let is_glob = pat.contains("*") or pat.contains("?") or pat.contains("[")
    let max_bytes: i64 = 16384

    let mut rg_args: [str] = ["--files", "--color=never"]
    if pat != "" and is_glob {
        rg_args.push("-g")
        rg_args.push(pat)
    }
    let env_map: Map<str, str> = {}
    match exec_run_ex("/usr/bin/rg", rg_args, base, env_map, "", 10000) {
        Ok(tup) {
            let (rc, stdout, _stderr) = tup
            if rc == 0 or rc == 1 {
                let pat_low = pat.to_lower()
                let out = StrBuf.new(2048)
                let mut shown: i64 = 0
                let mut total: i64 = 0
                let mut truncated = false
                for raw in stdout.lines() {
                    let rel = strip_leading_dot_slash(raw.trim())
                    if rel == "" {
                        continue
                    }
                    if pat != "" and not is_glob and not rel.to_lower().contains(pat_low) {
                        continue
                    }
                    total += 1
                    if shown < cap and not truncated {
                        let row = f"{rel}\n"
                        if out.len() + row.len() > max_bytes and shown > 0 {
                            truncated = true
                        } else {
                            out.push(row)
                            shown += 1
                        }
                    } else {
                        truncated = true
                    }
                }
                let hdr = StrBuf.new(out.len() + 128)
                hdr.push("files=")
                hdr.push_i64(shown)
                hdr.push(" total=")
                hdr.push_i64(total)
                if truncated {
                    hdr.push(" truncated=true")
                }
                hdr.push("\n")
                hdr.push(out.to_str())
                return Ok(hdr.to_str())
            }
        }
        Err(_) {}
    }

    let mut queue: [str] = [""]
    let mut head: i64 = 0
    let out = StrBuf.new(2048)
    let mut shown: i64 = 0
    let mut total: i64 = 0
    let mut truncated = false
    while head < queue.len() {
        let cur_rel = queue[head]
        head += 1
        let cur_full = if cur_rel == "" { base } else { f"{base}/{cur_rel}" }
        let entries = match fs_list_dir(cur_full) {
            Ok(xs) => xs
            Err(_) => continue
        }
        for name in entries {
            if name == ".git" or name == "target" or name == ".mage" or name == "node_modules" {
                continue
            }
            let child_rel = if cur_rel == "" { name } else { f"{cur_rel}/{name}" }
            let child_full = f"{base}/{child_rel}"
            if fs_is_dir(child_full) {
                queue.push(child_rel)
            } else {
                if pat != "" and not tools_simple_glob_match(pat, child_rel) {
                    continue
                }
                total += 1
                if shown < cap and not truncated {
                    let row = f"{child_rel}\n"
                    if out.len() + row.len() > max_bytes and shown > 0 {
                        truncated = true
                    } else {
                        out.push(row)
                        shown += 1
                    }
                } else {
                    truncated = true
                }
            }
        }
    }
    let hdr = StrBuf.new(out.len() + 128)
    hdr.push("files=")
    hdr.push_i64(shown)
    hdr.push(" total=")
    hdr.push_i64(total)
    if truncated {
        hdr.push(" truncated=true")
    }
    hdr.push("\n")
    hdr.push(out.to_str())
    return Ok(hdr.to_str())
}

priv fn is_c_decl_prefix_chars(s: str) -> bool {
    if s == "" {
        return false
    }
    let mut i: i64 = 0
    while i < s.len() {
        let b = s.byte_at(i)
        let is_alpha = (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
        let is_digit = b >= 48 and b <= 57
        let ok = is_alpha or is_digit or b == 95 or b == 42 or b == 32 or b == 9
        if not ok {
            return false
        }
        i += 1
    }
    return true
}

priv fn is_c_top_level_decl(raw_line: str, trimmed: str) -> bool {
    if raw_line == "" or trimmed == "" {
        return false
    }
    let b0 = raw_line.byte_at(0)
    if b0 == 32 or b0 == 9 {
        return false
    }
    if trimmed.starts_with("typedef struct ") or trimmed.starts_with("typedef enum ") or trimmed.starts_with("typedef union ") or trimmed.starts_with("typedef struct{") or trimmed.starts_with("typedef enum{") or trimmed.starts_with("typedef union{") {
        return true
    }
    if trimmed.starts_with("typedef ") {
        return true
    }
    if trimmed.ends_with(";") {
        return false
    }
    let paren = trimmed.find("(")
    if paren <= 0 {
        return false
    }
    let prefix = trimmed[..paren].trim()
    if not prefix.contains(" ") {
        return false
    }
    if not is_c_decl_prefix_chars(prefix) {
        return false
    }
    if prefix.starts_with("if ") or prefix.starts_with("else ") or prefix.starts_with("for ") or prefix.starts_with("while ") or prefix.starts_with("switch ") or prefix.starts_with("return ") or prefix.starts_with("case ") or prefix.starts_with("let ") or prefix.starts_with("var ") or prefix.starts_with("assert ") or prefix.starts_with("match ") or prefix.starts_with("test ") or prefix.starts_with("requires ") or prefix.starts_with("ensures ") or prefix.starts_with("invariant ") or prefix.starts_with("import ") or prefix.starts_with("use ") {
        return false
    }
    if trimmed.starts_with("static ") or trimmed.starts_with("MG_SIMD_INLINE ") or trimmed.starts_with("inline ") {
        return true
    }
    if trimmed.ends_with("{") or trimmed.ends_with(")") or trimmed.ends_with(",") {
        return true
    }
    return false
}

priv fn is_outline_decl_line(raw_line: str) -> bool {
    let trimmed = raw_line.trim()
    if trimmed == "" {
        return false
    }
    if trimmed.starts_with("fn ") or trimmed.starts_with("pub fn ") or trimmed.starts_with("priv fn ") {
        return true
    }
    if trimmed.starts_with("async fn ") or trimmed.starts_with("pub async fn ") or trimmed.starts_with("priv async fn ") {
        return true
    }
    if trimmed.starts_with("pub(crate) fn ") or trimmed.starts_with("pub(super) fn ") or trimmed.starts_with("pub(crate) async fn ") or trimmed.starts_with("pub(super) async fn ") {
        return true
    }
    if trimmed.starts_with("const fn ") or trimmed.starts_with("pub const fn ") or trimmed.starts_with("pub(crate) const fn ") or trimmed.starts_with("pub(super) const fn ") {
        return true
    }
    if trimmed.starts_with("unsafe fn ") or trimmed.starts_with("pub unsafe fn ") or trimmed.starts_with("pub(crate) unsafe fn ") or trimmed.starts_with("pub(super) unsafe fn ") {
        return true
    }
    if trimmed.starts_with("const unsafe fn ") or trimmed.starts_with("pub const unsafe fn ") {
        return true
    }
    if trimmed.starts_with("unsafe async fn ") or trimmed.starts_with("pub unsafe async fn ") or trimmed.starts_with("pub(crate) unsafe async fn ") or trimmed.starts_with("pub(super) unsafe async fn ") {
        return true
    }
    if trimmed.starts_with("struct ") or trimmed.starts_with("pub struct ") or trimmed.starts_with("priv struct ") or trimmed.starts_with("pub(crate) struct ") or trimmed.starts_with("pub(super) struct ") {
        return true
    }
    if trimmed.starts_with("value struct ") or trimmed.starts_with("linear struct ") or trimmed.starts_with("pub value struct ") or trimmed.starts_with("pub linear struct ") or trimmed.starts_with("priv value struct ") or trimmed.starts_with("priv linear struct ") {
        return true
    }
    if trimmed.starts_with("enum ") or trimmed.starts_with("pub enum ") or trimmed.starts_with("priv enum ") or trimmed.starts_with("pub(crate) enum ") or trimmed.starts_with("pub(super) enum ") {
        return true
    }
    if trimmed.starts_with("trait ") or trimmed.starts_with("pub trait ") or trimmed.starts_with("pub(crate) trait ") or trimmed.starts_with("pub(super) trait ") or trimmed.starts_with("unsafe trait ") or trimmed.starts_with("pub unsafe trait ") {
        return true
    }
    if trimmed.starts_with("impl ") or trimmed.starts_with("impl<") or trimmed.starts_with("unsafe impl ") or trimmed.starts_with("unsafe impl<") {
        return true
    }
    if trimmed.starts_with("class ") or trimmed.starts_with("def ") or trimmed.starts_with("async def ") {
        return true
    }
    if trimmed.starts_with("func ") or trimmed.starts_with("type ") or trimmed.starts_with("pub type ") or trimmed.starts_with("priv type ") or trimmed.starts_with("pub(crate) type ") or trimmed.starts_with("pub(super) type ") {
        return true
    }
    if trimmed.starts_with("export fn") or trimmed.starts_with("export function") or trimmed.starts_with("export async function") {
        return true
    }
    if trimmed.starts_with("export class") or trimmed.starts_with("export interface") or trimmed.starts_with("export type") {
        return true
    }
    if trimmed.starts_with("function ") or trimmed.starts_with("interface ") {
        return true
    }
    return is_c_top_level_decl(raw_line, trimmed)
}

fn tool_outline(workdir: str, rel_path: str, max_symbols: i64) -> Result<str, str> needs { fs } {
    let none_roots: [str] = []
    return tool_outline_filtered(workdir, rel_path, max_symbols, "", 0, 0, none_roots)
}

fn tool_outline_ex(workdir: str, rel_path: str, max_symbols: i64, read_roots: [str]) -> Result<str, str> needs { fs } {
    return tool_outline_filtered(workdir, rel_path, max_symbols, "", 0, 0, read_roots)
}

fn tool_outline_filtered(
    workdir: str,
    rel_path: str,
    max_symbols: i64,
    filter: str,
    start_line: i64,
    end_line: i64,
    read_roots: [str]
) -> Result<str, str> needs { fs } {
    let full = resolve_read_allow_path(workdir, rel_path, read_roots)?
    let fsize = fs_stat_size(full)?
    if fsize > 1048576 {
        return Err(f"outline: file `{rel_path}` exceeds 1 MiB limit ({fsize} bytes)")
    }
    let content = fs_read_text(full)?
    let cap = clamp(if max_symbols <= 0 { 200 } else { max_symbols }, 1, 1000)
    let max_bytes: i64 = 16384
    let all_lines = content.lines()
    let total_lines = all_lines.len()
    let filter_low = filter.trim().to_lower()
    let mut idx: i64 = if start_line > 1 { start_line - 1 } else { 0 }
    let limit_idx: i64 = if end_line > 0 and end_line < total_lines { end_line } else { total_lines }
    let out = StrBuf.new(2048)
    let mut shown: i64 = 0
    let mut truncated = false
    while idx < limit_idx {
        let raw_line = all_lines[idx]
        let trimmed = raw_line.trim()
        if is_outline_decl_line(raw_line) {
            if filter_low == "" or trimmed.to_lower().contains(filter_low) {
                let line_no = idx + 1
                let clipped = if trimmed.len() > 200 { trimmed[..200] + "..." } else { trimmed }
                let row = f"L{line_no}: {clipped}\n"
                if shown >= cap or (out.len() + row.len() > max_bytes and shown > 0) {
                    truncated = true
                    break
                }
                out.push(row)
                shown += 1
            }
        }
        idx += 1
    }
    let hdr = StrBuf.new(out.len() + 160)
    hdr.push("path=")
    hdr.push(rel_path)
    hdr.push(" symbols=")
    hdr.push_i64(shown)
    hdr.push(" total_lines=")
    hdr.push_i64(total_lines)
    if truncated {
        hdr.push(" truncated=true")
    }
    hdr.push("\n")
    hdr.push(out.to_str())
    return Ok(hdr.to_str())
}

priv fn check_expected_version_required(expected: str, cur_rev: str, cur_sha: str) -> Result<void, str> {
    let clean = expected.trim()
    if clean == "" {
        return Err(f"missing_revision: file has not been read yet; call `read` first or supply expected_sha256/expected_rev (current={cur_rev} file_sha256={cur_sha})")
    }
    if clean == cur_rev or clean == cur_sha {
        return Ok()
    }
    return Err(f"stale_revision: expected={clean} current={cur_rev} file_sha256={cur_sha}")
}

fn tool_edit_hashline(
    workdir: str,
    rel_path: str,
    start_anchor: str,
    end_anchor: str,
    replacement: str,
    expected_sha256: str
) -> Result<str, str> needs { fs, exec } {
    let full = safe_resolve_path(workdir, rel_path)?
    let content = fs_read_text(full)?
    let cur_sha = file_sha256(content)
    let cur_rev = cur_sha[..12]
    check_expected_version_required(expected_sha256, cur_rev, cur_sha)?

    let (s_line, s_hash) = parse_hashline_anchor(start_anchor)?
    let eff_end_anchor = if end_anchor.trim() == "" { start_anchor } else { end_anchor }
    let (e_line, e_hash) = parse_hashline_anchor(eff_end_anchor)?
    if e_line < s_line {
        return Err(f"hashline: end_anchor line {e_line} < start_anchor line {s_line}")
    }

    let all_lines = content.lines()
    let total_lines = all_lines.len()
    if s_line > total_lines or e_line > total_lines {
        return Err(f"hashline: anchor out of range (file has {total_lines} lines)")
    }

    let actual_start_h = line_hash2(all_lines[s_line - 1])
    if actual_start_h != s_hash {
        return Err(f"stale_anchor: start_anchor {start_anchor} mismatch; actual is {s_line}:{actual_start_h}| {all_lines[s_line - 1]}")
    }
    let actual_end_h = line_hash2(all_lines[e_line - 1])
    if actual_end_h != e_hash {
        return Err(f"stale_anchor: end_anchor {eff_end_anchor} mismatch; actual is {e_line}:{actual_end_h}| {all_lines[e_line - 1]}")
    }

    let had_trailing_nl = content.ends_with("\n")
    let mut new_lines: [str] = []
    let mut old_slice_lines: [str] = []
    let mut i: i64 = 0
    while i < s_line - 1 {
        new_lines.push(all_lines[i])
        i += 1
    }
    let mut j = s_line - 1
    while j < e_line {
        old_slice_lines.push(all_lines[j])
        j += 1
    }
    let mut rep_line_count: i64 = 0
    if replacement != "" {
        let mut rep_clean = replacement
        if rep_clean.ends_with("\n") {
            rep_clean = rep_clean[..rep_clean.len() - 1]
        }
        let rep_parts = rep_clean.split("\n")
        rep_line_count = rep_parts.len()
        for rl in rep_parts {
            new_lines.push(rl)
        }
    }
    let mut k = e_line
    while k < total_lines {
        new_lines.push(all_lines[k])
        k += 1
    }

    let mut updated = str_join(new_lines, "\n")
    if had_trailing_nl and updated != "" and not updated.ends_with("\n") {
        updated = updated + "\n"
    }
    if updated == content {
        let anchors_noop = format_refreshed_anchors(updated, s_line, e_line, 5)
        return Ok(f"ok path={rel_path} rev={cur_rev} file_sha256={cur_sha} changed=false noop_write=true\n{anchors_noop}")
    }
    atomic_write_file(full, updated)?
    let new_sha = file_sha256(updated)
    let new_rev = new_sha[..12]
    let old_text = str_join(old_slice_lines, "\n")
    let diff = format_concise_diff(rel_path, s_line, old_text, replacement, 3000)
    let new_end_line = if rep_line_count > 0 { s_line + rep_line_count - 1 } else { s_line }
    let anchors = format_refreshed_anchors(updated, s_line, new_end_line, 5)
    return Ok(f"ok path={rel_path} rev={new_rev} file_sha256={new_sha}\n{diff}{anchors}")
}

fn tool_edit_legacy(workdir: str, rel_path: str, expected_rev: str, old_text: str, new_text: str) -> Result<str, str> needs { fs, exec } {
    let full = safe_resolve_path(workdir, rel_path)?
    if old_text == "" {
        return Err("edit: old_text cannot be empty")
    }
    let content = fs_read_text(full)?
    let cur_sha = file_sha256(content)
    let cur_rev = cur_sha[..12]
    check_expected_version_required(expected_rev, cur_rev, cur_sha)?
    let pos = content.find(old_text)
    if pos < 0 {
        return Err("edit: old_text_not_found")
    }
    let rest_start = pos + old_text.len()
    let rest = content[rest_start..]
    if rest.find(old_text) >= 0 {
        return Err("edit: old_text_not_unique")
    }
    let updated = content[..pos] + new_text + rest
    let start_line = count_lines_before(content, pos)
    let new_line_count = if new_text == "" { 0 } else { new_text.lines().len() }
    let new_end_line = if new_line_count > 0 { start_line + new_line_count - 1 } else { start_line }
    if updated == content {
        let anchors_noop = format_refreshed_anchors(updated, start_line, new_end_line, 5)
        return Ok(f"ok path={rel_path} rev={cur_rev} file_sha256={cur_sha} changed=false noop_write=true\n{anchors_noop}")
    }
    atomic_write_file(full, updated)?
    let new_sha = file_sha256(updated)
    let new_rev = new_sha[..12]
    let diff = format_concise_diff(rel_path, start_line, old_text, new_text, 3000)
    let anchors = format_refreshed_anchors(updated, start_line, new_end_line, 5)
    return Ok(f"ok path={rel_path} rev={new_rev} file_sha256={new_sha}\n{diff}{anchors}")
}

fn tool_edit(workdir: str, rel_path: str, expected_rev: str, old_text: str, new_text: str) -> Result<str, str> needs { fs, exec } {
    return tool_edit_legacy(workdir, rel_path, expected_rev, old_text, new_text)
}

fn tool_edit_multi_hunks(workdir: str, rel_path: str, expected_rev: str, hunks: [(str, str)]) -> Result<str, str> needs { fs, exec } {
    if hunks.len() == 0 {
        return Err("edit: edits array cannot be empty")
    }
    let full = safe_resolve_path(workdir, rel_path)?
    let content = fs_read_text(full)?
    let cur_sha = file_sha256(content)
    let cur_rev = cur_sha[..12]
    check_expected_version_required(expected_rev, cur_rev, cur_sha)?
    let mut cur = content
    let out = StrBuf.new(512)
    let mut applied: i64 = 0
    let mut total_delta: i64 = 0
    for h in hunks {
        let (h_old, h_new) = h
        applied += 1
        if h_old == "" {
            return Err(f"edit: hunk {applied} old_text cannot be empty (atomic rollback: zero hunks applied)")
        }
        let pos = cur.find(h_old)
        if pos < 0 {
            return Err(f"edit: hunk {applied} old_text_not_found (atomic rollback: zero hunks applied)")
        }
        let rest = cur[pos + h_old.len()..]
        if rest.find(h_old) >= 0 {
            return Err(f"edit: hunk {applied} old_text_not_unique (atomic rollback: zero hunks applied)")
        }
        let start_line = count_lines_before(cur, pos)
        let old_n = if h_old == "" { 0 } else { h_old.lines().len() }
        let new_n = if h_new == "" { 0 } else { h_new.lines().len() }
        cur = cur[..pos] + h_new + rest
        let mut ln_delta = new_n - old_n
        if ln_delta == 0 and h_old.ends_with("\n") != h_new.ends_with("\n") {
            ln_delta = 1
        }
        let start_at = if old_n > 0 { start_line } else { start_line + 1 }
        out.push(format_concise_diff(rel_path, start_at, h_old, h_new, 1200))
        total_delta += ln_delta
    }
    if cur == content {
        let anchors_noop = format_refreshed_anchors(cur, 1, 2, 5)
        return Ok(f"ok path={rel_path} rev={cur_rev} file_sha256={cur_sha} changed=false noop_write=true hunks={applied}\n{anchors_noop}")
    }
    atomic_write_file(full, cur)?
    let new_sha = file_sha256(cur)
    let new_rev = new_sha[..12]
    let total_lines = cur.lines().len()
    let mut center_end = 2 + total_delta
    if center_end < 2 {
        center_end = 2
    }
    let mut center_start = 1
    if total_lines > 200 {
        center_start = 1
        center_end = 2
    }
    let anchors = format_refreshed_anchors(cur, center_start, center_end, 5)
    return Ok(f"ok path={rel_path} rev={new_rev} file_sha256={new_sha} bytes={cur.len()} hunks={applied}\n{out.to_str()}{anchors}")
}

fn tool_write(workdir: str, rel_path: str, expected_rev: str, content: str) -> Result<str, str> needs { fs, exec } {
    return tool_write_ex(workdir, rel_path, expected_rev, content, false)
}

fn tool_write_ex(workdir: str, rel_path: str, expected_rev: str, content: str, force_overwrite: bool) -> Result<str, str> needs { fs, exec } {
    let full = safe_resolve_path(workdir, rel_path)?
    let exists = fs_exists(full)?
    let mut old_line_count: i64 = 0
    if expected_rev == "" {
        if exists {
            let cur = fs_read_text(full)?
            let cur_rev = file_rev(cur)
            return Err(f"file_exists: `{rel_path}` already exists on disk and was not read by this worker; call `read` on `{rel_path}` first or supply expected_rev={cur_rev}")
        }
    } else {
        if not exists {
            return Err(f"file_not_found: expected_rev={expected_rev}")
        }
        let cur = fs_read_text(full)?
        let cur_sha = file_sha256(cur)
        let cur_rev = cur_sha[..12]
        if cur_rev != expected_rev and cur_sha != expected_rev {
            return Err(f"stale_revision: expected={expected_rev} current={cur_rev}")
        }
        old_line_count = cur.lines().len()
        if old_line_count > 300 and not force_overwrite {
            return Err(f"large_file_write_blocked: `{rel_path}` has {old_line_count} lines (>300); use `edit` with `edits` array or Hashline anchors for surgical changes (or pass force_overwrite=true if a full rewrite is strictly necessary)")
        }
        if cur == content {
            return Ok(f"ok path={rel_path} rev={cur_rev} file_sha256={cur_sha} bytes={content.len()} changed=false noop_write=true")
        }
    }
    atomic_write_file(full, content)?
    let new_sha = file_sha256(content)
    let new_rev = new_sha[..12]
    if exists and old_line_count > 200 {
        return Ok(f"ok path={rel_path} rev={new_rev} file_sha256={new_sha} bytes={content.len()} hint=prefer_edit_for_large_files")
    }
    return Ok(f"ok path={rel_path} rev={new_rev} file_sha256={new_sha} bytes={content.len()}")
}

fn needs_shell_fallback(cmd: str) -> bool {
    return cmd.contains(" ") or cmd.contains("\t") or cmd.contains("&&") or cmd.contains("|") or cmd.contains(">") or cmd.contains("<") or cmd.contains(";") or cmd.contains("\n") or cmd.contains("$")
}

priv fn write_exclusive_spill(spill_dir: str, base_name: str, content: str) -> Result<(str, str), str> needs { exec } {
    let dir = strip_trailing_slashes(spill_dir)
    let stem = if base_name.ends_with(".log") { base_name[..base_name.len() - 4] } else { base_name }
    let ext = if base_name.ends_with(".log") { ".log" } else { "" }
    let script = r#"
dir=$1
stem=$2
ext=$3
n=0
while [ "$n" -le 10000 ]; do
    if [ "$n" -eq 0 ]; then
        name="${stem}${ext}"
    else
        name="${stem}_n${n}${ext}"
    fi
    p="${name}"
    if [ ! -e "$p" ] && [ ! -L "$p" ] && (set -C; cat > "$p") 2>/dev/null; then
        printf '%s' "$name"
        exit 0
    fi
    n=$((n + 1))
done
exit 1
"#
    let env_map: Map<str, str> = {}
    let (rc, chosen, err) = exec_run_ex("sh", ["-c", script, "sh", dir, stem, ext], dir, env_map, content, 10000)?
    if rc != 0 or chosen.trim() == "" {
        return Err(f"run: could not allocate exclusive spill file for {base_name}: {err.trim()}")
    }
    let name = chosen.trim()
    return Ok((name, f"{dir}/{name}"))
}

priv fn tool_run_named(workdir: str, spill_dir: str, artifact_name: str, cmd: str, args: [str], timeout_ms: i64) -> Result<(i64, str), str> needs { fs, exec } {
    let clean_cmd = cmd.trim()
    if clean_cmd == "" {
        return Err("run: empty command")
    }
    fs_mkdir_all(spill_dir)?
    let eff_timeout = if timeout_ms <= 0 { 30000 } else { clamp(timeout_ms, 100, 300000) }
    let env_map: Map<str, str> = {}

    let mut eff_cmd = clean_cmd
    let mut eff_args = args
    if eff_args.len() == 0 and needs_shell_fallback(clean_cmd) {
        eff_cmd = "/bin/sh"
        eff_args = ["-c", clean_cmd]
    }

    let run_res = exec_run_ex(eff_cmd, eff_args, workdir, env_map, "", eff_timeout)
    match run_res {
        Err(e) {
            let timeout_msg = f"command_failed: {e}\ncmd={clean_cmd}\n"
            let (chosen_name, spill_path) = write_exclusive_spill(spill_dir, artifact_name, timeout_msg)?
            return Err(f"run_error: {e} artifact={chosen_name} spill_path={spill_path}")
        }
        Ok(tup) {
            let (exit_code, stdout, stderr) = tup
            let raw_buf = StrBuf.new(stdout.len() + stderr.len() + 32)
            raw_buf.push(stdout)
            if stderr != "" {
                if stdout != "" and not stdout.ends_with("\n") {
                    raw_buf.push("\n")
                }
                raw_buf.push("--- stderr ---\n")
                raw_buf.push(stderr)
            }
            let full_raw = raw_buf.to_str()
            let (chosen_name, spill_path) = write_exclusive_spill(spill_dir, artifact_name, full_raw)?

            let (view, was_truncated, omitted) = truncate_command_output(full_raw, 12000)
            let out = StrBuf.new(view.len() + 256)
            out.push("exit_code=")
            out.push_i64(exit_code)
            out.push(" total_chars=")
            out.push_i64(full_raw.len())
            out.push(" truncated=")
            if was_truncated {
                out.push("true omitted_chars=")
                out.push_i64(omitted)
            } else {
                out.push("false")
            }
            out.push(" artifact=")
            out.push(chosen_name)
            out.push(" spill_path=")
            out.push(spill_path)
            out.push("\n")
            out.push(view)
            return Ok((exit_code, out.to_str()))
        }
    }
}

fn tool_run_ex(workdir: str, spill_dir: str, step_id: i64, call_idx: i64, cmd: str, args: [str], timeout_ms: i64) -> Result<(i64, str), str> needs { fs, exec } {
    let artifact_name = f"step_{step_id}_c{call_idx}.log"
    return tool_run_named(workdir, spill_dir, artifact_name, cmd, args, timeout_ms)
}

fn tool_run(workdir: str, spill_dir: str, step_id: i64, cmd: str, args: [str], timeout_ms: i64) -> Result<str, str> needs { fs, exec } {
    let artifact_name = f"step_{step_id}.log"
    let (_, out) = tool_run_named(workdir, spill_dir, artifact_name, cmd, args, timeout_ms)?
    return Ok(out)
}

fn tool_artifact(spill_dir: str, artifact_name: str, start_line: i64, max_lines: i64) -> Result<str, str> needs { fs } {
    let full = safe_resolve_path(spill_dir, artifact_name)?
    let content = fs_read_text(full)?
    let all_lines = content.lines()
    let total_lines = all_lines.len()
    let start = if start_line < 1 { 1 } else { start_line }
    let req_max = if max_lines <= 0 { 100 } else { max_lines }
    let limit = clamp(req_max, 1, 200)
    let max_chars: i64 = 8000

    let body = StrBuf.new(2048)
    let mut shown: i64 = 0
    let mut idx = start - 1
    while idx < total_lines and shown < limit {
        let line_no = idx + 1
        let row = f"{line_no}| {all_lines[idx]}\n"
        if body.len() + row.len() > max_chars and shown > 0 {
            break
        }
        body.push(row)
        shown += 1
        idx += 1
    }
    let end_line = if shown == 0 { start - 1 } else { start + shown - 1 }
    let hdr = StrBuf.new(body.len() + 128)
    hdr.push("artifact=")
    hdr.push(artifact_name)
    hdr.push(" lines=")
    hdr.push_i64(start)
    hdr.push("-")
    hdr.push_i64(end_line)
    hdr.push("/")
    hdr.push_i64(total_lines)
    hdr.push("\n")
    hdr.push(body.to_str())
    return Ok(hdr.to_str())
}

fn tool_submit(summary: str) -> Result<str, str> {
    let clean = summary.trim()
    if clean == "" {
        return Err("submit: summary cannot be empty")
    }
    return Ok(f"submitted: {clean}")
}
