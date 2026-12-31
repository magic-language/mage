import ../src/jobs

test "jobs scaffold compiles" {
    let reg = job_registry_new("/tmp/mage_jobs_scaffold")
    assert reg.jobs.len() == 0
    assert job_status_str(JobStatus.Running) == "running"
    assert job_effective_timeout_ms(0) == 300000
}

test "jobs clamp helpers bound timeouts and tail lines" {
    assert job_effective_timeout_ms(1) == 1000
    assert job_effective_timeout_ms(1000) == 1000
    assert job_effective_timeout_ms(5000) == 5000
    assert job_effective_timeout_ms(99999999) == 3600000
    assert job_clamp_tail_lines(0) == 200
    assert job_clamp_tail_lines(-4) == 200
    assert job_clamp_tail_lines(1) == 1
    assert job_clamp_tail_lines(5000) == 2000
    assert job_status_str(JobStatus.Exited) == "exited"
    assert job_status_str(JobStatus.Killed) == "killed"
    assert job_status_str(JobStatus.TimedOut) == "timed_out"
    assert job_status_str(JobStatus.Failed) == "failed"
}

test "job_start runs a background command, polls to exited, and captures logs" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_start"
    let mut reg = job_registry_new(dir)
    let started = job_start(mut reg, "echo line1; echo line2", "/tmp", 60000)
    let job = match started {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    assert job.id.starts_with("job_")
    assert job.id.ends_with("_1")
    assert job.id.len() > 5
    assert job.cmd == "echo line1; echo line2"
    assert job.cwd == "/tmp"
    assert job.status == JobStatus.Running
    assert job.exit_code == -1
    assert job.timeout_ms == 60000
    assert job.log_path.starts_with(f"{dir}/")
    assert job.log_path.ends_with(".log")
    assert job.handle >= 0
    assert reg.jobs.len() == 1
    assert reg.next_id == 2
    assert reg.session.len() > 0
    assert fs_exists(job.log_path)?

    let mut seen_exited = false
    let mut polls: i64 = 0
    while polls < 100 {
        if not seen_exited {
            match job_status(mut reg, job.id) {
                Ok(s) => {
                    if s.status == JobStatus.Exited {
                        assert s.exit_code == 0
                        assert s.finished_at_ms >= s.started_at_ms
                        seen_exited = true
                    } else {
                        let _ = exec_run("/bin/sleep", ["0.01"], "", 1000)
                    }
                }
                Err(_) => {
                    assert false
                    return
                }
            }
        }
        polls = polls + 1
    }
    assert seen_exited

    let logs = match job_logs(reg, job.id, 10, 8192) {
        Ok(t) => t
        Err(_) => {
            assert false
            return
        }
    }
    assert logs == "line1\nline2"
    assert logs.contains("line1")
    assert logs.contains("line2")

    let listed = job_list(mut reg)
    assert listed.len() == 1
    assert listed[0].status == JobStatus.Exited
    assert listed[0].exit_code == 0

    let cleaned = job_cleanup_all(mut reg)
    assert cleaned == 0
}

test "job_logs tails lines and bounds bytes" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_logs"
    let mut reg = job_registry_new(dir)
    let started = job_start(mut reg, "echo a; echo b; echo c; echo d", "/tmp", 60000)
    let jid = match started {
        Ok(j) => j.id
        Err(_) => {
            assert false
            return
        }
    }
    let mut done = false
    let mut polls: i64 = 0
    while polls < 100 {
        if not done {
            match job_status(mut reg, jid) {
                Ok(s) => {
                    if s.status == JobStatus.Exited {
                        done = true
                    } else {
                        let _ = exec_run("/bin/sleep", ["0.01"], "", 1000)
                    }
                }
                Err(_) => {
                    break
                }
            }
        }
        polls = polls + 1
    }
    assert done

    let full = match job_logs(reg, jid, 0, 0) {
        Ok(t) => t
        Err(_) => {
            assert false
            return
        }
    }
    assert full == "a\nb\nc\nd"

    let last_two = match job_logs(reg, jid, 2, 8192) {
        Ok(t) => t
        Err(_) => ""
    }
    assert last_two == "c\nd"

    let last_one = match job_logs(reg, jid, 1, 8192) {
        Ok(t) => t
        Err(_) => ""
    }
    assert last_one == "d"

    let bounded_three = match job_logs(reg, jid, 200, 3) {
        Ok(t) => t
        Err(_) => ""
    }
    assert bounded_three == "c\nd"
    assert bounded_three.len() == 3

    let bounded_one = match job_logs(reg, jid, 200, 1) {
        Ok(t) => t
        Err(_) => ""
    }
    assert bounded_one == "d"

    let missing = job_logs(reg, "job_999", 10, 100)
    assert missing.is_err()
}

