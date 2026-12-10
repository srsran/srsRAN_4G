"use client";

import { useState } from "react";
import { StudioApiError, useStudio } from "@/lib/studio";
import { cloudRead, publicationLabels, type CloudBinding, type CloudDraft, type CloudTopology, type CloudVersion } from "@/lib/topology-cloud";
import { Button } from "./ui/button";

export function TopologyCloud({ mode, binding, onClose, onConfirm }: {
  mode: "load" | "status";
  binding?: CloudBinding;
  onClose: () => void;
  onConfirm: (id: string, binding: CloudBinding) => void;
}) {
  const [environment, setEnvironment] = useState(binding?.environmentId ?? "");
  const [token, setToken] = useState("");
  const [topologies, setTopologies] = useState<CloudTopology[]>();
  const [topologyId, setTopologyId] = useState("");
  const [versions, setVersions] = useState<CloudVersion[]>([]);
  const [version, setVersion] = useState("");
  const [preview, setPreview] = useState<CloudDraft>();
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const [replace, setReplace] = useState(false);
  const dirty = useStudio((state) => state.dirty);
  const local = useStudio((state) => state.topology);
  const selected = topologies?.find((topology) => topology.topology_id === topologyId);
  const canRead = !!environment.trim() && !!token.trim();

  async function run(task: () => Promise<void>) {
    setBusy(true);
    setError("");
    try {
      await task();
    } catch (error) {
      setError(error instanceof StudioApiError ? error.message : "The cloud request could not be completed. Check the connection and try again.");
    } finally {
      setBusy(false);
    }
  }

  function resetSelection() {
    setTopologies(undefined);
    setTopologyId("");
    setVersions([]);
    setVersion("");
    setPreview(undefined);
    setReplace(false);
    setError("");
  }

  async function listTopologies() {
    resetSelection();
    await run(async () => {
      setTopologies(await cloudRead<CloudTopology[]>("list_topologies", { environment_id: environment.trim() }, token));
    });
  }

  async function listVersions(id: string) {
    setTopologyId(id);
    setVersions([]);
    setVersion("");
    setPreview(undefined);
    setReplace(false);
    if (id) await run(async () => {
      setVersions(await cloudRead<CloudVersion[]>("list_topology_versions", { topology_id: id }, token));
    });
  }

  async function retrieve() {
    setPreview(undefined);
    setReplace(false);
    await run(async () => {
      const query: Record<string, string> = { environment_id: environment.trim(), topology_id: topologyId };
      if (version !== "active") query.version = version;
      setPreview(await cloudRead<CloudDraft>("load_topology", query, token));
    });
  }

  function load() {
    if (!preview || (useStudio.getState().dirty && !replace)) return;
    useStudio.getState().loadDraft(preview.topology);
    onConfirm(preview.topology.id, {
      environmentId: environment.trim(), topologyId: preview.topology_id,
      baseVersion: preview.version, baseVersionId: preview.version_id,
      latestVersion: preview.latest_version, activeVersionId: preview.active_version_id,
      activeVersion: versions.find((version) => version.version_id === preview.active_version_id)?.version,
      status: preview.publication_status, confirmedAt: new Date().toISOString(),
      localRevision: preview.topology.revision, canUpdate: preview.can_update,
    });
    onClose();
  }

  async function refresh() {
    if (!binding) return;
    const localId = local.id;
    await run(async () => {
      const topologies = await cloudRead<CloudTopology[]>("list_topologies", { environment_id: binding.environmentId }, token);
      const entry = topologies.find((item) => item.topology_id === binding.topologyId);
      if (!entry) {
        setError("This topology is no longer visible in the selected environment.");
        return;
      }
      const versions = await cloudRead<CloudVersion[]>("list_topology_versions", { topology_id: binding.topologyId }, token);
      const base = versions.find((version) => version.version_id === binding.baseVersionId);
      if (!base) {
        setError("The loaded version is no longer visible. Reopen the topology from the cloud.");
        return;
      }
      onConfirm(localId, { ...binding, status: base.publication_status,
        latestVersion: entry.latest_version, activeVersionId: entry.active_version_id,
        activeVersion: versions.find((version) => version.version_id === entry.active_version_id)?.version,
        confirmedAt: new Date().toISOString(),
      });
    });
  }

  return (
    <div className="modal-backdrop">
      <section className="modal" role="dialog" aria-modal="true" aria-labelledby="cloud-title">
        <h2 id="cloud-title">{mode === "load" ? "Load Topology from Supabase" : "Cloud topology status"}</h2>
        {mode === "load" ? (
          <>
            <label className="field"><span>Supabase environment ID</span>
              <input value={environment} disabled={busy} onChange={(event) => {
                setEnvironment(event.target.value);
                resetSelection();
              }} />
            </label>
            <label className="field"><span>Supabase user access token</span>
              <input type="password" autoComplete="off" value={token} disabled={busy} onChange={(event) => {
                setToken(event.target.value);
                resetSelection();
              }} />
            </label>
            <Button type="button" disabled={busy || !canRead} onClick={() => void listTopologies()}>List topologies</Button>
            {topologies?.length === 0 && <p>No topologies are available in this environment.</p>}
            {!!topologies?.length && (
              <label className="field"><span>Cloud topology</span>
                <select value={topologyId} disabled={busy} onChange={(event) => void listVersions(event.target.value)}>
                  <option value="">Choose a topology</option>
                  {topologies.map((row) => <option key={row.topology_id} value={row.topology_id}>
                    {row.studio_topology_id} · {row.topology_id}
                  </option>)}
                </select>
              </label>
            )}
            {!!versions.length && (
              <label className="field"><span>Cloud version</span>
                <select value={version} disabled={busy} onChange={(event) => {
                  setVersion(event.target.value);
                  setPreview(undefined);
                  setReplace(false);
                }}>
                  <option value="">Choose a version</option>
                  {selected?.active_version_id && <option value="active">Active approved version</option>}
                  {versions.map((row) => <option key={row.version_id} value={row.version}>
                    Version {row.version} · {publicationLabels[row.publication_status]}
                  </option>)}
                </select>
              </label>
            )}
            <Button type="button" disabled={busy || !version} onClick={() => void retrieve()}>Preview version</Button>
            {preview && (
              <>
                <p><strong>{preview.topology.name}</strong> · Version {preview.version} · {publicationLabels[preview.publication_status]}</p>
                <p>Version ID {preview.version_id}</p>
                <p>Review local defaults before running this draft. The cloud snapshot omits {preview.local_only_fields.join(", ")}.</p>
                {!!preview.neighbor_relations.length && <p>{preview.neighbor_relations.length} declared neighbor relationships are retained in the cloud base. Studio has no native neighbor editor.</p>}
                {!preview.can_update && <p>This version can be opened as a separate local draft. Its cloud source cannot be updated from this draft.</p>}
                {dirty && <label><input type="checkbox" checked={replace}
                  onChange={(event) => setReplace(event.target.checked)} /> Replace my unsaved local changes</label>}
              </>
            )}
          </>
        ) : binding ? (
          <>
            <dl>
              <dt>Cloud topology ID</dt><dd>{binding.topologyId}</dd>
              <dt>Loaded or submitted base</dt><dd>Version {binding.baseVersion} · {binding.baseVersionId}</dd>
              <dt>Base status</dt><dd>{publicationLabels[binding.status]}</dd>
              <dt>Active approved version</dt><dd>{binding.activeVersionId
                ? `${binding.activeVersion ? `Version ${binding.activeVersion} · ` : ""}${binding.activeVersionId}`
                : "None confirmed"}</dd>
              <dt>Latest cloud version</dt><dd>{binding.latestVersion}</dd>
              <dt>Local Studio revision</dt><dd>{local.revision}</dd>
              <dt>Last confirmed synchronization</dt><dd>{new Date(binding.confirmedAt).toLocaleString()}</dd>
            </dl>
            <p>{dirty ? "Unsaved local changes" : local.revision !== binding.localRevision ? "Local draft has newer changes" : "Local draft matches its recorded cloud revision"}</p>
            {!binding.canUpdate && <p>This separate draft cannot update its original cloud source.</p>}
            {binding.latestVersion !== binding.baseVersion && <p>Out of sync. Review and load the latest cloud version before publishing an update.</p>}
            <p>Approval and rejection are handled by the RoGuard administrator workflow.</p>
            <label className="field"><span>Supabase user access token</span>
              <input type="password" autoComplete="off" value={token} disabled={busy}
                onChange={(event) => setToken(event.target.value)} />
            </label>
            <Button type="button" disabled={busy || !token.trim()} onClick={() => void refresh()}>Refresh cloud status</Button>
          </>
        ) : <p>Local draft. Load or publish a topology to associate it with a cloud version.</p>}
        {busy && <p role="status">Contacting Supabase…</p>}
        {error && <p role="alert">{error}</p>}
        <div className="modal-actions">
          <Button type="button" disabled={busy} onClick={onClose}>Close</Button>
          {preview && <Button type="button" variant="default" disabled={busy || (dirty && !replace)}
            onClick={load}>Load into Studio</Button>}
        </div>
      </section>
    </div>
  );
}
