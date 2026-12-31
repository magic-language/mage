import ../src/tui

fn test_status() -> TuiStatus {
    return TuiStatus(
        route_name: "default",
        model: "deepseek",
        turns: 1,
        input_tokens: 100,
        output_tokens: 20,
        cache_hit_pct: 50,
        cost_micro_usd: 420,
        active_workers: 1,
        phase: "idle",
        elapsed_ms: 120,
        width: 0
    )
}

test "tui scaffold compiles" {
    let st = test_status()
    assert tui_render_status_bar(st, false).len() > 0
}

test "visible_len counts plain bytes" {
    assert tui_visible_len("hello") == 5
    assert tui_visible_len("") == 0
}

test "visible_len ignores ansi csi sequences" {
    let cyan = "[36mhi[0m"
    assert tui_visible_len(cyan) == 2
    assert tui_visible_len("[1;31mabcd[0m tail") == 9
    assert tui_visible_len("plain[0m") == 5
}

test "visible_len handles truncated escapes safely" {
    assert tui_visible_len("abc[") == 3
    assert tui_visible_len("abc") == 3
    assert tui_visible_len("abc[38;5") == 3
    assert tui_visible_len("") == 0
}

test "format_cost clamps and formats four decimals" {
    assert tui_format_cost(420) == "$0.0004"
    assert tui_format_cost(12500) == "$0.0125"
    assert tui_format_cost(1500000) == "$1.5000"
    assert tui_format_cost(0) == "$0.0000"
    assert tui_format_cost(-999) == "$0.0000"
    assert tui_format_cost(100000000) == "$100.0000"
}

test "format_tokens scales and clamps" {
    assert tui_format_tokens(-5) == "0"
    assert tui_format_tokens(0) == "0"
    assert tui_format_tokens(512) == "512"
    assert tui_format_tokens(999) == "999"
    assert tui_format_tokens(12400) == "12.4k"
    assert tui_format_tokens(1000) == "1.0k"
    assert tui_format_tokens(999999) == "999.9k"
    assert tui_format_tokens(1200000) == "1.2M"
    assert tui_format_tokens(3000000) == "3.0M"
}

test "spinner_frame wraps negative ticks and colors" {
    assert tui_spinner_frame(0, false) == tui_spinner_frame(10, false)
    assert tui_spinner_frame(0, false) == tui_spinner_frame(-10, false)
    assert tui_spinner_frame(-1, false) == tui_spinner_frame(9, false)
    assert tui_spinner_frame(-1, false) == tui_spinner_frame(-11, false)
    let plain = tui_spinner_frame(3, false)
    assert plain.len() == 1
    assert plain.find("") == -1
    let colored = tui_spinner_frame(3, true)
    assert colored.contains("[36m")
    assert colored.ends_with("[0m")
    assert tui_visible_len(colored) == 1
    let mut i = 0
    while i < 10 {
        assert tui_visible_len(tui_spinner_frame(i, true)) == 1
        i = i + 1
    }
}

test "status bar plain has no escapes and shows all segments" {
    let st = test_status()
    let bar = tui_render_status_bar(st, false)
    assert bar.find("") == -1
    assert bar.contains("[idle]")
    assert bar.contains("default/deepseek")
    assert bar.contains("1t")
    assert bar.contains("100/20 (50%)")
    assert bar.contains("$0.0004")
    assert bar.contains("1w")
    assert bar.contains("120ms")
    assert bar.split("\n").len() == 1
    assert tui_visible_len(bar) == bar.len()
}

test "status bar colored resets cleanly" {
    let st = test_status()
    let bar = tui_render_status_bar(st, true)
    assert bar.contains("[36m[idle][0m")
    assert tui_visible_len(bar) == tui_visible_len(tui_render_status_bar(st, false))
}

test "status bar clamps visible width keeping reset" {
    let st = TuiStatus(
        route_name: "longroute",
        model: "very-long-model-name",
        turns: 42,
        input_tokens: 12500,
        output_tokens: 3400,
        cache_hit_pct: 77,
        cost_micro_usd: 1500000,
        active_workers: 3,
        phase: "running",
        elapsed_ms: 91000,
        width: 24
    )
    let plain = tui_render_status_bar(st, false)
    assert tui_visible_len(plain) <= 24
    assert plain.find("") == -1
    let colored = tui_render_status_bar(st, true)
    assert tui_visible_len(colored) <= 24
    assert colored.ends_with("[0m")
    let wide = TuiStatus(
        route_name: "r",
        model: "m",
        turns: 0,
        input_tokens: 0,
        output_tokens: 0,
        cache_hit_pct: 150,
        cost_micro_usd: -5,
        active_workers: 0,
        phase: "idle",
        elapsed_ms: 0,
        width: 200
    )
    let bar = tui_render_status_bar(wide, false)
    assert bar.contains("(100%)")
    assert bar.contains("$0.0000")
    assert tui_visible_len(bar) <= 200
}

test "diff identical produces headers only" {
    let d = tui_render_diff("a.mg", "x\ny", "x\ny", 0, false)
    assert d.starts_with("--- a/a.mg\n+++ b/a.mg")
    assert d.find("@@") == -1
    assert d.find("") == -1
}

test "diff shows hunk, removals, additions, context" {
    let d = tui_render_diff("src/x.mg", "a\nb\nc\nd\ne", "a\nb\nc\nB\ne", 0, false)
    assert d.contains("--- a/src/x.mg")
    assert d.contains("+++ b/src/x.mg")
    assert d.contains("@@ -")
    assert d.contains("\n-d")
    assert d.contains("\n+B")
    assert d.contains("\n c")
    assert d.find("") == -1
}

