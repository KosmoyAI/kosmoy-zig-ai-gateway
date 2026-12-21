import assert from "node:assert/strict";
import { test } from "node:test";

import { formatChargeAmount, formatChargeRate, formatDecimal, parseDecimalRate } from "../src/lib/pricing.ts";

test("decimal rates preserve exact strings", () => {
  assert.deepEqual(parseDecimalRate(" 0001.23000000 ", "input rate"), {
    ok: true,
    value: "0001.23000000",
  });
  assert.deepEqual(parseDecimalRate("0", "cache rate"), { ok: true, value: "0" });
  assert.deepEqual(parseDecimalRate("9999999999.99999999", "output rate"), {
    ok: true,
    value: "9999999999.99999999",
  });
});

test("decimal rates enforce NUMERIC(18,8) lexical bounds", () => {
  for (const value of ["", "1e3", "-1", "+1", "Infinity", "NaN", "12345678901", "1.123456789", ".1", "1."]) {
    assert.equal(parseDecimalRate(value, "rate").ok, false);
  }
  assert.deepEqual(parseDecimalRate("", "rate", { optional: true }), { ok: true, value: null });
});

test("audit numbers retain decimal precision and explicit currency", () => {
  assert.equal(formatDecimal("1234567.000000000000000001"), "1,234,567.000000000000000001");
  assert.equal(formatChargeAmount("0.00000125", "usd"), "0.00000125 USD");
  assert.equal(formatChargeRate("0.00000125", "usd", "token"), "0.00000125 USD/token");
  assert.equal(formatChargeRate("0.25", "USD", "request"), "0.25 USD/request");
});
