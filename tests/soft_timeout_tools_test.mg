import ../src/tools
import ../src/jobs

priv fn extract_result_sha(output: str) -> str {
    for line in output.lines() {
        let idx = line.find("file_sha256=")
        if idx >= 0 {
            let rest = line[idx + 12..]
            let mut end = rest.len()
            let mut i = 0
            while i < rest.len() {
                let b = rest.byte_at(i)
                if b == 32 or b == 10 or b == 9 {
                    end = i
                    break
                }
                i += 1
            }
            if end > 0 {
                return rest[..end]
            }
        }
    }
    return ""
}

test "soft timeout: two consecutive edits using refreshed anchors succeed without re-reading" with fs, rand, exec, env, fake_clock(1000) {
    let dir = f"/tmp/mage_soft_refresh_{rand_u64()}"
    fs_mkdir_all(dir)?
    let body = "fn f(a: i64) -> i64 {\n    let x = a\n    let y = x\n    return y\n}\n"
    let _ = tool_write(dir, "sample.mg", "", body)?
    let r = tool_read(dir, "sample.mg", 1, 20)?
    assert r.contains("2:")
    let h2_line2 = line_hash2("    let x = a")
    let h3_line3 = line_hash2("    let y = x")
    let sha0 = file_sha256(body)

    let ed1 = tool_edit_hashline(dir, "sample.mg", f"2:{h2_line2}", f"2:{h2_line2}", "    let x = a + 1", sha0)?
    assert ed1.contains("ok path=sample.mg rev=")
    assert ed1.contains("anchors_refreshed")
    let new_h2 = line_hash2("    let x = a + 1")
    assert ed1.contains(f"L2#{new_h2}|     let x = a + 1")
    assert ed1.contains(f"L3#{h3_line3}|     let y = x")
    let sha1 = extract_result_sha(ed1)
    assert sha1 != ""
    assert sha1 != sha0

    let ed2 = tool_edit_hashline(dir, "sample.mg", f"L3#{h3_line3}", f"L3#{h3_line3}", "    let y = x * 2", sha1)?
    assert ed2.contains("ok path=sample.mg rev=")
    assert not ed2.contains("stale_anchor")
    let new_h3 = line_hash2("    let y = x * 2")
    assert ed2.contains(f"L3#{new_h3}|     let y = x * 2")
    let final_text = fs_read_text(f"{dir}/sample.mg")?
    assert final_text.contains("    let x = a + 1")
    assert final_text.contains("    let y = x * 2")

    let legacy_src = "alpha = 1\nbeta = 2\ngamma = 3\n"
    let _ = tool_write(dir, "legacy.txt", "", legacy_src)?
    let leg1 = tool_edit_legacy(dir, "legacy.txt", file_sha256(legacy_src), "beta = 2", "beta = 20")?
    assert leg1.contains("anchors_refreshed")
    assert leg1.contains(f"L2#{line_hash2(\"beta = 20\")}| beta = 20")
    let leg_sha1 = extract_result_sha(leg1)
    assert leg_sha1 != ""
    let leg2 = tool_edit_legacy(dir, "legacy.txt", leg_sha1, "gamma = 3", "gamma = 30")?
    assert leg2.contains("anchors_refreshed")
    assert leg2.contains(f"L3#{line_hash2(\"gamma = 30\")}| gamma = 30")
    let legacy_final = fs_read_text(f"{dir}/legacy.txt")?
    assert legacy_final == "alpha = 1\nbeta = 20\ngamma = 30\n"
    let leg_sha2 = extract_result_sha(leg2)
    assert leg_sha2 != ""
    let wrapped = tool_edit(dir, "legacy.txt", leg_sha2, "alpha = 1", "alpha = 10")?
    assert wrapped.contains("anchors_refreshed")
}

test "soft timeout: parse_hashline_anchor and format_refreshed_anchors behavior" {
    let a = parse_hashline_anchor("12:ab")
    match a {
        Ok(t) {
            let (ln, h) = t
            assert ln == 12
            assert h == "ab"
        }
        Err(_) => assert false
    }
    let b = parse_hashline_anchor("L12#ab")
    match b {
        Ok(t) {
            let (ln, h) = t
            assert ln == 12
            assert h == "ab"
        }
        Err(_) => assert false
    }
    let c = parse_hashline_anchor("l7#A1")
    match c {
        Ok(t) {
            let (ln, h) = t
            assert ln == 7
            assert h == "a1"
        }
        Err(_) => assert false
    }
    let d = parse_hashline_anchor("L9#ff| some content")
    match d {
        Ok(t) {
            let (ln, h) = t
            assert ln == 9
            assert h == "ff"
        }
        Err(_) => assert false
    }
    assert parse_hashline_anchor("").is_err()
    assert parse_hashline_anchor("abc:12").is_err()
    assert parse_hashline_anchor("0:ab").is_err()
    assert parse_hashline_anchor("L#ab").is_err()
    assert parse_hashline_anchor("3:zzz").is_err()

    let content = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n"
    let refreshed = format_refreshed_anchors(content, 5, 5, 5)
    let rows = refreshed.lines()
    assert rows[0].contains("anchors_refreshed")
    assert refreshed.contains(f"L1#{line_hash2(\"one\")}| one")
    assert refreshed.contains(f"L5#{line_hash2(\"five\")}| five")
    assert refreshed.contains(f"L10#{line_hash2(\"ten\")}| ten")
    assert not refreshed.contains("L11#")
    let narrow = format_refreshed_anchors(content, 5, 5, 0)
    assert narrow.contains(f"L5#{line_hash2(\"five\")}| five")
    assert not narrow.contains("L4#")
    assert not narrow.contains("L6#")
    assert format_refreshed_anchors("", 1, 1, 5) == ""
}

