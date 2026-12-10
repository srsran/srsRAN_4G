"use client";

import { useState } from "react";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { Loader2, PlugZap } from "lucide-react";
import { api } from "@/lib/studio";
import { Button } from "./ui/button";

type Connection = {
  dashboard_url: string;
  studio_url: string;
  connected: boolean;
  state: string;
};

export function RoguardConnection({
  onConnected,
  onCancel,
  actionLabel = "Connect RoGuard",
}: {
  onConnected?: () => Promise<void>;
  onCancel?: () => void;
  actionLabel?: string;
}) {
  const qc = useQueryClient();
  const [dashboardUrl, setDashboardUrl] = useState("");
  const [custom, setCustom] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const connection = useQuery({
    queryKey: ["roguard-connection"],
    queryFn: () => api<Connection>("/roguard/connection"),
    refetchInterval: 4000,
  });
  const status = connection.data;
  // An older backend reports Studio's frontend port as its unsaved dashboard default.
  const suggestedDashboard = status?.state === "not-configured" && status.dashboard_url === "http://localhost:3000"
    ? "http://localhost:3001" : status?.dashboard_url;

  return (
    <form onSubmit={async (event) => {
      event.preventDefault();
      if (!status) return;
      setBusy(true);
      setError("");
      try {
        const saved = await api<Connection>("/roguard/connection", "POST", {
          dashboard_url: (custom && dashboardUrl.trim()) || suggestedDashboard,
          studio_url: status.studio_url,
        });
        qc.setQueryData(["roguard-connection"], saved);
        setDashboardUrl("");
        setCustom(false);
        await onConnected?.();
      } catch (reason) {
        setError(String(reason));
      } finally {
        setBusy(false);
      }
    }}>
      {!onConnected && <h3>RoGuard connection</h3>}
      <p role="status">
        {busy ? "Connecting RoGuard and waiting for live ingestion…" : status?.connected
          ? `RoGuard is connected at ${status.dashboard_url}.`
          : status?.state === "ready" ? `Found RoGuard at ${status.dashboard_url}.`
          : status?.state === "unavailable" ? "RoGuard’s local dashboard and bridge are unavailable."
          : status ? `Ready to try ${suggestedDashboard}.`
          : connection.isError ? "Could not check RoGuard’s connection." : "Looking for RoGuard…"}
      </p>
      {status?.state === "unavailable" && (
        <p className="help-text">Run <code>npm run dev:local</code> in the <code>rogue-bs-detection</code> folder and keep that terminal open.</p>
      )}
      <Button type="button" size="sm" variant="ghost" aria-expanded={custom} disabled={busy}
        onClick={() => setCustom(!custom)}>
        {custom ? "Use automatic connection" : "Use a custom dashboard URL"}
      </Button>
      {custom && (
        <label className="field">
          <span>RoGuard dashboard URL</span>
          <input disabled={busy} value={dashboardUrl} placeholder={suggestedDashboard}
            onChange={(event) => setDashboardUrl(event.target.value)} />
        </label>
      )}
      {(error || connection.error) && <p role="alert">{error || String(connection.error)}</p>}
      <div className="modal-actions">
        {onCancel && <Button type="button" disabled={busy} onClick={onCancel}>Cancel</Button>}
        <Button type="submit" variant="default" disabled={busy || !status}>
          {busy ? <Loader2 size={14} className="spin" /> : <PlugZap size={14} />}
          {busy ? "Connecting…" : actionLabel}
        </Button>
      </div>
    </form>
  );
}
