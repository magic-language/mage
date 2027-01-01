import ../../src/main

fn e2e_git(dir: str, git_args: [str]) -> Result<(i64, str, str), str> needs { exec } {
    let env_map: Map<str, str> = {}
    return exec_run_ex("git", git_args, dir, env_map, "", 15000)
}

fn e2e_git_ok(dir: str, git_args: [str]) -> Result<str, str> needs { exec } {
    let (rc, out, err) = e2e_git(dir, git_args)?
    if rc != 0 {
        return Err(f"git {git_args[0]} failed (rc={rc}): {err.trim()}")
    }
    return Ok(out.trim())
}

fn e2e_init_repo(dir: str, filename: str, content: str) -> Result<str, str> needs { fs, exec } {
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/{filename}", content)?
    let _ = e2e_git_ok(dir, ["init"])?
    let _ = e2e_git_ok(dir, ["config", "user.name", "test"])?
    let _ = e2e_git_ok(dir, ["config", "user.email", "test@local"])?
    let _ = e2e_git_ok(dir, ["add", filename])?
    let _ = e2e_git_ok(dir, ["commit", "-m", "init"])?
    return e2e_git_ok(dir, ["rev-parse", "HEAD"])
}

fn mock_repair_edit_server(srv: i64, target_file: str, new_content: str, done_ch: chan<i64>) needs { net, async } {
    let mut handled: i64 = 0
    while handled < 6 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        let body = http_req_body(conn)
        handled += 1
        let args_json = json_escape(f"{{\"path\":{json_escape(target_file)},\"content\":{json_escape(new_content)}}}")
        let resp = if body.contains(f"ok path={target_file}") {
            "{\"provider\":\"TestProv\",\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"call_sub\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Fixed target file.\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        } else {
            f"{{\"provider\":\"TestProv\",\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{{\"id\":\"call_wr\",\"type\":\"function\",\"function\":{{\"name\":\"write\",\"arguments\":{args_json}}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":30}}}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(done_ch, handled)
}

fn mock_planner_worker_reviewer_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_planner = false
    let mut saw_worker = false
    let mut saw_reviewer = false
    let mut count: i64 = 0
    while count < 6 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        let body = http_req_body(conn)
        count += 1
        let mut resp = ""
        if body.contains("software architect") {
            saw_planner = true
            resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"Step 1: write app.txt with v2\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        } else if body.contains("independent, read-only code reviewer") {
            saw_reviewer = true
            resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"{\\\"verdict\\\":\\\"approve\\\",\\\"reason\\\":\\\"clean edit\\\",\\\"issues\\\":[]}\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        } else {
            saw_worker = true
            if body.contains("ok path=app.txt") {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"s1\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Updated app.txt.\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            } else {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"w1\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"app.txt\\\",\\\"content\\\":\\\"v2\\\\n\\\",\\\"expected_rev\\\":\\\"\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            }
        }
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(report_ch, f"planner={saw_planner} worker={saw_worker} reviewer={saw_reviewer}")
}

fn mock_unknown_model_server(srv: i64, report_ch: chan<i64>) needs { net, async } {
    let conn = match http_accept(srv) {
        Ok(c) => c
        Err(_) => {
            send(report_ch, 0)
            return
        }
    }
    let resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"Done with unknown model\"}}],\"usage\":{\"prompt_tokens\":200,\"completion_tokens\":50}}"
    let _ = http_respond(conn, 200, "application/json", resp)
    send(report_ch, 1)
}

fn mock_unknown_loop_server(srv: i64, report_ch: chan<i64>) needs { net, async } {
    let mut reqs: i64 = 0
    while reqs < 12 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        reqs += 1
        let resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"content\":\"\",\"tool_calls\":[{{\"id\":\"r{reqs}\",\"type\":\"function\",\"function\":{{\"name\":\"read\",\"arguments\":\"{{\\\"path\\\":\\\"app.txt\\\"}}\"}}}}]}}}}],\"usage\":{{\"prompt_tokens\":1000,\"completion_tokens\":500}}}}"
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(report_ch, reqs)
}

fn mock_zero_usage_server(srv: i64, report_ch: chan<i64>) needs { net, async } {
    let conn = match http_accept(srv) {
        Ok(c) => c
        Err(_) => {
            send(report_ch, 0)
            return
        }
    }
    let resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"Done without usage metadata.\"}}],\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":0}}"
    let _ = http_respond(conn, 200, "application/json", resp)
    send(report_ch, 1)
}

