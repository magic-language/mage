import "../src/refinery"
import "../src/provider"

test "v036 evidence_matches_rev rejects rev_error sentinels on both sides" {
    let err_ev = RevisionEvidence(
        task_id: "t1",
        tree_sha: "rev_error:hash_failed:foo.mg",
        head_sha: "rev_error",
        verify_cmd: "magic test",
        verify_status: "passed",
        verify_passed: true,
        verify_exit_code: 0,
        checked_at_ms: 100
    )
    assert not evidence_matches_rev(err_ev, "rev_error", "rev_error:hash_failed:foo.mg")
    assert not evidence_matches_rev(err_ev, "abc123", "tree123")
    let good_ev = RevisionEvidence(
        task_id: "t1",
        tree_sha: "tree123",
        head_sha: "abc123",
        verify_cmd: "magic test",
        verify_status: "passed",
        verify_passed: true,
        verify_exit_code: 0,
        checked_at_ms: 100
    )
    assert evidence_matches_rev(good_ev, "abc123", "tree123")
    assert not evidence_matches_rev(good_ev, "rev_error", "rev_error:hash_failed:foo.mg")
}

test "v036 openai_stream_acc reassembles fragmented tool call args linearly" {
    let mut acc = openai_stream_acc_new()
    let c1 = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"\"}}]}}]}"
    let c2 = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"src/main.mg\\\",\\\"start\\\":1\"}}]}}]}"
    let c3 = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\",\\\"end\\\":20}\"}}]},\"finish_reason\":\"tool_calls\"}]}"
    let _ = openai_stream_acc_feed(mut acc, c1)
    let _ = openai_stream_acc_feed(mut acc, c2)
    let _ = openai_stream_acc_feed(mut acc, c3)
    let _ = openai_stream_acc_feed(mut acc, "[DONE]")
    match openai_stream_acc_finish(acc, 10, 20, 30) {
        Ok(resp) {
            assert resp.tool_calls.len() == 1
            assert resp.tool_calls[0].id == "call_1"
            assert resp.tool_calls[0].name == "read"
            assert resp.tool_calls[0].input_json == "{\"path\":\"src/main.mg\",\"start\":1,\"end\":20}"
        }
        Err(_) {
            assert false
        }
    }
}
