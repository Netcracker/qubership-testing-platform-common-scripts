/* global require, process, __dirname */

// Unit tests for the pure helpers of tools/bruno-to-allure.js and for convertBrunoReport through
// its real interface: a Bruno JSON report file in, Allure result files in a temporary directory
// out. The sequential start-time layout is asserted by deltas and order, never by absolute
// wall-clock values.

const { describe, it, after } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const {
  convertBrunoReport,
  isEnvironmentOrMetaFile,
  mapBrunoStatus,
  parseBrunoAllureLabels,
  parseBrunoResults,
  parseBrunoTags,
  toAllureLabels
} = require(path.join(__dirname, "..", "..", "tools", "bruno-to-allure.js"));

const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), "bruno-allure-tests-"));
after(() => fs.rmSync(tempRoot, { recursive: true, force: true }));

function makeCaseDir() {
  return fs.mkdtempSync(path.join(tempRoot, "case-"));
}

function writeReport(dir, report) {
  const reportPath = path.join(dir, "bruno-report.json");
  fs.writeFileSync(reportPath, JSON.stringify(report), "utf8");
  return reportPath;
}

function convert(dir, report, collectionName = "my-collection", collectionDir) {
  const reportPath = writeReport(dir, report);
  const count = convertBrunoReport(reportPath, dir, collectionName, collectionDir);
  const results = fs.readdirSync(dir)
    .filter(name => name.endsWith("-result.json"))
    .map(name => JSON.parse(fs.readFileSync(path.join(dir, name), "utf8")))
    .sort((a, b) => a.start - b.start);
  return { count, results };
}

function brunoEntry(overrides = {}) {
  return {
    name: "request one",
    path: "api/request-one",
    status: "pass",
    request: { method: "POST", url: "https://api.example.com/v1/users" },
    response: { status: 200, responseTime: 100, data: "{\"ok\":true}" },
    testResults: [],
    ...overrides
  };
}

function label(result, name) {
  return result.labels.find(item => item.name === name);
}

function setEnv(t, name, value) {
  const original = process.env[name];
  process.env[name] = value;
  t.after(() => {
    if (original === undefined) {
      delete process.env[name];
    } else {
      process.env[name] = original;
    }
  });
}

function assertStrictlyIncreasing(values) {
  for (let i = 1; i < values.length; i++) {
    assert.ok(
      values[i] > values[i - 1],
      `start ${i} (${values[i]}) must be greater than start ${i - 1} (${values[i - 1]})`
    );
  }
}

