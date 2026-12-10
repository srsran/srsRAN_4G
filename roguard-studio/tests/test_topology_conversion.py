import json
from copy import deepcopy
from pathlib import Path
from uuid import UUID

import pytest

from app.topology_conversion import (
    V1, V2, BaselineDocument, NeighborRelation, import_snapshot, project_topology,
)

EXAMPLE = Path(__file__).resolve().parents[1] / 'docs/contracts/topology-example.json'


@pytest.fixture
def document():
    return json.loads(EXAMPLE.read_text())


def snapshot(document):
    return {
        'document': document,
        'topology_id': 'd31391f5-26fc-499f-aecb-362240f11e05',
        'version_id': 'f66c0547-0049-44ef-a6ee-64af7dfb269f',
        'version': 5,
        'studio_revision': 12,
        'studio_topology_id': 'remote-studio-design',
        'environment_id': '122ec1b0-b71a-4fd2-b227-34245267fe52',
        'active': True,
    }


def matrix_document(document):
    document = deepcopy(document)
    document['execution_adapter'] = 'matrix-iq-v2'
    core = {**document['epc_nodes'][0], 'id': 'epc-2'}
    document['epc_nodes'].append(core)
    enb = deepcopy(document['enodebs'][0])
    enb.update(id='enb-2', epc_id='epc-2')
    enb['cells'][0]['id'] = 'cell-2'
    document['enodebs'].append(enb)
    document['enodebs'][0]['cells'].append({
        **document['enodebs'][0]['cells'][0], 'id': 'cell-3', 'pci': 6, 'rf_port': 1, 'cell_id': 2,
    })
    document['ues'].append({**document['ues'][0], 'id': 'ue-2', 'epc_id': 'epc-2'})
    document['ues'][0]['path_attenuation_db'] = {'cell-3': 12.5}
    return document


def test_illustrative_round_trip(document):
    read = snapshot(document)
    draft = import_snapshot(read, local_id='new-local-project')
    assert draft.topology.id == 'new-local-project'
    assert draft.topology.revision == 0
    assert draft.origin.studio_revision == 12
    assert draft.origin.version_id == UUID(read['version_id'])
    assert draft.requires_local_setup
    assert [(link.kind, link.source, link.target) for link in draft.topology.links] == [('s1', 'epc-1', 'enb-1')]
    serialized = project_topology(draft.topology.model_dump(mode='json'))
    assert json.loads(serialized.model_dump_json()) == document
    assert 'environment_id' not in serialized.model_dump()
    assert 'version_id' not in serialized.model_dump()


def test_multiple_cells_and_enbs_preserve_ids_and_declared_neighbors(document):
    document = matrix_document(document)
    document.update(schema_version=V2, neighbor_relations=[
        {'from_cell_id': 'cell-1', 'to_cell_id': 'cell-2', 'relation_kind': 'declared'},
    ])
    draft = import_snapshot(snapshot(document), local_id='preview')
    serialized = project_topology(draft.topology, schema_version=draft.schema_version,
                                  neighbor_relations=draft.neighbor_relations)
    assert serialized.model_dump(mode='json') == document
    enb = next(node for node in draft.topology.nodes if node.id == 'enb-1')
    enb.name = 'Edited base station'
    enb.cells[0].config.pci = 4
    edited = project_topology(draft.topology, schema_version=V2, neighbor_relations=draft.neighbor_relations)
    assert edited.enodebs[0].id == 'enb-1'
    assert edited.enodebs[0].name == 'Edited base station'
    assert edited.enodebs[0].cells[0].id == 'cell-1'
    assert edited.neighbor_relations[0].to_cell_id == 'cell-2'
    assert edited.enodebs[1].cells[0].pci == 1  # Reuse across EPCs is valid.


def test_projection_keeps_leading_zeros_and_excludes_local_settings(document):
    draft = import_snapshot(snapshot(document), local_id='local')
    for node in draft.topology.nodes:
        node.config.mnc = '007'
        node.config.bind_addr = '127.0.17.99'
        node.config.device_id = 'private_device'
    draft.topology.nodes[-1].config.imsi = '001007000000099'
    projected = project_topology(draft.topology)
    assert projected.epc_nodes[0].mcc == '001'
    assert projected.epc_nodes[0].mnc == '007'
    wire = projected.model_dump_json()
    for omitted in ('private_device', '127.0.17.99', '001007000000099',
                    'imsi', 'password', 'measurements', 'observation', 'mme_addr', 'tx_port'):
        assert omitted not in wire
    assert import_snapshot(snapshot(projected.model_dump()), local_id='another').topology.nodes[0].config.mnc == '007'


@pytest.mark.parametrize(('field', 'value'), [
    ('pci', 504), ('pci', '1'), ('tac', 8), ('ul_earfcn', 21351), ('ho_active', True),
    ('dl_earfcn', 3449), ('rf_port', 1), ('root_seq_idx', 838),
])
def test_invalid_radio_fields(document, field, value):
    document['enodebs'][0]['cells'][0][field] = value
    with pytest.raises(ValueError):
        BaselineDocument.model_validate(document)


def test_missing_required_fields_and_unknown_fields(document):
    del document['enodebs'][0]['cells'][0]['ul_earfcn']
    document['ues'][0]['password'] = 'fixture-only'
    with pytest.raises(ValueError) as failure:
        BaselineDocument.model_validate(document)
    assert 'ul_earfcn' in str(failure.value)
    assert 'fixture-only' not in str(failure.value)
    assert 'password' in str(failure.value)


@pytest.mark.parametrize('failure', ['epc', 'attenuation', 'self', 'unknown', 'duplicate', 'v1'])
def test_invalid_relationships(document, failure):
    document = matrix_document(document)
    if failure == 'epc':
        document['enodebs'][0]['epc_id'] = 'missing'
    elif failure == 'attenuation':
        document['ues'][0]['path_attenuation_db']['cell-2'] = 3
    else:
        document['schema_version'] = V1 if failure == 'v1' else V2
        target = {'self': 'cell-1', 'unknown': 'missing'}.get(failure, 'cell-2')
        relation = NeighborRelation(from_cell_id='cell-1', to_cell_id=target, relation_kind='declared')
        document['neighbor_relations'] = [relation.model_dump()] * (2 if failure == 'duplicate' else 1)
    with pytest.raises(ValueError):
        import_snapshot(snapshot(document), local_id='local')


def test_projection_rejects_plmn_mismatch_in_studio_state(document):
    draft = import_snapshot(snapshot(document), local_id='local')
    draft.topology.nodes[-1].config.mnc = '02'
    with pytest.raises(ValueError, match='PLMN'):
        project_topology(draft.topology)


def test_projection_does_not_allocate_missing_frontend_identity_or_fill_plmn(document):
    design = import_snapshot(snapshot(document), local_id='local').topology.model_dump(mode='json')
    missing_identity = deepcopy(design)
    del missing_identity['nodes'][1]['cells'][0]['id']
    with pytest.raises(ValueError, match='explicit cell ID'):
        project_topology(missing_identity)
    del design['nodes'][0]['config']['mnc']
    with pytest.raises(ValueError, match='mnc'):
        project_topology(design)
