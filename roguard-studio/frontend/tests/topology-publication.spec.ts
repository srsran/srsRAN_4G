import { test, expect, type Page } from "@playwright/test";
import { initialTopology } from "../src/lib/studio";

const cloud = "d31391f5-26fc-499f-aecb-362240f11e05";
const version = "f66c0547-0049-44ef-a6ee-64af7dfb269f";
const environment = "dbea0ca4-055d-4561-8a44-60d3f879b42a";
const publish = "**/api/topologies/default/publish";
const prepare = `${publish}/prepare`;

async function openPublication(page: Page, revision = 4) {
  await page.route("**/api/topologies", (route) =>
    route.fulfill({ json: [{ ...initialTopology(), revision }] }));
  await page.goto("/");
  await page.getByText("Engine connected", { exact: true }).waitFor();
  await page.locator(".project-switcher > button").click();
  await page.getByRole("button", { name: "Publish Topology to Supabase" }).click();
  const modal = page.getByRole("dialog", { name: "Publish Topology to Supabase" });
  await modal.getByLabel("Supabase environment ID").fill(environment);
  await modal.getByLabel("Supabase user access token").fill("mock-user-token");
  await modal.getByLabel("Reason for publication").fill("Illustrative design");
  return modal;
}

test("publishes only the saved revision and leaves edits made during submission local", async ({ page }) => {
  let release!: () => void;
  const delivery = new Promise<void>((resolve) => { release = resolve; });
  const payloads: unknown[] = [];
  const simulationWrites: string[] = [];
  page.on("request", (request) => {
    if (request.method() === "POST" && request.url().includes("/api/simulations/"))
      simulationWrites.push(request.url());
  });
  await page.route(prepare, async (route) => {
    expect(route.request().postDataJSON()).toEqual({ studio_revision: 4, environment_id: environment });
    await route.fulfill({ json: { topology_id: null, expected_version: 0 } });
  });
  await page.route(publish, async (route) => {
    payloads.push(route.request().postDataJSON());
    expect(route.request().headers()["x-studio-cloud-token"]).toBe("mock-user-token");
    await delivery;
    await route.fulfill({ json: { topology_id: cloud, version_id: version, version: 1, publication_status: "pending" } });
  });
  const modal = await openPublication(page);
  await modal.getByRole("button", { name: "Submit for review" }).click();
  try {
    await expect.poll(() => payloads.length).toBe(1);
    await expect(modal.getByRole("button", { name: "Publishing…" })).toBeDisabled();
    await modal.evaluate((form) => (form as HTMLFormElement).requestSubmit());
    await page.getByRole("button", { name: "Evolved Packet Core", exact: true })
      .evaluate((button) => (button as HTMLButtonElement).click());
  } finally {
    release();
  }
  await expect(modal.getByText("Pending approval")).toBeVisible();
  await expect(modal.getByText(cloud, { exact: true })).toBeVisible();
  await expect(modal.getByText(version, { exact: true })).toBeVisible();
  await expect(modal.getByText("The current draft is newer than the submitted revision. Its changes remain local.")).toBeVisible();
  expect(payloads).toEqual([{
    topology_id: null, expected_version: 0, studio_revision: 4,
    request_key: expect.stringMatching(/^[0-9a-f-]{36}$/), reason: "Illustrative design",
  }]);
  expect(simulationWrites).toEqual([]);
  await modal.getByRole("button", { name: "Done" }).click();
  await expect(page.locator(".unsaved-dot")).toBeVisible();
});

test("retries an uncertain submission with the same envelope and distinguishes unchanged", async ({ page }) => {
  let prepares = 0;
  const requests: unknown[] = [];
  await page.route(prepare, (route) => {
    prepares++;
    return route.fulfill({ json: { topology_id: cloud, expected_version: 7 } });
  });
  await page.route(publish, (route) => {
    requests.push(route.request().postDataJSON());
    if (requests.length === 1) return route.abort("timedout");
    return route.fulfill({ json: { topology_id: cloud, version_id: version, version: 7, publication_status: "unchanged" } });
  });
  const modal = await openPublication(page);
  await modal.getByRole("button", { name: "Submit for review" }).click();
  await expect(modal.getByRole("alert")).toContainText("Retry the same submission");
  await modal.getByRole("button", { name: "Retry same submission" }).click();
  await expect(modal.getByText("Unchanged publication")).toBeVisible();
  await expect(modal.getByText("Active approved baseline")).toHaveCount(0);
  expect(prepares).toBe(1);
  expect(requests[0]).toMatchObject({ topology_id: cloud, expected_version: 7, studio_revision: 4 });
  expect(requests).toEqual([requests[0], requests[0]]);
});

test("displays validation or permission failures without reporting a receipt", async ({ page }) => {
  let publications = 0;
  let invalid = true;
  await page.route(prepare, (route) => invalid
    ? route.fulfill({ status: 422, json: { error: { code: "INVALID_TOPOLOGY", message: "Correct the saved LTE settings." } } })
    : route.fulfill({ json: { topology_id: null, expected_version: 0 } }));
  await page.route(publish, (route) => {
    publications++;
    return route.fulfill({ status: 403, json: { error: { code: "FORBIDDEN", message: "You do not have permission for this operation." } } });
  });
  const modal = await openPublication(page);
  await modal.getByRole("button", { name: "Submit for review" }).click();
  await expect(modal.getByRole("alert")).toHaveText("Correct the saved LTE settings.");
  expect(publications).toBe(0);
  invalid = false;
  await modal.getByRole("button", { name: "Submit for review" }).click();
  await expect(modal.getByRole("alert")).toHaveText("You do not have permission for this operation.");
  await expect(modal.getByLabel("Publication receipt")).toHaveCount(0);
  expect(publications).toBe(1);
});

test("requires a saved authored revision before publishing", async ({ page }) => {
  const modal = await openPublication(page, 0);
  await expect(modal.getByRole("status")).toContainText("Save the current design");
  await expect(modal.getByRole("button", { name: "Submit for review" })).toBeDisabled();
});
