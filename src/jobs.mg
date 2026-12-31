enum JobStatus {
    Running
    Exited
    Killed
    TimedOut
    Failed
}

struct BgJob {
    id: str
    cmd: str
    cwd: str
    handle: i64
    log_path: str
    status: JobStatus
    exit_code: i64
    started_at_ms: i64
    finished_at_ms: i64
    timeout_ms: i64
}

struct JobRegistry {
    jobs: [BgJob]
    next_id: i64
    log_dir: str
    session: str
}

fn job_status_str(st: JobStatus) -> str {
    return match st {
        JobStatus.Running => "running"
        JobStatus.Exited => "exited"
        JobStatus.Killed => "killed"
        JobStatus.TimedOut => "timed_out"
        JobStatus.Failed => "failed"
    }
}

fn job_effective_timeout_ms(timeout_ms: i64) -> i64 {
    ensures result >= 1000 and result <= 3600000
    if timeout_ms <= 0 {
        return 300000
    }
    return clamp(timeout_ms, 1000, 3600000)
}

fn job_clamp_tail_lines(tail_lines: i64) -> i64 {
    ensures result >= 1 and result <= 2000
    if tail_lines <= 0 {
        return 200
    }
    return clamp(tail_lines, 1, 2000)
}

fn job_registry_new(log_dir: str) -> JobRegistry {
    return JobRegistry(jobs: [], next_id: 1, log_dir: log_dir, session: "")
}

priv fn job_is_running(st: JobStatus) -> bool {
    return match st {
        JobStatus.Running => true
        JobStatus.Exited => false
        JobStatus.Killed => false
        JobStatus.TimedOut => false
        JobStatus.Failed => false
    }
}

priv fn job_shell_quote(s: str) -> str {
    let escaped = s.replace("'", "'\\''")
    return f"'{escaped}'"
}

priv fn job_find_index(reg: JobRegistry, job_id: str) -> i64 {
    let mut found: i64 = -1
    let mut i: i64 = 0
    while i < reg.jobs.len() {
        if found < 0 {
            if reg.jobs[i].id == job_id {
                found = i
            }
        }
        i = i + 1
    }
    return found
}

priv fn job_last_slash(s: str) -> i64 {
    let mut last: i64 = -1
    let mut i: i64 = 0
    while i < s.len() {
        if s.byte_at(i) == 47 {
            last = i
        }
        i = i + 1
    }
    return last
}

priv fn job_norm_abs(base: str, path: str) -> str {
    let p = path.trim()
    let b = base.trim()
    let mut full = p
    if not p.starts_with("/") {
        if b.starts_with("/") {
            full = f"{b}/{p}"
        }
    }
    if not full.starts_with("/") {
        return full
    }
    let mut out = ""
    for seg in full.split("/") {
        if seg == "" or seg == "." {
            continue
        }
        if seg == ".." {
            let k = job_last_slash(out)
            if k >= 0 {
                out = out[..k]
            }
        } else {
            out = f"{out}/{seg}"
        }
    }
    if out == "" {
        return "/"
    }
    return out
}

priv fn job_registry_session(mut reg: JobRegistry, base_dir: str) -> str needs { fs, clock } {
    if reg.session.len() > 0 {
        return reg.session
    }
    let seed = now_ms()
    let mut token = ""
    let mut attempt: i64 = 0
    let mut claimed = false
    while attempt < 100000 and not claimed {
        let cand = f"s{seed}_{attempt}"
        let marker = f"{base_dir}/.mage_session_{cand}"
        let exists = match fs_exists(marker) {
            Ok(b) => b
            Err(_) => false
        }
        if not exists {
            let _ = fs_write_text(marker, cand)
            token = cand
            claimed = true
        }
        attempt = attempt + 1
    }
    if token.len() == 0 {
        token = f"s{seed}_n{reg.next_id}"
    }
    reg.session = token
    return token
}

priv fn job_byte_limit(max_bytes: i64) -> i64 {
    if max_bytes <= 0 {
        return 8192
    }
    return max_bytes
}

