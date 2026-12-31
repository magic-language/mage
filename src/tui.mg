struct TuiStatus {
    route_name: str
    model: str
    turns: i64
    input_tokens: i64
    output_tokens: i64
    cache_hit_pct: i64
    cost_micro_usd: i64
    active_workers: i64
    phase: str
    elapsed_ms: i64
    width: i64
}

fn tui_esc_end(bs: [u8], start: i64) -> i64 {
    let n = bs.len()
    if start + 1 >= n {
        return start + 1
    }
    if i64(bs[start + 1]) != 91 {
        return start + 1
    }
    let mut j = start + 2
    let mut end = n
    let mut done = false
    while j < n and not done {
        let c = i64(bs[j])
        if c >= 64 and c <= 126 {
            end = j + 1
            done = true
        } else {
            j = j + 1
        }
    }
    return end
}

fn tui_visible_len(s: str) -> i64 {
    let bs = str_to_bytes(s)
    let n = bs.len()
    let mut i = 0
    let mut vis = 0
    while i < n {
        let b = i64(bs[i])
        if b == 27 {
            i = tui_esc_end(bs, i)
        } else {
            vis = vis + 1
            i = i + 1
        }
    }
    return vis
}

fn tui_clamp_visible(s: str, max_vis: i64, color: bool) -> str {
    if max_vis <= 0 {
        return s
    }
    let bs = str_to_bytes(s)
    let n = bs.len()
    let mut i = 0
    let mut vis = 0
    let mut cut = n
    let mut done = false
    while i < n and not done {
        let b = i64(bs[i])
        if b == 27 {
            i = tui_esc_end(bs, i)
        } else {
            if vis >= max_vis {
                cut = i
                done = true
            } else {
                vis = vis + 1
                i = i + 1
            }
        }
    }
    if cut >= n {
        return s
    }
    let head = s.slice(0, cut)
    if not color {
        return head
    }
    let sb = StrBuf.new(head.len() + 8)
    sb.push(head)
    sb.push("[0m")
    return sb.to_str()
}

fn tui_pad4(n: i64) -> str {
    if n < 10 {
        return f"000{n}"
    }
    if n < 100 {
        return f"00{n}"
    }
    if n < 1000 {
        return f"0{n}"
    }
    return f"{n}"
}

fn tui_format_cost(micro_usd: i64) -> str {
    let mut m = micro_usd
    if m < 0 {
        m = 0
    }
    let whole = m / 1000000
    let frac = (m % 1000000) / 100
    return f"${whole}.{tui_pad4(frac)}"
}

fn tui_format_tokens(n: i64) -> str {
    let mut v = n
    if v < 0 {
        v = 0
    }
    if v < 1000 {
        return f"{v}"
    }
    if v < 1000000 {
        let k10 = v / 100
        let w = k10 / 10
        let f = k10 % 10
        return f"{w}.{f}k"
    }
    let m10 = v / 100000
    let w = m10 / 10
    let f = m10 % 10
    return f"{w}.{f}M"
}

fn tui_color_line(text: str, code: str, color: bool) -> str {
    if not color {
        return text
    }
    let sb = StrBuf.new(text.len() + code.len() + 8)
    sb.push(code)
    sb.push(text)
    sb.push("[0m")
    return sb.to_str()
}

fn tui_spinner_frame(tick: i64, color: bool) -> str {
    let frames: [str] = ["|", "/", "-", "\\", "|", "/", "-", "\\", "*", "+"]
    let idx = ((tick % 10) + 10) % 10
    let f = frames[idx]
    if color {
        return tui_color_line(f, "[36m", true)
    }
    return f
}

