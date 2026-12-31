import "../src/watchdog"

test "tps routing: ewma tracks provider speed and sorts descending" {
    let empty: [str] = []
    let wd = watchdog_new(1000, 1, empty, 90000, 180000)
    let _ = watchdog_record_provider_ok(wd, "Doubleword", 1200, 180, 500, 2000)
    let _ = watchdog_record_provider_ok(wd, "Doubleword", 1100, 190, 500, 3000)
    let _ = watchdog_record_provider_ok(wd, "Doubleword", 1000, 200, 500, 4000)
    let _ = watchdog_record_provider_ok(wd, "Reka", 300, 720, 500, 5000)
    let _ = watchdog_record_provider_ok(wd, "Reka", 280, 740, 500, 6000)
    let _ = watchdog_record_provider_ok(wd, "Together", 500, 380, 500, 7000)
    let order = watchdog_get_preferred_provider_order(wd)
    assert order.len() == 3
    assert order[0] == "Reka"
    assert order[1] == "Together"
    assert order[2] == "Doubleword"
    let slow = watchdog_get_slow_providers(wd, 8000, 3, 250)
    assert slow.len() == 1
    assert slow[0] == "Doubleword"
}

test "tps routing: never excludes slow provider when no faster healthy alternative exists" {
    let empty: [str] = []
    let wd = watchdog_new(1000, 1, empty, 90000, 180000)
    let _ = watchdog_record_provider_ok(wd, "Doubleword", 1200, 180, 500, 2000)
    let _ = watchdog_record_provider_ok(wd, "Doubleword", 1100, 190, 500, 3000)
    let _ = watchdog_record_provider_ok(wd, "Doubleword", 1000, 185, 500, 4000)
    let slow = watchdog_get_slow_providers(wd, 5000, 3, 250)
    assert slow.len() == 0
}