priv fn job_bound_bytes_tail(text: str, limit: i64) -> str {
    let eff = job_byte_limit(limit)
    let n = text.len()
    if n <= eff {
        return text
    }
    return text.slice(n - eff, n)
}

priv fn job_tail_lines_text(text: str, keep: i64) -> str {
    let lines = text.split("\n")
    let mut total = lines.len()
    if total > 1 {
        if lines[total - 1] == "" {
            total = total - 1
        }
    }
    let mut start: i64 = total - keep
    if start < 0 {
        start = 0
    }
    let mut out = ""
    let mut i: i64 = start
    while i < total {
        if i > start {
            out = out + "\n"
        }
        out = out + lines[i]
        i = i + 1
    }
    return out
}

priv fn job_parse_rc_strict(raw: str) -> Result<i64, str> {
    let s = raw.trim()
    let n = s.len()
    if n == 0 {
        return Err("jobs: empty exit marker")
    }
    let mut i: i64 = 0
    let mut neg = false
    if s[0..1] == "-" {
        neg = true
        i = 1
    }
    if i >= n {
        return Err(f"jobs: malformed exit marker `{s}`")
    }
    let digits = "0123456789"
    let mut acc: i64 = 0
    while i < n {
        let ch = s[i..i + 1]
        let pos = digits.find(ch)
        if pos < 0 {
            return Err(f"jobs: malformed exit marker `{s}`")
        }
        acc = acc * 10 + pos
        i = i + 1
    }
    if neg {
        return Ok(0 - acc)
    }
    return Ok(acc)
}

priv fn job_read_marker(path: str) -> Result<i64, str> needs { fs } {
    let exists = fs_exists(path)?
    if not exists {
        return Err(f"jobs: marker missing `{path}`")
    }
    let txt = match fs_read_text(path) {
        Ok(t) => t
        Err(e) => return Err(f"jobs: unreadable marker `{path}`: {e}")
    }
    return job_parse_rc_strict(txt)
}

priv fn job_bytes_to_tail_str(raw: [u8]) -> str {
    let n = raw.len()
    if n == 0 {
        return ""
    }
    let mut skip: i64 = 0
    while skip < n and skip < 4 {
        let b = i64(raw[skip])
        if b >= 128 and b < 192 {
            skip += 1
        } else {
            break
        }
    }
    let slice_bytes = if skip > 0 { raw[skip..] } else { raw }
    match bytes_to_str(slice_bytes) {
        Ok(s) => return s
        Err(_) {}
    }
    let sb = StrBuf.new(slice_bytes.len())
    for bv in slice_bytes {
        let bi = i64(bv)
        if bi == 10 or bi == 13 or bi == 9 or (bi >= 32 and bi <= 126) {
            let one: [u8] = [bv]
            match bytes_to_str(one) {
                Ok(ch) => sb.push(ch)
                Err(_) => sb.push("?")
            }
        } else {
            sb.push("?")
        }
    }
    return sb.to_str()
}

priv fn job_read_bounded_tail(path: str, limit: i64) -> Result<str, str> needs { fs } {
    let total_size = fs_stat_size(path)?
    if total_size <= 0 {
        return Ok("")
    }
    let scaled = limit * 4
    let mut read_cap = if scaled > 65536 { scaled } else { 65536 }
    if read_cap > 262144 {
        read_cap = 262144
    }
    let offset = if total_size > read_cap { total_size - read_cap } else { 0 }
    let to_read = total_size - offset
    let f = fs_open_read(path)
    let chunk_res = fs_pread(f, offset, to_read)
    let _ = fs_close(f)
    let chunk = chunk_res?
    let mut text = job_bytes_to_tail_str(chunk)
    if offset > 0 {
        let nl = text.find("\n")
        if nl >= 0 and nl + 1 < text.len() {
            text = text[nl + 1..]
        }
    }
    return Ok(text)
}

