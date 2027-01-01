#!/usr/bin/env bun
// Tests .github/workflows/ci.yml without GitHub: what each job may do and what it runs on, and
// which jobs run for a pull request, a new release, a retry and when something fails.
//
//   scripts/test-workflow.ts                   runs the tests
//   scripts/test-workflow.ts <job> <step>      prints what this step runs, for other tests
import { YAML } from "bun";
import { join } from "node:path";

type Step = { name?: string; id?: string; if?: string; uses?: string; run?: string; env?: Record<string, string>; with?: Record<string, unknown> };
type Job = {
  needs?: string | string[];
  if?: string;
  environment?: string;
  "runs-on": string;
  permissions?: Record<string, string>;
  env?: Record<string, string>;
  outputs?: Record<string, string>;
  strategy?: { matrix: { include: Record<string, string>[] } };
  steps: Step[];
};

const text = await Bun.file(join(import.meta.dir, "../.github/workflows/ci.yml")).text();
const workflow = YAML.parse(text) as { permissions: unknown; concurrency: Record<string, string>; env: Record<string, string>; jobs: Record<string, Job> };
const jobs = workflow.jobs;

const [jobName, stepName] = process.argv.slice(2);
if (jobName) {
  const run = jobs[jobName]?.steps.find((step) => step.name === stepName)?.run;
  if (!run) throw new Error(`${jobName} has no step "${stepName}" that runs something`);
  process.stdout.write(run);
  process.exit();
}

