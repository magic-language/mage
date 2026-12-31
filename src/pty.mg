struct ShellSession {
    id: str
    cwd: str
    in_fifo: str
    out_log: str
    handle: i64
    alive: bool
    created_at_ms: i64
    read_offset: i64
}

struct ShellSessionRegistry {
    root_dir: str
    next_id: i64
    sessions: [ShellSession]
}

fn shell_registry_new(root_dir: str) -> ShellSessionRegistry {
    return ShellSessionRegistry(root_dir: root_dir, next_id: 1, sessions: [])
}

fn shell_effective_timeout_ms(timeout_ms: i64) -> i64 {
    ensures result >= 100 and result <= 600000
    if timeout_ms <= 0 {
        return 30000
    }
    return clamp(timeout_ms, 100, 600000)
}

fn shell_ready_marker() -> str {
    return "__MAGE_SHELL_READY__"
}

fn shell_pid_path(session: ShellSession) -> str {
    return f"{session.out_log}.pid"
}

fn shell_session_dir(root_dir: str, session_id: str) -> str {
    return f"{root_dir}/{session_id}"
}

priv fn pty_quote(s: str) -> str {
    let escaped = s.replace("'", "'\\''")
    return f"'{escaped}'"
}

priv fn pty_bytes_to_str(raw: [u8]) -> str {
    let n = raw.len()
    if n == 0 {
        return ""
    }
    match bytes_to_str(raw) {
        Ok(s) => return s
        Err(_) => {}
    }
    let sb = StrBuf.new(n)
    for bv in raw {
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

priv fn pty_find_index(reg: ShellSessionRegistry, session_id: str) -> i64 {
    let mut found: i64 = -1
    let mut i: i64 = 0
    while i < reg.sessions.len() {
        if found < 0 {
            if reg.sessions[i].id == session_id {
                found = i
            }
        }
        i = i + 1
    }
    return found
}

priv fn pty_parse_rc(tail: str) -> i64 {
    let parts = tail.split("\n")
    if parts.len() == 0 {
        return -1
    }
    let first = parts[0].trim()
    if first == "" {
        return -1
    }
    match first.parse_i64() {
        Some(v) => return v
        None => return -1
    }
}

priv fn pty_script(fifo: str, log: str, pid_file: str, cwd: str) -> str {
    let qf = pty_quote(fifo)
    let ql = pty_quote(log)
    let qp = pty_quote(pid_file)
    let qc = pty_quote(cwd)
    let qm = pty_quote(shell_ready_marker())
    let sb = StrBuf.new(256)
    sb.push("set +e\n")
    sb.push(f"rm -f {qf}\n")
    sb.push(f"mkfifo {qf} || exit 1\n")
    sb.push(f": > {ql}\n")
    sb.push(f"exec 3<>{qf}\n")
    sb.push("exec <&3\n")
    sb.push(f"exec >>{ql} 2>&1\n")
    sb.push(f"cd {qc} || exit 2\n")
    sb.push(f"echo $$ > {qp}\n")
    sb.push(f"echo {qm}\n")
    sb.push("if [ -x /bin/bash ]; then exec /bin/bash --norc --noprofile; fi\n")
    sb.push("exec /bin/sh\n")
    return sb.to_str()
}

priv fn pty_tick_ms() -> void needs { exec } {
    let _ = exec_run("/bin/sleep", ["0.01"], "", 2000)
}

priv fn pty_read_range(path: str, offset: i64, cap: i64) -> [u8] needs { fs } {
    if cap <= 0 {
        return []
    }
    let f = fs_open_read(path)
    let res = fs_pread(f, offset, cap)
    let _ = fs_close(f)
    match res {
        Ok(bytes) => return bytes
        Err(_) => return []
    }
}

fn shell_open(mut reg: ShellSessionRegistry, cwd: str) -> Result<ShellSession, str> needs { fs, exec, clock } {
    if cwd.len() == 0 {
        return Err("pty: cwd must not be empty")
    }
    if reg.root_dir.len() == 0 {
        return Err("pty: registry root_dir must not be empty")
    }
    let cwd_ok = fs_exists(cwd)?
    if not cwd_ok {
        return Err(f"pty: cwd does not exist `{cwd}`")
    }
    if not fs_is_dir(cwd) {
        return Err(f"pty: cwd is not a directory `{cwd}`")
    }
    fs_mkdir_all(reg.root_dir)?
    let sid = f"sess_{reg.next_id}"
    let dir = shell_session_dir(reg.root_dir, sid)
    fs_mkdir_all(dir)?
    let in_fifo = f"{dir}/in.fifo"
    let out_log = f"{dir}/out.log"
    let pid_file = f"{out_log}.pid"
    let _ = fs_remove(in_fifo)
    let _ = fs_remove(pid_file)
    fs_write_text(out_log, "")?
    let script = pty_script(in_fifo, out_log, pid_file, cwd)
    let env_map: Map<str, str> = {}
    let handle = exec_spawn("/bin/sh", ["-c", script], cwd, env_map, false, "")?
    let ts = now_ms()
    let deadline = clock_us() + 15000000
    let marker = shell_ready_marker()
    let mut cursor: i64 = 0
    let mut seen = ""
    let mut ready = false
    while clock_us() < deadline {
        if ready {
            break
        }
        let size = match fs_stat_size(out_log) {
            Ok(v) => v
            Err(_) => 0
        }
        if size > cursor {
            let bytes = pty_read_range(out_log, cursor, size - cursor)
            cursor = cursor + bytes.len()
            seen = seen + pty_bytes_to_str(bytes)
            if seen.find(marker) >= 0 {
                ready = true
            }
        }
        if not ready {
            pty_tick_ms()
        }
    }
    if not ready {
        let _ = exec_kill(handle)
        let _ = exec_wait(handle, 1000, 4096)
        let _ = fs_remove(in_fifo)
        let _ = fs_remove(pid_file)
        return Err(f"pty: shell did not become ready in `{cwd}`")
    }
    let session = ShellSession(
        id: sid,
        cwd: cwd,
        in_fifo: in_fifo,
        out_log: out_log,
        handle: handle,
        alive: true,
        created_at_ms: ts,
        read_offset: cursor
    )
    reg.next_id = reg.next_id + 1
    reg.sessions.push(session)
    return Ok(session)
}

fn shell_exec(mut reg: ShellSessionRegistry, session_id: str, cmd: str, timeout_ms: i64) -> Result<(i64, str), str> needs { fs, exec, clock } {
    if cmd.len() == 0 {
        return Err("pty: cmd must not be empty")
    }
    let idx = pty_find_index(reg, session_id)
    if idx < 0 {
        return Err(f"pty: unknown session_id `{session_id}`")
    }
    if not reg.sessions[idx].alive {
        return Err(f"pty: session `{session_id}` is not alive")
    }
    let eff_timeout = shell_effective_timeout_ms(timeout_ms)
    let log_path = reg.sessions[idx].out_log
    let fifo_path = reg.sessions[idx].in_fifo
    let start_offset = reg.sessions[idx].read_offset
    let seq = f"{clock_us()}_{start_offset}"
    let marker = f"__MAGE_DONE_{seq}:"
    let payload = f"{cmd}\necho \"{marker}$?\"\n"
    let write_cmd = f"cat > {pty_quote(fifo_path)}"
    let feed = exec_run("/bin/sh", ["-c", write_cmd], payload, 10000)
    match feed {
        Ok(_) => {}
        Err(e) => return Err(f"pty: cannot feed session `{session_id}`: {e}")
    }
    let deadline = clock_us() + eff_timeout * 1000
    let mut out = ""
    let mut cursor = start_offset
    let mut total: i64 = 0
    let mut marker_pos: i64 = -1
    let mut done = false
    while not done {
        let size = fs_stat_size(log_path)?
        if size > cursor {
            let avail = size - cursor
            let cap = if avail > 262144 { 262144 } else { avail }
            let bytes = pty_read_range(log_path, cursor, cap)
            if bytes.len() > 0 {
                cursor = cursor + bytes.len()
                total = total + bytes.len()
                out = out + pty_bytes_to_str(bytes)
            }
        }
        if marker_pos < 0 {
            if out.len() >= marker.len() {
                let hit = out.find(marker)
                if hit >= 0 {
                    marker_pos = hit
                }
            }
        }
        if marker_pos >= 0 {
            let tail = out[marker_pos + marker.len()..]
            if tail.find("\n") >= 0 {
                done = true
            }
        }
        if total >= 1048576 {
            break
        }
        if not done {
            if clock_us() >= deadline {
                break
            }
            pty_tick_ms()
        }
    }
    if marker_pos < 0 {
        reg.sessions[idx].read_offset = cursor
        return Err(f"pty: timeout after {eff_timeout}ms waiting for completion marker in session `{session_id}`")
    }
    let tail = out[marker_pos + marker.len()..]
    let rc = pty_parse_rc(tail)
    let before = out[..marker_pos]
    reg.sessions[idx].read_offset = cursor
    return Ok((rc, before))
}

fn shell_close(mut reg: ShellSessionRegistry, session_id: str) -> Result<bool, str> needs { fs, exec } {
    let idx = pty_find_index(reg, session_id)
    if idx < 0 {
        return Err(f"pty: unknown session_id `{session_id}`")
    }
    let mut stopped = false
    if reg.sessions[idx].alive {
        let handle = reg.sessions[idx].handle
        let _ = exec_kill(handle)
        let _ = exec_wait(handle, 1000, 4096)
        reg.sessions[idx].alive = false
        stopped = true
    }
    let _ = fs_remove(reg.sessions[idx].in_fifo)
    let _ = fs_remove(shell_pid_path(reg.sessions[idx]))
    return Ok(stopped)
}

fn shell_cleanup_all(mut reg: ShellSessionRegistry) -> i64 needs { fs, exec } {
    let mut killed: i64 = 0
    let mut i: i64 = 0
    while i < reg.sessions.len() {
        if reg.sessions[i].alive {
            let handle = reg.sessions[i].handle
            let _ = exec_kill(handle)
            let _ = exec_wait(handle, 1000, 4096)
            reg.sessions[i].alive = false
            killed = killed + 1
        }
        let _ = fs_remove(reg.sessions[i].in_fifo)
        let _ = fs_remove(shell_pid_path(reg.sessions[i]))
        let _ = fs_remove(reg.sessions[i].out_log)
        let _ = fs_remove(shell_session_dir(reg.root_dir, reg.sessions[i].id))
        i = i + 1
    }
    return killed
}