priv fn job_refresh(mut reg: JobRegistry, idx: i64) -> void needs { fs, exec, clock } {
    let cur = reg.jobs[idx]
    if not job_is_running(cur.status) {
        return
    }
    let rc_path = f"{cur.log_path}.rc"
    let dur_path = f"{cur.log_path}.dur"
    let done = match fs_exists(rc_path) {
        Ok(b) => b
        Err(_) => false
    }
    if done {
        let _ = exec_wait(cur.handle, 1000, 1024)
        let dur = match job_read_marker(dur_path) {
            Ok(d) => d
            Err(_) => -1
        }
        let elapsed = now_ms() - cur.started_at_ms
        let over_deadline = if dur >= 0 {
            dur > cur.timeout_ms
        } else {
            elapsed >= cur.timeout_ms
        }
        if over_deadline {
            reg.jobs[idx].status = JobStatus.TimedOut
            reg.jobs[idx].exit_code = -9
        } else {
            match job_read_marker(rc_path) {
                Ok(rc) => {
                    reg.jobs[idx].status = JobStatus.Exited
                    reg.jobs[idx].exit_code = rc
                }
                Err(_) => {
                    reg.jobs[idx].status = JobStatus.Failed
                    reg.jobs[idx].exit_code = -1
                }
            }
        }
        reg.jobs[idx].finished_at_ms = now_ms()
        return
    }
    let t = now_ms()
    if t - cur.started_at_ms >= cur.timeout_ms {
        let kill_ok = exec_kill(cur.handle)
        let wait_res = exec_wait(cur.handle, 1000, 1024)
        let late_done = match fs_exists(rc_path) {
            Ok(b) => b
            Err(_) => false
        }
        if not kill_ok and late_done {
            let dur = match job_read_marker(dur_path) {
                Ok(d) => d
                Err(_) => -1
            }
            if dur >= 0 and dur <= cur.timeout_ms {
                match job_read_marker(rc_path) {
                    Ok(rc) => {
                        reg.jobs[idx].status = JobStatus.Exited
                        reg.jobs[idx].exit_code = rc
                    }
                    Err(_) => {
                        reg.jobs[idx].status = JobStatus.Failed
                        reg.jobs[idx].exit_code = -1
                    }
                }
            } else {
                reg.jobs[idx].status = JobStatus.TimedOut
                reg.jobs[idx].exit_code = -9
            }
            reg.jobs[idx].finished_at_ms = t
            return
        }
        let _ = wait_res
        reg.jobs[idx].status = JobStatus.TimedOut
        reg.jobs[idx].exit_code = -9
        reg.jobs[idx].finished_at_ms = t
    }
}