fn tui_render_status_bar(st: TuiStatus, color: bool) -> str {
    let phase_txt = f"[{st.phase}]"
    let mut cache = st.cache_hit_pct
    if cache < 0 {
        cache = 0
    }
    if cache > 100 {
        cache = 100
    }
    let tokens = f"{tui_format_tokens(st.input_tokens)}/{tui_format_tokens(st.output_tokens)} ({cache}%)"
    let cost = tui_format_cost(st.cost_micro_usd)
    let sb = StrBuf.new(256)
    if color {
        sb.push("[36m")
        sb.push(phase_txt)
        sb.push("[0m")
    } else {
        sb.push(phase_txt)
    }
    sb.push(" ")
    sb.push(st.route_name)
    sb.push("/")
    sb.push(st.model)
    sb.push(" | ")
    sb.push(f"{st.turns}t")
    sb.push(" | ")
    sb.push(tokens)
    sb.push(" | ")
    sb.push(cost)
    sb.push(" | ")
    sb.push(f"{st.active_workers}w")
    sb.push(" | ")
    sb.push(f"{st.elapsed_ms}ms")
    let s = sb.to_str()
    if st.width > 0 {
        return tui_clamp_visible(s, st.width, color)
    }
    return s
}

struct TuiDiffLine {
    text: str
    has_nl: bool
}

fn tui_split_lines(text: str) -> [str] {
    let mut out: [str] = []
    if text.len() == 0 {
        return out
    }
    let parts = text.split("\n")
    let ends_nl = text.ends_with("\n")
    let mut n = parts.len()
    if ends_nl and n > 0 {
        n = n - 1
    }
    let mut i = 0
    while i < n {
        out.push(parts[i])
        i = i + 1
    }
    return out
}

fn tui_split_diff_lines(text: str) -> [TuiDiffLine] {
    let mut out: [TuiDiffLine] = []
    if text.len() == 0 {
        return out
    }
    let parts = text.split("\n")
    let ends_nl = text.ends_with("\n")
    let mut n = parts.len()
    if ends_nl and n > 0 {
        n = n - 1
    }
    let mut i = 0
    while i < n {
        let last_no_nl = (i == n - 1) and (not ends_nl)
        out.push(TuiDiffLine(text: parts[i], has_nl: not last_no_nl))
        i = i + 1
    }
    return out
}

fn tui_diff_line_eq(x: TuiDiffLine, y: TuiDiffLine) -> bool {
    if x.has_nl != y.has_nl {
        return false
    }
    return x.text == y.text
}

fn tui_diff_no_nl_marker() -> str {
    return "\\ No newline at end of file"
}

fn tui_diff_marker_line(removed: bool, color: bool) -> str {
    if removed {
        return tui_color_line(tui_diff_no_nl_marker(), "[31m", color)
    }
    return tui_color_line(tui_diff_no_nl_marker(), "[32m", color)
}

fn tui_render_diff(path: str, old_text: str, new_text: str, max_lines: i64, color: bool) -> str {
    let a = tui_split_diff_lines(old_text)
    let b = tui_split_diff_lines(new_text)
    let la = a.len()
    let lb = b.len()
    let mut lines: [str] = []
    lines.push(tui_color_line(f"--- a/{path}", "[36m", color))
    lines.push(tui_color_line(f"+++ b/{path}", "[36m", color))
    if old_text != new_text {
        let old_nl = old_text.ends_with("\n")
        let new_nl = new_text.ends_with("\n")
        let nl_diff = old_nl != new_nl
        let mut pre = 0
        let lim = if la < lb { la } else { lb }
        let mut scanning = true
        while pre < lim and scanning {
            if tui_diff_line_eq(a[pre], b[pre]) {
                pre = pre + 1
            } else {
                scanning = false
            }
        }
        let mut suf = 0
        let rem = lim - pre
        let mut scanning2 = true
        while suf < rem and scanning2 {
            if tui_diff_line_eq(a[la - 1 - suf], b[lb - 1 - suf]) {
                suf = suf + 1
            } else {
                scanning2 = false
            }
        }
        let a_len = la - pre - suf
        let b_len = lb - pre - suf
        let mut ctx_before = pre
        if ctx_before > 3 {
            ctx_before = 3
        }
        let mut ctx_after = suf
        if ctx_after > 3 {
            ctx_after = 3
        }
        let window = 64
        let mut a_emit = a_len
        if a_emit > window {
            a_emit = window
        }
        let mut b_emit = b_len
        if b_emit > window {
            b_emit = window
        }
        let a_start = pre - ctx_before + 1
        let a_count = ctx_before + a_emit + ctx_after
        let b_count = ctx_before + b_emit + ctx_after
        lines.push(tui_color_line(f"@@ -{a_start},{a_count} +{a_start},{b_count} @@", "[36m", color))
        let mut i = pre - ctx_before
        while i < pre {
            lines.push(f" {a[i].text}")
            i = i + 1
        }
        let mut k = 0
        while k < a_emit {
            lines.push(tui_color_line(f"-{a[pre + k].text}", "[31m", color))
            if nl_diff and not a[pre + k].has_nl {
                lines.push(tui_diff_marker_line(true, color))
            }
            k = k + 1
        }
        if a_emit < a_len {
            lines.push(tui_color_line(f"-... ({a_len - a_emit} more removed lines)", "[31m", color))
        }
        let mut m = 0
        while m < b_emit {
            lines.push(tui_color_line(f"+{b[pre + m].text}", "[32m", color))
            if nl_diff and not b[pre + m].has_nl {
                lines.push(tui_diff_marker_line(false, color))
            }
            m = m + 1
        }
        if b_emit < b_len {
            lines.push(tui_color_line(f"+... ({b_len - b_emit} more added lines)", "[32m", color))
        }
        let mut t = 0
        while t < ctx_after {
            lines.push(f" {b[lb - suf + t].text}")
            t = t + 1
        }
    }
    let mut total = lines.len()
    let mut truncated = false
    if max_lines > 0 and total > max_lines {
        truncated = true
    }
    let mut out: [str] = []
    let mut idx = 0
    if truncated {
        let keep = max_lines - 1
        while idx < keep and idx < total {
            out.push(lines[idx])
            idx = idx + 1
        }
        out.push("... (truncated)")
    } else {
        while idx < total {
            out.push(lines[idx])
            idx = idx + 1
        }
    }
    let sb = StrBuf.new(512)
    let mut w = 0
    let count = out.len()
    while w < count {
        sb.push(out[w])
        if w + 1 < count {
            sb.push("\n")
        }
        w = w + 1
    }
    total = count
    let _ = total
    return sb.to_str()
}

