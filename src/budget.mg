struct Budget {
    cap_cents: i64
    spent_cents: i64
    reserved_cents: i64
    overrun_cents: i64
    max_turns: i64
    turns_used: i64
    invariant cap_cents >= 0 and cap_cents <= 4000000000000000000 and spent_cents >= 0 and reserved_cents >= 0 and overrun_cents >= 0 and overrun_cents <= 9223372036854775807 - cap_cents and spent_cents <= cap_cents and reserved_cents <= cap_cents and max_turns > 0 and turns_used >= 0 and turns_used <= max_turns
}

fn budget_err_msg(code: i64) -> str {
    if code == 1 {
        return "max_turns_reached"
    }
    if code == 2 {
        return "budget_exhausted"
    }
    if code == 3 {
        return "actual_exceeds_hold"
    }
    if code == 4 {
        return "invalid_budget_params"
    }
    if code == 5 {
        return "invalid_lease_hold"
    }
    if code == 6 {
        return "budget_inflight_wait"
    }
    return "budget_error"
}

fn budget_cap_is_valid(cap_units: i64) -> bool {
    return cap_units >= 0 and cap_units <= 4000000000000000000
}

fn budget_new(cap_cents: i64, max_turns: i64) -> Result<Budget, i64> {
    if not budget_cap_is_valid(cap_cents) or max_turns <= 0 {
        return Err(4)
    }
    return Ok(Budget(
        cap_cents: cap_cents,
        spent_cents: 0,
        reserved_cents: 0,
        overrun_cents: 0,
        max_turns: max_turns,
        turns_used: 0
    ))
}

fn budget_remaining_cents(b: Budget) -> i64 {
    ensures result >= 0
    ensures result == max(0, b.cap_cents - b.spent_cents - b.reserved_cents)
    return max(0, b.cap_cents - b.spent_cents - b.reserved_cents)
}

fn budget_total_spent_cents(b: Budget) -> i64 {
    ensures result >= 0
    ensures result == b.spent_cents + b.overrun_cents
    return b.spent_cents + b.overrun_cents
}

fn reserve_turn(mut b: Budget, hold_cents: i64) -> Result<i64, i64> {
    ensures result.is_err() => b.reserved_cents == old(b.reserved_cents) and b.turns_used == old(b.turns_used) and b.spent_cents == old(b.spent_cents) and b.overrun_cents == old(b.overrun_cents)
    ensures result.is_ok() => hold_cents > 0 and b.reserved_cents == old(b.reserved_cents) + hold_cents and b.turns_used == old(b.turns_used) + 1 and b.spent_cents == old(b.spent_cents) and b.overrun_cents == 0
    if hold_cents <= 0 {
        return Err(5)
    }
    if b.turns_used >= b.max_turns {
        return Err(1)
    }
    if b.overrun_cents > 0 or b.spent_cents >= b.cap_cents {
        return Err(2)
    }
    let avail = b.cap_cents - b.spent_cents - b.reserved_cents
    if hold_cents > avail {
        return Err(2)
    }
    b.reserved_cents = b.reserved_cents + hold_cents
    b.turns_used = b.turns_used + 1
    return Ok(budget_remaining_cents(b))
}

fn reserve_turn_free(mut b: Budget) -> Result<i64, i64> {
    ensures result.is_err() => b.reserved_cents == old(b.reserved_cents) and b.turns_used == old(b.turns_used) and b.spent_cents == old(b.spent_cents) and b.overrun_cents == old(b.overrun_cents)
    ensures result.is_ok() => b.reserved_cents == old(b.reserved_cents) and b.turns_used == old(b.turns_used) + 1 and b.spent_cents == old(b.spent_cents) and b.overrun_cents == old(b.overrun_cents)
    if b.turns_used >= b.max_turns {
        return Err(1)
    }
    b.turns_used = b.turns_used + 1
    return Ok(budget_remaining_cents(b))
}

fn settle_turn(mut b: Budget, hold_cents: i64, actual_cents: i64) -> Result<i64, i64> {
    requires hold_cents >= 0
    requires actual_cents >= 0
    requires hold_cents <= b.reserved_cents
    ensures result.is_err() => b.spent_cents == old(b.spent_cents) and b.reserved_cents == old(b.reserved_cents) and b.overrun_cents == old(b.overrun_cents)
    ensures result.is_ok() => actual_cents <= hold_cents and b.reserved_cents == old(b.reserved_cents) - hold_cents
    if actual_cents > hold_cents {
        return Err(3)
    }
    let (remaining, _) = settle_turn_actual(mut b, hold_cents, actual_cents)?
    return Ok(remaining)
}