test "job_kill terminates a running job and is idempotent" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_kill"
    let mut reg = job_registry_new(dir)
    let started = job_start(mut reg, "sleep 30", "/tmp", 60000)
    let jid = match started {
        Ok(j) => j.id
        Err(_) => {
            assert false
            return
        }
    }
    match job_status(mut reg, jid) {
        Ok(s) => {
            assert s.status == JobStatus.Running
        }
        Err(_) => {
            assert false
        }
    }
    let killed = match job_kill(mut reg, jid) {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    assert killed.status == JobStatus.Killed
    assert killed.exit_code == -9
    assert job_status_str(killed.status) == "killed"
    assert killed.finished_at_ms >= killed.started_at_ms

    let again = match job_kill(mut reg, jid) {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    assert again.status == JobStatus.Killed
    assert again.exit_code == -9
    assert again.finished_at_ms == killed.finished_at_ms

    let post = match job_status(mut reg, jid) {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    assert post.status == JobStatus.Killed
    assert post.exit_code == -9

    let unknown = job_kill(mut reg, "job_missing")
    assert unknown.is_err()
}

test "job_cleanup_all kills every running job and counts them" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_cleanup"
    let mut reg = job_registry_new(dir)
    let _ = match job_start(mut reg, "sleep 30", "/tmp", 60000) {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    let _ = match job_start(mut reg, "sleep 30", "/tmp", 60000) {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    let quick = match job_start(mut reg, "echo quick", "/tmp", 60000) {
        Ok(j) => j.id
        Err(_) => {
            assert false
            return
        }
    }
    let mut done = false
    let mut polls: i64 = 0
    while polls < 100 {
        if not done {
            match job_status(mut reg, quick) {
                Ok(s) => {
                    if s.status == JobStatus.Exited {
                        done = true
                    } else {
                        let _ = exec_run("/bin/sleep", ["0.01"], "", 1000)
                    }
                }
                Err(_) => {
                    break
                }
            }
        }
        polls = polls + 1
    }
    assert done

    let killed = job_cleanup_all(mut reg)
    assert killed == 2

    let all = job_list(mut reg)
    assert all.len() == 3
    assert all[0].status == JobStatus.Killed
    assert all[0].exit_code == -9
    assert all[1].status == JobStatus.Killed
    assert all[1].exit_code == -9
    assert all[2].status == JobStatus.Exited
    assert all[2].exit_code == 0

    assert job_cleanup_all(mut reg) == 0
}

test "job_status transitions a running job to timed_out after its timeout elapses" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_timeout"
    let mut reg = job_registry_new(dir)
    let started = job_start(mut reg, "sleep 30", "/tmp", 1000)
    let job = match started {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    assert job.timeout_ms == 1000
    match job_status(mut reg, job.id) {
        Ok(s) => {
            assert s.status == JobStatus.Running
        }
        Err(_) => {
            assert false
        }
    }
    let mut timed_out = false
    let mut polls: i64 = 0
    while polls < 300 {
        if not timed_out {
            advance_clock(100)
            let _ = exec_run("/bin/sleep", ["0.01"], "", 1000)
            match job_status(mut reg, job.id) {
                Ok(s) => {
                    if s.status == JobStatus.TimedOut {
                        timed_out = true
                    }
                }
                Err(_) => {
                    break
                }
            }
        }
        polls = polls + 1
    }
    assert timed_out
    let timed = match job_status(mut reg, job.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert timed.status == JobStatus.TimedOut
    assert timed.exit_code == -9
    assert job_status_str(timed.status) == "timed_out"
    assert timed.finished_at_ms >= timed.started_at_ms
    assert job_cleanup_all(mut reg) == 0
}

test "job_start rejects empty commands, missing cwd, and unknown job ids" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_errors/nested/deep"
    let mut reg = job_registry_new(dir)
    let empty_cmd = job_start(mut reg, "", "/tmp", 1000)
    assert empty_cmd.is_err()
    let empty_cwd = job_start(mut reg, "echo hi", "", 1000)
    assert empty_cwd.is_err()
    let bad_cwd = job_start(mut reg, "echo hi", "/tmp/mage_jobs_missing_dir_xyz_9876", 1000)
    assert bad_cwd.is_err()
    assert reg.jobs.len() == 0

    match job_status(mut reg, "job_nope") {
        Ok(_) => {
            assert false
        }
        Err(msg) => {
            assert msg.contains("unknown job_id")
        }
    }
    assert job_kill(mut reg, "job_nope").is_err()
    assert job_logs(reg, "job_nope", 5, 64).is_err()

    let started = job_start(mut reg, "echo deep", "/tmp", 1000)
    let jid = match started {
        Ok(j) => j.id
        Err(_) => {
            assert false
            return
        }
    }
    assert fs_exists(dir)?
    let mut done = false
    let mut polls: i64 = 0
    while polls < 100 {
        if not done {
            match job_status(mut reg, jid) {
                Ok(s) => {
                    if s.status == JobStatus.Exited {
                        done = true
                    } else {
                        let _ = exec_run("/bin/sleep", ["0.01"], "", 1000)
                    }
                }
                Err(_) => {
                    break
                }
            }
        }
        polls = polls + 1
    }
    assert done
    match job_logs(reg, jid, 5, 64) {
        Ok(t) => {
            assert t == "deep"
        }
        Err(_) => {
            assert false
        }
    }
}

test "regression 1: run_command_soft reports pending state instead of success" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_soft_pending"
    let mut reg = job_registry_new(dir)
    let res = run_command_soft(mut reg, "/tmp", "echo start; sleep 5", 40, 60000)
    let (still_running, out, code, jid) = match res {
        Ok(t) => t
        Err(_) => {
            assert false
            return
        }
    }
    assert still_running
    assert code == -1
    assert code != 0
    assert out.contains("status=still_running")
    assert out.contains("still_running=true")
    assert jid.starts_with("job_")
    let _ = job_kill(mut reg, jid)
    let _ = job_cleanup_all(mut reg)

    let mut q_done = false
    let mut q_code: i64 = -1
    let mut q_out = ""
    let mut q_tries: i64 = 0
    while q_tries < 30 and not q_done {
        let quick = run_command_soft(mut reg, "/tmp", "exit 0", 600000, 600000)
        match quick {
            Ok(t) => {
                let (q_run, q_t, q_c, q_jid) = t
                if not q_run {
                    q_done = true
                    q_code = q_c
                    q_out = q_t
                } else {
                    let _ = job_kill(mut reg, q_jid)
                    let _ = job_cleanup_all(mut reg)
                }
            }
            Err(_) => {
                assert false
                return
            }
        }
        q_tries = q_tries + 1
    }
    assert q_done
    assert q_code == 0
    assert not q_out.contains("status=still_running")
    let _ = job_cleanup_all(mut reg)
}

test "regression 2: deadline enforced independently of polling schedule" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_deadline"
    let mut reg = job_registry_new(dir)
    let started = job_start(mut reg, "sleep 1.2; exit 0", "/tmp", 1000)
    let job = match started {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    let _ = exec_run("/bin/sleep", ["1.5"], "", 5000)
    advance_clock(1500)
    let st = match job_status(mut reg, job.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert st.status == JobStatus.TimedOut
    assert st.exit_code == -9
    assert job_status_str(st.status) == "timed_out"
    assert job_status_str(st.status) != "exited"
    let _ = job_cleanup_all(mut reg)

    let mut reg2 = job_registry_new("/tmp/mage_jobs_t_deadline_fast")
    let started2 = job_start(mut reg2, "echo fast; exit 0", "/tmp", 5000)
    let job2 = match started2 {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    let _ = exec_run("/bin/sleep", ["0.8"], "", 5000)
    let st2 = match job_status(mut reg2, job2.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert st2.status == JobStatus.Exited
    assert st2.exit_code == 0
    let _ = job_cleanup_all(mut reg2)
}

test "regression 3: registries sharing a directory never collide" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_nonce"
    let mut reg_a = job_registry_new(dir)
    let mut reg_b = job_registry_new(dir)
    let a = match job_start(mut reg_a, "sleep 0.4; exit 3", "/tmp", 60000) {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    let b = match job_start(mut reg_b, "exit 7", "/tmp", 60000) {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    assert a.id != b.id
    assert a.log_path != b.log_path
    assert reg_a.session != reg_b.session
    assert fs_exists(a.log_path)?
    assert fs_exists(b.log_path)?
    let _ = exec_run("/bin/sleep", ["0.8"], "", 5000)
    let a_st = match job_status(mut reg_a, a.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    let b_st = match job_status(mut reg_b, b.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert a_st.status == JobStatus.Exited
    assert a_st.exit_code == 3
    assert b_st.status == JobStatus.Exited
    assert b_st.exit_code == 7
    let _ = job_cleanup_all(mut reg_a)
    let _ = job_cleanup_all(mut reg_b)
}

test "regression 4: log and marker paths are absolute before spawning" with fs, exec, fake_clock(1000) {
    let mut reg = job_registry_new("mage_jobs_absrel")
    let started = job_start(mut reg, "echo absolute; exit 0", "/tmp", 60000)
    let job = match started {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    assert job.log_path.starts_with("/")
    assert job.log_path.starts_with("/tmp/")
    let rc_path = f"{job.log_path}.rc"
    let dur_path = f"{job.log_path}.dur"
    let mut done = false
    let mut polls: i64 = 0
    while polls < 200 {
        if not done {
            match job_status(mut reg, job.id) {
                Ok(s) => {
                    if not (s.status == JobStatus.Running) {
                        done = true
                    } else {
                        let _ = exec_run("/bin/sleep", ["0.02"], "", 2000)
                    }
                }
                Err(_) => {
                    break
                }
            }
        }
        polls = polls + 1
    }
    assert done
    let fin = match job_status(mut reg, job.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert fin.status == JobStatus.Exited
    assert fin.exit_code == 0
    assert fs_exists(rc_path)?
    assert fs_exists(dur_path)?
    let logs = match job_logs(reg, job.id, 5, 4096) {
        Ok(t) => t
        Err(_) => ""
    }
    assert logs == "absolute"
    let _ = job_cleanup_all(mut reg)
}

test "regression 5: malformed or empty exit markers report Failed" with fs, exec, fake_clock(1000) {
    let dir = "/tmp/mage_jobs_t_marker"
    let mut reg = job_registry_new(dir)
    let started = job_start(mut reg, "sleep 3", "/tmp", 60000)
    let job = match started {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    let rc_path = f"{job.log_path}.rc"
    fs_write_text(rc_path, "")?
    let empty_st = match job_status(mut reg, job.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert empty_st.status == JobStatus.Failed
    assert empty_st.exit_code == -1
    assert job_status_str(empty_st.status) == "failed"

    let mut reg2 = job_registry_new("/tmp/mage_jobs_t_marker_garbage")
    let started2 = job_start(mut reg2, "sleep 3", "/tmp", 60000)
    let job2 = match started2 {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    let rc_path2 = f"{job2.log_path}.rc"
    fs_write_text(rc_path2, "0abc")?
    let garbage_st = match job_status(mut reg2, job2.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert garbage_st.status == JobStatus.Failed
    assert garbage_st.exit_code == -1

    let mut reg3 = job_registry_new("/tmp/mage_jobs_t_marker_partial")
    let started3 = job_start(mut reg3, "sleep 3", "/tmp", 60000)
    let job3 = match started3 {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    let rc_path3 = f"{job3.log_path}.rc"
    fs_write_text(rc_path3, "3\n7")?
    let partial_st = match job_status(mut reg3, job3.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert partial_st.status == JobStatus.Failed
    assert partial_st.exit_code == -1

    let mut reg4 = job_registry_new("/tmp/mage_jobs_t_marker_ok")
    let started4 = job_start(mut reg4, "sleep 3", "/tmp", 60000)
    let job4 = match started4 {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    let rc_path4 = f"{job4.log_path}.rc"
    fs_write_text(rc_path4, "-7\n")?
    let signed_st = match job_status(mut reg4, job4.id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert signed_st.status == JobStatus.Exited
    assert signed_st.exit_code == -7
    let _ = job_cleanup_all(mut reg)
    let _ = job_cleanup_all(mut reg2)
    let _ = job_cleanup_all(mut reg3)
    let _ = job_cleanup_all(mut reg4)
}
