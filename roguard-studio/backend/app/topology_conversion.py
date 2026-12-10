"""Pure conversion between Studio designs and the cloud baseline contract."""
from collections import defaultdict
from dataclasses import dataclass
from typing import Annotated, Literal
from uuid import NAMESPACE_URL, UUID, uuid5

from pydantic import ConfigDict, Field, ValidationError, model_validator

from .compatibility import CHANNEL_MHZ, selected_adapter
from .models import Cell, CellConfig, Component, Config, Link, Strict, Topology
from .network import core_for, environment_id

V1 = 'roguard.lte-baseline.v1'
V2 = 'roguard.lte-baseline.v2'
SchemaVersion = Literal['roguard.lte-baseline.v1', 'roguard.lte-baseline.v2']
Identifier = Annotated[str, Field(pattern=r'^[A-Za-z0-9_-]{1,80}$')]
Name = Annotated[str, Field(min_length=1, max_length=80, pattern=r'^[^\x00-\x1f\x7f]+$')]
TAC = Annotated[int, Field(ge=1, le=65535)]
EARFCN = Annotated[int, Field(ge=2750, le=3449)]
Attenuation = Annotated[float, Field(ge=0, le=80)]
CELL_RADIO_FIELDS = {'cell_id', 'pci', 'tac', 'dl_earfcn', 'ul_earfcn', 'rf_port', 'root_seq_idx', 'ho_active'}


class LogicalEntity(Strict):
    model_config = ConfigDict(strict=True, hide_input_in_errors=True)
    id: Identifier
    name: Name


class BaselineEpc(LogicalEntity):
    core_adapter: Literal['srsepc']
    mcc: Literal['001']
    mnc: Annotated[str, Field(pattern=r'^[0-9]{2,3}$')]
    tac: TAC
    apn: Annotated[str, Field(pattern=r'^[a-z][a-z0-9-]{0,39}$')]


class BaselineCell(LogicalEntity):
    cell_id: Annotated[int, Field(ge=0, le=255)]
    pci: Annotated[int, Field(ge=0, le=503)]
    tac: TAC
    dl_earfcn: EARFCN
    ul_earfcn: Annotated[int, Field(ge=20750, le=21449)] | None
    rf_port: Annotated[int, Field(ge=0, le=2)]
    root_seq_idx: Annotated[int, Field(ge=0, le=837)]
    ho_active: bool
    rf_attenuation_db: Attenuation


class BaselineEnb(LogicalEntity):
    epc_id: Identifier
    enb_id: Annotated[int, Field(ge=0, le=1048575)]
    n_prb: Literal[6, 15, 25, 50, 100]
    cells: list[BaselineCell] = Field(min_length=1, max_length=3)


class BaselineUe(LogicalEntity):
    epc_id: Identifier
    dl_earfcn: EARFCN
    path_attenuation_db: dict[Identifier, Attenuation] = Field(max_length=20)


class NeighborRelation(Strict):
    model_config = ConfigDict(hide_input_in_errors=True)
    from_cell_id: Identifier
    to_cell_id: Identifier
    relation_kind: Literal['declared']


