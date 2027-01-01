struct OracleCluster {
    id: str
    summary: str
    @json("files", default: [])
    files: [str]
    @json("diff_excerpt", default: "")
    diff_excerpt: str
    @json("allow_contract_edit", default: false)
    allow_contract_edit: bool
}

struct OracleReport {
    score: i64
    total: i64
    @json("holdout_score", default: 0)
    holdout_score: i64
    @json("holdout_total", default: 0)
    holdout_total: i64
    @json("zero_loss", default: 0)
    zero_loss: i64
    @json("passing_fixtures", default: [])
    passing_fixtures: [str]
    @json("regressed_count", default: 0)
    regressed_count: i64
    @json("clusters", default: [])
    clusters: [OracleCluster]
}

struct BestCheckpoint {
    best_turn: i64
    best_mutations: i64
    best_test_pass_count: i64
    best_check_ok: bool
    best_commit_sha: str
    updated_at_ms: i64
}

fn oracle_accept_merge(
    prev_score: i64,
    new_score: i64,
    prev_total: i64,
    new_total: i64,
    prev_zero_loss: i64,
    new_zero_loss: i64,
    prev_holdout_score: i64,
    new_holdout_score: i64,
    prev_holdout_total: i64,
    new_holdout_total: i64,
    regressed_count: i64
) -> bool {
    requires prev_score >= 0 and new_score >= 0
    requires prev_total >= 0 and new_total >= 0
    requires prev_zero_loss >= 0 and new_zero_loss >= 0
    requires prev_holdout_score >= 0 and new_holdout_score >= 0
    requires prev_holdout_total >= 0 and new_holdout_total >= 0
    requires regressed_count >= 0
    ensures result => regressed_count == 0
    ensures result => new_total > 0 and new_total >= prev_total
    ensures result => new_holdout_total >= prev_holdout_total
    ensures result => new_holdout_score >= prev_holdout_score
    ensures result => (new_score > prev_score or (new_score >= prev_score and new_zero_loss > prev_zero_loss))
    ensures regressed_count > 0 => not result
    ensures new_total <= 0 or new_total < prev_total => not result
    ensures new_holdout_total < prev_holdout_total => not result
    ensures new_holdout_score < prev_holdout_score => not result
    if regressed_count != 0 or prev_score > prev_total or new_score > new_total or prev_holdout_score > prev_holdout_total or new_holdout_score > new_holdout_total {
        return false
    }
    if new_total <= 0 or new_total < prev_total {
        return false
    }
    if new_holdout_total < prev_holdout_total {
        return false
    }
    if new_holdout_score < prev_holdout_score {
        return false
    }
    if new_score > prev_score {
        return true
    }
    if new_score >= prev_score and new_zero_loss > prev_zero_loss {
        return true
    }
    return false
}

fn oracle_is_complete(score: i64, total: i64, holdout_score: i64, holdout_total: i64) -> bool {
    requires score >= 0 and total >= 0
    requires holdout_score >= 0 and holdout_total >= 0
    ensures total == 0 => not result
    ensures result => score >= total and (holdout_total == 0 or holdout_score >= holdout_total)
    if total == 0 {
        return false
    }
    if score < total {
        return false
    }
    if holdout_total > 0 and holdout_score < holdout_total {
        return false
    }
    return true
}

fn checkpoint_is_verified(test_passes: i64, check_ok: bool, mutations: i64) -> bool {
    requires test_passes >= -1
    requires mutations >= 0
    if mutations <= 0 {
        return false
    }
    if test_passes > 0 {
        return true
    }
    return check_ok
}

fn reflect_checkpoint_score(test_passes: i64, check_ok: bool, mutations: i64) -> i64 {
    requires test_passes >= -1
    requires mutations >= 0
    let cap_t = min(max(test_passes, 0), 100000000)
    let cap_m = min(max(mutations, 0), 100000000)
    let base = cap_t * 4 + cap_m * 2
    if check_ok {
        return base + 1
    }
    return base
}

fn partial_progress_beats(
    prev_tests: i64,
    prev_check_ok: bool,
    prev_mutations: i64,
    new_tests: i64,
    new_check_ok: bool,
    new_mutations: i64
) -> bool {
    requires prev_tests >= -1 and new_tests >= -1
    requires prev_mutations >= 0 and new_mutations >= 0
    let safe_prev_t = max(prev_tests, 0)
    let safe_new_t = max(new_tests, 0)
    let safe_prev_m = max(prev_mutations, 0)
    let safe_new_m = max(new_mutations, 0)
    if safe_new_t > safe_prev_t {
        return true
    }
    if safe_new_t < safe_prev_t {
        return false
    }
    if new_check_ok and not prev_check_ok {
        return true
    }
    if prev_check_ok and not new_check_ok {
        return false
    }
    return safe_new_m > safe_prev_m
}

