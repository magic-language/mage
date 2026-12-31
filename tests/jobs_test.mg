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
    assert job.id == "job_1"
    assert job.cmd == "echo line1; echo line2"
    assert job.cwd == "/tmp"
    assert job.status == JobStatus.Running
    assert job.exit_code == -1
    assert job.timeout_ms == 60000
    assert job.log_path == f"{dir}/job_1.log"
    assert job.handle >= 0
    assert reg.jobs.len() == 1
    assert reg.next_id == 2
    assert fs_exists(job.log_path)?

    let mut seen_exited = false
    let mut polls: i64 = 0
    while polls < 100 {
        if not seen_exited {
            match job_status(mut reg, "job_1") {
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

    let logs = match job_logs(reg, "job_1", 10, 8192) {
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
            sleep_ms(10)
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
