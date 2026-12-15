"use client";

import { useRef, useState } from "react";
import { api, StudioApiError, useStudio, type Topology } from "@/lib/studio";
import type { CloudBinding } from "@/lib/topology-cloud";
import { Button } from "./ui/button";

export type PublicationIntent = Pick<Topology, "id" | "name" | "revision">;

type Target = { topology_id: string | null; expected_version: number };
type Attempt = {
  draft: PublicationIntent;
  environment: string;
  body: Target & { studio_revision: number; request_key: string; reason: string };
};
type Receipt = {
  topology_id: string;
  version_id: string;
  version: number;
  publication_status: "pending" | "unchanged" | "approved" | "rejected";
  active?: boolean;
};

const statusLabels: Record<Receipt["publication_status"], string> = {
  pending: "Pending approval",
  unchanged: "Unchanged publication",
  approved: "Approved version",
  rejected: "Rejected version",
};

export function TopologyPublication({ intent, binding, onConfirm, onClose }: {
  intent: PublicationIntent | null;
  binding?: CloudBinding;
  onConfirm: (id: string, binding: CloudBinding) => void;
  onClose: () => void;
}) {
  const [token, setToken] = useState("");
  const [environment, setEnvironment] = useState("");
  const [reason, setReason] = useState("");
  const [busy, setBusy] = useState(false);
  const [retry, setRetry] = useState<Attempt>();
  const [result, setResult] = useState<{ receipt: Receipt; draft: PublicationIntent }>();
  const [error, setError] = useState("");
  const inFlight = useRef(false);
  const current = useStudio((state) => state.topology);
  const dirty = useStudio((state) => state.dirty);

  if (!intent) return null;
  const draft = retry?.draft ?? intent;
  const destination = binding?.environmentId ?? environment;
  const blocked = !retry && binding?.canUpdate === false;
  const receipt = result?.draft.id === draft.id ? result.receipt : undefined;
  const needsSave = !retry && (dirty || current.id !== draft.id ||
    current.revision !== draft.revision || draft.revision < 1);
  const newerEdits = receipt && (dirty || current.id !== result?.draft.id ||
    current.revision !== result?.draft.revision);

  async function publish() {
    const latest = useStudio.getState();
    if (inFlight.current || blocked || (!retry && (needsSave || latest.dirty ||
        latest.topology.id !== draft.id || latest.topology.revision !== draft.revision))) return;
    inFlight.current = true;
    setBusy(true);
    setResult(undefined);
    setError("");
    let attempt = retry;
    try {
      const path = `/topologies/${encodeURIComponent(draft.id)}/publish`;
      const request = { headers: { "X-Studio-Cloud-Token": token.trim() } };
      if (!attempt) {
        const target = await api<Target>(`${path}/prepare`, "POST", {
          studio_revision: draft.revision,
          environment_id: destination.trim(),
          ...(binding && { topology_id: binding.topologyId, base_version: binding.baseVersion }),
        }, { ...request, signal: AbortSignal.timeout(20000) });
        const state = useStudio.getState();
        if (state.dirty || state.topology.id !== draft.id || state.topology.revision !== draft.revision) {
          setError("The design changed during validation. Reopen Publish after saving the revision you want to submit.");
          return;
        }
        if (!target || !Number.isInteger(target.expected_version) || target.expected_version < 0 ||
            (target.topology_id !== null && typeof target.topology_id !== "string")) {
          setError("Studio could not resolve the cloud version. Try again.");
          return;
        }
        attempt = { draft, environment: destination.trim(), body: {
          topology_id: target.topology_id,
          expected_version: target.expected_version,
          studio_revision: draft.revision,
          reason: reason.trim(),
          request_key: crypto.randomUUID(),
        } };
      }
      const saved = await api<Receipt>(path, "POST", attempt.body, {
        headers: { ...request.headers, "X-Studio-Environment-Id": attempt.environment },
        signal: AbortSignal.timeout(20000),
      });
      if (!saved || typeof saved.topology_id !== "string" || typeof saved.version_id !== "string" ||
          !Number.isInteger(saved.version) || saved.version < 1 ||
          !Object.hasOwn(statusLabels, saved.publication_status)) {
        throw new Error("Invalid publication receipt");
      }
      setResult({ receipt: saved, draft: attempt.draft });
      const previous = binding?.topologyId === saved.topology_id ? binding : undefined;
      onConfirm(attempt.draft.id, {
        environmentId: attempt.environment, topologyId: saved.topology_id,
        baseVersion: saved.version, baseVersionId: saved.version_id,
        latestVersion: Math.max(saved.version, previous?.latestVersion ?? 0),
        activeVersionId: saved.active === true ? saved.version_id : previous?.activeVersionId ?? null,
        activeVersion: saved.active === true ? saved.version : previous?.activeVersion,
        status: saved.publication_status, localRevision: attempt.draft.revision,
        confirmedAt: new Date().toISOString(), canUpdate: true,
      });
      setRetry(undefined);
      setReason("");
    } catch (error) {
      const uncertain = attempt && (!(error instanceof StudioApiError) ||
        ((error.status >= 500 || error.status === 408) && error.publicationAttempted !== false));
      if (uncertain || (retry && error instanceof StudioApiError && [401, 403, 503].includes(error.status))) {
        setRetry(attempt);
        const message = error instanceof StudioApiError ? error.message : "Studio did not receive a publication receipt.";
        setError(`${message} Retry the same submission to check its outcome.`);
      } else {
        setRetry(undefined);
        setError(error instanceof StudioApiError ? error.message : "Could not validate the saved topology. Check the connection and try again.");
      }
    } finally {
      inFlight.current = false;
      setBusy(false);
    }
  }

  return (
    <div className="modal-backdrop">
      <form className="modal" role="dialog" aria-modal="true" aria-labelledby="publication-title"
        onSubmit={(event) => { event.preventDefault(); void publish(); }}>
        <h2 id="publication-title">Publish Topology to Supabase</h2>
        <p><strong>{draft.name}</strong> · Studio revision {draft.revision}</p>
        <p>Publication submits this design for review. The trusted baseline changes only after approval.</p>
        {binding && !retry && <p>Cloud base version {binding.baseVersion} · {binding.topologyId}</p>}
        {blocked && <p role="status">This separate draft cannot submit updates to the original cloud topology.</p>}
        {needsSave && !receipt && <p role="status">Save the current design, then reopen Publish to submit that revision.</p>}
        {!receipt && (
          <>
            <label className="field">
              <span>Supabase environment ID</span>
              <input required disabled={busy || !!retry || !!binding} value={destination}
                onChange={(event) => setEnvironment(event.target.value)} />
            </label>
            <label className="field">
              <span>Supabase user access token</span>
              <input required type="password" autoComplete="off" disabled={busy || !!retry} value={token}
                onChange={(event) => setToken(event.target.value)} />
            </label>
            <label className="field">
              <span>Reason for publication</span>
              <input required minLength={5} maxLength={500} disabled={busy || !!retry} value={reason}
                onChange={(event) => setReason(event.target.value)} />
            </label>
          </>
        )}
        {error && <p role="alert">{error}</p>}
        {receipt && (
          <dl aria-label="Publication receipt">
            <dt>Status</dt><dd>{receipt.active && receipt.publication_status === "approved"
              ? "Active approved baseline" : statusLabels[receipt.publication_status]}</dd>
            <dt>Cloud topology ID</dt><dd>{receipt.topology_id}</dd>
            <dt>Version ID</dt><dd>{receipt.version_id}</dd>
            <dt>Version number</dt><dd>{receipt.version}</dd>
            <dt>Studio revision submitted</dt><dd>{result?.draft.revision}</dd>
          </dl>
        )}
        {newerEdits && <p role="status">The current draft is newer than the submitted revision. Its changes remain local.</p>}
        <div className="modal-actions">
          <Button type="button" disabled={busy} onClick={() => {
            setError("");
            setResult(undefined);
            if (!retry) setToken("");
            onClose();
          }}>{receipt ? "Done" : "Close"}</Button>
          {!receipt && <Button type="submit" variant="default" disabled={busy || blocked || needsSave || !token.trim() ||
            (!retry && (!destination.trim() || reason.trim().length < 5))}>
            {busy ? "Publishing…" : retry ? "Retry same submission" : "Submit for review"}
          </Button>}
        </div>
      </form>
    </div>
  );
}