describe("sequential start-time layout", () => {
  // The slot is runDuration converted to milliseconds, plus one. The extra millisecond keeps
  // consecutive start times strictly apart even when a slot rounds to zero, which is what makes
  // Allure pick the last retry.
  it("spaces timestamp-less requests by runDuration in milliseconds, not by responseTime", () => {
    const dir = makeCaseDir();
    const { results } = convert(dir, [
      brunoEntry({ runDuration: 5.25 }),
      brunoEntry({ response: { status: 200, responseTime: 200 } })
    ]);

    assertStrictlyIncreasing(results.map(result => result.start));
    assert.equal(results[1].start - results[0].start, 5251);
    // Step duration stays the response time even when the slot is the whole run.
    assert.equal(results[0].stop - results[0].start, 100);
  });

  it("falls back to responseTime when runDuration is absent", () => {
    const dir = makeCaseDir();
    const { results } = convert(dir, [
      brunoEntry(),
      brunoEntry({ response: { status: 200, responseTime: 200 } })
    ]);

    assertStrictlyIncreasing(results.map(result => result.start));
    assert.equal(results[1].start - results[0].start, 101);
  });

  it("falls back to responseTime when runDuration is not a number", () => {
    const dir = makeCaseDir();
    const { results } = convert(dir, [
      brunoEntry({ runDuration: "2" }),
      brunoEntry({ response: { status: 200, responseTime: 200 } })
    ]);

    assertStrictlyIncreasing(results.map(result => result.start));
    assert.equal(results[1].start - results[0].start, 101);
  });

  it("keeps start times strictly increasing when runDuration is zero", () => {
    const dir = makeCaseDir();
    const { results } = convert(dir, [
      brunoEntry({ runDuration: 0, response: undefined }),
      brunoEntry({ runDuration: 0, response: undefined })
    ]);

    assertStrictlyIncreasing(results.map(result => result.start));
    assert.equal(results[1].start - results[0].start, 1);
  });

  it("uses the report timestamp when the entry has one", () => {
    const dir = makeCaseDir();
    const { results } = convert(dir, [
      brunoEntry({ timestamp: "2026-12-30T10:00:00.000Z", response: { status: 200, responseTime: 150 } })
    ]);

    assert.equal(results[0].start, Date.parse("2026-12-30T10:00:00.000Z"));
    assert.equal(results[0].stop - results[0].start, 150);
  });

  it("rounds a runDuration with fractional milliseconds up to the ceiling", () => {
    const dir = makeCaseDir();
    const { results } = convert(dir, [
      brunoEntry({ runDuration: 5.2515 }),
      brunoEntry({ response: { status: 200, responseTime: 200 } })
    ]);

    assertStrictlyIncreasing(results.map(result => result.start));
    // 5251.5 ms rounds up to a 5252 ms slot, plus one.
    assert.equal(results[1].start - results[0].start, 5253);
  });

  it("gives retries the same historyId and strictly increasing start times", () => {
    const dir = makeCaseDir();
    const { results } = convert(dir, [
      brunoEntry({
        name: "login",
        path: "api/login",
        testResults: [{ status: "fail", description: "status is 200", error: "expected 200 received 500" }]
      }),
      brunoEntry({ name: "login", path: "api/login" })
    ]);

    assertStrictlyIncreasing(results.map(result => result.start));
    assert.equal(results[0].status, "failed");
    assert.equal(results[1].status, "passed");
    assert.equal(results[0].historyId, "82d287b1a206a3e0191b462b1515aa5f");
    assert.equal(results[1].historyId, results[0].historyId);
  });
});

describe("report formats", () => {
  it("flattens the results blocks of a bruno run report", () => {
    const dir = makeCaseDir();
    const { count, results } = convert(dir, [
      { results: [brunoEntry()] },
      { results: [brunoEntry({ name: "request two" }), brunoEntry({ name: "request three" })] }
    ]);

    assert.equal(count, 3);
    assert.equal(results.length, 3);
  });

  it("reads a flat array report", () => {
    const dir = makeCaseDir();
    const { count } = convert(dir, [brunoEntry()]);

    assert.equal(count, 1);
  });

  it("rejects a report with no results array", () => {
    const dir = makeCaseDir();
    const reportPath = writeReport(dir, {});

    assert.throws(() => convertBrunoReport(reportPath, dir, "my-collection"), /Invalid Bruno report format/);
  });

  it("treats a mixed array as a flat list of results", () => {
    const dir = makeCaseDir();
    const { count } = convert(dir, [{ results: [brunoEntry()] }, brunoEntry({ name: "request two" })]);

    assert.equal(count, 2);
  });

  it("skips conversion when the report holds only environment and meta files", () => {
    const dir = makeCaseDir();
    const { count } = convert(dir, [
      brunoEntry({ path: "environments/dev.bru" }),
      brunoEntry({ path: "collection.bru" }),
      brunoEntry({ path: undefined, name: "collection" })
    ]);

    assert.equal(count, 0);
    assert.deepEqual(fs.readdirSync(dir).filter(name => name !== "bruno-report.json"), []);
  });
});

