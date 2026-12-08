import http from "k6/http";

export const options = {
  scenarios: {
    traffic: {
      executor: "constant-arrival-rate",
      rate: Number(__ENV.RATE || 50),
      timeUnit: "1s",
      duration: __ENV.DURATION || "30s",
      preAllocatedVUs: 20,
      maxVUs: 100,
    },
  },
  thresholds: {
    http_req_failed: ["rate<0.01"],
    dropped_iterations: ["count==0"],
  },
  summaryTrendStats: ["med", "p(95)", "p(99)", "max"],
};

const base = __ENV.BASE || "http://127.0.0.1:8080";
const host = __ENV.HOST || "tasks.dev.localhost";

export default function () {
  http.get(`${base}/tasks`, { headers: { Host: host }, timeout: "5s" });
}