fn add_cost_units(total: i64, charge: i64) -> i64 {
    let safe_total = max(total, 0)
    return safe_total + min(max(charge, 0), 9223372036854775807 - safe_total)
}

fn settle_turn_actual(mut b: Budget, hold_cents: i64, actual_cents: i64) -> Result<(i64, i64), i64> {
    requires hold_cents >= 0
    requires actual_cents >= 0
    requires hold_cents <= b.reserved_cents
    ensures result.is_ok()
    ensures b.turns_used == old(b.turns_used) and b.reserved_cents == old(b.reserved_cents) - hold_cents
    ensures b.spent_cents + b.overrun_cents == old(b.spent_cents) + old(b.overrun_cents) + min(actual_cents, 9223372036854775807 - old(b.spent_cents) - old(b.overrun_cents))
    let within_cap = min(actual_cents, b.cap_cents - b.spent_cents)
    let overrun = min(actual_cents - within_cap, 9223372036854775807 - b.cap_cents - b.overrun_cents)
    b.reserved_cents = b.reserved_cents - hold_cents
    b.spent_cents = b.spent_cents + within_cap
    b.overrun_cents = b.overrun_cents + overrun
    return Ok((budget_remaining_cents(b), overrun))
}

fn refund_turn(mut b: Budget, hold_cents: i64) {
    requires hold_cents >= 0
    requires hold_cents <= b.reserved_cents
    ensures b.reserved_cents == old(b.reserved_cents) - hold_cents
    ensures b.spent_cents == old(b.spent_cents)
    ensures b.turns_used == old(b.turns_used)
    b.reserved_cents = b.reserved_cents - hold_cents
}

fn refund_turn_pre_gen(mut b: Budget, hold_cents: i64) {
    requires hold_cents >= 0
    requires hold_cents <= b.reserved_cents
    requires b.turns_used > 0
    ensures b.reserved_cents == old(b.reserved_cents) - hold_cents
    ensures b.spent_cents == old(b.spent_cents)
    ensures b.turns_used == old(b.turns_used) - 1
    b.reserved_cents = b.reserved_cents - hold_cents
    b.turns_used = b.turns_used - 1
}

fn forfeit_turn_retry(mut b: Budget, hold_cents: i64) -> Result<i64, i64> {
    requires hold_cents >= 0
    requires hold_cents <= b.reserved_cents
    requires b.turns_used > 0
    ensures result.is_ok() => b.reserved_cents == old(b.reserved_cents) - hold_cents and b.turns_used == old(b.turns_used) - 1
    b.turns_used = b.turns_used - 1
    let (remaining, _) = settle_turn_actual(mut b, hold_cents, hold_cents)?
    return Ok(remaining)
}

fn compute_turn_hold(b: Budget, required_hold: i64) -> Result<i64, i64> {
    ensures result.is_ok() => required_hold > 0 and b.overrun_cents == 0 and required_hold <= b.cap_cents - b.spent_cents - b.reserved_cents
    ensures result == Err(6) => b.reserved_cents > 0 and required_hold <= b.cap_cents - b.spent_cents
    if required_hold <= 0 {
        return Err(5)
    }
    if b.overrun_cents > 0 or required_hold > b.cap_cents - b.spent_cents {
        return Err(2)
    }
    let avail = b.cap_cents - b.spent_cents - b.reserved_cents
    if avail < required_hold {
        return Err(6)
    }
    return Ok(required_hold)
}

fn estimate_cost_cents(input_tokens: i64, output_tokens: i64, cache_read_tokens: i64, cache_write_tokens: i64) -> i64 {
    requires input_tokens >= 0 and input_tokens <= 100000000
    requires output_tokens >= 0 and output_tokens <= 100000000
    requires cache_read_tokens >= 0 and cache_read_tokens <= 100000000
    requires cache_write_tokens >= 0 and cache_write_tokens <= 100000000
    ensures result >= 0
    let micro = input_tokens * 300 + output_tokens * 1500 + cache_read_tokens * 30 + cache_write_tokens * 375
    if micro == 0 {
        return 0
    }
    return (micro + 999999) / 1000000
}

fn estimate_cost_micro_usd(
    is_flash_tier: bool,
    uncached_input_tokens: i64,
    output_tokens: i64,
    cache_read_tokens: i64,
    cache_write_tokens: i64
) -> i64 {
    requires uncached_input_tokens >= 0 and uncached_input_tokens <= 100000000
    requires output_tokens >= 0 and output_tokens <= 100000000
    requires cache_read_tokens >= 0 and cache_read_tokens <= 100000000
    requires cache_write_tokens >= 0 and cache_write_tokens <= 100000000
    ensures result >= 0
    let in_rate: i64 = if is_flash_tier { 150 } else { 3000 }
    let out_rate: i64 = if is_flash_tier { 600 } else { 15000 }
    let cr_rate: i64 = if is_flash_tier { 15 } else { 300 }
    let cw_rate: i64 = if is_flash_tier { 188 } else { 3750 }
    let nano = uncached_input_tokens * in_rate + output_tokens * out_rate + cache_read_tokens * cr_rate + cache_write_tokens * cw_rate
    if nano == 0 {
        return 0
    }
    return (nano + 999) / 1000
}

