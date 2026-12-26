import assert from "node:assert/strict"
import test from "node:test"
import {collectCharges, reviewWithCharges} from "./vercel_charges.mjs"

const now = new Date("2026-03-01T14:00:00Z")
const meter = {currency: "USD", recordCount: 1, billedCost: 0.41, effectiveCost: 0.2}
const summary = {periodStart: "2026-02-28T08:00:00Z", periodEnd: "2026-03-01T08:00:00Z",
                 recordCount: 1, totalsByCurrency: [meter]}
function connector(options = {}) {
  return async request => {
    assert.deepEqual(request, {from: "2026-03-01T00:00:00.000Z", to: "2026-03-02T00:00:00.000Z", slug: "example"})
    return {structuredContent: {result: {summary, byService: [meter], sample: ["private"], ...options}}}
  }
}

test("keep only reconciled account figures for the actual service period", async () => {
  const result = await collectCharges(connector(), "example", now)
  assert.deepEqual(result, {schema: 1, charges: [{provider: "vercel", currency: "USD",
    start: summary.periodStart, end: summary.periodEnd, observed: "2026-03-01T14:00:00Z",
    billed: 0.41, effective: 0.2}]})
})

test("reject partial, duplicate, inconsistent and future results", async () => {
  for (const options of [{byService: []}, {byService: [meter, meter]},
    {byService: [{...meter, billedCost: 0.1}]}, {summary: {...summary, periodEnd: "2026-03-02T08:00:00Z"}},
    {summary: {...summary, periodStart: "2026-02-28T11:00:00Z"}}]) {
    await assert.rejects(collectCharges(connector(options), "example", now))
  }
})

test("pass only aggregates and keep other readers available after connector failure", async () => {
  const options = {slug: "example", runReview: JSON.parse, now}
  const ok = await reviewWithCharges({...options, listBillingCharges: connector()})
  assert.equal(ok.chargesAvailable, true)
  assert.equal(ok.review.charges.length, 1)
  assert.equal(JSON.stringify(ok).includes("private"), false)
  const gap = await reviewWithCharges({...options, listBillingCharges: async () => { throw Error("private") }})
  assert.deepEqual(gap, {chargesAvailable: false, review: {schema: 1}})
})
