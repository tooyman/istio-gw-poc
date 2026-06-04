/**
 * k6 benchmark script — Istio Gateway API key validation
 *
 * Four scenarios driven by SCENARIO env var:
 *   0 = baseline     (no filter — raw gateway + routing only)
 *   1 = lua-sidecar  (Lua httpCall → key-validator service)
 *   2 = lua-hash     (Lua + pure-Lua SHA256, inline table)
 *   3 = wasm-hash    (WASM + Go crypto/sha256, pluginConfig)
 *
 * Usage (inside cluster via k6-job.yaml):
 *   k6 run --env SCENARIO=0 --env GW_URL=http://... script.js
 *
 * Metrics reported: http_req_duration (p50, p95, p99), reqs/sec, error rate
 */
import http from 'k6/http';
import { check, sleep } from 'k6';
import { Rate, Trend } from 'k6/metrics';

// ── test parameters ──────────────────────────────────────────────────────────

const SCENARIO  = __ENV.SCENARIO  || '0';
const GW_URL    = __ENV.GW_URL    || 'http://poc-gateway-istio.infra.svc.cluster.local';
const VALID_KEY = __ENV.VALID_KEY || 'mbl-prod-a1b2c3';   // mobile-app key

export const options = {
  vus:      10,       // virtual users (concurrent)
  duration: '30s',    // per scenario
  thresholds: {
    http_req_duration: ['p(95)<5000'],   // 5s hard limit (generous for kind)
    http_req_failed:   ['rate<0.01'],    // <1% error rate
  },
  summaryTrendStats: ['min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max', 'count'],
};

// ── scenario descriptions ─────────────────────────────────────────────────────

const SCENARIO_NAMES = {
  '0': 'Baseline (no filter)',
  '1': 'Option 1 — Lua + sidecar',
  '2': 'Option 2 — Lua + SHA256',
  '3': 'Option 3 — WASM + SHA256',
};

// ── setup ─────────────────────────────────────────────────────────────────────

export function setup() {
  console.log(`\n${'='.repeat(56)}`);
  console.log(`  Scenario ${SCENARIO}: ${SCENARIO_NAMES[SCENARIO] || 'unknown'}`);
  console.log(`  Gateway: ${GW_URL}`);
  console.log(`  VUs: ${options.vus}  Duration: ${options.duration}`);
  console.log('='.repeat(56));

  // Warm-up: send a few requests to let Envoy settle before measuring
  for (let i = 0; i < 5; i++) {
    const headers = SCENARIO === '0' ? {} : { 'x-api-key': VALID_KEY };
    http.get(`${GW_URL}/api/payments/get`, { headers });
  }
}

// ── main test loop ────────────────────────────────────────────────────────────

export default function () {
  const headers = {};

  // Scenario 0 (baseline): no x-api-key — filter is absent, gateway routes directly
  // Scenarios 1/2/3: valid key so we measure the happy path (not auth rejection latency)
  if (SCENARIO !== '0') {
    headers['x-api-key'] = VALID_KEY;
  }

  const res = http.get(`${GW_URL}/api/payments/get`, {
    headers,
    tags: { scenario: SCENARIO },
  });

  const expectedStatus = SCENARIO === '0' ? [200, 401] : [200];
  check(res, {
    'status OK':          (r) => expectedStatus.includes(r.status),
    'has x-consumer-id':  (r) => SCENARIO === '0' || r.headers['X-Consumer-Id'] !== undefined,
  });
}

// ── teardown / summary ────────────────────────────────────────────────────────

export function handleSummary(data) {
  const dur  = data.metrics.http_req_duration;
  const rps  = data.metrics.http_reqs.values.rate.toFixed(1);
  const failedMetric = data.metrics.http_req_failed;
  const errs = ((failedMetric && failedMetric.values && failedMetric.values.rate || 0) * 100).toFixed(2);

  const summary = {
    scenario:   SCENARIO,
    name:       SCENARIO_NAMES[SCENARIO] || 'unknown',
    p50_ms:     dur.values['med'].toFixed(2),
    p95_ms:     dur.values['p(95)'].toFixed(2),
    p99_ms:     dur.values['p(99)'].toFixed(2),
    max_ms:     dur.values['max'].toFixed(2),
    rps:        rps,
    error_pct:  errs,
  };

  console.log('\n── Benchmark Result ──');
  console.log(JSON.stringify(summary, null, 2));

  // Write JSON result file for run-benchmark.sh to collect
  return {
    [`/results/scenario-${SCENARIO}.json`]: JSON.stringify(summary, null, 2),
    stdout: `\nScenario ${SCENARIO} complete. p95=${summary.p95_ms}ms  rps=${rps}\n`,
  };
}
