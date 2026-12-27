import exec from "k6/execution";
import http from "k6/http";

const { OP, RATE, SECONDS = "60", BASES = "http://127.0.0.1:18080", VUS = "100" } = __ENV;

const paths = {
  empty: "/tasks?after=9223372036854775807",
  page: "/tasks",
  page100: "/tasks?limit=100",
  create: "/tasks",
};
const bases = BASES.split(",");
const params = { headers: { "Content-Type": "application/json" }, timeout: "5s" };
const body = JSON.stringify({ title: "x".repeat(60) });

export const options = {
  scenarios: {
    step: {
      executor: "constant-arrival-rate",
      rate: Number(RATE),
      timeUnit: "1s",
      duration: `${SECONDS}s`,
      preAllocatedVUs: Number(VUS),
      maxVUs: Number(VUS),
    },
  },
  summaryTrendStats: ["med", "p(95)", "p(99)", "max"],
};

export default function () {
  const url = bases[exec.scenario.iterationInTest % bases.length] + paths[OP];
  if (OP === "create") {
    http.post(url, body, params);
  } else {
    http.get(url, params);
  }
}

export function handleSummary({ metrics }) {
  const latency = metrics.http_req_duration.values;
  const row = [
    metrics.http_reqs.values.count,
    metrics.dropped_iterations?.values.count ?? 0,
    metrics.http_req_failed.values.rate,
    latency.med,
    latency["p(95)"],
    latency["p(99)"],
  ];
  return { stdout: row.join(",") };
}
