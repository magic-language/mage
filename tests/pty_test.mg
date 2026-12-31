import ../src/pty

test "pty scaffold exposes registry and ready marker" {
    let reg = shell_registry_new("/tmp/mage_pty_scaffold")
    assert reg.root_dir == "/tmp/mage_pty_scaffold"
    assert reg.next_id == 1
    assert reg.sessions.len() == 0
    assert shell_ready_marker() == "__MAGE_SHELL_READY__"
}

test "pty timeout clamp bounds shell_exec deadlines" {
    assert shell_effective_timeout_ms(0) == 30000
    assert shell_effective_timeout_ms(-5) == 30000
    assert shell_effective_timeout_ms(1) == 100
    assert shell_effective_time_ms_safe(100) == 100
    assert shell_effective_timeout_ms(5000) == 5000
    assert shell_effective_timeout_ms(99999999) == 600000
}

fn shell_effective_time_ms_safe(v: i64) -> i64 {
    return shell_effective_timeout_ms(v)
}

test "pty session persists exported env vars and cwd across shell_exec calls" with fs, exec, fake_clock(1000) {
    let root = "/tmp/mage_pty_t_persist"
    let mut reg = shell_registry_new(root)
    let opened = shell_open(mut reg, "/")
    let session = match opened {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert session.id == "sess_1"
    assert session.alive
    assert session.handle >= 0
    assert session.cwd == "/"
    assert session.in_fifo == f"{root}/sess_1/in.fifo"
    assert session.out_log == f"{root}/sess_1/out.log"
    assert session.read_offset >= 0
    assert fs_exists(session.in_fifo)?
    assert reg.sessions.len() == 1
    assert reg.next_id == 2

    let sid = session.id
    let setup = shell_exec(mut reg, sid, "export FOO=bar; cd /tmp; echo setup-ok", 15000)
    let setup_pair = match setup {
        Ok(p) => p
        Err(_) => {
            assert false
            let _ = shell_cleanup_all(mut reg)
            return
        }
    }
    assert setup_pair.0 == 0
    assert setup_pair.1.contains("setup-ok")

    let probe = shell_exec(mut reg, sid, "echo \"$FOO:$(pwd)\"", 15000)
    let probe_pair = match probe {
        Ok(p) => p
        Err(_) => {
            assert false
            let _ = shell_cleanup_all(mut reg)
            return
        }
    }
    assert probe_pair.0 == 0
    assert probe_pair.1.contains("bar:/tmp")
    assert not probe_pair.1.contains("$FOO")

    let plain_var = shell_exec(mut reg, sid, "PLAIN=kept; echo assigned", 15000)
    match plain_var {
        Ok(p) => {
            assert p.0 == 0
            assert p.1.contains("assigned")
        }
        Err(_) => {
            assert false
        }
    }
    let plain_probe = shell_exec(mut reg, sid, "echo \"plain=${PLAIN}\"", 15000)
    match plain_probe {
        Ok(p) => {
            assert p.0 == 0
            assert p.1.contains("plain=kept")
        }
        Err(_) => {
            assert false
        }
    }

    let closed = shell_close(mut reg, sid)
    match closed {
        Ok(was_alive) => {
            assert was_alive
        }
        Err(_) => {
            assert false
        }
    }
    assert reg.sessions[0].alive == false
    assert not fs_exists(session.in_fifo)?
    assert shell_cleanup_all(mut reg) == 0
}

test "pty shell_exec propagates non-zero exit codes and merges stderr" with fs, exec, fake_clock(1000) {
    let root = "/tmp/mage_pty_t_exit"
    let mut reg = shell_registry_new(root)
    let opened = shell_open(mut reg, "/tmp")
    let sid = match opened {
        Ok(s) => s.id
        Err(_) => {
            assert false
            return
        }
    }

    let failed = shell_exec(mut reg, sid, "false", 15000)
    let failed_pair = match failed {
        Ok(p) => p
        Err(_) => {
            assert false
            let _ = shell_cleanup_all(mut reg)
            return
        }
    }
    assert failed_pair.0 == 1
    assert failed_pair.1.trim() == ""

    let nonzero = shell_exec(mut reg, sid, "sh -c 'exit 7'", 15000)
    match nonzero {
        Ok(p) => {
            assert p.0 == 7
        }
        Err(_) => {
            assert false
        }
    }

    let stderr_probe = shell_exec(mut reg, sid, "echo oops >&2; echo ok", 15000)
    match stderr_probe {
        Ok(p) => {
            assert p.0 == 0
            assert p.1.contains("oops")
            assert p.1.contains("ok")
        }
        Err(_) => {
            assert false
        }
    }

    let offset_after = reg.sessions[0].read_offset
    assert offset_after > 0
    let log_size = fs_stat_size(reg.sessions[0].out_log)?
    assert offset_after <= log_size

    let offset_before = reg.sessions[0].read_offset
    let bounded = shell_exec(mut reg, sid, "echo incremental", 15000)
    match bounded {
        Ok(p) => {
            assert p.0 == 0
            assert p.1.contains("incremental")
            assert not p.1.contains("oops")
            assert p.1.len() < 64
        }
        Err(_) => {
            assert false
        }
    }
    assert reg.sessions[0].read_offset > offset_before
    assert shell_cleanup_all(mut reg) == 1
}

test "pty shell_close and shell_cleanup_all stop every session with zero leaks" with fs, exec, fake_clock(1000) {
    let root = "/tmp/mage_pty_t_cleanup"
    let mut reg = shell_registry_new(root)
    let mut ids: [str] = []
    let mut i: i64 = 0
    while i < 2 {
        match shell_open(mut reg, "/tmp") {
            Ok(s) => {
                ids.push(s.id)
            }
            Err(_) => {
                assert false
                let _ = shell_cleanup_all(mut reg)
                return
            }
        }
        i = i + 1
    }
    assert reg.sessions.len() == 2
    assert ids.len() == 2
    assert ids[0] == "sess_1"
    assert ids[1] == "sess_2"

    let first = ids[0]
    match shell_exec(mut reg, first, "echo alive", 15000) {
        Ok(p) => {
            assert p.0 == 0
            assert p.1.contains("alive")
        }
        Err(_) => {
            assert false
        }
    }

    let closed = shell_close(mut reg, first)
    match closed {
        Ok(was_alive) => {
            assert was_alive
        }
        Err(_) => {
            assert false
        }
    }
    assert reg.sessions[0].alive == false
    assert reg.sessions[1].alive == true
    assert not fs_exists(reg.sessions[0].in_fifo)?
    match shell_close(mut reg, first) {
        Ok(was_alive) => {
            assert was_alive == false
        }
        Err(_) => {
            assert false
        }
    }

    let killed = shell_cleanup_all(mut reg)
    assert killed == 1
    assert reg.sessions[0].alive == false
    assert reg.sessions[1].alive == false
    assert not fs_exists(reg.sessions[1].in_fifo)?
    assert shell_cleanup_all(mut reg) == 0

    let dead = shell_exec(mut reg, first, "echo nope", 1000)
    assert dead.is_err()
    let dead_second = shell_exec(mut reg, ids[1], "echo nope", 1000)
    assert dead_second.is_err()
}

test "pty shell_open and shell_exec reject bad inputs" with fs, exec, fake_clock(1000) {
    let root = "/tmp/mage_pty_t_errors"
    let mut reg = shell_registry_new(root)
    assert shell_open(mut reg, "").is_err()
    assert shell_open(mut reg, "/tmp/mage_pty_missing_cwd_xyz_9876").is_err()
    assert reg.sessions.len() == 0

    let mut bad_reg = shell_registry_new("")
    assert shell_open(mut bad_reg, "/tmp").is_err()

    let opened = shell_open(mut reg, "/tmp")
    let sid = match opened {
        Ok(s) => s.id
        Err(_) => {
            assert false
            return
        }
    }
    assert shell_exec(mut reg, sid, "", 1000).is_err()
    assert shell_exec(mut reg, "sess_999", "echo hi", 1000).is_err()
    assert shell_close(mut reg, "sess_999").is_err()
    assert shell_cleanup_all(mut reg) == 1
}
