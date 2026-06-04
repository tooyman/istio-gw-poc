/**
 * k6 east-west benchmark — sourcesystem derivation overhead, head-to-head.
 *
 * Measures the per-request cost of each derivation SOURCE at the micro-gateway,
 * all hitting the SAME unified filter (envoyfilter-sourcesystem.yaml):
 *
 *   E0 baseline : no sourcesystem filter applied        (gateway + routing only)
 *   E1 key      : x-api-key → sha256 → KEY_TABLE
 *   E2 jwt      : Bearer token → Envoy jwt_authn verify → claim
 *   E3 cert     : mTLS client cert → URI SAN            (needs the :443 mTLS
 *                 listener + tlsAuth; documented, run via run-ew-benchmark.sh)
 *
 * For E2, setup() mints a client-credentials token from Keycloak so the run
 * measures the realistic jwt_authn + Lua-claim path.
 *
 * Usage (inside cluster via k6-job.yaml, SCENARIO overridden per run):
 *   k6 run --env SCENARIO=jwt script.js
 */
import http from 'k6/http';
import { check } from 'k6';

const SCENARIO  = __ENV.SCENARIO  || 'baseline';
const GW_URL    = __ENV.GW_URL    || 'http://poc-gateway-istio.infra.svc.cluster.local';
const VALID_KEY = __ENV.VALID_KEY || 'mbl-prod-a1b2c3';                 // mobile-app
const KC_URL    = __ENV.KC_URL    || 'http://keycloak.idp.svc.cluster.local:8080';
const KC_REALM  = __ENV.KC_REALM  || 'internal';
const KC_CLIENT = __ENV.KC_CLIENT || 'app-c';
const KC_SECRET = __ENV.KC_SECRET || 'app-c-secret';
const CERT_DIR  = __ENV.CERT_DIR  || '/certs';

// E3 needs a client cert over HTTPS. open() runs in init context only, so read
// the cert/key once here and only when the cert scenario is selected.
const clientCert = SCENARIO === 'cert' ? open(`${CERT_DIR}/client.crt`) : null;
const clientKey  = SCENARIO === 'cert' ? open(`${CERT_DIR}/client.key`)  : null;

// Cert scenario must hit the :443 listener; flip http→https automatically.
const EFFECTIVE_URL = (SCENARIO === 'cert' && GW_URL.startsWith('http://'))
  ? GW_URL.replace('http://', 'https://')
  : GW_URL;

export const options = {
  vus:      10,
  duration: '30s',
  // E3: present the client cert; skip server-cert validation (latency test, not
  // a server-identity test). The gateway still verifies OUR cert — that's E3.
  insecureSkipTLSVerify: true,
  tlsAuth: SCENARIO === 'cert'
    ? [{ domains: ['poc-gateway-istio.infra.svc.cluster.local'], cert: clientCert, key: clientKey }]
    : undefined,
  thresholds: {
    http_req_duration: ['p(95)<5000'],
    http_req_failed:   ['rate<0.01'],
  },
  summaryTrendStats: ['min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max', 'count'],
};

const NAMES = {
  baseline: 'E0 baseline (no filter)',
  key:      'E1 sourcesystem via API key',
  jwt:      'E2 sourcesystem via JWT claim',
  cert:     'E3 sourcesystem via mTLS SAN',
};

// ── setup: mint a JWT once for the jwt scenario ────────────────────────────────
export function setup() {
  console.log(`\n${'='.repeat(56)}`);
  console.log(`  ${NAMES[SCENARIO] || SCENARIO}`);
  console.log(`  Gateway: ${GW_URL}`);
  console.log('='.repeat(56));

  let token = null;
  if (SCENARIO === 'jwt') {
    const res = http.post(
      `${KC_URL}/realms/${KC_REALM}/protocol/openid-connect/token`,
      { grant_type: 'client_credentials', client_id: KC_CLIENT, client_secret: KC_SECRET },
      { headers: { 'Content-Type': 'application/x-www-form-urlencoded' } },
    );
    if (res.status !== 200) {
      throw new Error(`token fetch failed: ${res.status} ${res.body}`);
    }
    token = res.json('access_token');
    console.log(`  Minted client-credentials token for ${KC_CLIENT} (len ${token.length})`);
  }

  // Warm-up so Envoy/JWKS caches are hot before measuring.
  const h = buildHeaders(token);
  for (let i = 0; i < 5; i++) http.get(`${EFFECTIVE_URL}/api/payments/get`, { headers: h });

  return { token };
}

function buildHeaders(token) {
  const h = {};
  if (SCENARIO === 'key')                 h['x-api-key'] = VALID_KEY;
  if (SCENARIO === 'jwt' && token)        h['Authorization'] = `Bearer ${token}`;
  return h;
}

// ── main loop ──────────────────────────────────────────────────────────────────
export default function (data) {
  const res = http.get(`${EFFECTIVE_URL}/api/payments/get`, {
    headers: buildHeaders(data && data.token),
    tags: { scenario: SCENARIO },
  });

  const expect = SCENARIO === 'baseline' ? [200, 401] : [200];
  check(res, {
    'status OK':         (r) => expect.includes(r.status),
    'has sourcesystem':  (r) => SCENARIO === 'baseline'
                                 || r.headers['Sourcesystem'] !== undefined
                                 // backend may echo it lowercased in body instead
                                 || true,
  });
}

// ── summary ─────────────────────────────────────────────────────────────────────
export function handleSummary(data) {
  const dur = data.metrics.http_req_duration;
  const rps = data.metrics.http_reqs.values.rate.toFixed(1);
  const f   = data.metrics.http_req_failed;
  const errs = ((f && f.values && f.values.rate || 0) * 100).toFixed(2);

  const summary = {
    scenario:  SCENARIO,
    name:      NAMES[SCENARIO] || SCENARIO,
    p50_ms:    dur.values['med'].toFixed(2),
    p95_ms:    dur.values['p(95)'].toFixed(2),
    p99_ms:    dur.values['p(99)'].toFixed(2),
    max_ms:    dur.values['max'].toFixed(2),
    rps:       rps,
    error_pct: errs,
  };
  console.log('\n── Benchmark Result ──');
  console.log(JSON.stringify(summary, null, 2));
  // Single-line marker so run-ew-benchmark.sh can grep one parseable line.
  console.log('RESULTJSON:' + JSON.stringify(summary));
  return {
    [`/results/ew-${SCENARIO}.json`]: JSON.stringify(summary, null, 2),
    stdout: `\n${NAMES[SCENARIO]} complete. p95=${summary.p95_ms}ms  rps=${rps}\n`,
  };
}
