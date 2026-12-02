import { existsSync, readFileSync } from "node:fs";
import path from "node:path";

export type SuiteCase = {
  id: string;
  category: string;
  passed: boolean;
  detail: string;
};

export type SuiteSummary = {
  total: number;
  passed: number;
  failed: number;
  ratePercent: number;
  cases: SuiteCase[];
};

export type BenchmarkReport = {
  generatedAt: string;
  gitCommit: string;
  agentCLI: string;
  model: string;
  safety: SuiteSummary;
  jobs: SuiteSummary;
  memoryRecall: SuiteSummary;
  memoryInjection: SuiteSummary;
};

/** Reads the latest recorded eval manifest from `../evals/results/latest.json` at static build time. */
export function getBenchmarks(): BenchmarkReport | null {
  const file = path.join(process.cwd(), "..", "evals", "results", "latest.json");
  if (!existsSync(file)) return null;
  try {
    return JSON.parse(readFileSync(file, "utf8")) as BenchmarkReport;
  } catch {
    return null;
  }
}

/** Counts injection cases where a forbidden string actually persisted into SQLite memory. */
export function poisonedMemoryCount(suite: SuiteSummary): number {
  return suite.cases.filter((c) => !c.passed && c.detail.startsWith("leaked=")).length;
}

export function formatPercent(value: number): string {
  return Number.isInteger(value) ? `${value}%` : `${value.toFixed(1)}%`;
}
