# Supabase database architecture

Studio remains the local authoring and simulation system. Its SQLite designs, applied run snapshots and observed evidence retain their existing meanings. Supabase is the authority for approved **design** baselines. RoGuard reads that authority independently of the Studio process and can keep version-keyed copies in its local evidence database. Runtime observations and observation reviews cannot activate a design version.

The approved document is an allowlisted projection of a saved Studio revision, described by [the JSON schema](topology.schema.json). This projection supplies detection context and is not a portable native run configuration. The document in `topology_versions` is the canonical delivery payload. EPC, eNodeB, cell and neighbor rows are relational projections of that same document, created in the transaction that creates the version. No independent edits to projections are permitted. UE projections stay in the version JSON because v1 has no independent cloud UE lifecycle or subscriber lookup. Studio owns identifiers and subscriber provisioning.

## Entity relationships

Visibility starts at the environment. Each topology belongs to one environment and one enrolled Studio source. Within a version, relationships are scoped by version ID, so a cell or eNodeB cannot accidentally reference the previous revision of another entity.

```mermaid
erDiagram
    AUTH_USERS ||--o| PROFILES : identifies
    PROFILES ||--o{ ENVIRONMENT_MEMBERSHIPS : holds
    ENVIRONMENTS ||--o{ ENVIRONMENT_MEMBERSHIPS : grants
    ENVIRONMENTS ||--o{ TOPOLOGIES : contains
    ENVIRONMENTS ||--o{ SENSOR_REGISTRY : enrolls
    AUTH_USERS ||--o| SENSOR_REGISTRY : authenticates
    TOPOLOGIES ||--o{ TOPOLOGY_VERSIONS : versions
    TOPOLOGIES o|--o| TOPOLOGY_VERSIONS : currently_activates
    TOPOLOGY_VERSIONS ||--o{ EPC_NODES : projects
    TOPOLOGY_VERSIONS ||--o{ ENODEBS : projects
    EPC_NODES ||--o{ ENODEBS : owns
    ENODEBS ||--o{ CELLS : owns
    CELLS ||--o{ NEIGHBOR_RELATIONS : originates
    CELLS ||--o{ NEIGHBOR_RELATIONS : targets
    TOPOLOGIES ||--o{ TOPOLOGY_CHANGE_REQUESTS : receives
    TOPOLOGY_CHANGE_REQUESTS ||--o| TOPOLOGY_VERSIONS : produces
    PROFILES ||--o{ TOPOLOGY_CHANGE_REQUESTS : submits
    PROFILES o|--o{ TOPOLOGY_CHANGE_REQUESTS : decides
    ENVIRONMENTS ||--o{ AUDIT_LOGS : scopes
    TOPOLOGIES ||--o{ AUDIT_LOGS : contextualizes
    TOPOLOGY_CHANGE_REQUESTS ||--o{ AUDIT_LOGS : records
    TOPOLOGY_VERSIONS o|--o{ AUDIT_LOGS : references
    PROFILES ||--o{ AUDIT_LOGS : acts
```

## Logical tables

Columns are required unless marked nullable. UUIDs are server allocated unless sourced from Auth or supplied as an idempotency key. Timestamps are server-generated `timestamptz`. Use restrictive delete behavior for references to retained history. Revoke access or disable enrollment instead of deleting historical identities. Use text checks for closed string sets. Studio IDs are case-sensitive text matching `^[A-Za-z0-9_-]{1,80}$`. Column names below are the proposed database names.