fn should_replace_best(
    prev_tests: i64,
    prev_check_ok: bool,
    prev_mutations: i64,
    new_tests: i64,
    new_check_ok: bool,
    new_mutations: i64
) -> bool {
    requires prev_tests >= -1 and new_tests >= -1
    requires prev_mutations >= 0 and new_mutations >= 0
    ensures new_mutations <= 0 => not result
    let safe_prev_m = max(prev_mutations, 0)
    let safe_new_m = max(new_mutations, 0)
    let safe_prev_t = max(prev_tests, -1)
    let safe_new_t = max(new_tests, -1)
    if safe_new_m <= 0 {
        return false
    }
    let new_verified = checkpoint_is_verified(safe_new_t, new_check_ok, safe_new_m)
    let prev_verified = checkpoint_is_verified(safe_prev_t, prev_check_ok, safe_prev_m)
    if new_verified and not prev_verified {
        return true
    }
    if prev_verified and not new_verified {
        return false
    }
    if new_verified and prev_verified {
        if safe_new_t > safe_prev_t {
            return true
        }
        if safe_new_t < safe_prev_t {
            return false
        }
        if safe_new_m > safe_prev_m {
            return true
        }
        if safe_new_m < safe_prev_m {
            return false
        }
        return new_check_ok and not prev_check_ok
    }
    return partial_progress_beats(safe_prev_t, prev_check_ok, safe_prev_m, safe_new_t, new_check_ok, safe_new_m)
}

priv fn checkpoint_from_fields(
    turn: i64,
    mutations: i64,
    test_passes: i64,
    check_ok: bool,
    commit_sha: str,
    updated_at_ms: i64
) -> BestCheckpoint {
    let safe_m = max(mutations, 0)
    let safe_t = max(test_passes, -1)
    let safe_ok = check_ok and checkpoint_is_verified(safe_t, check_ok, safe_m)
    return BestCheckpoint(
        best_turn: turn,
        best_mutations: safe_m,
        best_test_pass_count: max(safe_t, 0),
        best_check_ok: safe_ok,
        best_commit_sha: commit_sha,
        updated_at_ms: updated_at_ms
    )
}

fn checkpoint_is_eligible(cp: BestCheckpoint) -> bool {
    return checkpoint_is_verified(cp.best_test_pass_count, cp.best_check_ok, cp.best_mutations)
}

fn should_replace_best_checkpoint(prev: BestCheckpoint, candidate: BestCheckpoint) -> bool {
    requires candidate.best_mutations >= 0
    requires prev.best_mutations >= 0
    requires candidate.best_test_pass_count >= 0
    requires prev.best_test_pass_count >= 0
    return should_replace_best(
        prev.best_test_pass_count,
        prev.best_check_ok,
        prev.best_mutations,
        candidate.best_test_pass_count,
        candidate.best_check_ok,
        candidate.best_mutations
    )
}

fn build_best_checkpoint(
    turn: i64,
    mutations: i64,
    test_passes: i64,
    check_ok: bool,
    commit_sha: str,
    updated_at_ms: i64
) -> BestCheckpoint {
    requires mutations >= 0
    ensures result.best_mutations >= 0
    return checkpoint_from_fields(turn, mutations, test_passes, check_ok, commit_sha, updated_at_ms)
}

fn is_better_checkpoint(
    prev_tests: i64,
    prev_check_ok: bool,
    prev_mutations: i64,
    new_tests: i64,
    new_check_ok: bool,
    new_mutations: i64
) -> bool {
    requires prev_tests >= -1 and new_tests >= -1
    requires prev_mutations >= 0 and new_mutations >= 0
    ensures new_tests > prev_tests => result
    ensures new_tests < prev_tests => not result
    if new_tests > prev_tests {
        return true
    }
    if new_tests < prev_tests {
        return false
    }
    return should_replace_best(prev_tests, prev_check_ok, prev_mutations, new_tests, new_check_ok, new_mutations)
}

priv fn fixture_in_list(xs: [str], target: str) -> bool {
    for item in xs {
        if item == target {
            return true
        }
    }
    return false
}

