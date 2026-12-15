import { test, expect, type Page } from "@playwright/test";
import { initialTopology } from "../src/lib/studio";

const env = "dbea0ca4-055d-4561-8a44-60d3f879b42a";
const cloud = "d31391f5-26fc-499f-aecb-362240f11e05";
const oldVersion = "17595f04-8b1a-4498-a30d-d2e909ab66cf";
const activeVersion = "f66c0547-0049-44ef-a6ee-64af7dfb269f";
const pendingVersion = "304ae00e-4c1d-4616-b928-7365fb58b6d9";

async function openAction(page: Page, action: string) {
  await page.locator(".project-switcher > button").click();
  await page.getByRole("button", { name: action, exact: true }).click();
  return page.getByRole("dialog", { name: action, exact: true });
}

async function start(page: Page) {
  await page.route("**/api/topologies", (route) =>
    route.fulfill({ json: [{ ...initialTopology(), revision: 4 }] }));
  await page.goto("/");
  await page.getByText("Engine connected", { exact: true }).waitFor();
}

async function browse(page: Page) {
  const modal = await openAction(page, "Load Topology from Supabase");
  await modal.getByLabel("Supabase environment ID").fill(env);
  await modal.getByLabel("Supabase user access token").fill("mock-user-token");
  await modal.getByRole("button", { name: "List topologies" }).click();
  return modal;
}

test("loads a historical draft only after confirmation, guards stale updates, and refreshes approval", async ({ page }) => {
  let latest = 3;
  const starting = { ...initialTopology(), revision: 4 };
  await page.route("**/api/supabase/list_topologies?*", (route) =>
    route.fulfill({ json: [{ topology_id: cloud, studio_topology_id: "default",
      active_version_id: activeVersion, latest_version: latest }] }));
  await page.route("**/api/supabase/list_topology_versions?*", (route) =>
    route.fulfill({ json: [
      { version: 2, version_id: oldVersion, publication_status: "approved" },
      { version: 3, version_id: activeVersion, publication_status: "approved" },
      ...(latest === 4 ? [{ version: 4, version_id: pendingVersion, publication_status: "rejected" }] : []),
    ] }));
  await page.route("**/api/supabase/load_topology?*", (route) => {
    const isHistorical = new URL(route.request().url()).searchParams.get("version") === "2";
    return route.fulfill({ json: { topology: { ...starting, name: isHistorical ? "Historical design" : "Active design" },
      topology_id: cloud, version_id: isHistorical ? oldVersion : activeVersion,
      version: isHistorical ? 2 : 3, latest_version: 3, active_version_id: activeVersion,
      publication_status: "approved", can_update: true, neighbor_relations: [],
      local_only_fields: ["subscriber provisioning"] } });
  });
  await page.route("**/api/topologies/default", (route) => {
    const topology = route.request().postDataJSON();
    return route.fulfill({ json: { ...topology, revision: topology.revision + 1 } });
  });
  const preparation: { base_version: number }[] = [];
  await page.route("**/api/topologies/default/publish/prepare", (route) => {
    const body = route.request().postDataJSON();
    preparation.push(body);
    expect(body.topology_id).toBe(cloud);
    return body.base_version === 2
      ? route.fulfill({ status: 409, json: { error: { message: "Load and review the latest cloud version before submitting an update." } } })
      : route.fulfill({ json: { topology_id: cloud, expected_version: 3 } });
  });
  let submissions = 0;
  await page.route("**/api/topologies/default/publish", (route) => {
    submissions++;
    expect(route.request().postDataJSON()).toMatchObject({ topology_id: cloud, expected_version: 3 });
    return route.fulfill({ json: { topology_id: cloud, version_id: pendingVersion, version: 4, publication_status: "pending" } });
  });
  const simulationWrites: string[] = [];
  page.on("request", (request) => {
    if (request.method() === "POST" && request.url().includes("/api/simulations/"))
      simulationWrites.push(request.url());
  });

  await start(page);
  await page.getByRole("button", { name: "Evolved Packet Core", exact: true }).click();
  let loader = await browse(page);
  await loader.getByLabel("Cloud topology").selectOption(cloud);
  await loader.getByLabel("Cloud version").selectOption("2");
  await loader.getByRole("button", { name: "Preview version" }).click();
  await expect(loader.getByText("Historical design")).toBeVisible();
  await expect(loader.getByRole("button", { name: "Load into Studio" })).toBeDisabled();
  await expect(page.locator(".project-switcher")).toContainText(starting.name);
  await loader.getByLabel("Replace my unsaved local changes").check();
  await loader.getByRole("button", { name: "Load into Studio" }).click();
  await expect(page.locator(".project-switcher")).toContainText("Historical design");
  await page.getByRole("button", { name: "Save project", exact: true }).click();
  await expect(page.locator(".unsaved-dot")).toHaveCount(0);

  let publication = await openAction(page, "Publish Topology to Supabase");
  await publication.getByLabel("Supabase user access token").fill("mock-user-token");
  await publication.getByLabel("Reason for publication").fill("Review historical changes");
  await publication.getByRole("button", { name: "Submit for review" }).click();
  await expect(publication.getByRole("alert")).toContainText("Load and review the latest");
  expect(submissions).toBe(0);
  await publication.getByRole("button", { name: "Close" }).click();
  await expect(page.locator(".project-switcher")).toContainText("Historical design");

  loader = await browse(page);
  await loader.getByLabel("Cloud topology").selectOption(cloud);
  await loader.getByLabel("Cloud version").selectOption("active");
  await loader.getByRole("button", { name: "Preview version" }).click();
  await loader.getByRole("button", { name: "Load into Studio" }).click();
  await page.getByRole("button", { name: "Save project", exact: true }).click();
  await expect(page.locator(".unsaved-dot")).toHaveCount(0);
  publication = await openAction(page, "Publish Topology to Supabase");
  await publication.getByLabel("Supabase user access token").fill("mock-user-token");
  await publication.getByLabel("Reason for publication").fill("Submit reconciled topology");
  await publication.getByRole("button", { name: "Submit for review" }).click();
  await expect(publication.getByText("Pending approval", { exact: true })).toBeVisible();
  await publication.getByRole("button", { name: "Done" }).click();
  expect(preparation.map((body) => body.base_version)).toEqual([2, 3]);

  latest = 4;
  const status = await openAction(page, "Cloud topology status");
  await status.getByLabel("Supabase user access token").fill("mock-user-token");
  await status.getByRole("button", { name: "Refresh cloud status" }).click();
  await expect(status.getByText("Rejected", { exact: true })).toBeVisible();
  await expect(status.getByText(`Version 3 · ${activeVersion}`, { exact: true })).toBeVisible();
  await expect(status.getByRole("button", { name: /approve|reject/i })).toHaveCount(0);
  expect(simulationWrites).toEqual([]);
});

