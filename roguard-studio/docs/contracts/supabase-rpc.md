# Studio and RoGuard integration contract

Studio's topology publication and cloud read endpoints have been removed. This document records the previous design and the database migration contracts.

This is the v1 database contract for Developer 2. The database layout and ERD are in [database architecture](database-architecture.md). The baseline document is defined by [topology.schema.json](topology.schema.json) and demonstrated in [topology-example.json](topology-example.json). The Studio HTTP endpoint is planned. The SQL migration implements the database interfaces marked below. Publication queues review and leaves the active baseline untouched.

## Studio source parameters and publication mapping

Studio sends `srsran.studio.topology.v2` to its local CRUD API. The publication service loads that saved document and projects it into `roguard.lte-baseline.v1`. Environment ID, topology ID, source ID, revision and approval metadata belong in the operation envelope or server records.

| Studio scope | Actual source fields and limits | V1 publication |
|---|---|---|
| Design | ID, name, local revision, nodes, S1/ZeroMQ/annotation links, groups, positions, mobility plans, and adapter selection `auto\|legacy\|matrix-iq-v2`. Graph links are configuration. | Project name and resolved adapter. Resolve effective ownership through the selected adapter and use explicit EPC references in the projection. Links, groups, coordinates, and planned mobility stay local. |
| EPC | `core_adapter` srsEPC/Open5GS selection, MCC fixed to synthetic `001`, MNC 2–3 digits, TAC 1–65535, APN, loopback MME address and logging. | srsEPC, PLMN, TAC, APN, stable ID, name. Open5GS execution remains unavailable and an Open5GS design is ineligible for v1. |
| eNodeB | 20-bit eNodeB ID, core ownership, PLMN, PRBs, loopback S1/GTP and MME addresses, gains 0–100, radio device ID, ZeroMQ TX/RX ports 1024–65535, log/metric flags, and AWGN settings where rendered. Model accepts 75 PRBs, which current admission rejects. Legacy configured base rate is 23.04 Msps. Matrix runtime derives sample rate from bandwidth. | Stable ID, name, core reference, eNodeB ID, PRBs. Validate source PLMN matches EPC and derive approved eNodeB PLMN from its EPC. Bindings, gains, ports, metrics settings, runtime sample rate, and AWGN stay local. |
| Owned cell | Stable ID and name, LTE cell ID 0–255, PCI 0–503, TAC 1–65535, DL EARFCN 2750–3449, optional UL EARFCN 20750–21449, configured RF port 0–4, PRACH root 0–837, handover flag, attenuation 0–80 dB. The in-memory model permits up to five owned cells. | All listed cell fields. V1 limits each eNodeB to three cells, with RF ports 0–2, paired UL = DL + 18000 when explicit, and handover false. A null UL preserves the design's implicit pairing. |
| UE | Stable ID and name, synthetic IMSI, PLMN/APN, search EARFCN, core and radio environment, gains, ZeroMQ device/endpoints, fixed lab namespace, logging and metrics, per-cell path attenuation, and planned movement. | Stable ID, name, effective EPC reference, search EARFCN renamed `dl_earfcn`, and per-cell attenuation. The effective carrier group is derivable from EPC and EARFCN. Subscriber identities and keys, UE APN duplication, bindings, and private artifacts stay local. |
| Neighbors | Studio has no explicit neighbor configuration. Planned links, scenario metadata and handover flags provide no approved neighbor list. | `neighbor_relations` must be empty. No neighbor or handover inference. |

Model support, adapter admission and native evidence are distinct. Legacy direct mode uses one EPC/eNodeB/cell/UE. Legacy co-channel mode uses one EPC and UE with two or three total 50-PRB cells. Matrix mode admits at most two EPCs, four eNodeBs and four total cells, with at most three co-channel cells per eNodeB and UE capacity bounded by host resources. Schema limits include the Studio graph ceiling of 100 process/annotation nodes. Host readiness and an exact native acceptance record are independent of publication. Review [Studio models](../../backend/app/models.py), [adapter compatibility](../../backend/app/compatibility.py), [matrix validation](../../backend/app/network.py), and the [native capability matrix](../NETWORK_CAPABILITY_MATRIX.md).

## Validation and authority