fn combine_regression_counts(reported: i64, missing: i64, score_drop: i64) -> i64 {
    requires reported >= 0 and missing >= 0 and score_drop >= 0
    ensures result >= reported and result >= missing and result >= score_drop
    ensures result >= 0
    let mut reg = reported
    if missing > reg {
        reg = missing
    }
    if score_drop > reg {
        reg = score_drop
    }
    return reg
}

fn count_passing_regressions(prev_passing: [str], new_passing: [str]) -> i64 {
    let mut reg: i64 = 0
    for item in prev_passing {
        if not fixture_in_list(new_passing, item) {
            reg += 1
        }
    }
    return reg
}

fn compute_effective_regressions(prev: OracleReport, next: OracleReport) -> i64 {
    let rep = max(next.regressed_count, 0)
    let missing = if prev.passing_fixtures.len() > 0 {
        count_passing_regressions(prev.passing_fixtures, next.passing_fixtures)
    } else {
        0
    }
    let drop = if next.score < prev.score { prev.score - next.score } else { 0 }
    return combine_regression_counts(rep, max(missing, 0), max(drop, 0))
}

fn is_shared_contract_file(rel_path: str) -> bool {
    let (normalized, _) = normalize_path_components(rel_path)
    let low = normalized.to_lower()
    if low == "magic.toml" or low.ends_with("/magic.toml") {
        return true
    }
    if low == "types.mg" or low.ends_with("/types.mg") {
        return true
    }
    if low == "contract.mg" or low.ends_with("/contract.mg") or low == "contracts.mg" or low.ends_with("/contracts.mg") {
        return true
    }
    return false
}

fn filter_cluster_files(files: [str], allow_contract_edit: bool) -> [str] {
    if allow_contract_edit {
        return files
    }
    let mut out: [str] = []
    for f in files {
        if not is_shared_contract_file(f) {
            out.push(f)
        }
    }
    return out
}

fn enforce_single_contract_owner(clusters: [OracleCluster]) -> [OracleCluster] {
    let mut out: [OracleCluster] = []
    let mut assigned = false
    for c in clusters {
        let mut can_edit = false
        if c.allow_contract_edit and not assigned {
            can_edit = true
            assigned = true
        }
        let eff_files = filter_cluster_files(c.files, can_edit)
        out.push(OracleCluster(
            id: c.id,
            summary: c.summary,
            files: eff_files,
            diff_excerpt: c.diff_excerpt,
            allow_contract_edit: can_edit
        ))
    }
    return out
}

priv fn extract_last_json_object(raw: str) -> str {
    let trimmed = raw.trim()
    if json_valid(trimmed) and trimmed.starts_with("{") {
        return trimmed
    }
    let lines = raw.lines()
    let mut idx = lines.len() - 1
    while idx >= 0 {
        let cand = lines[idx].trim()
        if cand.starts_with("{") and cand.ends_with("}") and json_valid(cand) {
            return cand
        }
        idx -= 1
    }
    let start = raw.find("{")
    if start < 0 {
        return trimmed
    }
    let mut end = raw.len() - 1
    while end > start {
        if raw.byte_at(end) == 125 {
            let slice = raw[start..end + 1]
            if json_valid(slice) {
                return slice
            }
        }
        end -= 1
    }
    return trimmed
}

fn parse_oracle_report(raw_stdout: str) -> Result<OracleReport, str> {
    let json_text = extract_last_json_object(raw_stdout)
    if not json_valid(json_text) {
        let clip = if raw_stdout.len() > 240 { raw_stdout[..240] } else { raw_stdout }
        return Err(f"oracle: invalid JSON report: {clip}")
    }
    let rep = json_decode<OracleReport>(json_text)?
    if rep.total <= 0 or rep.score < 0 or rep.score > rep.total {
        return Err("oracle: visible score must be within a positive total")
    }
    if rep.holdout_total < 0 or rep.holdout_score < 0 or rep.holdout_score > rep.holdout_total {
        return Err("oracle: inconsistent report: holdout_score must be within holdout_total")
    }
    if rep.regressed_count < 0 or rep.zero_loss < 0 {
        return Err("oracle: regression and zero loss counts must be nonnegative")
    }
    if rep.passing_fixtures.len() > rep.score {
        return Err("oracle: passing fixtures exceed the visible score")
    }
    let mut seen: Set<str> = Set::new()
    for fixture in rep.passing_fixtures {
        if fixture.trim() == "" or seen.contains(fixture) {
            return Err("oracle: passing fixture identifiers must be nonblank and unique")
        }
        seen.insert(fixture)
    }
    return Ok(rep)
}

