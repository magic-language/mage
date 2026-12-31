import ../src/planner
import ../src/session

test "session scaffold compiles" {
    assert session_mode_str(SessionMode.Direct) == "direct"
    assert session_exit_code(SessionOutcome.Completed) == 0
    assert session_exit_code(SessionOutcome.Interrupted) == 130
    let s = SessionSummary(
        session_id: "s1",
        mode: SessionMode.Direct,
        outcome: SessionOutcome.Completed,
        turns_used: 1,
        tasks_total: 1,
        tasks_merged: 1,
        cost_micro_usd: 0,
        pricing_known: true,
        unknown_cost_turns: 0,
        verify_status: "passed",
        summary: "ok"
    )
    assert format_session_status(s).contains("session=s1")
}

test "session_mode_str covers all modes" {
    assert session_mode_str(SessionMode.Direct) == "direct"
    assert session_mode_str(SessionMode.PlanFirst) == "plan_first"
    assert session_mode_str(SessionMode.Swarm) == "swarm"
    assert session_mode_str(SessionMode.Repair) == "repair"
}

test "session_outcome_str and exit codes cover all outcomes" {
    assert session_outcome_str(SessionOutcome.Completed) == "completed"
    assert session_outcome_str(SessionOutcome.Failed) == "failed"
    assert session_outcome_str(SessionOutcome.Blocked) == "blocked"
    assert session_outcome_str(SessionOutcome.BudgetExhausted) == "budget_exhausted"
    assert session_outcome_str(SessionOutcome.Interrupted) == "interrupted"
    assert session_outcome_str(SessionOutcome.UsageError) == "usage_error"
    assert session_exit_code(SessionOutcome.Completed) == 0
    assert session_exit_code(SessionOutcome.Failed) == 1
    assert session_exit_code(SessionOutcome.UsageError) == 2
    assert session_exit_code(SessionOutcome.Blocked) == 3
    assert session_exit_code(SessionOutcome.BudgetExhausted) == 4
    assert session_exit_code(SessionOutcome.Interrupted) == 130
}

test "decide_execution_mode respects explicit overrides first" {
    let files = ["src/a.mg", "src/b.mg", "src/c.mg", "src/d.mg"]
    assert decide_execution_mode("fix the bug", files, 4, "direct", true) == SessionMode.Direct
    assert decide_execution_mode("fix the bug", files, 4, "plan", true) == SessionMode.PlanFirst
    assert decide_execution_mode("fix the bug", files, 4, "plan_first", true) == SessionMode.PlanFirst
    assert decide_execution_mode("fix the bug", files, 4, "swarm", false) == SessionMode.Swarm
    assert decide_execution_mode("fix the bug", files, 4, "team", false) == SessionMode.Swarm
    assert decide_execution_mode("fix the bug", files, 1, "repair", false) == SessionMode.Repair
    assert decide_execution_mode("fix the bug", files, 4, "  SWARM ", false) == SessionMode.Swarm
}

test "decide_execution_mode oracle forces repair" {
    let files = ["src/a.mg", "src/b.mg", "src/c.mg", "src/d.mg"]
    assert decide_execution_mode("refactor all modules", files, 8, "", true) == SessionMode.Repair
    assert decide_execution_mode("anything", [], 1, "", true) == SessionMode.Repair
}

test "decide_execution_mode worker and file thresholds" {
    let two = ["src/a.mg", "src/b.mg"]
    let three = ["src/a.mg", "src/b.mg", "src/c.mg"]
    let four = ["src/a.mg", "src/b.mg", "src/c.mg", "src/d.mg"]
    assert decide_execution_mode("add tests", two, 3, "", false) == SessionMode.Swarm
    assert decide_execution_mode("add tests", two, 1, "", false) == SessionMode.PlanFirst
    assert decide_execution_mode("add tests", four, 1, "", false) == SessionMode.Swarm
    assert decide_execution_mode("refactor across modules", three, 1, "", false) == SessionMode.Swarm
    assert decide_execution_mode("parallel cleanup", three, 1, "", false) == SessionMode.Swarm
    assert decide_execution_mode("all modules cleanup", three, 1, "", false) == SessionMode.Swarm
    assert decide_execution_mode("refactor this", two, 1, "", false) == SessionMode.PlanFirst
    assert decide_execution_mode("design the new cache", [], 1, "", false) == SessionMode.PlanFirst
    assert decide_execution_mode("plan the migration", [], 1, "", false) == SessionMode.PlanFirst
    assert decide_execution_mode("migrate storage", [], 1, "", false) == SessionMode.PlanFirst
    assert decide_execution_mode("fix the typo", [], 1, "", false) == SessionMode.Direct
    assert decide_execution_mode("fix the typo", ["src/a.mg"], 1, "", false) == SessionMode.Direct
}

