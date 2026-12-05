// k6 run -e BASE_URL=http://localhost:8080 -e PEAK=1500 loadtest/k6.js
// Workload = SIS #3 mix: 70% GET counts, 3% like, 1% unlike, 26% view; hot items get most traffic.
import http from 'k6/http';
import { check } from 'k6';

const BASE = __ENV.BASE_URL || 'http://localhost:8000';
const ITEMS = parseInt(__ENV.ITEMS || '100000');
const PEAK = parseInt(__ENV.PEAK || '1500');   // requests/s at the plateau

export const options = {
  scenarios: {
    mixed: {
      executor: 'ramping-arrival-rate',          // open model: fixed RPS, latency does not throttle the load
      startRate: 100, timeUnit: '1s', preAllocatedVUs: 200, maxVUs: 2000,
      stages: [
        { target: Math.round(PEAK / 4), duration: '1m' },  // warm-up
        { target: PEAK, duration: '2m' },                  // ramp: should trigger the HPA
        { target: PEAK, duration: '3m' },                  // plateau
        { target: 100, duration: '1m' },
      ],
    },
  },
  thresholds: {
    http_req_failed: ['rate<0.01'],
    'http_req_duration{kind:read}': ['p(95)<100'],
    'http_req_duration{kind:write}': ['p(95)<200'],
  },
};

// Skewed like SIS #3's Zipf(1.1): u^3 piles most requests onto the lowest ids.
const item = () => 1 + Math.floor(ITEMS * Math.pow(Math.random(), 3)) % ITEMS;
const user = () => 1 + Math.floor(Math.random() * 2000000);
const OK_WRITE = http.expectedStatuses(202, 204);

export default function () {
  const x = Math.random(), i = item();
  if (x < 0.70) {
    const r = http.get(`${BASE}/items/${i}/counts`, { tags: { kind: 'read' } });
    check(r, { 'counts 200': (r) => r.status === 200 });
  } else {
    let r;
    const p = { tags: { kind: 'write' }, responseCallback: OK_WRITE };
    if (x < 0.73) r = http.put(`${BASE}/items/${i}/like?user_id=${user()}`, null, p);
    else if (x < 0.74) r = http.del(`${BASE}/items/${i}/like?user_id=${user()}`, null, p);
    else r = http.post(`${BASE}/items/${i}/view?user_id=${user()}`, null, p);
    check(r, { 'write accepted': (r) => r.status === 202 || r.status === 204 });
  }
}