fn job_start(mut reg: JobRegistry, cmd: str, cwd: str, timeout_ms: i64) -> Result<BgJob, str> needs { fs, exec, clock } {
    if cmd.len() == 0 {
        return Err("jobs: cmd must not be empty")
    }
    if cwd.len() == 0 {
        return Err("jobs: cwd must not be empty")
    }
    let cwd_ok = fs_exists(cwd)?
    if not cwd_ok {
        return Err(f"jobs: cwd does not exist `{cwd}`")
    }
    let base_dir = job_norm_abs(cwd, reg.log_dir)
    reg.log_dir = base_dir
    fs_mkdir_all(base_dir)?
    let session = job_registry_session(mut reg, base_dir)
    let eff_timeout = job_effective_timeout_ms(timeout_ms)
    let ts = now_ms()
    let jid = f"job_{session}_{reg.next_id}"
    reg.next_id = reg.next_id + 1
    let log_path = f"{base_dir}/{jid}.log"
    let rc_path = f"{log_path}.rc"
    let rc_tmp = f"{log_path}.rc.tmp"
    let dur_path = f"{log_path}.dur"
    let dur_tmp = f"{log_path}.dur.tmp"
    let _ = fs_remove(rc_path)
    let _ = fs_remove(rc_tmp)
    let _ = fs_remove(dur_path)
    let _ = fs_remove(dur_tmp)
    fs_write_text(log_path, "")?
    let quoted_log = job_shell_quote(log_path)
    let quoted_rc = job_shell_quote(rc_path)
    let quoted_tmp = job_shell_quote(rc_tmp)
    let quoted_dur = job_shell_quote(dur_path)
    let quoted_dur_tmp = job_shell_quote(dur_tmp)
    let t_sec = eff_timeout / 1000
    let t_rem = eff_timeout - t_sec * 1000
    let t_pad = if t_rem < 10 {
        f"00{t_rem}"
    } else if t_rem < 100 {
        f"0{t_rem}"
    } else {
        f"{t_rem}"
    }
    let t_arg = f"{t_sec}.{t_pad}s"
    let quoted_cmd = job_shell_quote(cmd)
    let over_ms = eff_timeout + 1
    let shell_cmd = f"__t0=$(date +%s%3N); timeout -k 0.2s {t_arg} /bin/sh -c {quoted_cmd} > {quoted_log} 2>&1; __rc=$?; __t1=$(date +%s%3N); __d=$((__t1 - __t0)); if [ \"$__rc\" -eq 124 ] || [ \"$__rc\" -eq 137 ]; then __d={over_ms}; fi; printf '%s' \"$__d\" > {quoted_dur_tmp}; mv -f {quoted_dur_tmp} {quoted_dur}; printf '%s' \"$__rc\" > {quoted_tmp} && mv -f {quoted_tmp} {quoted_rc}"
    let env_map: Map<str, str> = {}
    let handle = exec_spawn("/bin/sh", ["-c", shell_cmd], cwd, env_map, false, "")?
    let job = BgJob(
        id: jid,
        cmd: cmd,
        cwd: cwd,
        handle: handle,
        log_path: log_path,
        status: JobStatus.Running,
        exit_code: -1,
        started_at_ms: ts,
        finished_at_ms: 0,
        timeout_ms: eff_timeout
    )
    reg.jobs.push(job)
    return Ok(job)
}

fn job_status(mut reg: JobRegistry, job_id: str) -> Result<BgJob, str> needs { fs, exec, clock } {
    let _ = fs_exists(reg.log_dir)
    let idx = job_find_index(reg, job_id)
    if idx < 0 {
        return Err(f"jobs: unknown job_id `{job_id}`")
    }
    job_refresh(mut reg, idx)
    return Ok(reg.jobs[idx])
}

fn job_logs(reg: JobRegistry, job_id: str, tail_lines: i64, max_bytes: i64) -> Result<str, str> needs { fs } {
    let keep = job_clamp_tail_lines(tail_lines)
    let limit = job_byte_limit(max_bytes)
    let idx = job_find_index(reg, job_id)
    if idx < 0 {
        return Err(f"jobs: unknown job_id `{job_id}`")
    }
    let path = reg.jobs[idx].log_path
    let exists = fs_exists(path)?
    if not exists {
        return Ok("")
    }
    let text = job_read_bounded_tail(path, limit)?
    let tailed = job_tail_lines_text(text, keep)
    return Ok(job_bound_bytes_tail(tailed, limit))
}

fn job_kill(mut reg: JobRegistry, job_id: str) -> Result<BgJob, str> needs { fs, exec, clock } {
    let idx = job_find_index(reg, job_id)
    if idx < 0 {
        return Err(f"jobs: unknown job_id `{job_id}`")
    }
    job_refresh(mut reg, idx)
    if job_is_running(reg.jobs[idx].status) {
        let cur = reg.jobs[idx]
        let kill_ok = exec_kill(cur.handle)
        let wait_res = exec_wait(cur.handle, 1000, 1024)
        let rc_path = f"{cur.log_path}.rc"
        let late_done = match fs_exists(rc_path) {
            Ok(b) => b
            Err(_) => false
        }
        if not kill_ok and late_done {
            match job_read_marker(rc_path) {
                Ok(rc) => {
                    reg.jobs[idx].status = JobStatus.Exited
                    reg.jobs[idx].exit_code = rc
                }
                Err(_) => {
                    reg.jobs[idx].status = JobStatus.Failed
                    reg.jobs[idx].exit_code = -1
                }
            }
            reg.jobs[idx].finished_at_ms = now_ms()
            return Ok(reg.jobs[idx])
        }
        if not kill_ok {
            match wait_res {
                Err(we) => return Err(f"jobs: kill/wait failed for `{job_id}`: {we}")
                Ok(_) => {}
            }
        }
        reg.jobs[idx].status = JobStatus.Killed
        reg.jobs[idx].exit_code = -9
        reg.jobs[idx].finished_at_ms = now_ms()
    }
    return Ok(reg.jobs[idx])
}