test("a denied environment leaves the local project intact", async ({ page }) => {
  await page.route("**/api/supabase/list_topologies?*", (route) => route.fulfill({
    status: 404, json: { error: { message: "The environment is unavailable to this user." } },
  }));
  await start(page);
  const loader = await browse(page);
  await expect(loader.getByRole("alert")).toHaveText("The environment is unavailable to this user.");
  await expect(loader.getByRole("button", { name: "Load into Studio" })).toHaveCount(0);
  await expect(page.locator(".project-switcher")).toContainText(initialTopology().name);
});

test("shows an approved baseline only after authoritative refresh confirms the pending version", async ({ page }) => {
  let approved = false;
  await page.route("**/api/supabase/list_topologies?*", (route) =>
    route.fulfill({ json: [{ topology_id: cloud, studio_topology_id: "default",
      active_version_id: approved ? pendingVersion : activeVersion, latest_version: 4 }] }));
  await page.route("**/api/supabase/list_topology_versions?*", (route) =>
    route.fulfill({ json: [
      { version: 3, version_id: activeVersion, publication_status: "approved" },
      { version: 4, version_id: pendingVersion, publication_status: approved ? "approved" : "pending" },
    ] }));
  await page.route("**/api/supabase/load_topology?*", (route) =>
    route.fulfill({ json: {
      topology: { ...initialTopology(), name: "Candidate", revision: 4 },
      topology_id: cloud, version_id: pendingVersion, version: 4, latest_version: 4,
      active_version_id: activeVersion, publication_status: "pending", can_update: true,
      neighbor_relations: [], local_only_fields: ["subscriber provisioning"],
    } }));
  const writes: string[] = [];
  page.on("request", (request) => {
    const path = new URL(request.url()).pathname;
    if (request.method() === "POST" && /\/publish$|\/api\/simulations\/|approve_topology/.test(path)) writes.push(path);
  });
  await start(page);
  const loader = await browse(page);
  await loader.getByLabel("Cloud topology").selectOption(cloud);
  await loader.getByLabel("Cloud version").selectOption("4");
  await loader.getByRole("button", { name: "Preview version" }).click();
  await loader.getByRole("button", { name: "Load into Studio" }).click();
  const status = await openAction(page, "Cloud topology status");
  await expect(status.getByText("Pending approval", { exact: true })).toBeVisible();
  await expect(status.getByText(`Version 3 · ${activeVersion}`, { exact: true })).toBeVisible();
  approved = true;
  await expect(status.getByText("Pending approval", { exact: true })).toBeVisible();
  await status.getByLabel("Supabase user access token").fill("mock-user-token");
  await status.getByRole("button", { name: "Refresh cloud status" }).click();
  await expect(status.getByText("Approved", { exact: true })).toBeVisible();
  const active = status.getByText("Active approved version", { exact: true }).locator("xpath=following-sibling::dd[1]");
  await expect(active).toHaveText(`Version 4 · ${pendingVersion}`);
  expect(writes).toEqual([]);
});