1. The Studio server checks local session and trusted Origin, verifies the publisher's Supabase Auth access token, and loads the exact saved revision of the requested local topology. It obtains the Studio source UUID from its local Store and resolves the cloud topology within the enrolled source scope. It rejects a mismatched source, topology ID, or revision. A browser never supplies the projected document, deciding actor, Studio source ID, or approval timestamp.
2. Studio reuses design and adapter validation. It requires `valid` and `adapter_supported`, and does not require `environment_ready` or `native_verified`. It rejects adapter-ignored core assignments that would make the projection diverge from effective ownership. It checks core and node PLMN consistency, cell and EPC TAC consistency, and publishes the selected adapter rather than `auto`.
3. The trusted writer validates the closed schema and cross-record invariants. These include unique component/cell IDs across the document, resolvable EPC and attenuation references, ordered contiguous RF ports, and matching UE carrier groups. Require 1–4 total cells, at most 100 combined EPCs/eNodeBs/UEs, at least one eNodeB and UE per EPC, and at least one fixed-frequency UE per EPC/carrier. Enforce selected adapter count and bandwidth limits, Band 7 carrier fit, valid UL pairing, and matrix-specific validation such as unique PCI within a core/carrier, distinct sibling PCI modulo three and equal bandwidth within a core/carrier. Reuse Studio rules for any stricter adapter-specific checks. JSON Schema covers shape and scalar ranges. Cross-field and native eligibility checks belong to the writer.
4. In Supabase, authorize the verified actor against environment membership and enrollment. Under the topology row lock, resolve idempotent replay first, compare the expected latest submitted or approved version, then commit the pending request and its immutable version identity and document. The approval workflow will create the approved relational projection and manage the active pointer separately. Require nondecreasing Studio revision for ordinary publication and reject a different document for a previously published ordinary revision. An explicit restore can refer to an older revision. Do not accept further fields in the browser request.

## Endpoints and RPCs

| Interface | Input and caller | Behavior |
|---|---|---|
| Studio `POST /api/topologies/{studio_topology_id}/publish` | Local session, trusted Origin and verified cloud user access token. Body below. | Load and project the saved revision, call the writer RPC, and return the receipt. A publication uses a snapshot, so edits after the revision check do not change the submitted payload. |
| Supabase `publish_topology_v1` | Named arguments `p_topology_id uuid`, `p_studio_source_id uuid`, `p_studio_topology_id text`, `p_studio_revision integer`, `p_expected_version integer`, `p_request_key uuid`, `p_actor_id uuid`, `p_reason text`, `p_document jsonb`. Trusted Studio backend only. | For an existing topology, use the same pending-publication behavior as `publish_topology`. The existing named argument signature is preserved. |
| Supabase `publish_topology` | Same named arguments as `publish_topology_v1`, plus `p_environment_id uuid DEFAULT NULL`. Backend only. | Save an immutable pending revision. To create a topology, pass null as `p_topology_id` and supply the verified environment ID for an enrolled source. Reuse cloud topology identity on a retry. |
| Supabase `list_topologies` | `p_environment_id uuid`. Environment members. | Array of topology IDs, source/local IDs, creation time, active version ID and latest version number. |
| Supabase `list_topology_versions` | `p_topology_id uuid`. Environment members. | Array ordered newest first with the snapshot fields below except `document` and `active`. |
| Supabase `get_topology_snapshot` | `p_topology_id uuid`, `p_version integer`. Environment members. | Returns `topology_id`, `version_id`, `version`, `studio_revision`, `content_sha256`, `publication_status`, `recorded_at`, `document`, and `active`. Includes pending history. |
| Supabase `compare_topology_versions` | `p_topology_id uuid`, `p_from_version integer`, `p_to_version integer`. Environment members. | Returns the topology ID, both version numbers and hashes, `metadata_changed`, and arrays `epc_nodes`, `enodebs`, `cells`, and `ues`. Each change contains `id`, `change` (added, removed or modified), `before`, and `after`. Cells include their parent logical `enodeb_id`. |
| Supabase `get_active_topology` | `p_environment_id uuid`, `p_studio_source_id uuid`, `p_studio_topology_id text`. Enrolled sensor or environment member. | Returns only the active approved baseline. Equivalent to `get_approved_topology_v1` with a null version. |
| Supabase `get_approved_topology_v1` | `p_environment_id uuid`, `p_studio_source_id uuid`, `p_studio_topology_id text`, `p_version integer DEFAULT NULL`. RoGuard enrolled principal or environment member. | Resolve a baseline by scope. Null version returns the active revision. A positive version returns that historical approved revision. Return the read envelope below. |
| Future Supabase `restore_topology_v1` | `p_topology_id uuid`, `p_restore_version integer`, `p_expected_version integer`, `p_request_key uuid`, `p_actor_id uuid`, `p_reason text`. Trusted backend with a verified environment admin. | Copy a compatible historical approved document to a new monotonically numbered version with restore provenance. Use the same transaction and receipt as publication. Reserve for an admin workflow. |