fn job_list(mut reg: JobRegistry) -> [BgJob] needs { fs, exec, clock } {
    let _ = fs_exists(reg.log_dir)
    let mut i: i64 = 0
    while i < reg.jobs.len() {
        job_refresh(mut reg, i)
        i = i + 1
    }
    return reg.jobs
}

fn job_soft_timeout_clamp(soft_timeout_ms: i64) -> i64 {
    if soft_timeout_ms <= 0 {
        return 60000
    }
    return clamp(soft_timeout_ms, 25, 600000)
}

fn job_hard_timeout_clamp(hard_timeout_ms: i64) -> i64 {
    if hard_timeout_ms <= 0 {
        return 300000
    }
    return clamp(hard_timeout_ms, 5000, 600000)
}

fn run_command_soft(mut reg: JobRegistry, workdir: str, cmd: str, soft_timeout_ms: i64, hard_timeout_ms: i64) -> Result<(bool, str, i64, str), str> needs { exec, fs, clock } {
    let hard = job_hard_timeout_clamp(hard_timeout_ms)
    let soft = job_soft_timeout_clamp(soft_timeout_ms)
    let started = job_start(mut reg, cmd, workdir, hard)?
    let job_id = started.id
    let mut done = false
    let mut exit_code: i64 = -1
    let mut polls: i64 = 0
    let max_polls: i64 = 200000
    while not done and polls < max_polls {
        match job_status(mut reg, job_id) {
            Ok(s) => {
                if not job_is_running(s.status) {
                    done = true
                    exit_code = s.exit_code
                }
            }
            Err(e) => return Err(e)
        }
        if done {
            break
        }
        let spent = now_ms() - started.started_at_ms
        if spent >= soft {
            break
        }
        sleep_ms(50)
        polls = polls + 1
    }
    if not done {
        match job_status(mut reg, job_id) {
            Ok(s) => {
                if not job_is_running(s.status) {
                    done = true
                    exit_code = s.exit_code
                }
            }
            Err(_) => {}
        }
    }
    if done {
        let tail = match job_logs(reg, job_id, 30, 4096) {
            Ok(t) => t
            Err(_) => ""
        }
        return Ok((false, tail, exit_code, job_id))
    }
    let still_elapsed = max(now_ms() - started.started_at_ms, 0)
    let tail = match job_logs(reg, job_id, 30, 4096) {
        Ok(t) => t
        Err(_) => ""
    }
    let sb = StrBuf.new(tail.len() + 512)
    sb.push("status=still_running still_running=true job_id=")
    sb.push(job_id)
    sb.push(" elapsed_ms=")
    sb.push_i64(still_elapsed)
    sb.push(" soft_timeout_ms=")
    sb.push_i64(soft)
    sb.push(" hard_timeout_ms=")
    sb.push_i64(hard)
    sb.push("\n")
    sb.push("tail (last 30 lines):\n")
    sb.push(tail)
    sb.push("\n")
    sb.push("Process is still running. Call job_status/job_logs to check progress or job_kill to terminate if stuck.")
    return Ok((true, sb.to_str(), -1, job_id))
}

fn job_cleanup_all(mut reg: JobRegistry) -> i64 needs { exec, clock } {
    let mut killed: i64 = 0
    let mut i: i64 = 0
    while i < reg.jobs.len() {
        if job_is_running(reg.jobs[i].status) {
            let _ = exec_kill(reg.jobs[i].handle)
            let _ = exec_wait(reg.jobs[i].handle, 1000, 1024)
            reg.jobs[i].status = JobStatus.Killed
            reg.jobs[i].exit_code = -9
            reg.jobs[i].finished_at_ms = now_ms()
            killed = killed + 1
        }
        i = i + 1
    }
    return killed
}