test "build_execution_plan direct and plan_first shapes" {
    let direct = build_execution_plan("fix the typo", ["src/a.mg"], 1, "", false)
    assert direct.mode == SessionMode.Direct
    assert direct.estimated_workers == 1
    assert direct.steps.len() == 1
    assert direct.delegates.len() == 0
    assert direct.reason != ""
    assert direct.goal == "fix the typo"
    assert direct.steps[0].owned_files.len() == 1
    assert direct.steps[0].parallelizable == false

    let plan = build_execution_plan("add tests", ["src/a.mg", "src/b.mg"], 1, "", false)
    assert plan.mode == SessionMode.PlanFirst
    assert plan.estimated_workers == 1
    assert plan.steps.len() == 2
    assert plan.delegates.len() == 0
    assert plan.reason.contains("plan_first")
}

test "build_execution_plan repair mode has single delegate" {
    let rep = build_execution_plan("fix failing oracle", ["src/a.mg"], 4, "", true)
    assert rep.mode == SessionMode.Repair
    assert rep.estimated_workers == 1
    assert rep.delegates.len() == 1
    assert rep.delegates[0].task_id == "repair_1"
    assert rep.delegates[0].role == "repair"
    assert rep.steps.len() == 1
    assert rep.steps[0].parallelizable == false
    assert validate_disjoint_delegates(rep.delegates).is_ok()
}

test "build_execution_plan swarm partitions files into disjoint delegates" {
    let files = ["src/a.mg", "src/b.mg", "src/c.mg", "src/d.mg"]
    let plan = build_execution_plan("refactor all modules", files, 2, "", false)
    assert plan.mode == SessionMode.Swarm
    assert plan.delegates.len() == 2
    assert plan.estimated_workers == 2
    assert plan.steps.len() == 2
    assert plan.steps[0].parallelizable == true
    assert plan.steps[1].parallelizable == true
    assert plan.reason.contains("swarm")
    assert validate_disjoint_delegates(plan.delegates).is_ok()
    let mut total_owned: i64 = 0
    for d in plan.delegates {
        assert d.owned_files.len() == 2
        assert d.task_id != ""
        assert d.role == "worker"
        total_owned += d.owned_files.len()
    }
    assert total_owned == 4

    let wide = build_execution_plan("refactor all modules", files, 4, "", false)
    assert wide.mode == SessionMode.Swarm
    assert wide.delegates.len() == 4
    assert wide.estimated_workers == 4
    assert validate_disjoint_delegates(wide.delegates).is_ok()

    let capped = build_execution_plan("refactor all modules", files, 9, "", false)
    assert capped.delegates.len() == 4
    assert capped.estimated_workers == 4
    assert validate_disjoint_delegates(capped.delegates).is_ok()
}

test "build_execution_plan swarm dedupes repeated candidate files" {
    let files = ["src/a.mg", "./src/a.mg", "src/b.mg"]
    let plan = build_execution_plan("refactor across modules", files, 2, "", false)
    assert plan.mode == SessionMode.Swarm
    assert validate_disjoint_delegates(plan.delegates).is_ok()
    let mut total_owned: i64 = 0
    for d in plan.delegates {
        total_owned += d.owned_files.len()
    }
    assert total_owned == 2
}

test "validate_disjoint_delegates accepts clean delegates" {
    let ok = [
        DelegateSpec(task_id: "t1", role: "worker", prompt: "a", owned_files: ["src/a.mg"], depends_on: []),
        DelegateSpec(task_id: "t2", role: "worker", prompt: "b", owned_files: ["src/b.mg"], depends_on: ["t1"])
    ]
    assert validate_disjoint_delegates(ok).is_ok()
    let empty: [DelegateSpec] = []
    assert validate_disjoint_delegates(empty).is_ok()
}