test "diff colorizes and stays valid" {
    let d = tui_render_diff("f.mg", "old", "new", 0, true)
    assert d.contains("[36m--- a/f.mg[0m")
    assert d.contains("[31m-old[0m")
    assert d.contains("[32m+new[0m")
    assert d.ends_with("[0m")
}

test "diff truncates with footer" {
    let mut old_sb = StrBuf.new(256)
    let mut new_sb = StrBuf.new(256)
    let mut i = 0
    while i < 40 {
        if i > 0 {
            old_sb.push("\n")
            new_sb.push("\n")
        }
        old_sb.push(f"line{i} old")
        new_sb.push(f"line{i} new")
        i = i + 1
    }
    let d = tui_render_diff("big.mg", old_sb.to_str(), new_sb.to_str(), 8, false)
    let parts = d.split("\n")
    assert parts.len() == 8
    assert parts[7] == "... (truncated)"
    assert d.find("") == -1
    let full = tui_render_diff("big.mg", old_sb.to_str(), new_sb.to_str(), 0, false)
    assert full.split("\n").len() > 8
    assert full.find("... (truncated)") == -1
}

test "diff marks missing trailing newline when old lacks one" {
    let d = tui_render_diff("n.mg", "x\ny", "x\ny\n", 0, false)
    assert d.contains("@@ -")
    assert d.contains("\\ No newline at end of file")
    let lines = d.split("\n")
    let mut hits = 0
    let mut after_minus = false
    let mut after_plus = false
    let mut i = 0
    while i < lines.len() {
        if lines[i] == "\\ No newline at end of file" {
            hits = hits + 1
            if i > 0 and lines[i - 1] == "-y" {
                after_minus = true
            }
            if i > 0 and lines[i - 1] == "+y" {
                after_plus = true
            }
        }
        i = i + 1
    }
    assert hits == 1
    assert after_minus
    assert not after_plus
    assert d.ends_with("+y")
}

test "diff marks missing trailing newline when new lacks one" {
    let d = tui_render_diff("n.mg", "x\ny\n", "x\ny", 0, false)
    assert d.contains("@@ -")
    assert d.ends_with("\\ No newline at end of file")
    let lines = d.split("\n")
    let mut hits = 0
    let mut after_minus = false
    let mut after_plus = false
    let mut i = 0
    while i < lines.len() {
        if lines[i] == "\\ No newline at end of file" {
            hits = hits + 1
            if i > 0 and lines[i - 1] == "-y" {
                after_minus = true
            }
            if i > 0 and lines[i - 1] == "+y" {
                after_plus = true
            }
        }
        i = i + 1
    }
    assert hits == 1
    assert after_plus
    assert not after_minus
    assert d.contains("\n-y")
    assert d.contains("\n+y")
}

test "diff identical content with matching newline state stays empty" {
    let same = tui_render_diff("e.mg", "x\n", "x\n", 0, false)
    assert same.find("@@") == -1
    assert same.find("\\ No newline at end of file") == -1
    let same2 = tui_render_diff("e.mg", "x", "x", 0, false)
    assert same2.find("@@") == -1
    assert same2.find("\\ No newline at end of file") == -1
    let newline_only = tui_render_diff("e.mg", "a\nb\n", "a\nb", 0, false)
    assert newline_only.contains("@@ -")
    assert newline_only.contains("\\ No newline at end of file")
    assert newline_only.find("\n-b") != -1
    assert newline_only.find("\n+b") != -1
    let reversed = tui_render_diff("e.mg", "a\nb", "a\nb\n", 0, false)
    assert reversed.contains("@@ -")
    assert reversed.contains("\\ No newline at end of file")
    assert reversed.find("\n-b") != -1
    assert reversed.find("\n+b") != -1
}

test "complete_slash filters, sorts, dedups case-insensitively" {
    let cmds: [str] = ["/model", "/help", "/Model", "/clear", "/compact", "/help"]
    let all = tui_complete_slash("", cmds)
    assert all.len() == 5
    assert all[0] == "/Model"
    assert all[1] == "/clear"
    assert all[2] == "/compact"
    assert all[3] == "/help"
    assert all[4] == "/model"
    let mo = tui_complete_slash("/MO", cmds)
    assert mo.len() == 2
    assert mo[0] == "/Model"
    assert mo[1] == "/model"
    let h = tui_complete_slash("/h", cmds)
    assert h.len() == 1
    assert h[0] == "/help"
    assert tui_complete_slash("/zzz", cmds).len() == 0
    assert tui_complete_slash("/c", cmds).len() == 2
}

test "history_push trims, dedups, evicts" {
    let mut hist: [str] = []
    tui_history_push(hist, "  hello  ", 3)
    assert hist.len() == 1
    assert hist[0] == "hello"
    tui_history_push(hist, "hello", 3)
    assert hist.len() == 1
    tui_history_push(hist, "   ", 3)
    assert hist.len() == 1
    tui_history_push(hist, "", 3)
    assert hist.len() == 1
    tui_history_push(hist, "two", 3)
    tui_history_push(hist, "three", 3)
    assert hist.len() == 3
    tui_history_push(hist, "four", 3)
    assert hist.len() == 3
    assert hist[0] == "two"
    assert hist[1] == "three"
    assert hist[2] == "four"
    tui_history_push(hist, "four", 3)
    assert hist.len() == 3
    tui_history_push(hist, "zero", 0)
    assert hist.len() == 0
    tui_history_push(hist, "after", -4)
    assert hist.len() == 0
}

test "history_push evicts oldest when exceeding a single slot" {
    let mut hist: [str] = []
    tui_history_push(hist, "a", 1)
    tui_history_push(hist, "b", 1)
    assert hist.len() == 1
    assert hist[0] == "b"
    tui_history_push(hist, "b", 1)
    assert hist.len() == 1
    assert hist[0] == "b"
}