priv fn parse_number_before(text: str, end_pos: i64) -> i64 {
    let mut pos = end_pos - 1
    while pos >= 0 and text.byte_at(pos) == 32 {
        pos -= 1
    }
    let mut start = pos
    while start >= 0 {
        let b = text.byte_at(start)
        if b < 48 or b > 57 {
            break
        }
        start -= 1
    }
    let num_start = start + 1
    if num_start > pos {
        return -1
    }
    return match text[num_start..pos + 1].parse_i64() {
        Some(v) => v
        None => -1
    }
}

fn parse_test_pass_count(output: str) -> i64 {
    let mut best: i64 = -1
    let mut offset: i64 = 0
    while offset < output.len() {
        let rest = output[offset..]
        let idx = rest.find(" passed")
        if idx < 0 {
            break
        }
        let abs_idx = offset + idx
        let n = parse_number_before(output, abs_idx)
        if n > best {
            best = n
        }
        offset = abs_idx + 7
    }
    if best >= 0 {
        return best
    }
    let p_idx = output.find("passed=")
    if p_idx >= 0 {
        let start = p_idx + 7
        let mut end = start
        while end < output.len() {
            let b = output.byte_at(end)
            if b < 48 or b > 57 {
                break
            }
            end += 1
        }
        if end > start {
            match output[start..end].parse_i64() {
                Some(v) => return v
                None {}
            }
        }
    }
    return -1
}

