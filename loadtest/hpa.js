import http from "k6/http";
import { Counter } from "k6/metrics";

const non2xx = new Counter("non_2xx");

const rate = Number(__ENV.RATE || 300);

const host = __ENV.HOST || "tasks.localhost";
const base = __ENV.BASE || `https://${host}:8443`;

export const options = {
  hosts: { [host]: "127.0.0.1" },
  insecureSkipTLSVerify: true,
  scenarios: {
    warmup: {
      executor: "constant-arrival-rate",
      rate: 10,
      timeUnit: "1s",
      duration: "30s",
      preAllocatedVUs: 10,
      maxVUs: 50,
      tags: { phase: "warmup" },
    },
    load: {
      executor: "constant-arrival-rate",
      startTime: "30s",
      rate,
      timeUnit: "1s",
      duration: __ENV.DURATION || "180s",
      preAllocatedVUs: 100,
      maxVUs: Number(__ENV.MAX_VUS || 1500),
      tags: { phase: "load" },
    },
  },
  thresholds: {
    "http_req_duration{phase:load}": ["p(99)<300"],
    "http_req_failed{phase:load}": ["rate<0.005"],
    "dropped_iterations{scenario:load}": ["count==0"],
    "non_2xx{phase:load}": ["count==0"],
  },
  summaryTrendStats: ["med", "p(95)", "p(99)", "max"],
};

export default function () {
  const res = http.get(`${base}/tasks`, { headers: { Host: host }, timeout: "10s" });
  if (res.status < 200 || res.status >= 300) {
    non2xx.add(1, { status: String(res.status) });
  }
}