fn tui_str_lt(x: str, y: str) -> bool {
    let xb = str_to_bytes(x)
    let yb = str_to_bytes(y)
    let nx = xb.len()
    let ny = yb.len()
    let lim = if nx < ny { nx } else { ny }
    let mut i = 0
    let mut verdict = 0
    while i < lim and verdict == 0 {
        let cx = i64(xb[i])
        let cy = i64(yb[i])
        if cx < cy {
            verdict = -1
        } else if cx > cy {
            verdict = 1
        } else {
            i = i + 1
        }
    }
    if verdict == 0 {
        if nx < ny {
            verdict = -1
        } else if nx > ny {
            verdict = 1
        }
    }
    return verdict < 0
}

fn tui_complete_slash(prefix: str, commands: [str]) -> [str] {
    let p = prefix.to_lower()
    let mut cand: [str] = []
    let mut i = 0
    while i < commands.len() {
        let c = commands[i]
        if c.to_lower().starts_with(p) and not cand.contains(c) {
            cand.push(c)
        }
        i = i + 1
    }
    let mut res: [str] = []
    let want = cand.len()
    while res.len() < want {
        let mut best = ""
        let mut found = false
        let mut j = 0
        while j < want {
            let c = cand[j]
            if not res.contains(c) {
                if not found {
                    best = c
                    found = true
                } else if tui_str_lt(c, best) {
                    best = c
                }
            }
            j = j + 1
        }
        if not found {
            break
        }
        res.push(best)
    }
    return res
}

fn tui_history_push(mut hist: [str], entry: str, max_entries: i64) -> void {
    let trimmed = entry.trim()
    if max_entries <= 0 {
        while hist.len() > 0 {
            let _ = hist.pop()
        }
        return
    }
    if trimmed.len() == 0 {
        return
    }
    if hist.len() > 0 and hist[hist.len() - 1] == trimmed {
        return
    }
    hist.push(trimmed)
    if hist.len() > max_entries {
        let drop = hist.len() - max_entries
        let mut kept: [str] = []
        let mut i = drop
        while i < hist.len() {
            kept.push(hist[i])
            i = i + 1
        }
        while hist.len() > 0 {
            let _ = hist.pop()
        }
        let mut j = 0
        while j < kept.len() {
            hist.push(kept[j])
            j = j + 1
        }
    }
}