Scope lookups through a deployed Studio backend must verify that the caller has access to the cloud topology before revealing enrollment details. Use `404` for out-of-scope resources. Within a visible environment, return `403` when the actor lacks the requested write role.

### Studio publication request

Send the cloud topology UUID when available and the last saved Studio revision. For a new topology send a null topology ID. The backend supplies the verified environment ID to the writer. Use the latest version number from the topology or version list as the precondition. Send zero only before the first version. Generate a new request UUID for a distinct submission and reuse it for retries.

```json
{
  "topology_id": "d31391f5-26fc-499f-aecb-362240f11e05",
  "studio_revision": 12,
  "expected_version": 0,
  "request_key": "7593b7dd-abf2-4498-8478-0f98b30d6318",
  "reason": "Approve the validated single-cell LTE design"
}
```

### Publication response

Use HTTP `200` for successful submission or replay. The receipt identifies the pending version. It does not activate the version. An unchanged submission returns the existing version identity, Studio revision, schema version, hash and `publication_status: "unchanged"`. It creates no request or version, so there is no new receipt to look up.

```json
{
  "topology_id": "d31391f5-26fc-499f-aecb-362240f11e05",
  "version_id": "f66c0547-0049-44ef-a6ee-64af7dfb269f",
  "version": 1,
  "studio_revision": 12,
  "schema_version": "roguard.lte-baseline.v1",
  "request_key": "7593b7dd-abf2-4498-8478-0f98b30d6318",
  "change_request_id": "22839045-5d98-45a1-810d-66bdac947513",
  "publication_status": "pending",
  "submitted_at": "2026-12-10T16:30:00Z",
  "content_sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
}
```

The illustrated hash is a placeholder. The server returns the actual digest. Read response shape uses the following required fields and types. The read response excludes approval reason, actor identity and idempotency keys from the machine reader.

| Read response field | Type and meaning |
|---|---|
| `environment_id`, `studio_source_id`, `topology_id`, `version_id` | UUID strings for the resolved scope and immutable revision. |
| `studio_topology_id` | String, original Studio design ID. |
| `version`, `studio_revision` | Positive integers. |
| `approved_at` | UTC timestamp string. |
| `active` | Boolean evaluated at read time. |
| `content_sha256` | 64 lowercase hex characters. |
| `document` | Object conforming to [topology.schema.json](topology.schema.json). Schema version is inside the document. |

### Error format

Studio normalizes application and dependency errors to the envelope below. For direct Supabase calls, use PostgREST's `code`, `message`, `details`, and `hint` envelope with the matching HTTP status. Domain RPC failures use `PT400\|PT403\|PT404\|PT409\|PT422` as appropriate, the stable application code as `message`, and a JSON-encoded safe details object or null as `details`. Platform authentication and network errors are mapped by the client adapter. Never forward database exception text or authorization headers to the Studio UI.

```json
{
  "error": {
    "code": "BASE_VERSION_CONFLICT",
    "message": "The latest topology version changed. Reload before publishing.",
    "details": { "expected_version": 0, "latest_version": 1 }
  }
}
```

| HTTP | Application code | Client handling |
|---|---|---|
| 400 | `INVALID_REQUEST` | Correct the request envelope. |
| 401 | `AUTH_REQUIRED` | Renew local session or sign in to Supabase as applicable. |
| 403 | `FORBIDDEN` | Publisher/admin authorization or trusted local origin required. |
| 404 | `ENVIRONMENT_NOT_FOUND`, `TOPOLOGY_NOT_FOUND`, `VERSION_NOT_FOUND`, `BASELINE_NOT_FOUND` | Check enrollment. A visible topology with no active or requested approved revision returns `BASELINE_NOT_FOUND`. |
| 409 | `STUDIO_REVISION_CONFLICT`, `BASE_VERSION_CONFLICT`, `IDEMPOTENCY_CONFLICT`, `REVISION_ALREADY_PUBLISHED` | Reload and review before a distinct approval. Details may give authorized current and expected revision/version. |
| 422 | `INVALID_TOPOLOGY`, `UNSUPPORTED_PROFILE`, `UNSUPPORTED_SCHEMA_VERSION` | Correct design or use compatible software. Details may include a `path` identifying the invalid payload section. |
| 503 | `BASELINE_STORE_UNAVAILABLE` | Preserve local work. Retry an uncertain publication using the original key. |