function check(what: string, actual: unknown, expected: unknown) {
  if (Bun.deepEquals(actual, expected, true)) return;
  console.error(`FAILED  ${what}: expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
  process.exit(1);
}
const needs = (name: string) => [jobs[name].needs ?? []].flat();
const named = (test: (job: Job, name: string) => boolean) => Object.keys(jobs).filter((name) => test(jobs[name], name));
const uses = (job: Job, action: string) => job.steps.filter((step) => step.uses?.startsWith(`${action}@`));

// What each job may do.
const tests = ["worker", "test", "server"];
const releases = named((_, name) => !tests.includes(name));
const isMac = (runner: string) => runner === "blacksmith-6vcpu-macos-latest";
check("the runners of the tests", jobs.test.strategy!.matrix.include.map(({ part, runner }) => [part, runner]), [
  ["linux", "ubuntu-latest"],
  ["mac", "blacksmith-6vcpu-macos-latest"],
]);
check("the other jobs on Macs", named((job) => isMac(job["runs-on"])), ["build", "sign", "verify", "feed"]);
check("the jobs on Linux", named((job) => job["runs-on"] === "ubuntu-latest"), ["worker", "server", "version", "release", "prepare", "publish"]);
check("the permissions", workflow.permissions, { contents: "read" });
check("the jobs with other permissions", named((job) => job.permissions !== undefined), ["test", "release"]);
check("the permissions of the tests", jobs.test.permissions, { actions: "read", contents: "read" });
check("the permissions of the release", jobs.release.permissions, { contents: "write" });
check("the jobs in `signing`", named((job) => job.environment === "signing"), ["sign"]);
check("the jobs in `release`", named((job) => job.environment === "release"), ["prepare", "feed", "publish"]);
check("the jobs in an environment", named((job) => job.environment !== undefined), ["sign", "prepare", "feed", "publish"]);
check("the concurrency", workflow.concurrency, {
  group: "${{ github.event_name == 'push' && 'main' || format('pull-request-{0}', github.event.number) }}",
  "cancel-in-progress": "${{ github.event_name == 'pull_request' }}",
});

// Secrets are only in the `env` of the steps that need them.
const secrets: Record<string, string[]> = {};
for (const [name, { steps, ...rest }] of Object.entries(jobs)) {
  check(`secrets for all of ${name}`, JSON.stringify(rest).includes("secrets."), false);
  for (const { env = {}, ...step } of steps) {
    check(`secrets in a command of ${name}`, JSON.stringify(step).includes("secrets."), false);
    const given = Object.values(env).flatMap((value) => /^\$\{\{ secrets\.(\w+) \}\}$/.exec(value)?.[1] ?? []);
    const other = Object.values(env).filter((value) => value.includes("secrets.") && !/^\$\{\{ secrets\.\w+( != '')? \}\}$/.test(value));
    check(`secrets used in another way in ${name}`, other, []);
    if (given.length) secrets[`${name}: ${step.name}`] = given;
  }
}
check("secrets for all jobs", JSON.stringify(workflow.env).includes("secrets."), false);
const cloudflare = ["CLOUDFLARE_API_TOKEN", "CLOUDFLARE_ACCOUNT_ID"];
check("the steps with secrets", secrets, {
  "sign: Sign, notarize, staple and verify both downloads": ["DEVELOPER_ID_P12", "P12_PASSWORD", "NOTARY_PRIVATE_KEY", "NOTARY_KEY_ID", "NOTARY_ISSUER"],
  "feed: Sign the update": ["SPARKLE_PRIVATE_KEY"],
  "publish: Apply pending D1 migrations": cloudflare,
  "publish: Deploy": cloudflare,
});

for (const [, action, version] of text.matchAll(/uses: ([^@\s]+)@(\S+)/g)) {
  check(`${action} is pinned to a commit`, /^[0-9a-f]{40}$/.test(version), true);
}
for (const name of Object.keys(jobs)) {
  for (const step of uses(jobs[name], "actions/checkout")) check(`${name} keeps no token`, step.with?.["persist-credentials"], false);
}
for (const name of releases) {
  const job = jobs[name];
  check(`caches in ${name}`, [...uses(job, "actions/cache"), ...uses(job, "Swatinem/rust-cache")], []);
  for (const step of uses(job, "oven-sh/setup-bun")) check(`bun's cache in ${name}`, step.with?.["no-cache"], true);
  for (const step of uses(job, "actions/setup-node")) check(`Node's cache in ${name}`, step.with?.["package-manager-cache"], false);
}

// Who makes and who gets each artifact. What the tests use never gets into a release.
const artifacts = (action: string) =>
  Object.keys(jobs).flatMap((name) => uses(jobs[name], `actions/${action}-artifact`).map((step) => `${name}: ${step.with?.name}`));
check("the artifacts made", artifacts("upload"), ["worker: test-worker", "build: compiled", "sign: app", "prepare: downloads", "feed: feed"]);
check("the artifacts used", artifacts("download"), [
  "test: test-worker", "server: test-worker", "sign: compiled", "verify: app", "release: app", "feed: downloads", "publish: downloads", "publish: feed",
]);

// Linux uses only what a Mac has verified, as it says in a job output.
const step = (job: string, name: string) => jobs[job].steps.find((step) => step.name === name)!;
for (const [job, name] of [["verify", "Verify the downloads"], ["feed", "Verify the downloads"]]) {
  check(`the output of ${job}`, jobs[job].outputs, { verified: "${{ steps.verify.outputs.verified }}" });
  check(`the id in ${job}`, step(job, name).id, "verify");
  const { run = "" } = step(job, name);
  check(`${job} verifies before it says so`, run.indexOf("verify-downloads.sh") >= 0 && run.indexOf("verify-downloads.sh") < run.indexOf("verified="), true);
}
check("what the release takes", step("release", "Release on GitHub").env!.ROLLTOP_VERIFIED, "${{ needs.verify.outputs.verified }}");
check("what the feed takes", step("feed", "Verify the downloads").env!.FILES, "${{ needs.prepare.outputs.files }}");
check("what the page takes", step("publish", "Build the Worker and the download page").env!.ROLLTOP_VERIFIED, "${{ needs.feed.outputs.verified }}");
check("who may say what is verified", text.match(/ROLLTOP_VERIFIED/g)!.length, 2);
// The build before it takes minutes, so the live version has to be checked last.
check("the end of publish", jobs.publish.steps.slice(-4).map(({ name }) => name), [
  "Build the Worker and the download page", "Apply pending D1 migrations", "Check the live version again", "Deploy",
]);
check("the last check", step("publish", "Check the live version again").run, 'scripts/check-version.sh "$VERSION" "$FEED_URL" "build/Rolltop-$VERSION.zip"');
check("the deploy", step("publish", "Deploy").run, "bunx cf deploy --prebuilt --no-provision");

// Which jobs run. Like GitHub, for the few things that the conditions in ci.yml use.
type Result = "success" | "failure" | "cancelled" | "skipped";
type Case = {
  event?: string; ref?: string; repository?: string; paused?: boolean; cancelled?: boolean;
  state?: "new" | "released" | "superseded"; released?: string; ready?: string;
  /** How a job ends, if it runs. Otherwise it succeeds. */
  ends?: Record<string, Result>;
};

function run(what: Case): string {
  const results: Record<string, Result> = {};
  const outputs: Record<string, Record<string, string>> = {
    version: { state: what.state ?? "new", version: "1.2.3" },
    release: { released: what.released ?? "true" },
    prepare: { ready: what.ready ?? "true" },
  };
  const before = (name: string): string[] => needs(name).flatMap((other) => [other, ...before(other)]);
  // A job comes after those that it needs, in the file too.
  for (const [name, job] of Object.entries(jobs)) {
    const needed = Object.fromEntries(needs(name).map((other) => {
      if (!results[other]) throw new Error(`${name} needs ${other}, which comes after it`);
      const given = results[other] === "success" ? outputs[other] ?? {} : {};
      return [other, { result: results[other], outputs: new Proxy(given, { get: (all, key) => all[key as string] ?? "" }) }];
    }));
    const success = () => !what.cancelled && before(name).every((other) => results[other] === "success");
    const condition = job.if ?? "success()";
    for (const [, other] of condition.matchAll(/needs\.(\w+)/g)) {
      if (!needs(name).includes(other)) throw new Error(`${name} reads ${other}, but doesn't need it`);
    }
    // Without one of these, GitHub adds success().
    const complete = /\b(success|failure|cancelled|always)\(\)/.test(condition) ? condition : `success() && (${condition})`;
    const github = { event_name: what.event ?? "push", ref: what.ref ?? "refs/heads/main", repository: what.repository ?? "rplaurie/rolltop" };
    const runs = new Function("github", "vars", "needs", "success", "cancelled", `return ${complete}`)(
      github, { RELEASES: what.paused ? "paused" : "" }, needed, success, () => what.cancelled ?? false,
    );
    results[name] = runs ? what.ends?.[name] ?? "success" : "skipped";
  }
  return Object.keys(results).filter((name) => results[name] !== "skipped").join(" ");
}

const all = "worker test server version build sign verify release prepare feed publish";
const tested = "worker test server";
const cases: [string, Case, string][] = [
  ["a pull request", { event: "pull_request", ref: "refs/pull/1/merge" }, tested],
  ["a push while releases are paused", { paused: true }, tested],
  ["a push to a copy of the repository", { repository: "someone/rolltop" }, tested],
  ["a new release", {}, all],
  ["a retry of a version with a tag", { state: "released" }, `${tested} version release prepare feed publish`],
  ["a commit in a newer release", { state: "superseded" }, `${tested} version`],
  ["a commit whose workflows have changed since", { released: "false" }, `${tested} version build sign verify release`],
  ["publishing that isn't set up", { ready: "false" }, `${tested} version build sign verify release prepare`],
  ["a Worker that doesn't build", { ends: { worker: "failure", test: "failure" } }, "worker test version build"],
  ["a feed that can't be read", { ends: { version: "failure" } }, `${tested} version`],
  ["a run that is cancelled", { cancelled: true }, ""],
];
// Nothing goes on after any job that fails or is cancelled, whether the version is new or not.
for (const state of ["new", "released"] as const) {
  const usual = run({ state }).split(" ");
  for (const result of ["failure", "cancelled"] as const) {
    for (const name of usual) {
      const ran = run({ state, ends: { [name]: result } }).split(" ");
      const after = usual.filter((other) => {
        const on = (job: string): boolean => needs(job).some((need) => need === name || on(need));
        return on(other);
      });
      check(`${name} ends with ${result} and the version is ${state}`, ran, usual.filter((other) => !after.includes(other)));
    }
  }
}
for (const [what, input, expected] of cases) check(what, run(input), expected);

console.log("ok      the workflow");