priv fn parent_dir_of_cp(path: str) -> str {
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

fn save_best_checkpoint(path: str, cp: BestCheckpoint) -> Result<void, str> needs { fs } {
    let parent = parent_dir_of_cp(path)
    if parent != "" {
        fs_mkdir_all(parent)?
    }
    let body = json_encode(cp) + "\n"
    let _ = fs_write_atomic(path, str_to_bytes(body))?
    return Ok()
}

fn load_best_checkpoint(path: str) -> Result<BestCheckpoint, str> needs { fs } {
    let raw = fs_read_text(path)?
    return json_decode<BestCheckpoint>(raw)
}

priv fn owned_path_is_unsafe(raw_path: str) -> bool {
    let t = raw_path
    if t == "" {
        return true
    }
    if t.starts_with("/") or t.starts_with("\\") or t.starts_with("~") {
        return true
    }
    if t.contains("\\") {
        return true
    }
    let mut i: i64 = 0
    while i < t.len() {
        if t.byte_at(i) == 0 {
            return true
        }
        i += 1
    }
    for seg in t.split("/") {
        if seg == ".." {
            return true
        }
    }
    return false
}

fn normalize_owned_path(raw_path: str) -> (str, bool) {
    return normalize_path_components(raw_path.trim())
}

priv fn normalize_path_components(raw_path: str) -> (str, bool) {
    if owned_path_is_unsafe(raw_path) {
        return ("", false)
    }
    let t = raw_path
    let is_dir = t.ends_with("/") or t.ends_with("/.")
    let mut parts: [str] = []
    for seg in t.split("/") {
        if seg == "" or seg == "." {
            continue
        }
        parts.push(seg)
    }
    if parts.len() == 0 {
        return ("", is_dir)
    }
    return (str_join(parts, "/"), is_dir)
}

fn is_path_owned_strict(rel_path: str, owned_files: [str], allow_unrestricted: bool) -> bool {
    let norm = normalize_path_components(rel_path)
    let target = norm.0
    if target.trim() == "" {
        return false
    }
    if owned_files.len() == 0 {
        return allow_unrestricted
    }
    for owned in owned_files {
        let onorm = normalize_owned_path(owned)
        let opath = onorm.0
        let odir = onorm.1
        if opath == "" {
            continue
        }
        if not odir and target == opath {
            return true
        }
        if odir and target.starts_with(opath + "/") {
            return true
        }
    }
    return false
}

fn filter_valid_clusters(clusters: [OracleCluster], allow_unrestricted: bool) -> [OracleCluster] {
    let enforced = enforce_single_contract_owner(clusters)
    let mut out: [OracleCluster] = []
    for c in enforced {
        if c.files.len() == 0 and not allow_unrestricted {
            continue
        }
        out.push(c)
    }
    return out
}

priv fn clip_text(text: str, cap: i64) -> str {
    let t = text.trim()
    if t.len() > cap {
        return t[..cap]
    }
    return t
}

fn validate_oracle_exec_and_parse(exit_code: i64, raw_stdout: str, raw_stderr: str) -> Result<OracleReport, str> {
    if exit_code != 0 {
        let err_clip = clip_text(raw_stderr, 240)
        let out_clip = clip_text(raw_stdout, 240)
        return Err(f"oracle: oracle command failed with exit code {exit_code}: stderr=`{err_clip}` stdout=`{out_clip}`")
    }
    return parse_oracle_report(raw_stdout)
}

fn symlink_target_escapes_repo(link_rel_path: str, target: str) -> bool {
    let link_norm = normalize_path_components(link_rel_path)
    let link_path = link_norm.0
    if link_path == "" {
        return true
    }
    let t = target
    if t == "" {
        return true
    }
    if t.starts_with("/") or t.starts_with("\\") or t.starts_with("~") or t.contains("\\") {
        return true
    }
    let mut i: i64 = 0
    while i < t.len() {
        if t.byte_at(i) == 0 {
            return true
        }
        i += 1
    }
    let mut depth: i64 = -1
    for seg in link_path.split("/") {
        if seg == "" or seg == "." {
            continue
        }
        depth += 1
    }
    if depth < 0 {
        return true
    }
    for seg in t.split("/") {
        if seg == "" or seg == "." {
            continue
        }
        if seg == ".." {
            depth -= 1
            if depth < 0 {
                return true
            }
            continue
        }
        depth += 1
    }
    return false
}

priv fn git_name_status_records(raw: str) -> Result<[[str]], str> {
    let mut records: [[str]] = []
    let mut rows: [str] = []
    let mut start = 0
    for pos in 0..raw.len() {
        if raw.byte_at(pos) == 0 {
            rows.push(raw[start..pos])
            start = pos + 1
        }
    }
    let nul = start > 0
    if nul and start != raw.len() {
        return Err("incomplete Git name-status output")
    }
    if not nul { rows = raw.lines() }
    let mut i = 0
    while i < rows.len() {
        let row = rows[i]
        i += 1
        if row == "" {
            if nul and i < rows.len() { return Err("empty Git name-status record") }
            continue
        }
        let mut fields = if nul { [row] } else { row.split("\t") }
        let status = fields[0]
        let rename = status.starts_with("R") or status.starts_with("C")
        if rename {
            if status.len() < 2 or status.len() > 4 {
                return Err(f"invalid Git name-status: {status}")
            }
            let mut similarity = 0
            for j in 1..status.len() {
                let digit = status.byte_at(j) - 48
                if digit < 0 or digit > 9 { return Err(f"invalid Git name-status: {status}") }
                similarity = similarity * 10 + digit
            }
            if similarity > 100 { return Err(f"invalid Git name-status: {status}") }
        } else if not ["A", "D", "M", "T", "U", "X", "B"].contains(status) {
            return Err(f"invalid Git name-status: {status}")
        }
        let count = if rename { 2 } else { 1 }
        if nul {
            for _ in 0..count {
                if i >= rows.len() { return Err("incomplete Git name-status record") }
                fields.push(rows[i])
                i += 1
            }
        }
        if fields.len() != count + 1 {
            return Err("incomplete Git name-status record")
        }
        for j in 1..fields.len() {
            if fields[j] == "" { return Err("empty Git name-status path") }
        }
        records.push(fields)
    }
    return Ok(records)
}

fn parse_git_name_status_paths(raw: str) -> [str] {
    let records = git_name_status_records(raw).unwrap_or([])
    let mut out: [str] = []
    for entry in records {
        for i in 1..entry.len() { out.push(entry[i]) }
    }
    return out
}

fn parse_git_name_status_renames(raw: str) -> [[str]] {
    let records = git_name_status_records(raw).unwrap_or([])
    let mut out: [[str]] = []
    for entry in records {
        if entry.len() == 3 { out.push([entry[1], entry[2]]) }
    }
    return out
}

fn verify_diff_name_status_ownership(raw: str, owned_files: [str], allow_unrestricted: bool) -> Result<void, str> {
    let records = git_name_status_records(raw)?
    for entry in records {
        for i in 1..entry.len() {
            let p = entry[i]
            if not is_path_owned_strict(p, owned_files, allow_unrestricted) {
                let allowed = str_join(owned_files, ", ")
                return Err(f"rename_ownership_violation: changed path `{p}` is outside owned_files [{allowed}]")
            }
        }
    }
    return Ok()
}

fn verify_rename_contract_scope(raw: str) -> Result<void, str> {
    for entry in git_name_status_records(raw)? {
        if entry.len() != 3 { continue }
        let src = entry[1]
        let dst = entry[2]
        if is_shared_contract_file(src) or is_shared_contract_file(dst) {
            return Err(f"rename_ownership_violation: shared contract file cannot be relocated ({src} -> {dst})")
        }
    }
    return Ok()
}
