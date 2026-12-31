import std/http as http

import ../src/budget
import ../src/billing
import ../src/coordinator
import ../src/adapters
import ../src/config
import ../src/provider
import ../src/tools

priv fn scale_turn_in_tokens(sel: i64) -> i64 {
    return 100 + sel * 40
}

priv fn scale_turn_out_tokens(sel: i64) -> i64 {
    return 20 + sel * 10
}

priv fn scale_charge(sel: i64) -> i64 {
    let rec = compute_turn_charge(
        BillingMode.ApiMetered,
        "openai",
        "gpt-4o-mini",
        scale_turn_in_tokens(sel),
        scale_turn_out_tokens(sel),
        0,
        0
    )
    return rec.cost_micro_usd
}

priv fn scale_worker_sustained(coord: Mutex<Coordinator>, wid: i64, report: chan<i64>) needs { clock, async } {
    let _ = coord_acquire_worker(coord)
    let mut settled: i64 = 0
    let mut turn: i64 = 0
    while turn < 3 {
        let sel = (wid + turn) % 4
        let hold = 2000 + sel * 2000
        let charge = scale_charge(sel)
        match coord_acquire_provider_turn_for_mode(coord, BillingMode.ApiMetered, hold, 20000) {
            Ok(tup) {
                let (lease, _, _) = tup
                match coord_settle_provider_turn_ex(coord, move lease, charge, false) {
                    Ok(triple) {
                        let (_, over, _) = triple
                        if over == 0 {
                            settled = settled + charge
                        }
                    }
                    Err(_) {}
                }
            }
            Err(_) {}
        }
        turn = turn + 1
    }
    coord_release_worker(coord)
    send(report, settled)
}

test "scale 100 sustained metered workers reconcile exact independent spend" with fake_clock(1000), async {
    let coord = coordinator_new(500000, 500, 100, 25, 8)?
    let report: chan<i64> = chan(200)
    let t0 = clock_us()
    scope {
        for i in range(100) {
            spawn scale_worker_sustained(coord, i, report)
        }
    }
    let mut total: i64 = 0
    let mut w: i64 = 0
    while w < 100 {
        total = total + recv(report)
        w = w + 1
    }
    let elapsed_ms = (clock_us() - t0) / 1000
    let snap = coord_snapshot(coord)
    assert total == snap.spent_units
    assert snap.reserved_units == 0
    assert snap.overrun_units == 0
    assert snap.spent_units <= snap.cap_units
    assert snap.spent_units > 0
    assert snap.turns_used == 300
    assert snap.active_workers == 0
    assert snap.provider_inflight == 0
    assert snap.build_inflight == 0
    assert snap.total_ambiguous_forfeits == 0
    assert snap.total_forfeited_units == 0
    assert elapsed_ms < 5000
}

priv fn scale_hold_for(wid: i64) -> i64 {
    let sel = wid % 3
    if sel == 0 {
        return 2500
    }
    if sel == 1 {
        return 5000
    }
    return 10000
}

priv fn scale_exhaust_charge(hold: i64) -> i64 {
    if hold == 2500 {
        return compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-4o-mini", 10000, 1500, 0, 0).cost_micro_usd
    }
    if hold == 5000 {
        return compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-4o-mini", 20000, 3000, 0, 0).cost_micro_usd
    }
    return compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-4o-mini", 40000, 6000, 0, 0).cost_micro_usd
}

priv fn scale_worker_exhaust(
    coord: Mutex<Coordinator>,
    wid: i64,
    report: chan<(str, i64)>
) needs { clock, async } {
    let hold = scale_hold_for(wid)
    let charge = scale_exhaust_charge(hold)
    let mut settled: i64 = 0
    let mut status = "completed"
    let mut turn: i64 = 0
    while turn < 3 {
        match coord_acquire_provider_turn_for_mode(coord, BillingMode.ApiMetered, hold, 25) {
            Ok(tup) {
                let (lease, _, _) = tup
                match coord_settle_provider_turn_ex(coord, move lease, charge, false) {
                    Ok(triple) {
                        let (_, over, _) = triple
                        if over > 0 {
                            status = "overrun"
                            break
                        }
                        settled = settled + charge
                    }
                    Err(_) {
                        status = "settle_error"
                        break
                    }
                }
            }
            Err(e) {
                if e == "budget_exhausted" {
                    status = "budget_exhausted"
                } else if e == "max_turns_reached" {
                    status = "max_turns_reached"
                } else {
                    status = "other_error"
                }
                break
            }
        }
        turn = turn + 1
    }
    send(report, (status, settled))
}

