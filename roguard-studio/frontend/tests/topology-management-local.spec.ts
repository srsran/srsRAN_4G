import { expect, test } from "@playwright/test";

test("authors, saves, reloads and previews a topology through the local Studio API", async ({ page }) => {
  const cloudWrites: string[] = [];
  const runtimeWrites: string[] = [];
  page.on("request", (request) => {
    const path = new URL(request.url()).pathname;
    if (request.method() === "POST" && path.endsWith("/publish")) cloudWrites.push(path);
    if (request.method() === "POST" && path.startsWith("/api/simulations/")) runtimeWrites.push(path);
  });

  await page.goto("/");
  await expect(page.getByText("Engine connected", { exact: true })).toBeVisible();
  await page.locator(".project-switcher > button").click();
  await expect(page.locator(".project-dropdown").getByRole("button")).toHaveText([
    "New project",
    "New from template",
    "Open saved project",
    "Saved experiments",
    "Import topology JSON",
  ]);
  await page.getByRole("button", { name: "New project", exact: true }).click();
  await page.getByLabel("Project name", { exact: true }).fill("Local topology delivery test");
  await page.getByRole("button", { name: "Create project", exact: true }).click();
  for (const label of ["Evolved Packet Core", "LTE eNodeB", "User Equipment"]) {
    await page.getByRole("button", { name: label, exact: true }).click();
  }
  await expect(page.locator(".react-flow__edge")).toHaveCount(2);
  await page.getByTitle("Automatic layout", { exact: true }).click();
  await page.locator(".kind-enb .owned-cell").click();
  await page.getByLabel("Physical cell ID", { exact: true }).fill("6");

  const savedResponse = page.waitForResponse((response) =>
    response.request().method() === "PUT" && /\/api\/topologies\/[^/]+$/.test(response.url()));
  await page.getByRole("button", { name: "Save project", exact: true }).click();
  const saved = await savedResponse;
  expect(saved.ok()).toBeTruthy();
  const { id, revision } = await saved.json();
  expect(revision).toBeGreaterThan(0);
  await expect(page.locator(".unsaved-dot")).toHaveCount(0);
  await page.reload();
  await expect(page.locator(".project-switcher")).toContainText("Local topology delivery test");
  await expect(page.locator(".kind-enb .owned-cell")).toContainText("PCI 6");
  const loaded = await page.request.get(`/api/topologies/${id}`);
  expect(loaded.ok()).toBeTruthy();
  expect((await loaded.json()).revision).toBe(revision);

  await page.getByTitle("Automatic layout", { exact: true }).click();
  await page.locator(".kind-enb .owned-cell").click();
  await page.getByRole("button", { name: "Native files", exact: true }).click();
  await page.getByRole("button", { name: "Generate native preview", exact: true }).click();
  const rr = page.locator(".inspector details").filter({
    has: page.locator("summary").filter({ hasText: /^rr.conf$/ }),
  });
  await rr.locator("summary").click();
  await expect(rr.locator("pre")).toContainText("pci = 6;");
  expect(cloudWrites).toEqual([]);
  expect(runtimeWrites).toEqual([]);
  expect((await (await page.request.get("/api/simulations")).json()).state).toBe("stopped");
});