test "soft timeout: run_command_soft returns fast command result without leaving it running" with fs, exec, rand, fake_clock(1000) {
    let dir = f"/tmp/mage_soft_fast_{rand_u64()}"
    let mut reg = job_registry_new(dir)
    let res = run_command_soft(mut reg, "/tmp", "echo hi", 600000, 600000)
    let tup = match res {
        Ok(t) => t
        Err(_) => {
            assert false
            return
        }
    }
    let (still_running, output, exit_code, job_id) = tup
    assert not still_running
    assert exit_code == 0
    assert job_id.starts_with("job_") and job_id.ends_with("_1")
    assert output.contains("hi")
    assert not output.contains("still_running")
    let listed = job_list(mut reg)
    assert listed.len() == 1
    assert listed[0].status == JobStatus.Exited
    assert listed[0].exit_code == 0
    assert job_cleanup_all(mut reg) == 0
}

test "soft timeout: run_command_soft leaves a slow command alive, reports still_running, and job_kill cleans it up" with fs, exec, rand, fake_clock(1000) {
    let dir = f"/tmp/mage_soft_slow_{rand_u64()}"
    let mut reg = job_registry_new(dir)
    let res = run_command_soft(mut reg, "/tmp", "sleep 2", 150, 30000)
    let tup = match res {
        Ok(t) => t
        Err(_) => {
            assert false
            return
        }
    }
    let (still_running, output, exit_code, job_id) = tup
    assert still_running
    assert exit_code == -1
    assert job_id.starts_with("job_") and job_id.ends_with("_1")
    assert output.contains("status=still_running")
    assert output.contains(f"job_id={job_id}")
    assert output.contains("elapsed_ms=")
    assert output.contains("tail (last 30 lines):")
    assert output.contains("Process is still running. Call job_status/job_logs to check progress or job_kill to terminate if stuck.")

    let alive = match job_status(mut reg, job_id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert alive.status == JobStatus.Running
    assert alive.exit_code == -1
    assert reg.jobs.len() == 1

    let killed = match job_kill(mut reg, job_id) {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    assert killed.status == JobStatus.Killed
    assert killed.exit_code == -9
    let after = match job_status(mut reg, job_id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert after.status == JobStatus.Killed
    assert job_cleanup_all(mut reg) == 0

    let empty = run_command_soft(mut reg, "/tmp", "", 1000, 30000)
    assert empty.is_err()
    assert job_soft_timeout_clamp(0) == 60000
    assert job_soft_timeout_clamp(1) == 25
    assert job_hard_timeout_clamp(1) == 5000
    assert job_hard_timeout_clamp(9999999999) == 600000
}

test "soft timeout: parse_soft_check_decision parses, clamps, and defaults safely" {
    let cont = parse_soft_check_decision("{\"decision\":\"CONTINUE\",\"reason\":\"build still compiling\",\"extend_s\":120}")
    assert cont.decision == "CONTINUE"
    assert cont.reason == "build still compiling"
    assert cont.extend_s == 120

    let wrap = parse_soft_check_decision("```json\n{\"decision\":\"WRAP_UP\",\"reason\":\"tests pending\",\"extend_s\":45}\n```")
    assert wrap.decision == "WRAP_UP"
    assert wrap.reason == "tests pending"
    assert wrap.extend_s == 45

    let prose = parse_soft_check_decision("Here is my call:\n{\"decision\":\"ABORT_STUCK\",\"reason\":\"no output for 5m\",\"extend_s\":300}\nthanks")
    assert prose.decision == "ABORT_STUCK"
    assert prose.reason == "no output for 5m"
    assert prose.extend_s == 300

    let low = parse_soft_check_decision("{\"decision\":\"continue\",\"reason\":\"almost\",\"extend_s\":5}")
    assert low.decision == "CONTINUE"
    assert low.extend_s == 30

    let high = parse_soft_check_decision("{\"decision\":\"WRAP_UP\",\"reason\":\"huge\",\"extend_s\":99999}")
    assert high.decision == "WRAP_UP"
    assert high.extend_s == 300

    let negative = parse_soft_check_decision("{\"decision\":\"ABORT_STUCK\",\"reason\":\"neg\",\"extend_s\":-40}")
    assert negative.decision == "ABORT_STUCK"
    assert negative.extend_s == 30

    let malformed = parse_soft_check_decision("not json at all")
    assert malformed.decision == "CONTINUE"
    assert malformed.extend_s == 90

    let empty = parse_soft_check_decision("")
    assert empty.decision == "CONTINUE"
    assert empty.extend_s == 90
    assert empty.reason != ""

    let bad_decision = parse_soft_check_decision("{\"decision\":\"SOMETHING_ELSE\",\"reason\":\"hmm\",\"extend_s\":100}")
    assert bad_decision.decision == "CONTINUE"
    assert bad_decision.extend_s == 90

    let missing_extend = parse_soft_check_decision("{\"decision\":\"WRAP_UP\",\"reason\":\"no extend\"}")
    assert missing_extend.decision == "WRAP_UP"
    assert missing_extend.extend_s >= 30 and missing_extend.extend_s <= 300
}