describe("request and response attachments", () => {
  it("attaches request and response files to a failed request", () => {
    const dir = makeCaseDir();
    const { results } = convert(dir, [
      brunoEntry({
        request: { method: "POST", url: "https://api.example.com/v1/users", headers: { "x-auth": "token" }, data: "{\"name\":\"a\"}" },
        response: { status: 500, responseTime: 100, data: "{\"error\":\"boom\"}" },
        testResults: [{ status: "fail", description: "status is 200", error: "expected 200 received 500" }]
      })
    ]);
    const result = results[0];

    assert.equal(result.status, "failed");
    assert.ok(
      fs.existsSync(path.join(dir, `${result.uuid}-request.json`)),
      `${result.uuid}-request.json is missing`
    );
    assert.ok(
      fs.existsSync(path.join(dir, `${result.uuid}-response.json`)),
      `${result.uuid}-response.json is missing`
    );
    const requestStep = result.steps.find(step => step.name === "Request");
    const responseStep = result.steps.find(step => step.name === "Response");
    assert.equal(requestStep.attachments[0].name, "Request");
    assert.equal(responseStep.status, "failed");
    assert.equal(result.statusDetails.message, "status is 200: expected 200 received 500");
  });

  it("omits attachments from a passed request", () => {
    const dir = makeCaseDir();
    const { results } = convert(dir, [brunoEntry()]);
    const result = results[0];

    assert.equal(result.status, "passed");
    assert.deepEqual(
      fs.readdirSync(dir).sort(),
      ["bruno-report.json", `${result.uuid}-result.json`, "executor.json"].sort()
    );
    assert.deepEqual(result.steps, []);
  });

  it("attaches request and response files to every request when DEBUG_HTTP_MODE is true", t => {
    setEnv(t, "DEBUG_HTTP_MODE", "true");
    const dir = makeCaseDir();
    const { results } = convert(dir, [brunoEntry()]);
    const result = results[0];

    assert.ok(
      fs.existsSync(path.join(dir, `${result.uuid}-request.json`)),
      `${result.uuid}-request.json is missing`
    );
    assert.ok(
      fs.existsSync(path.join(dir, `${result.uuid}-response.json`)),
      `${result.uuid}-response.json is missing`
    );
    assert.ok(result.steps.some(step => step.name === "Request"), "no Request step");
    assert.ok(result.steps.some(step => step.name === "Response"), "no Response step");
  });
});

describe("labels and identity", () => {
  it("derives subSuite, package, and host from the request path and URL", () => {
    const dir = makeCaseDir();
    const { results } = convert(dir, [brunoEntry({ path: "api/users/create_user" })]);
    const result = results[0];

    assert.equal(label(result, "subSuite").value, "api / users");
    assert.equal(label(result, "package").value, "my-collection.api.users.create_user");
    assert.equal(label(result, "host").value, "api.example.com");
    assert.equal(label(result, "parentSuite").value, "Backend (Bruno)");
    assert.equal(label(result, "suite").value, "my-collection");
  });

  it("omits subSuite for a request at the collection root", () => {
    const dir = makeCaseDir();
    const { results } = convert(dir, [brunoEntry({ path: "ping" })]);

    assert.equal(label(results[0], "subSuite"), undefined);
    assert.equal(label(results[0], "package").value, "my-collection.ping");
  });

  it("carries tags from the source .bru file as Allure labels", () => {
    const dir = makeCaseDir();
    const collectionDir = path.join(dir, "collection");
    fs.mkdirSync(path.join(collectionDir, "api", "users"), { recursive: true });
    fs.writeFileSync(
      path.join(collectionDir, "api", "users", "create_user.bru"),
      ["meta {", "  name: create_user", "  tags: [\"smoke\"]", "}", ""].join("\n"),
      "utf8"
    );

    const { results } = convert(dir, [brunoEntry({ path: "api/users/create_user" })], "my-collection", collectionDir);

    assert.ok(results[0].labels.some(item => item.name === "tag" && item.value === "smoke"));
  });

  it("maps tags to tag labels and passes allure labels through", () => {
    assert.deepEqual(
      toAllureLabels({
        tags: ["smoke", "regression"],
        allureLabels: [{ name: "severity", value: "critical" }]
      }),
      [
        { name: "tag", value: "smoke" },
        { name: "tag", value: "regression" },
        { name: "severity", value: "critical" }
      ]
    );
  });

  it("names the trigger author in the user label and executor.json", t => {
    setEnv(t, "TRIGGER_AUTHOR", "ci-bot");
    const dir = makeCaseDir();
    const { results } = convert(dir, [brunoEntry()]);

    assert.equal(label(results[0], "user").value, "ci-bot");
    const executor = JSON.parse(fs.readFileSync(path.join(dir, "executor.json"), "utf8"));
    assert.deepEqual(executor, { name: "ci-bot", type: "atp3-python-runner" });
  });
});

