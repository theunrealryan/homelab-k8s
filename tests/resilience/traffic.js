import http from "k6/http";
import { Counter } from "k6/metrics";

const base = __ENV.BASE || "http://127.0.0.1:8080";
const host = __ENV.HOST || "tasks.dev.localhost";
const allow503 = __ENV.ALLOW_503 === "1";
const timeout = __ENV.TIMEOUT || "5s";
const prefix = __ENV.PREFIX || "resilience";
const maxDuration = __ENV.MAX_DURATION_MS;
const maxLogged = 20;

const codes = [0, 200, 201, 400, 404, 429, 500, 502, 503, 504];
const byStatus = {};
for (const code of codes) {
  byStatus[code] = new Counter(`status_${code}`);
}
const other = new Counter("status_other");
const failed = new Counter("failed_requests");

export const options = {
  scenarios: {
    traffic: {
      executor: "constant-arrival-rate",
      rate: Number(__ENV.RATE || 20),
      timeUnit: "1s",
      duration: __ENV.DURATION || "60s",
      preAllocatedVUs: 20,
      maxVUs: 100,
    },
  },
  thresholds: {
    failed_requests: ["count==0"],
    ...(allow503 ? {} : { dropped_iterations: ["count==0"] }),
    ...(maxDuration ? { http_req_duration: [`max<${maxDuration}`] } : {}),
  },
  summaryTrendStats: ["med", "p(95)", "p(99)", "max"],
};

export function setup() {
  for (const code of codes) {
    byStatus[code].add(0);
  }
  other.add(0);
  failed.add(0);
}

const params = {
  headers: { Host: host, "Content-Type": "application/json" },
  timeout,
};

let logged = 0;

function record(step, res, expected) {
  (byStatus[res.status] || other).add(1);
  const ok = expected.includes(res.status) || (allow503 && res.status === 503);
  if (!ok) {
    failed.add(1);
    if (logged < maxLogged) {
      logged += 1;
      console.log(`${new Date().toISOString()} ${step} -> ${res.status} ${res.error || ""}`);
    }
  }
}

export default function () {
  const title = `${prefix}-${__VU}-${__ITER}`;
  const created = http.post(`${base}/tasks`, JSON.stringify({ title }), params);
  record("POST /tasks", created, [201]);
  if (created.status !== 201) {
    return;
  }
  record("GET /tasks", http.get(`${base}/tasks`, params), [200]);
  const id = created.json("id");
  record("PUT /tasks/{id}", http.put(`${base}/tasks/${id}`, JSON.stringify({ done: true }), params), [200]);
  record("DELETE /tasks/{id}", http.del(`${base}/tasks/${id}`, null, params), [200]);
}