test "validate_disjoint_delegates rejects empty task_id and empty owned_files" {
    let no_id = [
        DelegateSpec(task_id: "", role: "worker", prompt: "a", owned_files: ["src/a.mg"], depends_on: [])
    ]
    assert validate_disjoint_delegates(no_id).is_err()
    let no_files = [
        DelegateSpec(task_id: "t1", role: "worker", prompt: "a", owned_files: [], depends_on: [])
    ]
    assert validate_disjoint_delegates(no_files).is_err()
}

test "validate_disjoint_delegates rejects duplicate task ids" {
    let dup = [
        DelegateSpec(task_id: "t1", role: "worker", prompt: "a", owned_files: ["src/a.mg"], depends_on: []),
        DelegateSpec(task_id: "t1", role: "worker", prompt: "b", owned_files: ["src/b.mg"], depends_on: [])
    ]
    assert validate_disjoint_delegates(dup).is_err()
}

test "validate_disjoint_delegates rejects duplicate and overlapping paths" {
    let same = [
        DelegateSpec(task_id: "t1", role: "worker", prompt: "a", owned_files: ["src/a.mg"], depends_on: []),
        DelegateSpec(task_id: "t2", role: "worker", prompt: "b", owned_files: ["./src/a.mg"], depends_on: [])
    ]
    assert validate_disjoint_delegates(same).is_err()

    let prefix = [
        DelegateSpec(task_id: "t1", role: "worker", prompt: "a", owned_files: ["src/"], depends_on: []),
        DelegateSpec(task_id: "t2", role: "worker", prompt: "b", owned_files: ["src/a.mg"], depends_on: [])
    ]
    assert validate_disjoint_delegates(prefix).is_err()

    let sibling = [
        DelegateSpec(task_id: "t1", role: "worker", prompt: "a", owned_files: ["src/a.mg"], depends_on: []),
        DelegateSpec(task_id: "t2", role: "worker", prompt: "b", owned_files: ["src/ab.mg"], depends_on: [])
    ]
    assert validate_disjoint_delegates(sibling).is_ok()
}