describe("mapBrunoStatus", () => {
  it("maps pass and passed to passed", () => {
    assert.equal(mapBrunoStatus({ status: "pass" }, false), "passed");
    assert.equal(mapBrunoStatus({ status: "passed" }, false), "passed");
  });

  it("maps skip and skipped to skipped", () => {
    assert.equal(mapBrunoStatus({ status: "skip" }, false), "skipped");
    assert.equal(mapBrunoStatus({ status: "skipped" }, false), "skipped");
  });

  it("maps a skipped response status to skipped", () => {
    assert.equal(mapBrunoStatus({ status: "pass", response: { status: "skipped" } }, false), "skipped");
  });

  it("fails a passing request with a failed assertion", () => {
    assert.equal(mapBrunoStatus({ status: "pass" }, true), "failed");
  });

  it("fails an unknown or absent raw status", () => {
    assert.equal(mapBrunoStatus({ status: "" }, false), "failed");
    assert.equal(mapBrunoStatus({}, false), "failed");
  });
});

describe("isEnvironmentOrMetaFile", () => {
  it("detects an environments segment anywhere in the path", () => {
    assert.equal(isEnvironmentOrMetaFile({ path: "collections/environments/dev.bru" }), true);
  });

  it("detects collection.bru and folder.bru by their path", () => {
    assert.equal(isEnvironmentOrMetaFile({ path: "collection.bru" }), true);
    assert.equal(isEnvironmentOrMetaFile({ path: "api/folder.bru" }), true);
  });

  it("detects meta files by their name when the path is empty", () => {
    assert.equal(isEnvironmentOrMetaFile({ name: "collection" }), true);
  });

  it("keeps a regular request", () => {
    assert.equal(isEnvironmentOrMetaFile({ path: "api/users/login" }), false);
  });

  it("keeps an entry with no path and no name", () => {
    assert.equal(isEnvironmentOrMetaFile({}), false);
  });
});

describe("bruno source parsing", () => {
  it("parses quoted tags and strips trailing comments", () => {
    const source = [
      "meta {",
      "  name: login",
      "  tags: [",
      "    \"smoke\", # run on the smoke suite",
      "    'regression'",
      "  ]",
      "}"
    ].join("\n");

    assert.deepEqual(parseBrunoTags(source), ["smoke", "regression"]);
  });

  it("parses no tags from a source without a meta block", () => {
    assert.deepEqual(parseBrunoTags("no meta here"), []);
  });

  it("parses allure.label entries and strips quotes and comments", () => {
    const source = [
      "meta {",
      "  name: login",
      "  allure.label.severity: critical",
      "  allure.label.owner: \"team-a\" # set by ci",
      "}"
    ].join("\n");

    assert.deepEqual(
      parseBrunoAllureLabels(source),
      [
        { name: "severity", value: "critical" },
        { name: "owner", value: "team-a" }
      ]
    );
  });

  it("parses no labels from a source without a meta block", () => {
    assert.deepEqual(parseBrunoAllureLabels("no meta here"), []);
  });

  it("rejects a report that is neither an array nor has a results array", () => {
    assert.throws(() => parseBrunoResults({}), /Invalid Bruno report format/);
  });

  it("takes the results array of a single-collection report", () => {
    assert.deepEqual(parseBrunoResults({ results: [1, 2] }), [1, 2]);
  });
});