class BaselineDocument(Strict):
    model_config = ConfigDict(strict=True, hide_input_in_errors=True)
    schema_version: SchemaVersion
    technology: Literal['lte']
    runtime: Literal['srsran_4g']
    transport: Literal['zeromq']
    band: Literal[7]
    name: str = Field(min_length=1, max_length=100, pattern=r'^[^\x00-\x1f\x7f]+$')
    execution_adapter: Literal['legacy', 'matrix-iq-v2']
    epc_nodes: list[BaselineEpc] = Field(min_length=1, max_length=2)
    enodebs: list[BaselineEnb] = Field(min_length=1, max_length=4)
    ues: list[BaselineUe] = Field(min_length=1, max_length=98)
    neighbor_relations: list[NeighborRelation] = Field(max_length=12)

    @model_validator(mode='after')
    def validate_design(self):
        cores = {epc.id: epc for epc in self.epc_nodes}
        cells = [cell for enb in self.enodebs for cell in enb.cells]
        entities = [*self.epc_nodes, *self.enodebs, *self.ues, *cells]
        if len({entity.id for entity in entities}) != len(entities):
            raise ValueError('Logical entity IDs must be unique')
        if len(entities) - len(cells) > 100 or len(cells) > 4:
            raise ValueError('Topology exceeds the publication limits')
        if {enb.epc_id for enb in self.enodebs} != cores.keys():
            raise ValueError('Each eNodeB needs an existing EPC and each EPC needs an eNodeB')
        if len({(enb.epc_id, enb.enb_id) for enb in self.enodebs}) != len(self.enodebs):
            raise ValueError('LTE eNodeB IDs must be unique within an EPC')

        carriers = defaultdict(list)
        for enb in self.enodebs:
            if [cell.rf_port for cell in enb.cells] != list(range(len(enb.cells))):
                raise ValueError('Cell RF ports must be contiguous and ordered')
            if len({cell.cell_id for cell in enb.cells}) != len(enb.cells):
                raise ValueError('LTE cell IDs must be unique within an eNodeB')
            if len({cell.dl_earfcn for cell in enb.cells}) != 1:
                raise ValueError('Sibling cells must share one downlink carrier')
            if len({cell.pci % 3 for cell in enb.cells}) != len(enb.cells):
                raise ValueError('Co-channel sibling cells need distinct PCI modulo three')
            for cell in enb.cells:
                if cell.ho_active or cell.tac != cores[enb.epc_id].tac:
                    raise ValueError('Cell TAC must match its EPC and handover must be disabled')
                if cell.ul_earfcn is not None and cell.ul_earfcn != cell.dl_earfcn + 18000:
                    raise ValueError('Explicit Band 7 UL EARFCN must equal DL EARFCN plus 18000')
                margin = min(cell.dl_earfcn - 2750, 3450 - cell.dl_earfcn) / 10
                if margin < CHANNEL_MHZ[enb.n_prb] / 2:
                    raise ValueError('Carrier bandwidth exceeds Band 7 boundaries')
                carriers[enb.epc_id, cell.dl_earfcn].append((enb.n_prb, cell))

        if {(ue.epc_id, ue.dl_earfcn) for ue in self.ues} != carriers.keys():
            raise ValueError('UEs and cells must share an EPC and carrier, with a UE on each carrier')
        for entries in carriers.values():
            if len({prbs for prbs, _ in entries}) != 1 or len({cell.pci for _, cell in entries}) != len(entries):
                raise ValueError('Each EPC/carrier requires equal bandwidth and distinct PCIs')
        for ue in self.ues:
            if ue.path_attenuation_db.keys() - {cell.id for _, cell in carriers[ue.epc_id, ue.dl_earfcn]}:
                raise ValueError('UE attenuation must reference cells on its own EPC/carrier')

        if self.execution_adapter == 'legacy' and (
            len(cores) != 1 or len(self.ues) != 1 or len(cells) > 3
            or self.ues[0].path_attenuation_db
            or (len(cells) > 1 and any(enb.n_prb != 50 for enb in self.enodebs))
            or (len(cells) == 1 and cells[0].rf_attenuation_db != 0)
        ):
            raise ValueError('Topology exceeds the legacy publication profile')

        cell_ids = {cell.id for cell in cells}
        pairs = {(relation.from_cell_id, relation.to_cell_id) for relation in self.neighbor_relations}
        if self.schema_version == V1 and pairs:
            raise ValueError('Declared neighbors require baseline v2')
        if len(pairs) != len(self.neighbor_relations) or any(
            source == target or source not in cell_ids or target not in cell_ids for source, target in pairs
        ):
            raise ValueError('Neighbors must be unique directed pairs of different existing cells')
        return self


class SnapshotIdentity(Strict):
    model_config = ConfigDict(hide_input_in_errors=True)
    topology_id: UUID
    version_id: UUID
    version: int = Field(gt=0, strict=True)
    studio_revision: int = Field(gt=0, strict=True)
    environment_id: UUID | None = None
    studio_source_id: UUID | None = None
    studio_topology_id: Identifier | None = None


@dataclass(frozen=True)
class ImportedDesign:
    topology: Topology
    origin: SnapshotIdentity
    schema_version: SchemaVersion
    neighbor_relations: tuple[NeighborRelation, ...]
    local_only_fields: tuple[str, ...] = (
        'subscriber provisioning', 'loopback bindings and ZeroMQ endpoints', 'device IDs',
        'gains and AWGN', 'logging and metrics', 'layout, annotations and mobility', 'ZeroMQ diagram links',
    )
    requires_local_setup: bool = True


def _require_explicit_source_fields(topology: Topology) -> None:
    required = {
        'epc': {'mcc', 'mnc', 'tac', 'apn'},
        'enb': {'mcc', 'mnc', 'enb_id', 'n_prb'},
        'ue': {'mcc', 'mnc', 'apn', 'earfcn'},
    }
    for node in topology.nodes:
        if node.kind not in required:
            continue
        missing = required[node.kind] - node.config.model_fields_set
        if 'id' not in node.model_fields_set or missing:
            raise ValueError(f'Missing explicit {node.kind} ID or configuration fields: {sorted(missing)}')
        for cell in node.cells:
            if 'id' not in cell.model_fields_set or CELL_RADIO_FIELDS - cell.config.model_fields_set:
                raise ValueError('Missing explicit cell ID or LTE configuration fields')