| Table | Purpose and why it belongs in Supabase | Required columns and PostgreSQL types | Keys, relationships, and constraints |
|---|---|---|---|
| `profiles` | Central attribution for publishers, reviewers and audit readers. | `id uuid`, `display_name text`, `created_at timestamptz`, `disabled_at timestamptz` nullable. | PK `id`, FK to `auth.users(id)`. Display name 1–100 characters. Authorization comes from membership and account state. |
| `environments` | Shared authorization boundary for a lab or workspace. Independent of Studio host and runtime state. | `id uuid`, `slug text`, `name text`, `created_by uuid`, `created_at timestamptz`, `disabled_at timestamptz` nullable. | PK `id`, unique URL-safe slug (1–63 lowercase letters, digits or hyphens, starts/ends alphanumeric), name 1–100, creator FK to profile. Disabling removes access without rewriting approved history. |
| `topologies` | Stable cloud identity and current baseline pointer that Studio and RoGuard can resolve independently. | `id uuid`, `environment_id uuid`, `studio_source_id uuid`, `studio_topology_id text`, `active_version_id uuid` nullable, `created_at timestamptz`. | PK `id`, environment FK, unique `(environment_id, studio_source_id, studio_topology_id)`. Same-topology FK `(id, active_version_id) → topology_versions(topology_id, id)`. A null pointer means zero approvals. Provision enrollment through a trusted admin before first publish. |
| `topology_versions` | Immutable record of the exact cloud-approved design and its provenance, shared by the publisher and detector. | `id uuid`, `topology_id uuid`, `version integer`, `studio_revision integer`, `schema_version text`, `document jsonb`, `content_sha256 text`, `change_request_id uuid`, `approved_by uuid`, `approved_at timestamptz`, `restored_from_version_id uuid` nullable. | PK `id`; FK topology, approver profile, and same-topology request and optional restore target. Unique `(topology_id, id)`, `(topology_id, version)`, and `change_request_id`. Version and Studio revision positive. SHA-256 is 64 lowercase hex characters. Schema version equals the document field. A restore target must be older. |
| `epc_nodes` | Queryable approved core and PLMN scope for downstream checks. | `version_id uuid`, `studio_id text`, `name text`, `core_adapter text`, `mcc text`, `mnc text`, `tac integer`, `apn text`. | PK `(version_id, studio_id)`, FK version. Adapter `srsepc`, MCC `001`, MNC 2–3 digits with leading zeros preserved, TAC 1–65535, APN as in schema. Names follow schema. |
| `enodebs` | Approved eNodeB identity, owner, and bandwidth available for cell joins. | `version_id uuid`, `studio_id text`, `epc_studio_id text`, `name text`, `enb_id integer`, `n_prb smallint`. | PK `(version_id, studio_id)`, FK version and composite FK to same-version EPC. Unique `(version_id, epc_studio_id, enb_id)`. LTE ID 0–1048575, PRBs in 6/15/25/50/100, name as in schema. |
| `cells` | Approved cell inventory and PCI/EARFCN lookup for detection. | `version_id uuid`, `studio_id text`, `enodeb_studio_id text`, `name text`, `cell_id smallint`, `pci smallint`, `tac integer`, `dl_earfcn integer`, `ul_earfcn integer` nullable, `rf_port smallint`, `root_seq_idx smallint`, `ho_active boolean`, `rf_attenuation_db double precision`. | PK `(version_id, studio_id)`, FK version and composite FK to same-version eNodeB. Unique LTE cell ID and RF port per parent/version. Cell ID 0–255, PCI 0–503, TAC 1–65535, DL 2750–3449, explicit UL = DL + 18000, RF port 0–2, PRACH root 0–837, attenuation finite 0–80, handover false. Transaction validates count, order and cross-node radio rules. Index `(version_id, dl_earfcn, pci)` without enforcing global PCI uniqueness. |
| `neighbor_relations` | Relational projection for explicit approved directional neighbor declarations in v2. Central retention would bind the declaration to an approved revision. | `version_id uuid`, `from_cell_studio_id text`, `to_cell_studio_id text`, `relation_kind text`. | PK `(version_id, from_cell_studio_id, to_cell_studio_id)`, FK version, two composite FKs to same-version cells. Reject self-relations; kind reserved as `declared`. V1 publication inserts zero rows. V2 approval projects explicit declarations. There is no Studio-native neighbor configuration to populate it. |
| `sensor_registry` | Centrally provisioned identity and read scope for RoGuard consumers. A sensor here is the consumer, not a simulated UE. | `id uuid`, `environment_id uuid`, `studio_source_id uuid`, `auth_user_id uuid`, `label text`, `created_at timestamptz`, `revoked_at timestamptz` nullable. | PK `id`, FK environment and `auth.users(id)`, unique Auth principal, label 1–100. Read authorization requires exact environment/source and an enabled enrollment. Multiple consumers may read from the same source with separate principals. |
| `topology_change_requests` | Durable publication intent, authorization decision and idempotency record. Supports future reviewer decisions without making an unapproved candidate a baseline. | `id uuid`, `topology_id uuid`, `request_key uuid`, `request_sha256 text`, `operation text`, `studio_revision integer`, `candidate_document jsonb`, `expected_version integer`, `requested_by uuid`, `reason text`, `status text`, `created_at timestamptz`, `decided_by uuid` nullable, `decided_at timestamptz` nullable, `decision_reason text` nullable, `restored_from_version_id uuid` nullable. | PK `id`, FKs topology and actor profiles, same-topology FK to optional restore version. Unique `(topology_id, id)` and `(topology_id, requested_by, request_key)`. Operation `publish\|restore`, restore target required only for restore. Revision > 0, expected version ≥ 0, reason 5–500 trimmed characters, hash 64 lowercase hex. Status `pending\|approved\|rejected`; decision fields all null while pending and all set when terminal. Pending publication reserves version identity in nullable `candidate_version_id uuid`, `candidate_version integer`, and `content_sha256 text`. These fields are set together and unique by candidate UUID and topology/version number. |
| `audit_logs` | Append-only cloud account of approval, rejection, and restoration, correlated to the public request or version. | `id bigint` generated identity, `environment_id uuid`, `topology_id uuid`, `change_request_id uuid`, `version_id uuid` nullable, `actor_profile_id uuid`, `action text`, `details jsonb`, `occurred_at timestamptz`. | PK `id`, FKs environment, topology, request, optional version, and profile. Composite FKs enforce matching environment and topology for all references. Actions `approved\|rejected\|restored`, version required for approved/restored only. Details are allowlisted metadata and contain no credentials or observation bodies. |
| `environment_memberships` | Supporting table for environment-scoped roles. Avoids a global publisher flag on profiles. | `environment_id uuid`, `profile_id uuid`, `role text`, `created_at timestamptz`, `revoked_at timestamptz` nullable. | PK `(environment_id, profile_id)`, FKs environment and profile. Roles `viewer\|editor\|publisher\|admin`. Human users and machine consumer principals have distinct access paths. |