## Versioning and retries

- Studio revision tracks the saved design. Cloud version tracks submitted changes. Review and activation preserve the assigned version identity. Schema version tracks wire compatibility. Do not substitute one for another. Restore creates a new cloud version with the original Studio revision and document. The next ordinary publish must satisfy the highest prior ordinary publication revision, including after a restore.
- Hash the UTF-8 RFC 8785 canonical JSON bytes with SHA-256. Sort EPC, eNodeB and UE arrays by ASCII Studio ID and cell arrays by RF port before canonicalization. Hash the document alone for content identity. Hash a canonical request object of operation, actor ID, topology ID, Studio revision, expected version, trimmed reason, document digest, and restore target (null for publish) for idempotency. Store and compare the server-computed fingerprints.
- Scope the idempotency key by topology and actor. Matching request fingerprints return the original receipt even if the latest version has advanced. Different fingerprints on the same key return `IDEMPOTENCY_CONFLICT`. A success receipt must remain recoverable after a later Studio save. Studio preflights retries against the stored request using the original browser envelope (topology ID, Studio route ID, revision, expected version, reason and key) before requiring the local revision to still be available. Do this via trusted `get_publication_receipt_v1(p_topology_id uuid, p_studio_topology_id text, p_studio_source_id uuid, p_actor_id uuid, p_request_key uuid, p_studio_revision integer, p_expected_version integer, p_reason text)`, with the same enrollment and role checks as publish. Return the stored receipt or null if no committed request exists. A first-publication retry without a cloud ID can repeat `publish_topology` with its original environment/source/local identity and payload. A conflicting envelope gets `IDEMPOTENCY_CONFLICT`. If preflight and the local stale check race with a commit, a subsequent same-key retry can recover the receipt.
- A different document for an already submitted Studio revision returns `REVISION_ALREADY_PUBLISHED`. The same document as the latest pending or approved version returns `unchanged` when submitted with the current base and a fresh key. To reactivate a prior design, use a reviewed restore or save a new Studio revision and publish it.
- The read RPC has no dependency on the Studio session, live runtime or evidence stream. RoGuard resolves the exact workspace/source/topology and compares only native observed PCI and EARFCN to approved cells. Where trustworthy core scope is available it can narrow the candidates. Zero matches, one match, multiple matches and unavailable baseline must be distinguishable. Duplicate matches cannot establish cell identity. Configured PLMN, TAC, EARFCN and inferred ECI remain design context, and neighbor rows provide no native evidence.
- Persist baseline version and digest with each evaluation, or record why comparison was unavailable. Replay previously evaluated events against their pinned version. For historical events with no recorded selection, leave evaluation unavailable unless an explicit baseline version is supplied for a separate analysis. A cloud outage is distinct from a confirmed missing baseline or a cell mismatch.