test "scale 100 concurrent workers hit hard budget exhaustion without hanging" with fake_clock(2000), async {
    let coord = coordinator_new(100000, 500, 100, 25, 8)?
    let report: chan<(str, i64)> = chan(200)
    let t0 = clock_us()
    scope {
        for i in range(100) {
            spawn scale_worker_exhaust(coord, i, report)
        }
    }
    let mut total: i64 = 0
    let mut exhausted: i64 = 0
    let mut completed: i64 = 0
    let mut bad: i64 = 0
    let mut w: i64 = 0
    while w < 100 {
        let (status, settled) = recv(report)
        total = total + settled
        if status == "budget_exhausted" {
            exhausted = exhausted + 1
        } else if status == "completed" {
            completed = completed + 1
        } else {
            bad = bad + 1
        }
        w = w + 1
    }
    let elapsed_ms = (clock_us() - t0) / 1000
    let snap = coord_snapshot(coord)
    assert exhausted + completed == 100
    assert bad == 0
    assert exhausted >= 1
    assert total == snap.spent_units
    assert snap.spent_units <= 100000
    assert snap.reserved_units == 0
    assert snap.overrun_units == 0
    assert snap.active_workers == 0
    assert snap.provider_inflight == 0
    assert elapsed_ms < 10000
}

