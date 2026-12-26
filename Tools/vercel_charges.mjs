// Pass the approved billing connector as a function. Never forward projects or samples.
export async function collectCharges(listBillingCharges, slug, now = new Date()) {
  const day = 86400000
  const from = new Date(Math.floor(now.getTime() / day) * day)
  const to = new Date(+from + day)
  const response = await listBillingCharges({slug, from: from.toISOString(), to: to.toISOString()})
  if (response.isError) throw Error("Billing reader unavailable")
  const data = response.structuredContent ?? JSON.parse(response.content[0].text)
  const {summary, byService} = data.result
  const start = Date.parse(summary.periodStart)
  const end = Date.parse(summary.periodEnd)
  const totals = summary.totalsByCurrency
  if (!(start < end && end <= now && now - end < day && end - start === day &&
        Array.isArray(totals) && totals.length && Array.isArray(byService) &&
        new Set(totals.map(t => t.currency)).size === totals.length &&
        totals.reduce((sum, t) => sum + t.recordCount, 0) === summary.recordCount &&
        byService.every(row => totals.some(t => t.currency === row.currency)))) {
    throw Error("Unverified charge window")
  }
  const stamp = date => date.toISOString().replace(/\.\d{3}Z$/, "Z")
  const charges = totals.map(t => {
    const rows = byService.filter(r => r.currency === t.currency)
    const matches = key => Number.isFinite(t[key]) && rows.every(r => Number.isFinite(r[key])) &&
      Math.abs(rows.reduce((sum, r) => sum + r[key], 0) - t[key]) < 1e-7
    if (!/^[A-Z]{3}$/.test(t.currency) || !Number.isSafeInteger(t.recordCount) || t.recordCount < 1 ||
        !matches("recordCount") || !matches("billedCost") || !matches("effectiveCost")) {
      throw Error("Unreconciled charges")
    }
    return {provider: "vercel", currency: t.currency, start: stamp(new Date(start)), end: stamp(new Date(end)),
            observed: stamp(now), billed: t.billedCost, effective: t.effectiveCost}
  })
  return {schema: 1, charges}
}

// A connector host supplies both capabilities. The launcher receives aggregates only.
export async function reviewWithCharges({listBillingCharges, slug, runReview, now}) {
  let evidence
  try {
    evidence = await collectCharges(listBillingCharges, slug, now)
  } catch {
    return {chargesAvailable: false, review: await runReview(JSON.stringify({schema: 1}))}
  }
  return {chargesAvailable: true, review: await runReview(JSON.stringify(evidence))}
}