def project_topology(
    topology: Topology | dict, *, schema_version: SchemaVersion = V1,
    neighbor_relations: tuple[NeighborRelation, ...] = (),
) -> BaselineDocument:
    """Validate and project Studio state without probing or starting the local runtime."""
    frontend_input = isinstance(topology, dict)
    try:
        topology = Topology.model_validate(topology.model_dump() if isinstance(topology, Topology) else topology)
    except ValidationError as error:
        paths = [f"{'.'.join(map(str, issue['loc'])) or 'topology'} ({issue['type']})"
                 for issue in error.errors(include_input=False, include_context=False)]
        raise ValueError('Invalid Studio design: ' + ', '.join(paths)) from None
    if frontend_input:
        _require_explicit_source_fields(topology)
    adapter = selected_adapter(topology)
    epcs, enbs, ues = [], [], []
    for node in topology.nodes:
        identity = {'id': node.id, 'name': node.name}
        cfg = node.config
        if node.kind == 'epc':
            epcs.append({**identity, 'core_adapter': node.core_adapter, **cfg.model_dump(
                include={'mcc', 'mnc', 'tac', 'apn'})})
        elif node.kind in ('enb', 'ue'):
            core = core_for(topology, node)
            if core is None:
                raise ValueError('Each eNodeB and UE needs an effective EPC owner')
            if (cfg.mcc, cfg.mnc) != (core.config.mcc, core.config.mnc):
                raise ValueError('Node PLMN must match its EPC')
            identity['epc_id'] = core.id
            if node.kind == 'enb':
                enbs.append({**identity, 'enb_id': cfg.enb_id, 'n_prb': cfg.n_prb, 'cells': [
                    {'id': cell.id, 'name': cell.name, 'rf_attenuation_db': cell.rf_attenuation_db,
                     **cell.config.model_dump(include=CELL_RADIO_FIELDS)} for cell in node.cells
                ]})
            else:
                if cfg.apn != core.config.apn:
                    raise ValueError('UE APN must match its EPC')
                if adapter == 'legacy' and node.radio_environment:
                    raise ValueError('Legacy ignores explicit UE radio environments')
                if node.radio_environment:
                    widths = {enb.config.n_prb for enb in topology.nodes if enb.kind == 'enb'
                              and core_for(topology, enb) == core
                              and any(cell.config.dl_earfcn == cfg.earfcn for cell in enb.cells)}
                    if len(widths) != 1 or node.radio_environment != environment_id(core.id, cfg.earfcn, next(iter(widths))):
                        raise ValueError('UE radio environment must match its effective EPC and carrier')
                ues.append({**identity, 'dl_earfcn': cfg.earfcn, 'path_attenuation_db': node.path_attenuation_db})
    return BaselineDocument(
        schema_version=schema_version, technology='lte', runtime='srsran_4g', transport='zeromq',
        band=7, name=topology.name, execution_adapter=adapter, epc_nodes=epcs, enodebs=enbs,
        ues=ues, neighbor_relations=[relation.model_dump() for relation in neighbor_relations],
    )


def import_snapshot(snapshot: dict, *, local_id: str) -> ImportedDesign:
    """Build a fresh local draft from an already authorized snapshot, without saving or running it."""
    document = BaselineDocument.model_validate(snapshot.get('document'))
    origin = SnapshotIdentity.model_validate({
        field: snapshot[field] for field in SnapshotIdentity.model_fields if field in snapshot
    })
    cores = {epc.id: epc for epc in document.epc_nodes}
    nodes, links = [], []
    for epc in document.epc_nodes:
        nodes.append(Component(id=epc.id, name=epc.name, kind='epc', core_adapter=epc.core_adapter,
                               config=Config(**epc.model_dump(include={'mcc', 'mnc', 'tac', 'apn'}))))
    for enb in document.enodebs:
        core = cores[enb.epc_id]
        nodes.append(Component(
            id=enb.id, name=enb.name, kind='enb', core_id=core.id,
            config=Config(mcc=core.mcc, mnc=core.mnc, enb_id=enb.enb_id, n_prb=enb.n_prb,
                          tac=core.tac, earfcn=enb.cells[0].dl_earfcn),
            cells=[Cell(id=cell.id, name=cell.name, rf_attenuation_db=cell.rf_attenuation_db,
                        config=CellConfig(**cell.model_dump(include=CELL_RADIO_FIELDS)))
                   for cell in enb.cells],
        ))
        links.append(Link(id=str(uuid5(NAMESPACE_URL, f'srsran-studio:s1:{core.id}:{enb.id}')),
                          source=core.id, target=enb.id, kind='s1'))
    for ue in document.ues:
        core = cores[ue.epc_id]
        nodes.append(Component(id=ue.id, name=ue.name, kind='ue', core_id=core.id,
                               config=Config(mcc=core.mcc, mnc=core.mnc, apn=core.apn, earfcn=ue.dl_earfcn),
                               path_attenuation_db=ue.path_attenuation_db))
    topology = Topology(id=local_id, name=document.name, nodes=nodes, links=links,
                        execution_adapter=document.execution_adapter)
    return ImportedDesign(topology, origin, document.schema_version, tuple(document.neighbor_relations))