priv fn scale_http_request() -> TurnRequest {
    return TurnRequest(
        system_prompt: "You are Mage.",
        messages: [CanonicalMessage(role: "user", content: "ping", tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: 512,
        timeout_ms: 20000,
        stream: false,
        provider_ignore: [],
        workdir: "."
    )
}

priv fn scale_http_route(base_url: str) -> ModelRoute {
    return ModelRoute(
        name: "scale",
        protocol: "openrouter",
        provider: "openrouter",
        model: "gpt-4o-mini",
        base_url: base_url,
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 20000
    )
}

priv fn scale_mock_openrouter_server(srv: i64, done: chan<i64>) needs { net, async } {
    let mut handled: i64 = 0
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
        let _body = http_req_body(conn)
        handled = handled + 1
        let resp = "{\"provider\":\"MockProv\",\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"pong\"}}],\"usage\":{\"prompt_tokens\":120,\"completion_tokens\":30}}"
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(done, handled)
}

priv fn scale_worker_http(
    coord: Mutex<Coordinator>,
    route: ModelRoute,
    payload: str,
    report: chan<i64>
) needs { net, clock, async } {
    let mut out: i64 = -1
    match coord_acquire_provider_turn_for_mode(coord, BillingMode.ApiMetered, 2000, 30000) {
        Ok(tup) {
            let (lease, _, _) = tup
            let t0 = now_ms()
            match call_http_adapter(route, scale_http_request(), "test-key", payload, 20000, t0) {
                Ok(r) {
                    let charge = compute_turn_charge(
                        BillingMode.ApiMetered,
                        route.provider,
                        route.model,
                        r.usage.input_tokens,
                        r.usage.output_tokens,
                        r.usage.cache_read_tokens,
                        r.usage.cache_write_tokens
                    )
                    match coord_settle_provider_turn_ex(coord, move lease, charge.cost_micro_usd, false) {
                        Ok(triple) {
                            let (_, over, _) = triple
                            if over == 0 {
                                out = charge.cost_micro_usd
                            }
                        }
                        Err(_) {}
                    }
                }
                Err(_) {
                    let _ = coord_refund_provider_turn(coord, move lease)
                }
            }
        }
        Err(_) {}
    }
    send(report, out)
}

test "scale 100 concurrent http workers throttle through 20 provider permits" with net, fake_clock(3000), async {
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = f"http://127.0.0.1:{port}/v1/chat/completions"
    let route = scale_http_route(url)
    let payload = build_adapter_request_body(route, scale_http_request())?
    let coord = coordinator_new(500000, 500, 100, 20, 8)?
    let done: chan<i64> = chan(1)
    let report: chan<i64> = chan(200)
    let mut total: i64 = 0
    let mut ok_count: i64 = 0
    scope {
        spawn scale_mock_openrouter_server(srv, done)
        for i in range(100) {
            spawn scale_worker_http(coord, route, payload, report)
        }
        let mut w: i64 = 0
        while w < 100 {
            let v = recv(report)
            if v >= 0 {
                ok_count = ok_count + 1
                total = total + v
            }
            w = w + 1
        }
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let handled = recv(done)
    let expected_one = compute_turn_charge(BillingMode.ApiMetered, "openrouter", "gpt-4o-mini", 120, 30, 0, 0).cost_micro_usd
    let snap = coord_snapshot(coord)
    assert ok_count == 100
    assert handled == 100
    assert expected_one > 0
    assert total == expected_one * 100
    assert snap.spent_units == total
    assert snap.reserved_units == 0
    assert snap.overrun_units == 0
    assert snap.turns_used == 100
    assert snap.provider_inflight == 0
    assert snap.active_workers == 0
}

priv fn d3_field_i64(text: str, key: str) -> i64 {
    let parts = text.trim().split(" ")
    let mut i: i64 = 0
    while i < parts.len() {
        let part = parts[i]
        if part.starts_with(key) {
            let digits = part.slice(key.len(), part.len())
            match digits.parse_i64() {
                Some(v) { return v }
                None { return -1 }
            }
        }
        i += 1
    }
    return -1
}

priv fn d3_c_server_source() -> str {
    return r#"
#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <unistd.h>

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_inflight = 0;
static int g_peak = 0;
static int g_total = 0;
static long long g_billed = 0;
static char g_rep[512];

static const char *OK_BODY = "{\"provider\":\"MockProv\",\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"d3\"}}],\"usage\":{\"prompt_tokens\":200,\"completion_tokens\":50}}";

static int read_req(int c, char *buf, int cap) {
  int have = 0;
  for (;;) {
    buf[have] = 0;
    char *sep = strstr(buf, "\r\n\r\n");
    if (sep != NULL) {
      int hlen = (int)(sep - buf) + 4;
      int cl = 0;
      char *p = buf;
      while (p < sep) {
        if (strncasecmp(p, "content-length:", 15) == 0) cl = atoi(p + 15);
        char *nl = strstr(p, "\r\n");
        if (nl == NULL || nl >= sep) break;
        p = nl + 2;
      }
      while (have < hlen + cl && have < cap - 1) {
        ssize_t n = recv(c, buf + have, (size_t)(cap - 1 - have), 0);
        if (n <= 0) return 0;
        have += (int)n;
      }
      return have > 0 ? 1 : 0;
    }
    if (have >= cap - 1) return 0;
    ssize_t n = recv(c, buf + have, (size_t)(cap - 1 - have), 0);
    if (n <= 0) return 0;
    have += (int)n;
  }
}

static void *handle_conn(void *arg) {
  int c = *(int *)arg;
  free(arg);
  char buf[16384];
  if (!read_req(c, buf, (int)sizeof(buf))) { close(c); return NULL; }
  if (strstr(buf, "GET /shutdown") != NULL) {
    int total = 0;
    int peak = 0;
    long long billed = 0;
    pthread_mutex_lock(&g_mu);
    total = g_total;
    peak = g_peak;
    billed = g_billed;
    pthread_mutex_unlock(&g_mu);
    FILE *rf = fopen(g_rep, "w");
    if (rf != NULL) {
      fprintf(rf, "total_reqs=%d peak_inflight=%d server_billed=%lld", total, peak, billed);
      fclose(rf);
    }
    const char *ok_body = "{\"ok\":true}";
    char oresp[512];
    int orl = snprintf(oresp, sizeof(oresp), "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", (int)strlen(ok_body), ok_body);
    if (orl > 0) send(c, oresp, (size_t)orl, 0);
    close(c);
    _exit(0);
  }
  pthread_mutex_lock(&g_mu);
  g_inflight++;
  if (g_inflight > g_peak) g_peak = g_inflight;
  pthread_mutex_unlock(&g_mu);
  usleep(8000);
  char resp[2048];
  int rl = snprintf(resp, sizeof(resp), "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", (int)strlen(OK_BODY), OK_BODY);
  if (rl > 0) send(c, resp, (size_t)rl, 0);
  long long charge = (200LL * 150LL + 50LL * 600LL + 999LL) / 1000LL;
  pthread_mutex_lock(&g_mu);
  g_total++;
  g_billed += charge;
  if (g_inflight > 0) g_inflight--;
  pthread_mutex_unlock(&g_mu);
  close(c);
  return NULL;
}

int main(int argc, char **argv) {
  if (argc < 3) return 1;
  snprintf(g_rep, sizeof(g_rep), "%s", argv[2]);
  int s = socket(AF_INET, SOCK_STREAM, 0);
  if (s < 0) return 2;
  int one = 1;
  setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
  struct sockaddr_in a;
  memset(&a, 0, sizeof(a));
  a.sin_family = AF_INET;
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  a.sin_port = 0;
  if (bind(s, (struct sockaddr *)&a, sizeof(a)) != 0) return 3;
  socklen_t al = sizeof(a);
  getsockname(s, (struct sockaddr *)&a, &al);
  if (listen(s, 512) != 0) return 4;
  FILE *pf = fopen(argv[1], "w");
  if (pf == NULL) return 5;
  fprintf(pf, "%d", (int)ntohs(a.sin_port));
  fclose(pf);
  for (;;) {
    int *slot = (int *)malloc(sizeof(int));
    if (slot == NULL) break;
    int c = accept(s, NULL, NULL);
    if (c < 0) { free(slot); break; }
    *slot = c;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_t th;
    if (pthread_create(&th, &attr, handle_conn, slot) != 0) { close(c); free(slot); }
    pthread_attr_destroy(&attr);
  }
  close(s);
  return 0;
}
"#
}

priv fn d3_client_source(port: i64, mage_src_dir: str) -> str {
    return f"import {mage_src_dir}/coordinator\nimport {mage_src_dir}/billing\nimport {mage_src_dir}/budget\nimport {mage_src_dir}/adapters\nimport {mage_src_dir}/config\npriv fn d3_req() -> TurnRequest {{\n    return TurnRequest(\n        system_prompt: \"You are Mage.\",\n        messages: [CanonicalMessage(role: \"user\", content: \"ping\", tool_call_id: \"\", tool_calls: [], continuation: [])],\n        tools: [],\n        max_tokens: 512,\n        timeout_ms: 20000,\n        stream: false,\n        provider_ignore: [],\n        workdir: \".\"\n    )\n}}\npriv fn d3_worker(coord: Mutex<Coordinator>, route: ModelRoute, payload: str, report: chan<i64>) needs {{ net, clock, async }} {{\n    let mut settled: i64 = 0\n    let mut turn: i64 = 0\n    while turn < 3 {{\n        match coord_acquire_provider_turn_for_mode(coord, BillingMode.ApiMetered, 2000, 120000) {{\n            Ok(tup) {{\n                let (lease, _, _) = tup\n                let t0 = now_ms()\n                match call_http_adapter(route, d3_req(), \"test-key\", payload, 20000, t0) {{\n                    Ok(r) {{\n                        let charge = compute_turn_charge(BillingMode.ApiMetered, route.provider, route.model, r.usage.input_tokens, r.usage.output_tokens, r.usage.cache_read_tokens, r.usage.cache_write_tokens)\n                        match coord_settle_provider_turn(coord, move lease, charge.cost_micro_usd, false) {{\n                            Ok(_) {{ settled = settled + charge.cost_micro_usd }}\n                            Err(_) {{}}\n                        }}\n                    }}\n                    Err(_) {{ let _ = coord_refund_provider_turn(coord, move lease) }}\n                }}\n            }}\n            Err(_) {{}}\n        }}\n        turn = turn + 1\n    }}\n    send(report, settled)\n}}\nfn main() needs {{ net, clock, io, async }} {{\n    let coord = match coordinator_new(5000000, 1000, 20, 8, 8) {{\n        Ok(c) => c\n        Err(_) => {{ print(\"ERR:coord\")\n            return }}\n    }}\n    let route = ModelRoute(name: \"d3\", protocol: \"openai_chat\", provider: \"openai\", model: \"gpt-4o-mini\", base_url: \"http://127.0.0.1:{port}/v1/chat/completions\", api_key_env: \"\", billing_mode: \"api_metered\", cli_bin: \"\", max_tokens: 1024, timeout_ms: 20000)\n    let payload = match build_adapter_request_body(route, d3_req()) {{\n        Ok(p) => p\n        Err(_) => {{ print(\"ERR:payload\")\n            return }}\n    }}\n    let report: chan<i64> = chan(300)\n    let mut total: i64 = 0\n    scope {{\n        for i in range(100) {{\n            spawn d3_worker(coord, route, payload, report)\n        }}\n        let mut w: i64 = 0\n        while w < 100 {{\n            total = total + recv(report)\n            w += 1\n        }}\n    }}\n    let snap = coord_snapshot(coord)\n    print(f\"OK turns={{snap.turns_used}} spent={{snap.spent_units}} reserved={{snap.reserved_units}} settled={{total}}\")\n}}\n"
}

test "scale 100 sustained release-mode workers with independent server metering and peak concurrency proof" with fs, exec, rand, net, async, env {
    let tag = f"{rand_u64()}"
    let srv_c = f"/tmp/mage_d3_srv_{tag}.c"
    let srv_bin = f"/tmp/mage_d3_srv_{tag}"
    let port_file = f"/tmp/mage_d3_port_{tag}.txt"
    let rep_file = f"/tmp/mage_d3_rep_{tag}.txt"
    let scratch = f"/tmp/mage_s100_{tag}"
    fs_mkdir_all(scratch)?
    defer exec_run("rm", ["-rf", "--", scratch], "/tmp", 5000)
    let cli_mg = f"{scratch}/client.mg"
    let cli_bin = f"{scratch}/client"
    fs_write_text(srv_c, d3_c_server_source())?
    let (cc_rc, _cc_out, _cc_err) = exec_run_ex("clang", ["-O1", srv_c, "-o", srv_bin, "-lpthread"], "/tmp", {}, "", 30000)?
    assert cc_rc == 0
    let env: Map<str, str> = {}
    let h = exec_spawn(srv_bin, [port_file, rep_file], "/tmp", env, false, "")?
    let mut port: i64 = 0
    let mut tries: i64 = 0
    while port == 0 and tries < 100 {
        if fs_exists(port_file)? {
            let txt = fs_read_text(port_file)?
            if txt.trim() != "" {
                match txt.trim().parse_i64() {
                    Some(p) => port = p
                    None {}
                }
            }
        }
        if port == 0 {
            let _ = exec_run("/bin/sleep", ["0.02"], "", 2000)
        }
        tries += 1
    }
    assert port > 0
    let (copy_rc, _, _) = exec_run("cp", ["-R", "--", "src", scratch], ".", 5000)?
    assert copy_rc == 0
    fs_write_text(cli_mg, d3_client_source(port, "./src"))?
    let magic_bin = resolve_magic_bin()
    let (mb_rc, _mb_out, _mb_err) = exec_run_ex(magic_bin, ["build", "--release", "client.mg", "-o", cli_bin], scratch, {}, "", 180000)?
    assert mb_rc == 0
    let (run_rc, run_out, _run_err) = exec_run_ex(cli_bin, [], "/tmp", {}, "", 180000)?
    assert run_rc == 0
    assert run_out.contains("OK ")
    let turns = d3_field_i64(run_out, "turns=")
    let spent = d3_field_i64(run_out, "spent=")
    let reserved = d3_field_i64(run_out, "reserved=")
    let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    let mut rep = ""
    let mut waited: i64 = 0
    while not rep.contains("server_billed=") and waited < 200 {
        if fs_exists(rep_file)? {
            rep = fs_read_text(rep_file)?
        }
        if not rep.contains("server_billed=") {
            let _ = exec_run("/bin/sleep", ["0.02"], "", 2000)
        }
        waited += 1
    }
    let _ = exec_kill(h)
    let _ = exec_wait(h, 2000, 4096)
    let _ = fs_remove(srv_c)
    let _ = fs_remove(srv_bin)
    let _ = fs_remove(port_file)
    let _ = fs_remove(cli_mg)
    let _ = fs_remove(cli_bin)
    let total_reqs = d3_field_i64(rep, "total_reqs=")
    let peak_inflight = d3_field_i64(rep, "peak_inflight=")
    let server_billed = d3_field_i64(rep, "server_billed=")
    let _ = fs_remove(rep_file)
    assert total_reqs == 300
    assert peak_inflight >= 5
    assert peak_inflight <= 20
    assert server_billed > 0
    assert turns == 300
    assert spent == server_billed
    assert reserved == 0
}