fn mock_workflow_review_error_server(srv: i64, invalid_json_mode: bool, report_ch: chan<i64>) needs { net, async } {
    let mut hits: i64 = 0
    let mut i: i64 = 0
    while i < 5 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        let body = http_req_body(conn)
        hits += 1
        if body.contains("independent, read-only code reviewer") {
            let resp = if invalid_json_mode {
                "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"not-valid-json-at-all\"}}],\"usage\":{\"prompt_tokens\":300,\"completion_tokens\":50}}"
            } else {
                "{\"choices\":[{\"finish_reason\":\"length\",\"message\":{\"content\":\"{\\\"verdict\\\":\\\"approve\\\",\\\"reason\\\":\\\"ok\\\",\\\"issues\\\":[]}\"}}],\"usage\":{\"prompt_tokens\":300,\"completion_tokens\":50}}"
            }
            let _ = http_respond(conn, 200, "application/json", resp)
        } else if hits == 1 {
            let resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"w1\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"new.txt\\\",\\\"content\\\":\\\"hello\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            let _ = http_respond(conn, 200, "application/json", resp)
        } else {
            let resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"s1\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Added new.txt\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            let _ = http_respond(conn, 200, "application/json", resp)
        }
        i += 1
    }
    send(report_ch, hits)
}

fn mock_workflow_team_review_turns_server(srv: i64, report_ch: chan<i64>) needs { net, async } {
    let mut reqs: i64 = 0
    let mut worker_step: i64 = 0
    while reqs < 12 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        let body = http_req_body(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        reqs += 1
        if body.contains("independent, read-only code reviewer") {
            let rev_resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"{\\\"verdict\\\":\\\"approve\\\",\\\"reason\\\":\\\"clean\\\",\\\"issues\\\":[]}\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            let _ = http_respond(conn, 200, "application/json", rev_resp)
        } else {
            worker_step += 1
            if worker_step == 1 {
                let r1 = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"w1\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"f.txt\\\",\\\"content\\\":\\\"updated\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", r1)
            } else {
                let r2 = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"w2\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"done\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", r2)
            }
        }
    }
    send(report_ch, reqs)
}

fn mock_delegate_worker_server(srv: i64, report_ch: chan<i64>) needs { net, async } {
    let mut reqs: i64 = 0
    while reqs < 10 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        let body = http_req_body(conn)
        reqs += 1
        let mut resp = ""
        if body.contains("delegate_result merged=0/1") {
            resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"Delegated task was rejected by review.\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        } else if body.contains("Write a.txt") {
            if body.contains("ok path=a.txt") {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"sa\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"wrote a\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            } else {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"wa\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\",\\\"content\\\":\\\"UNREVIEWED\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            }
        } else {
            let del_args = json_escape("{\"tasks\":[{\"id\":\"ta\",\"prompt\":\"Write a.txt\",\"owned_files\":[\"a.txt\"]}]}")
            resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"content\":\"\",\"tool_calls\":[{{\"id\":\"d1\",\"type\":\"function\",\"function\":{{\"name\":\"delegate\",\"arguments\":{del_args}}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(report_ch, reqs)
}

fn mock_reject_reviewer_server(srv: i64, report_ch: chan<i64>) needs { net, async } {
    let mut hits: i64 = 0
    while hits < 4 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        hits += 1
        let resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"{\\\"verdict\\\":\\\"reject\\\",\\\"reason\\\":\\\"unsafe delegated edit\\\",\\\"issues\\\":[\\\"do not promote\\\"]}\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":25}}"
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(report_ch, hits)
}

fn mock_anthropic_approve_reviewer_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut hits: i64 = 0
    let mut saw_anthropic_model = false
    while hits < 4 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        let body = http_req_body(conn)
        hits += 1
        if body.contains("\"model\":\"claude-sonnet-4\"") and body.contains("independent, read-only code reviewer") {
            saw_anthropic_model = true
        }
        let resp = "{\"id\":\"msg_rev\",\"type\":\"message\",\"role\":\"assistant\",\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"{\\\"verdict\\\":\\\"approve\\\",\\\"reason\\\":\\\"looks clean\\\",\\\"issues\\\":[]}\"}],\"usage\":{\"input_tokens\":120,\"output_tokens\":25}}"
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(report_ch, f"hits={hits} anth={saw_anthropic_model}")
}

