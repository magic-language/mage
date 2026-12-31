import ../src/billing
import ../src/watchdog

test "billing and watchdog scaffold compiles" {
    assert allows_zero_hold(BillingMode.Subscription)
    assert allows_zero_hold(BillingMode.LocalFree)
    assert not allows_zero_hold(BillingMode.ApiMetered)
    assert watchdog_route_key("openai_responses", "openai", "gpt-5") == "openai_responses|openai|gpt-5"
}
