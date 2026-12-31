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
    return JobRegistry(jobs: [], next_id: 1, log_dir: log_dir)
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

priv fn job_parse_rc(raw: str) -> i64 {
    let s = raw.trim()
    if s.len() == 0 {
        return 0
    }
    let mut neg = false
    let mut i: i64 = 0
    if s[0..1] == "-" {
        neg = true
        i = 1
    }
    let digits = "0123456789"
    let mut acc: i64 = 0
    while i < s.len() {
        let ch = s[i..i + 1]
        let pos = digits.find(ch)
        if pos < 0 {
            break
        }
        acc = acc * 10 + pos
        i = i + 1
    }
    if neg {
        return 0 - acc
    }
    return acc
}

priv fn job_refresh(mut reg: JobRegistry, idx: i64) -> void needs { fs, exec, clock } {
    let cur = reg.jobs[idx]
    if not job_is_running(cur.status) {
        return
    }
    let rc_path = f"{cur.log_path}.rc"
    let done = match fs_exists(rc_path) {
        Ok(b) => b
        Err(_) => false
    }
    if done {
        let rc = match fs_read_text(rc_path) {
            Ok(txt) => job_parse_rc(txt)
            Err(_) => 0
        }
        let _ = exec_wait(cur.handle, 1000, 1024)
        reg.jobs[idx].status = JobStatus.Exited
        reg.jobs[idx].exit_code = rc
        reg.jobs[idx].finished_at_ms = now_ms()
        return
    }
    let t = now_ms()
    if t - cur.started_at_ms >= cur.timeout_ms {
        let _ = exec_kill(cur.handle)
        let _ = exec_wait(cur.handle, 1000, 1024)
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
    fs_mkdir_all(reg.log_dir)?
    let eff_timeout = job_effective_timeout_ms(timeout_ms)
    let ts = now_ms()
    let jid = f"job_{reg.next_id}"
    reg.next_id = reg.next_id + 1
    let log_path = f"{reg.log_dir}/{jid}.log"
    let rc_path = f"{log_path}.rc"
    let rc_tmp = f"{log_path}.rc.tmp"
    let _ = fs_remove(rc_path)
    let _ = fs_remove(rc_tmp)
    fs_write_text(log_path, "")?
    let quoted_log = job_shell_quote(log_path)
    let quoted_rc = job_shell_quote(rc_path)
    let quoted_tmp = job_shell_quote(rc_tmp)
    let shell_cmd = f"({cmd}) > {quoted_log} 2>&1; __rc=$?; printf '%s' \"$__rc\" > {quoted_tmp} && mv -f {quoted_tmp} {quoted_rc}"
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
    let text = fs_read_text(path)?
    let tailed = job_tail_lines_text(text, keep)
    return Ok(job_bound_bytes_tail(tailed, limit))
}

fn job_kill(mut reg: JobRegistry, job_id: str) -> Result<BgJob, str> needs { exec, clock } {
    let idx = job_find_index(reg, job_id)
    if idx < 0 {
        return Err(f"jobs: unknown job_id `{job_id}`")
    }
    if job_is_running(reg.jobs[idx].status) {
        let _ = exec_kill(reg.jobs[idx].handle)
        let _ = exec_wait(reg.jobs[idx].handle, 1000, 1024)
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
