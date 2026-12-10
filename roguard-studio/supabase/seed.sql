-- Illustrative fixture for a fresh local Supabase database only.
-- Authentication rows are UUID anchors with no login credentials.
begin;

do $$
declare
    publisher_id constant uuid := 'e1dfca8d-dbec-4f32-8c0c-cb0a3b65b931';
    consumer_id constant uuid := 'b0f8f020-66bb-45a6-9ad9-e13c33c850c0';
    environment_key constant uuid := '9fe1ffed-71ac-4244-914c-dfa9f8cf4a41';
    source_key constant uuid := '126614f4-5804-4c9c-a0f3-82968188e147';
    topology_key constant uuid := 'd31391f5-26fc-499f-aecb-362240f11e05';
    request_id constant uuid := '22839045-5d98-45a1-810d-66bdac947513';
    version_key constant uuid := 'f66c0547-0049-44ef-a6ee-64af7dfb269f';
    approval_time constant timestamptz := transaction_timestamp();
    approval_reason constant text := 'Approve the illustrative single-cell LTE baseline';
    baseline constant jsonb := $baseline$
{
  "schema_version": "roguard.lte-baseline.v1",
  "technology": "lte",
  "runtime": "srsran_4g",
  "transport": "zeromq",
  "band": 7,
  "name": "Single-cell LTE laboratory",
  "execution_adapter": "legacy",
  "epc_nodes": [
    {
      "id": "epc-1",
      "name": "EPC 1",
      "core_adapter": "srsepc",
      "mcc": "001",
      "mnc": "01",
      "tac": 7,
      "apn": "srsapn"
    }
  ],
  "enodebs": [
    {
      "id": "enb-1",
      "name": "eNodeB 1",
      "epc_id": "epc-1",
      "enb_id": 411,
      "n_prb": 50,
      "cells": [
        {
          "id": "cell-1",
          "name": "Cell 1",
          "cell_id": 1,
          "pci": 1,
          "tac": 7,
          "dl_earfcn": 3350,
          "ul_earfcn": 21350,
          "rf_port": 0,
          "root_seq_idx": 128,
          "ho_active": false,
          "rf_attenuation_db": 0
        }
      ]
    }
  ],
  "ues": [
    {
      "id": "ue-1",
      "name": "UE 1",
      "epc_id": "epc-1",
      "dl_earfcn": 3350,
      "path_attenuation_db": {}
    }
  ],
  "neighbor_relations": []
}
$baseline$;
begin
    insert into auth.users (id) values (publisher_id), (consumer_id);
    insert into roguard_private.profiles (id, display_name)
    values (publisher_id, 'Illustrative publisher');
    insert into roguard_private.environments (id, slug, name, created_by)
    values (environment_key, 'local-lte-lab', 'Local LTE lab', publisher_id);
    insert into roguard_private.environment_memberships (environment_id, profile_id, role)
    values (environment_key, publisher_id, 'publisher');
    insert into roguard_private.sensor_registry (environment_id, studio_source_id, auth_user_id, label)
    values (environment_key, source_key, consumer_id, 'Illustrative RoGuard consumer');
    insert into roguard_private.topologies (id, environment_id, studio_source_id, studio_topology_id)
    values (topology_key, environment_key, source_key, 'default');

    insert into roguard_private.topology_change_requests (
        id, topology_id, request_key, request_sha256, operation, studio_revision,
        candidate_document, expected_version, requested_by, reason, status,
        decided_by, decided_at, decision_reason
    ) values (
        request_id, topology_key, '7593b7dd-abf2-4498-8478-0f98b30d6318',
        '72e1fe6f2dcd89d5f2ab57d88dad1d9e2ada619d1704565b013ac1861aa2e86d', 'publish', 12,
        baseline, 0, publisher_id, approval_reason, 'approved',
        publisher_id, approval_time, approval_reason
    );

    insert into roguard_private.topology_versions (
        id, topology_id, version, studio_revision, schema_version, document,
        content_sha256, change_request_id, approved_by, approved_at
    ) values (
        version_key, topology_key, 1, 12, 'roguard.lte-baseline.v1', baseline,
        '00b2439f09bf39bf3f1bdb16858b9c777bb9363fc6bec9c427840c4a10d902a0', request_id, publisher_id, approval_time
    );

    insert into roguard_private.epc_nodes (version_id, studio_id, name, mcc, mnc, tac, apn)
    values (version_key, 'epc-1', 'EPC 1', '001', '01', 7, 'srsapn');
    insert into roguard_private.enodebs (version_id, studio_id, epc_studio_id, epc_tac, name, enb_id, n_prb)
    values (version_key, 'enb-1', 'epc-1', 7, 'eNodeB 1', 411, 50);
    insert into roguard_private.cells (
        version_id, studio_id, enodeb_studio_id, enb_id, channel_bandwidth_khz, name,
        cell_id, pci, tac, dl_earfcn, ul_earfcn, rf_port, root_seq_idx, rf_attenuation_db
    ) values (
        version_key, 'cell-1', 'enb-1', 411, 10000, 'Cell 1',
        1, 1, 7, 3350, 21350, 0, 128, 0
    );

    update roguard_private.topologies set active_version_id = version_key where id = topology_key;
    insert into roguard_private.audit_logs (
        environment_id, topology_id, change_request_id, version_id, actor_profile_id, action
    ) values (environment_key, topology_key, request_id, version_key, publisher_id, 'approved');
end;
$$;

commit;