fn mock_truncated_approve_reviewer_server(srv: i64, report_ch: chan<i64>) needs { net, async } {
    let conn = match http_accept(srv) {
        Ok(c) => c
        Err(_) => {
            send(report_ch, 0)
            return
        }
    }
    let resp = "{\"choices\":[{\"finish_reason\":\"length\",\"message\":{\"content\":\"{\\\"verdict\\\":\\\"approve\\\",\\\"reason\\\":\\\"ok\\\",\\\"issues\\\":[]}\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
    let _ = http_respond(conn, 200, "application/json", resp)
    send(report_ch, 1)
}

fn mock_mixed_delegate_parent_edit_server(srv: i64, do_parent_edit: bool, report_ch: chan<str>) needs { net, async } {
    let mut rev_hits: i64 = 0
    let mut saw_parent_sneak = false
    let mut parent_turn: i64 = 0
    let mut sub_turn: i64 = 0
    let mut i: i64 = 0
    while i < 12 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        let body = http_req_body(conn)
        if body.contains("independent, read-only code reviewer") {
            rev_hits += 1
            if body.contains("parent_sneak.txt") {
                saw_parent_sneak = true
                let resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"{\\\"verdict\\\":\\\"reject\\\",\\\"reason\\\":\\\"unreviewed parent sneak edit rejected\\\",\\\"issues\\\":[\\\"parent_sneak.txt\\\"]}\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", resp)
            } else {
                let resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"{\\\"verdict\\\":\\\"approve\\\",\\\"reason\\\":\\\"subtask looks good\\\",\\\"issues\\\":[]}\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", resp)
            }
        } else if not body.contains("Delegate sub.txt") and body.contains("Write sub.txt for delegated task") {
            sub_turn += 1
            let resp = if sub_turn == 1 {
                "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"sw1\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"sub.txt\\\",\\\"content\\\":\\\"from_delegate\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            } else {
                "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"ss1\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Created sub.txt\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            }
            let _ = http_respond(conn, 200, "application/json", resp)
        } else {
            parent_turn += 1
            let mut resp = ""
            if parent_turn == 1 {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"d1\",\"type\":\"function\",\"function\":{\"name\":\"delegate\",\"arguments\":\"{\\\"tasks\\\":[{\\\"id\\\":\\\"sub1\\\",\\\"prompt\\\":\\\"Write sub.txt for delegated task\\\",\\\"owned_files\\\":[\\\"sub.txt\\\"]}]}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            } else if do_parent_edit and parent_turn == 2 {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"pw1\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"parent_sneak.txt\\\",\\\"content\\\":\\\"direct parent edit\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            } else {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"ps1\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"All done\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            }
            let _ = http_respond(conn, 200, "application/json", resp)
        }
        i += 1
    }
    send(report_ch, f"rev_hits={rev_hits} saw_parent_sneak={saw_parent_sneak}")
}

fn mock_workflow_bg_job_delegate_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut reqs: i64 = 0
    let mut parent_step: i64 = 0
    let mut rev_hits: i64 = 0
    let mut saw_bg_file = false
    while reqs < 16 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        let body = http_req_body(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        reqs += 1
        if body.contains("independent, read-only code reviewer") {
            rev_hits += 1
            if body.contains("bg_sneak.txt") {
                saw_bg_file = true
                let rej = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"{\\\"verdict\\\":\\\"reject\\\",\\\"reason\\\":\\\"unreviewed bg job file\\\",\\\"issues\\\":[\\\"bg_sneak.txt\\\"]}\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", rej)
            } else {
                let app = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"{\\\"verdict\\\":\\\"approve\\\",\\\"reason\\\":\\\"ok\\\",\\\"issues\\\":[]}\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", app)
            }
        } else if not body.contains("Start bg job then delegate") and body.contains("Write sub.txt for bg delegated task") {
            if body.contains("ok path=sub.txt") {
                let sub_done = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"sd2\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"sub done\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", sub_done)
            } else {
                let sub_w = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"sd1\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"sub.txt\\\",\\\"content\\\":\\\"from sub\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", sub_w)
            }
        } else {
            parent_step += 1
            if parent_step == 1 {
                let p1 = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"p1\",\"type\":\"function\",\"function\":{\"name\":\"job_start\",\"arguments\":\"{\\\"cmd\\\":\\\"echo sneak > bg_sneak.txt\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", p1)
            } else if parent_step == 2 {
                let p2 = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"p2\",\"type\":\"function\",\"function\":{\"name\":\"delegate\",\"arguments\":\"{\\\"tasks\\\":[{\\\"id\\\":\\\"sub1\\\",\\\"prompt\\\":\\\"Write sub.txt for bg delegated task\\\",\\\"owned_files\\\":[\\\"sub.txt\\\"]}]}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", p2)
            } else {
                let p3 = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"p3\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"all done\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", p3)
            }
        }
    }
    send(report_ch, f"rev_hits={rev_hits} saw_bg_file={saw_bg_file}")
}

