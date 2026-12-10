import { api, type Topology } from "./studio";

export type PublicationStatus = "pending" | "approved" | "rejected" | "unchanged";
export type CloudBinding = {
  environmentId: string;
  topologyId: string;
  baseVersion: number;
  baseVersionId: string;
  latestVersion: number;
  activeVersionId: string | null;
  activeVersion?: number;
  status: PublicationStatus;
  confirmedAt: string;
  localRevision: number;
  canUpdate: boolean;
};

export type CloudTopology = { topology_id: string; studio_topology_id: string; active_version_id: string | null; latest_version: number };
export type CloudVersion = { version_id: string; version: number; publication_status: PublicationStatus };
export type CloudDraft = {
  topology: Topology;
  topology_id: string;
  version_id: string;
  version: number;
  latest_version: number;
  active_version_id: string | null;
  publication_status: PublicationStatus;
  can_update: boolean;
  local_only_fields: string[];
  neighbor_relations: { from_cell_id: string; to_cell_id: string; relation_kind: "declared" }[];
};

export const publicationLabels: Record<PublicationStatus, string> = {
  pending: "Pending approval", approved: "Approved", rejected: "Rejected", unchanged: "Unchanged publication",
};

export function cloudRead<T>(operation: string, query: Record<string, string>, token: string): Promise<T> {
  return api<T>(`/supabase/${operation}?${new URLSearchParams(query)}`, "GET", undefined, {
    headers: { "X-Studio-Cloud-Token": token.trim() },
    signal: AbortSignal.timeout(20000),
  });
}