Canonical JSON is defined by [RFC 8785](https://www.rfc-editor.org/rfc/rfc8785). Custom RPC HTTP statuses use [PostgREST error conventions](https://docs.postgrest.org/en/stable/references/errors.html).

## Authentication and authorization

- Humans use Supabase Auth and have a profile and active environment membership. Environment members can list, inspect and compare versions within scope. Publisher and admin can submit candidates with a reason. Approval, activation and restore remain separate workflows. Studio's cookie provides local session access only. Carry the verified cloud identity across the local boundary, for example using a dedicated cloud-token header so the existing Studio bearer boundary stays intact. Validate signature, issuer/project, audience and expiry server-side, and check active account/membership. Never accept actor claims from the publication body.
- RoGuard uses a dedicated Supabase Auth principal per enrolled consumer and calls only the approved-read RPC. Resolve the principal via `auth.uid()` and match `sensor_registry` environment and source with revocation checked at each read. Store the consumer's session/refresh credentials server-side. The Studio evidence bearer is for the local evidence API.
- The write and receipt RPCs are backend-only. For PostgREST access, grant execution only to the server credential role, with actor and source supplied by the trusted Studio backend and membership checked again in the RPC. A Supabase secret credential is elevated. Use it only on a trusted managed backend. For workstation deployments, the managed publication gateway owns the elevated credential. The gateway verifies the user access token and the request's enrolled source credential independently, derives the actor and source from those verifications, and restricts the source credential to its enrolled environment/source. A source credential for publication is separate from the evidence bearer. Use HTTPS for this boundary. Both proofs are required for writes and receipt lookup from a workstation. Never ship it with the local application. Provision and revoke environments, memberships and sensor enrollments administratively in v1.
- Keep the underlying tables in a private schema. Revoke direct table and function access by default. Explicitly grant the approved-read RPC to authenticated principals, then enforce its scope in the function. Use RLS with scoped policies on any exposed tables. If an RPC needs definer privileges to access private tables, use a narrowly privileged owner, fixed empty search path, fully qualified objects, explicit grants and membership checks. Human and sensor callers cannot update active pointers, published versions or projections directly. Database tests must exercise cross-environment reads, revoked principals and anonymous RPC execution. [Supabase database functions](https://supabase.com/docs/guides/database/functions) · [Supabase RLS](https://supabase.com/docs/guides/database/postgres/row-level-security)

## Administrator review

Publication and activation are separate transactions. Submission reserves a version and records the active baseline UUID at that moment. The publication precondition `p_expected_version` still refers to the latest submitted or approved history entry. The approval precondition compares the captured active UUID to the current active UUID. The two checks serve different purposes when multiple submissions await review.

| Function | Arguments | Access and result |
|---|---|---|
| `submit_topology_change` | All named `publish_topology` arguments, plus optional `p_evidence_reference text` after `p_environment_id`. | Trusted publisher backend only. Uses the existing publication and idempotency rules. The optional immutable reference is an opaque identifier of up to 200 ASCII letters, digits, dots, underscores, colons or hyphens, starting with a letter or digit. For example `run:42`. The database stores the reference without fetching evidence. |
| `get_pending_change_requests` | `p_environment_id uuid`. | Environment administrator with a Supabase Auth token. Returns pending receipts with the candidate document, submitter, reason, evidence reference, captured and current active UUIDs, and a `stale` flag. |
| `approve_topology_change` | `p_request_id uuid`, `p_comment text`. | Environment administrator only. Locks the topology, verifies that the candidate was based on the current active baseline, revalidates the document and hash, and promotes the reserved version ID and number. It writes the relational projection, decision, single active pointer and audit event in one transaction. |
| `reject_topology_change` | `p_request_id uuid`, `p_comment text`. | Environment administrator only. Records the decision and audit event. The candidate and evidence reference stay in history, and the active baseline stays in place. A stale submission can still be rejected. |

The review RPCs derive reviewer identity from `auth.uid()` and require a trimmed 5–500 character comment. They return the publication receipt with `publication_status` set to `approved` or `rejected`, plus `reviewer_id`, `decided_at`, `review_comment`, `evidence_reference`, and `active_version_id`. Approval of a first version works when the captured and current active UUIDs are both null. A repeated decision returns `409 CHANGE_ALREADY_DECIDED`. An outdated approval returns `409 ACTIVE_BASE_CONFLICT` with both baseline UUIDs. Submit a revised candidate against the current history after reviewing the new baseline. Missing or out-of-scope requests return `404 CHANGE_REQUEST_NOT_FOUND`. In-scope non-admin reviewers receive `403 FORBIDDEN`. Changing the evidence reference on a retry returns `409 IDEMPOTENCY_CONFLICT`.

Approved baselines can now use either [v1](topology.schema.json) or [v2](topology-v2.schema.json). V1 still requires an empty neighbor list. V2 accepts explicitly declared directed neighbor pairs between existing cells in the same version. Each object carries `from_cell_id`, `to_cell_id`, and `relation_kind: "declared"`. Canonicalization sorts these pairs by source and destination before hashing. No self-pairs or duplicates are accepted. Developer 2 can keep sending v1 until the client supports explicit neighbor declarations. Consumers must recognize v2 before a v2 baseline is activated for their sources. Neighbor declarations provide design context and do not imply observed neighbors, handover support or an srsRAN runtime configuration change.

EPC, eNodeB and cell additions, removals and parameter edits are expressed by submitting the full updated document while retaining logical IDs for existing entities. Changing the configured eNodeB LTE ID or LTE cell ID changes the generated ECI. PLMN edits remain subject to the synthetic MCC `001` and MNC rules. Approval updates the cloud baseline only. A runtime observation, evidence reference or rejected request cannot initiate a decision, reconfigure srsRAN, or update a model.