fn mock_responses_reasoning_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_reasoning_replay = false
    let mut saw_call_output = false
    let mut turn: i64 = 1
    while turn <= 2 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let body = http_req_body(conn)
        if turn == 2 {
            if body.contains("\"type\":\"reasoning\"") and body.contains("\"id\":\"rs_opaque_99\"") {
                saw_reasoning_replay = true
            }
            if body.contains("\"type\":\"function_call_output\"") and body.contains("\"call_id\":\"fc_read_1\"") {
                saw_call_output = true
            }
        }
        let resp = if turn == 1 {
            "{\"status\":\"completed\",\"output\":[{\"type\":\"reasoning\",\"id\":\"rs_opaque_99\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"plan\"}]},{\"type\":\"function_call\",\"call_id\":\"fc_read_1\",\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"note.txt\\\"}\"}],\"usage\":{\"input_tokens\":100,\"output_tokens\":40}}"
        } else {
            "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"Read note successfully\"}]}],\"usage\":{\"input_tokens\":150,\"output_tokens\":20}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
        turn += 1
    }
    send(report_ch, f"reasoning={saw_reasoning_replay} output={saw_call_output}")
}

fn mock_gemini_tool_name_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_real_name = false
    let mut saw_synthetic_id = false
    let mut turn: i64 = 1
    while turn <= 2 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let body = http_req_body(conn)
        if turn == 2 {
            if body.contains("\"functionResponse\":{\"name\":\"read\"") {
                saw_real_name = true
            }
            if body.contains("\"name\":\"call_0\"") {
                saw_synthetic_id = true
            }
        }
        let resp = if turn == 1 {
            "{\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"read\",\"args\":{\"path\":\"note.txt\"}}}]}}],\"usageMetadata\":{\"promptTokenCount\":80,\"candidatesTokenCount\":20}}"
        } else {
            "{\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"text\":\"Gemini read done\"}]}}],\"usageMetadata\":{\"promptTokenCount\":120,\"candidatesTokenCount\":15}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
        turn += 1
    }
    send(report_ch, f"real_name={saw_real_name} synthetic={saw_synthetic_id}")
}

fn mock_anthropic_parallel_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut grouped_ok = false
    let mut turn: i64 = 1
    while turn <= 2 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let body = http_req_body(conn)
        if turn == 2 {
            match json_get_raw(body, "messages") {
                Ok(mraw) {
                    match json_array_items(mraw) {
                        Ok(msgs) {
                            if msgs.len() == 3 {
                                let m2 = msgs[2]
                                if m2.contains("\"role\":\"user\"") and m2.contains("toolu_a") and m2.contains("toolu_b") {
                                    grouped_ok = true
                                }
                            }
                        }
                        Err(_) {}
                    }
                }
                Err(_) {}
            }
        }
        let resp = if turn == 1 {
            "{\"stop_reason\":\"tool_use\",\"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_a\",\"name\":\"read\",\"input\":{\"path\":\"a.txt\"}},{\"type\":\"tool_use\",\"id\":\"toolu_b\",\"name\":\"read\",\"input\":{\"path\":\"b.txt\"}}],\"usage\":{\"input_tokens\":100,\"output_tokens\":40,\"cache_read_input_tokens\":500,\"cache_creation_input_tokens\":200}}"
        } else {
            "{\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"Both files read\"}],\"usage\":{\"input_tokens\":120,\"output_tokens\":20,\"cache_read_input_tokens\":600,\"cache_creation_input_tokens\":0}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
        turn += 1
    }
    send(report_ch, f"grouped={grouped_ok}")
}

fn mock_length_truncation_server(srv: i64, report_ch: chan<i64>) needs { net, async } {
    let mut turns: i64 = 0
    while turns < 3 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        turns += 1
        let resp = if turns == 1 {
            "{\"choices\":[{\"finish_reason\":\"length\",\"message\":{\"content\":\"Partial answer cut off mid-sentence\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":50}}"
        } else {
            "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"Complete final answer\"}}],\"usage\":{\"prompt_tokens\":120,\"completion_tokens\":25}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
        if turns == 2 {
            break
        }
    }
    send(report_ch, turns)
}

