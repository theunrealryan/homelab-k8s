import http from "k6/http";
import { Counter } from "k6/metrics";

const non2xx = new Counter("non_2xx");

const host = __ENV.HOST || "tasks.dev.localhost";
const base = __ENV.BASE || `https://${host}:8443`;

export const options = {
  hosts: { [host]: "127.0.0.1" },
  insecureSkipTLSVerify: true,
  scenarios: {
    traffic: {
      executor: "constant-arrival-rate",
      rate: Number(__ENV.RATE || 50),
      timeUnit: "1s",
      duration: __ENV.DURATION || "75s",
      preAllocatedVUs: 20,
      maxVUs: 200,
    },
  },
  summaryTrendStats: ["med", "p(95)", "p(99)", "max"],
};

export default function () {
  const res = http.get(`${base}/tasks`, { headers: { Host: host }, timeout: "5s" });
  if (res.status < 200 || res.status >= 300) {
    non2xx.add(1, { status: String(res.status) });
  }
}
