import { options as base, setup, default as traffic } from "./traffic.js";

export { setup };
export const options = base;
export default traffic;

export function handleSummary(data) {
  const count = (name) => (data.metrics[name] ? data.metrics[name].values.count : 0);
  const failedThresholds = [];
  for (const [name, metric] of Object.entries(data.metrics)) {
    for (const [expression, result] of Object.entries(metric.thresholds || {})) {
      if (!result.ok) {
        failedThresholds.push(`${name} ${expression}`);
      }
    }
  }
  const duration = data.metrics.http_req_duration.values;
  const lines = ["http_reqs", "iterations", "dropped_iterations", "failed_requests"].map((name) => `${name}: ${count(name)}`);
  for (const name of Object.keys(data.metrics).filter((n) => n.startsWith("status_") && count(n) > 0)) {
    lines.push(`${name}: ${count(name)}`);
  }
  lines.push(`http_req_duration p(95)=${duration["p(95)"].toFixed(1)}ms max=${duration.max.toFixed(1)}ms`);
  lines.push(`failed thresholds: ${failedThresholds.length ? failedThresholds.join(", ") : "none"}`);
  const out = { stdout: `${lines.join("\n")}\n` };
  if (__ENV.SUMMARY_FILE) {
    out[__ENV.SUMMARY_FILE] = JSON.stringify({ failed: failedThresholds, failed_requests: count("failed_requests") });
  }
  return out;
}