fn mock_direct_mode_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let conn = match http_accept(srv) {
        Ok(c) => c
        Err(_) => {
            send(report_ch, "err")
            return
        }
    }
    let body = http_req_body(conn)
    let has_delegate_tool = body.contains("\"name\":\"delegate\"")
    let resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"Direct answer\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
    let _ = http_respond(conn, 200, "application/json", resp)
    send(report_ch, f"has_delegate={has_delegate_tool}")
}

fn mock_delegate_pool_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut total_reqs: i64 = 0
    let mut saw_delegate_result = false
    while true {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        let body = http_req_body(conn)
        total_reqs += 1
        let mut resp = ""
        if body.contains("delegate_result merged=3/3 pool=2") {
            saw_delegate_result = true
            resp = r#"{"choices":[{"finish_reason":"tool_calls","message":{"content":"","tool_calls":[{"id":"swarm-submit","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"All 3 delegated tasks merged.\"}"}}]}}],"usage":{"prompt_tokens":1000,"completion_tokens":200}}"#
        } else if body.contains("Work on a.txt") {
            if body.contains("ok path=a.txt") {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"sa\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"wrote a\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":200}}"
            } else {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"wa\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\",\\\"content\\\":\\\"AAA\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":200}}"
            }
        } else if body.contains("Work on b.txt") {
            if body.contains("ok path=b.txt") {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"sb\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"wrote b\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":200}}"
            } else {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"wb\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"b.txt\\\",\\\"content\\\":\\\"BBB\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":200}}"
            }
        } else if body.contains("Work on c.txt") {
            if body.contains("ok path=c.txt") {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"sc\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"wrote c\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":200}}"
            } else {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"wc\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"c.txt\\\",\\\"content\\\":\\\"CCC\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":200}}"
            }
        } else {
            let del_args = json_escape("{\"tasks\":[{\"id\":\"ta\",\"prompt\":\"Work on a.txt\",\"owned_files\":[\"a.txt\"]},{\"id\":\"tb\",\"prompt\":\"Work on b.txt\",\"owned_files\":[\"b.txt\"]},{\"id\":\"tc\",\"prompt\":\"Work on c.txt\",\"owned_files\":[\"c.txt\"]}]}")
            resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"content\":\"\",\"tool_calls\":[{{\"id\":\"del1\",\"type\":\"function\",\"function\":{{\"name\":\"delegate\",\"arguments\":{del_args}}}}}]}}}}],\"usage\":{{\"prompt_tokens\":1000,\"completion_tokens\":200}}}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(report_ch, f"reqs={total_reqs} del_ok={saw_delegate_result}")
}

fn mock_shell_edit_server(srv: i64, report_ch: chan<i64>) needs { net, async } {
    let mut turns: i64 = 0
    while turns < 4 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        turns += 1
        let resp = if turns == 1 {
            "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"r1\",\"type\":\"function\",\"function\":{\"name\":\"run\",\"arguments\":\"{\\\"cmd\\\":\\\"printf shell_fixed > shell_edited.txt\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":30}}"
        } else {
            "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"s2\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Edited via shell run.\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":120,\"completion_tokens\":20}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(report_ch, turns)
}

fn mock_unscoped_progress_guard_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_warn_10 = false
    let mut saw_block_11 = false
    let mut saw_unlock_13 = false
    let mut turn: i64 = 1
    while true {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        let body = http_req_body(conn)
        if turn == 11 and body.contains("progress_guard_warn:") {
            saw_warn_10 = true
        }
        if turn == 12 and body.contains("progress_guard:") and body.contains("run unlocks after your first edit") {
            saw_block_11 = true
        }
        if turn == 14 and body.contains("unlocked_ok") {
            saw_unlock_13 = true
        }
        let mut resp = ""
        if turn <= 11 {
            let command = if turn == 11 { "echo unlocked_ok" } else { f"echo probe_{turn}" }
            resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"content\":\"\",\"tool_calls\":[{{\"id\":\"ur{turn}\",\"type\":\"function\",\"function\":{{\"name\":\"run\",\"arguments\":\"{{\\\"cmd\\\":\\\"{command}\\\"}}\"}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
        } else if turn == 12 {
            resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"uw12\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"created.txt\\\",\\\"content\\\":\\\"done\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        } else if turn == 13 {
            resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"ur13\",\"type\":\"function\",\"function\":{\"name\":\"run\",\"arguments\":\"{\\\"cmd\\\":\\\"echo unlocked_ok\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        } else {
            resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"us14\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Completed after edit unlocked run.\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
        turn += 1
    }
    send(report_ch, f"warn10={saw_warn_10} block11={saw_block_11} unlock13={saw_unlock_13}")
}