fn estimate_worst_case_turn_cost_micro_usd(is_flash_tier: bool, prompt_chars: i64, max_output_tokens: i64) -> i64 {
    requires prompt_chars >= 0 and prompt_chars <= 100000000
    requires max_output_tokens >= 1 and max_output_tokens <= 1000000
    ensures result >= 1
    let est_in = (prompt_chars + 2) / 3 + 256
    let cost = estimate_cost_micro_usd(is_flash_tier, est_in, max_output_tokens, 0, 0)
    if cost > 0 {
        return cost
    }
    return 1
}

fn estimate_worst_case_turn_cost_cents(prompt_chars: i64, max_output_tokens: i64) -> i64 {
    requires prompt_chars >= 0 and prompt_chars <= 100000000
    requires max_output_tokens >= 1 and max_output_tokens <= 1000000
    ensures result >= 1
    let est_in = (prompt_chars + 2) / 3 + 256
    let cost = estimate_cost_cents(est_in, max_output_tokens, 0, 0)
    if cost > 0 {
        return cost
    }
    return 1
}

fn is_flash_model_name(model: str) -> bool {
    let m = model.to_lower()
    return m.contains("deepseek") or m.contains("flash") or m.contains("mini") or m.contains("haiku") or m.contains("nano")
}

module lease {
    linear struct TurnLease {
        session_id: i64
        hold_cents: i64
    }

    fn open_turn_lease(session_id: i64, hold_cents: i64) -> TurnLease {
        requires hold_cents > 0
        return TurnLease(session_id: session_id, hold_cents: hold_cents)
    }

    fn open_zero_turn_lease(session_id: i64) -> TurnLease {
        return TurnLease(session_id: session_id, hold_cents: 0)
    }

    fn settle_turn_lease(move l: TurnLease, mut b: Budget, actual_cents: i64) -> Result<(i64, i64), i64> {
        let hold = l.hold_cents
        consume(move l)
        if hold < 0 or hold > b.reserved_cents {
            return Err(5)
        }
        if hold == 0 {
            if actual_cents <= 0 {
                return Ok((budget_remaining_cents(b), 0))
            }
            return settle_turn_actual(mut b, 0, actual_cents)
        }
        let nonneg_actual = if actual_cents < 0 { 0 } else { actual_cents }
        return settle_turn_actual(mut b, hold, nonneg_actual)
    }

    fn forfeit_turn_lease(move l: TurnLease, mut b: Budget) -> Result<i64, i64> {
        let hold = l.hold_cents
        consume(move l)
        if hold < 0 or hold > b.reserved_cents {
            return Err(5)
        }
        if hold == 0 {
            return Ok(budget_remaining_cents(b))
        }
        return settle_turn(mut b, hold, hold)
    }

    fn forfeit_turn_lease_retry(move l: TurnLease, mut b: Budget) -> Result<i64, i64> {
        let hold = l.hold_cents
        consume(move l)
        if hold < 0 or hold > b.reserved_cents {
            return Err(5)
        }
        if hold == 0 {
            if b.turns_used > 0 {
                return forfeit_turn_retry(mut b, 0)
            }
            return Ok(budget_remaining_cents(b))
        }
        if b.turns_used > 0 {
            return forfeit_turn_retry(mut b, hold)
        }
        return settle_turn(mut b, hold, hold)
    }

    fn refund_turn_lease(move l: TurnLease, mut b: Budget) -> Result<i64, i64> {
        let hold = l.hold_cents
        consume(move l)
        if hold < 0 or hold > b.reserved_cents {
            return Err(5)
        }
        refund_turn(mut b, hold)
        return Ok(budget_remaining_cents(b))
    }

    fn refund_turn_lease_pre_gen(move l: TurnLease, mut b: Budget) -> Result<i64, i64> {
        let hold = l.hold_cents
        consume(move l)
        if hold < 0 or hold > b.reserved_cents {
            return Err(5)
        }
        if b.turns_used > 0 {
            refund_turn_pre_gen(mut b, hold)
        } else {
            refund_turn(mut b, hold)
        }
        return Ok(budget_remaining_cents(b))
    }
}