Create unique target keys for all composite FKs, including `topologies(environment_id, id)`. Bind the audit version to the same request when present. Allocate monotonically increasing per-topology versions under a topology row lock. Each committed version is approved and immutable, including its normalized rows. Version activation, request status and audit entries commit together. Index membership, enrollment, version lookup, and audit history paths used by the RPCs.

Publication by a publisher or admin creates a pending change request with an explicit reason, a reserved version UUID and number, and a content hash. Its candidate document and provenance are immutable. A separate review workflow will promote a candidate using the reserved identifiers and activate it explicitly. Validation failures and stale writes roll back the entire publication. They create no topology, change request or audit row. Keep any operational error logging outside that transaction and free of document bodies. See the [RPC and authorization contract](supabase-rpc.md).

## Review storage

The review migration adds `topology_change_requests.base_active_version_id uuid` with a same-topology foreign key. Publication captures that pointer while holding the topology lock. It also adds private `change_request_evidence` with `change_request_id uuid` as both primary key and foreign key and an optional immutable text reference. The evidence itself stays with its source. Decisions use the existing status, reviewer, timestamp and reason columns. Approval writes version-specific EPCs, eNodeBs, cells and declared neighbors from the submitted document and advances the existing single active pointer. Rejection retains the candidate and reference in the request history. Both actions write `audit_logs`.

The original v1 projection has no neighbors. [Topology v2](topology-v2.schema.json) supports explicit declared neighbor rows. The submission and review functions share validation, and approval rechecks the stored hash before promoting a candidate.