test "parse_cli_intent prompt-first defaults" {
    let it = match parse_cli_intent(["fix the bug"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert it.subcommand == "session"
    assert it.prompt == "fix the bug"
    assert it.repo_dir == "."
    assert it.mode_hint == ""
    assert it.route_override == ""
    assert it.recipe_path == ""
    assert it.oracle_cmd == ""
    assert it.verify_cmd == ""
    assert it.max_workers == 1
    assert it.workers_explicit == false
    assert it.max_turns == 45
    assert it.max_turns_explicit == false
    assert it.budget_micro_usd == 500000
    assert it.budget_explicit == false
    assert it.json_output == false
    assert it.help_requested == false
}

test "parse_cli_intent joins multi word prompt and flags" {
    let it = match parse_cli_intent(["--repo", "/tmp/r", "add", "tests", "--json"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert it.subcommand == "session"
    assert it.prompt == "add tests"
    assert it.repo_dir == "/tmp/r"
    assert it.json_output == true
    assert it.help_requested == false
}

test "parse_cli_intent recognizes subcommands" {
    let team = match parse_cli_intent(["team", "--recipe", "r.json"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert team.subcommand == "team"
    assert team.recipe_path == "r.json"
    assert team.prompt == ""
    assert team.help_requested == false

    let rep = match parse_cli_intent(["repair", "--oracle", "./check.sh"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert rep.subcommand == "repair"
    assert rep.oracle_cmd == "./check.sh"
    assert rep.help_requested == false

    let run_it = match parse_cli_intent(["run", "do the thing"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert run_it.subcommand == "run"
    assert run_it.prompt == "do the thing"

    let chk = match parse_cli_intent(["check"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert chk.subcommand == "check"
    assert chk.help_requested == false

    let cfg = match parse_cli_intent(["config", "--mode", "swarm"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert cfg.subcommand == "config"
    assert cfg.mode_hint == "swarm"

    let st = match parse_cli_intent(["status"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert st.subcommand == "status"
}

test "parse_cli_intent handles every flag" {
    let it = match parse_cli_intent([
        "team",
        "--repo", "/tmp/repo",
        "--mode", "swarm",
        "--model", "gpt-5",
        "--recipe", "r.json",
        "--oracle", "./oracle.sh",
        "--verify", "magic test",
        "--workers", "4",
        "--max-turns", "7",
        "--budget", "0.25",
        "--json"
    ]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert it.subcommand == "team"
    assert it.repo_dir == "/tmp/repo"
    assert it.mode_hint == "swarm"
    assert it.route_override == "gpt-5"
    assert it.recipe_path == "r.json"
    assert it.oracle_cmd == "./oracle.sh"
    assert it.verify_cmd == "magic test"
    assert it.max_workers == 4
    assert it.max_turns == 7
    assert it.budget_micro_usd == 250000
    assert it.json_output == true

    let route = match parse_cli_intent(["--route", "deepseek", "--budget", "2"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert route.route_override == "deepseek"
    assert route.budget_micro_usd == 2000000

    let inline = match parse_cli_intent(["--workers=3", "--repo=/tmp/x", "ship it"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert inline.max_workers == 3
    assert inline.repo_dir == "/tmp/x"
    assert inline.prompt == "ship it"
}

test "parse_cli_intent help paths" {
    let h1 = match parse_cli_intent(["--help"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert h1.help_requested == true
    assert h1.subcommand == "session"

    let h2 = match parse_cli_intent(["-h"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert h2.help_requested == true

    let h3 = match parse_cli_intent(["help"]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert h3.subcommand == "help"
    assert h3.help_requested == true

    let h4 = match parse_cli_intent([]) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert h4.help_requested == true
    assert h4.subcommand == "session"
}

test "parse_cli_intent rejects bad input" {
    assert parse_cli_intent(["--bogus"]).is_err()
    assert parse_cli_intent(["--repo"]).is_err()
    assert parse_cli_intent(["--mode"]).is_err()
    assert parse_cli_intent(["--workers"]).is_err()
    assert parse_cli_intent(["--workers", "abc"]).is_err()
    assert parse_cli_intent(["--workers", "0"]).is_err()
    assert parse_cli_intent(["--max-turns", "-3"]).is_err()
    assert parse_cli_intent(["--budget", "xyz"]).is_err()
    assert parse_cli_intent(["--budget", "-1"]).is_err()
    assert parse_cli_intent(["--recipe"]).is_err()
    assert parse_cli_intent(["--oracle"]).is_err()
    assert parse_cli_intent(["--verify"]).is_err()
}

test "format_session_status includes every field" {
    let s = SessionSummary(
        session_id: "sess-42",
        mode: SessionMode.Swarm,
        outcome: SessionOutcome.Completed,
        turns_used: 5,
        tasks_total: 4,
        tasks_merged: 3,
        cost_micro_usd: 1250000,
        pricing_known: true,
        unknown_cost_turns: 0,
        verify_status: "passed",
        summary: "merged three of four worker tasks"
    )
    let line = format_session_status(s)
    assert line.contains("session=sess-42")
    assert line.contains("mode=swarm")
    assert line.contains("outcome=completed")
    assert line.contains("turns=5")
    assert line.contains("merged=3/4")
    assert line.contains("cost=$1.2500")
    assert line.contains("verify=passed")
    assert line.contains("summary=merged three of four worker tasks")
    assert not line.contains("\n")
}

test "format_session_status truncates long summaries and formats small cost" {
    let s = SessionSummary(
        session_id: "s2",
        mode: SessionMode.Repair,
        outcome: SessionOutcome.BudgetExhausted,
        turns_used: 12,
        tasks_total: 2,
        tasks_merged: 1,
        cost_micro_usd: 50000,
        pricing_known: true,
        unknown_cost_turns: 0,
        verify_status: "",
        summary: "this is a very long summary string that definitely exceeds the sixty character limit imposed by the status formatter"
    )
    let line = format_session_status(s)
    assert line.contains("cost=$0.0500")
    assert line.contains("verify=unknown")
    assert line.contains("...")
    assert not line.contains("sixty character limit imposed")
    assert line.contains("mode=repair")
    assert line.contains("outcome=budget_exhausted")
}
