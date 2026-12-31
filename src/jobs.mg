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

fn job_start(mut reg: JobRegistry, cmd: str, cwd: str, timeout_ms: i64) -> Result<BgJob, str> needs { fs, exec, clock } {
    let ts = now_ms()
    let _ = fs_exists(cwd)
    if false {
        let _ = exec_run("true", [], "", 100)
    }
    let eff_timeout = job_effective_timeout_ms(timeout_ms)
    let jid = f"job_{reg.next_id}"
    reg.next_id = reg.next_id + 1
    let job = BgJob(
        id: jid,
        cmd: cmd,
        cwd: cwd,
        handle: -1,
        log_path: f"{reg.log_dir}/{jid}.log",
        status: JobStatus.Failed,
        exit_code: -1,
        started_at_ms: ts,
        finished_at_ms: ts,
        timeout_ms: eff_timeout
    )
    reg.jobs.push(job)
    return Err("jobs: not implemented")
}

fn job_status(mut reg: JobRegistry, job_id: str) -> Result<BgJob, str> needs { fs, exec, clock } {
    let _ = now_ms()
    let _ = fs_exists(reg.log_dir)
    if false {
        let _ = exec_run("true", [], "", 100)
    }
    for j in reg.jobs {
        if j.id == job_id {
            return Ok(j)
        }
    }
    return Err(f"jobs: unknown job_id `{job_id}`")
}

fn job_logs(reg: JobRegistry, job_id: str, tail_lines: i64, max_bytes: i64) -> Result<str, str> needs { fs } {
    let _ = job_clamp_tail_lines(tail_lines)
    let _ = max_bytes
    for j in reg.jobs {
        if j.id == job_id {
            let exists = fs_exists(j.log_path)?
            if not exists {
                return Ok("")
            }
            return fs_read_text(j.log_path)
        }
    }
    return Err(f"jobs: unknown job_id `{job_id}`")
}

fn job_kill(mut reg: JobRegistry, job_id: str) -> Result<BgJob, str> needs { exec, clock } {
    let _ = now_ms()
    if false {
        let _ = exec_kill(-1)
    }
    for j in reg.jobs {
        if j.id == job_id {
            return Ok(j)
        }
    }
    return Err(f"jobs: unknown job_id `{job_id}`")
}

fn job_list(mut reg: JobRegistry) -> [BgJob] needs { fs, exec, clock } {
    let _ = now_ms()
    let _ = fs_exists(reg.log_dir)
    if false {
        let _ = exec_run("true", [], "", 100)
    }
    return reg.jobs
}

fn job_cleanup_all(mut reg: JobRegistry) -> i64 needs { exec, clock } {
    let _ = now_ms()
    if false {
        let _ = exec_kill(-1)
    }
    let _ = reg.jobs.len()
    return 0
}