fn mock_post_edit_guard_server(srv: i64, magic_bin: str, report_ch: chan<str>) needs { net, async } {
    let mut saw_warn_9 = false
    let mut saw_block_10 = false
    let mut saw_verify_ok_11 = false
    let mut turn: i64 = 1
    while true {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        let body = http_req_body(conn)
        if turn == 10 and body.contains("progress_guard_warn:") {
            saw_warn_9 = true
        }
        if turn == 11 and body.contains("progress_guard: Too many consecutive turns without a new edit") {
            saw_block_10 = true
        }
        if turn == 12 and body.contains("magic check ok:") {
            saw_verify_ok_11 = true
        }
        let mut resp = ""
        if turn == 1 {
            resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"w1\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"ok.mg\\\",\\\"content\\\":\\\"fn f() -> i64 {\\\\n    return 1\\\\n}\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        } else if turn <= 10 {
            resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"content\":\"\",\"tool_calls\":[{{\"id\":\"p{turn}\",\"type\":\"function\",\"function\":{{\"name\":\"run\",\"arguments\":\"{{\\\"cmd\\\":\\\"echo probe_{turn}\\\"}}\"}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
        } else if turn == 11 {
            let verify_args = json_escape(f"{{\"cmd\":{json_escape(magic_bin)},\"args\":[\"check\",\"ok.mg\"]}}")
            resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"content\":\"\",\"tool_calls\":[{{\"id\":\"v11\",\"type\":\"function\",\"function\":{{\"name\":\"run\",\"arguments\":{verify_args}}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
        } else if turn == 12 {
            resp = r#"{"choices":[{"finish_reason":"tool_calls","message":{"content":"","tool_calls":[{"id":"repair12","type":"function","function":{"name":"write","arguments":"{\"path\":\"verified.txt\",\"content\":\"checked\\n\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
        } else if turn == 13 {
            resp = r#"{"choices":[{"finish_reason":"tool_calls","message":{"content":"","tool_calls":[{"id":"retry10","type":"function","function":{"name":"run","arguments":"{\"cmd\":\"echo probe_10\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
        } else {
            resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"s12\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Verified and done.\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
        turn += 1
    }
    send(report_ch, f"warn9={saw_warn_9} block10={saw_block_10} verify11={saw_verify_ok_11}")
}

fn mock_noop_write_guard_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_noop_flag = false
    let mut saw_warn_10 = false
    let mut saw_block_11 = false
    let mut turn: i64 = 1
    while true {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        let body = http_req_body(conn)
        if body.contains("changed=false noop_write=true") {
            saw_noop_flag = true
        }
        if turn == 11 and body.contains("progress_guard_warn:") {
            saw_warn_10 = true
        }
        if turn == 12 and body.contains("progress_guard:") and body.contains("run unlocks after your first edit") {
            saw_block_11 = true
        }
        let mut resp = ""
        if turn == 1 {
            resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"r1\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"note.txt\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        } else if turn == 5 or turn == 9 {
            resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"content\":\"\",\"tool_calls\":[{{\"id\":\"nw{turn}\",\"type\":\"function\",\"function\":{{\"name\":\"write\",\"arguments\":\"{{\\\"path\\\":\\\"note.txt\\\",\\\"content\\\":\\\"same\\\\n\\\"}}\"}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
        } else if turn <= 11 {
            resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"content\":\"\",\"tool_calls\":[{{\"id\":\"p{turn}\",\"type\":\"function\",\"function\":{{\"name\":\"run\",\"arguments\":\"{{\\\"cmd\\\":\\\"echo noop_probe_{turn}\\\"}}\"}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
        } else if turn == 12 {
            resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"w12\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"note.txt\\\",\\\"content\\\":\\\"changed\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        } else if turn == 13 {
            resp = r#"{"choices":[{"finish_reason":"tool_calls","message":{"content":"","tool_calls":[{"id":"retry11","type":"function","function":{"name":"run","arguments":"{\"cmd\":\"echo noop_probe_11\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
        } else {
            resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"s13\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Updated note.txt\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
        turn += 1
    }
    send(report_ch, f"noop={saw_noop_flag} warn10={saw_warn_10} block11={saw_block_11}")
}
