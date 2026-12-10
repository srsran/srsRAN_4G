create schema roguard_private;
revoke all on schema roguard_private from public, anon, authenticated, service_role;

create table roguard_private.profiles (
    id uuid primary key references auth.users (id),
    display_name text not null check (char_length(display_name) between 1 and 100),
    created_at timestamptz not null default now(),
    disabled_at timestamptz check (disabled_at >= created_at)
);

create table roguard_private.environments (
    id uuid primary key default gen_random_uuid(),
    slug text not null unique check (slug ~ '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'),
    name text not null check (char_length(name) between 1 and 100),
    created_by uuid not null references roguard_private.profiles (id),
    created_at timestamptz not null default now(),
    disabled_at timestamptz check (disabled_at >= created_at)
);

create table roguard_private.environment_memberships (
    environment_id uuid not null references roguard_private.environments (id),
    profile_id uuid not null references roguard_private.profiles (id),
    role text not null check (role in ('viewer', 'editor', 'publisher', 'admin')),
    created_at timestamptz not null default now(),
    revoked_at timestamptz check (revoked_at >= created_at),
    primary key (environment_id, profile_id)
);

create table roguard_private.topologies (
    id uuid primary key default gen_random_uuid(),
    environment_id uuid not null references roguard_private.environments (id),
    studio_source_id uuid not null,
    studio_topology_id text not null check (studio_topology_id ~ '^[A-Za-z0-9_-]{1,80}$'),
    active_version_id uuid,
    created_at timestamptz not null default now(),
    unique (environment_id, id),
    unique (environment_id, studio_source_id, studio_topology_id)
);

create table roguard_private.topology_change_requests (
    id uuid primary key default gen_random_uuid(),
    topology_id uuid not null references roguard_private.topologies (id),
    request_key uuid not null,
    request_sha256 text not null check (request_sha256 ~ '^[0-9a-f]{64}$'),
    operation text not null check (operation in ('publish', 'restore')),
    studio_revision integer not null check (studio_revision > 0),
    candidate_document jsonb not null check (jsonb_typeof(candidate_document) = 'object'),
    expected_version integer not null check (expected_version >= 0),
    requested_by uuid not null references roguard_private.profiles (id),
    reason text not null check (reason = btrim(reason) and char_length(reason) between 5 and 500),
    status text not null check (status in ('pending', 'approved', 'rejected')),
    created_at timestamptz not null default now(),
    decided_by uuid references roguard_private.profiles (id),
    decided_at timestamptz check (decided_at >= created_at),
    decision_reason text check (
        decision_reason = btrim(decision_reason) and char_length(decision_reason) between 5 and 500
    ),
    restored_from_version_id uuid,
    unique (topology_id, id),
    unique (topology_id, requested_by, request_key),
    check ((operation = 'restore') = (restored_from_version_id is not null)),
    check (
        (status = 'pending' and num_nonnulls(decided_by, decided_at, decision_reason) = 0)
        or (status in ('approved', 'rejected') and num_nonnulls(decided_by, decided_at, decision_reason) = 3)
    )
);

create table roguard_private.topology_versions (
    id uuid primary key default gen_random_uuid(),
    topology_id uuid not null references roguard_private.topologies (id),
    version integer not null check (version > 0),
    studio_revision integer not null check (studio_revision > 0),
    schema_version text not null check (schema_version = 'roguard.lte-baseline.v1'),
    document jsonb not null,
    content_sha256 text not null check (content_sha256 ~ '^[0-9a-f]{64}$'),
    change_request_id uuid not null unique,
    approved_by uuid not null references roguard_private.profiles (id),
    approved_at timestamptz not null default now(),
    restored_from_version_id uuid,
    unique (topology_id, id),
    unique (topology_id, version),
    unique (topology_id, change_request_id, id),
    foreign key (topology_id, change_request_id)
        references roguard_private.topology_change_requests (topology_id, id),
    foreign key (topology_id, restored_from_version_id)
        references roguard_private.topology_versions (topology_id, id),
    check (restored_from_version_id is distinct from id),
    check ((
        jsonb_typeof(document) = 'object'
        and document ->> 'schema_version' = schema_version
        and document @> '{"technology":"lte","runtime":"srsran_4g","transport":"zeromq","band":7,"neighbor_relations":[]}'::jsonb
        and document -> 'neighbor_relations' = '[]'::jsonb
        and document ->> 'execution_adapter' in ('legacy', 'matrix-iq-v2')
    ) is true)
);

alter table roguard_private.topologies
    add constraint topologies_active_version_fk foreign key (id, active_version_id)
        references roguard_private.topology_versions (topology_id, id);

alter table roguard_private.topology_change_requests
    add constraint requests_restore_version_fk foreign key (topology_id, restored_from_version_id)
        references roguard_private.topology_versions (topology_id, id);

create table roguard_private.epc_nodes (
    version_id uuid not null references roguard_private.topology_versions (id),
    studio_id text not null check (studio_id ~ '^[A-Za-z0-9_-]{1,80}$'),
    name text not null check (char_length(name) between 1 and 80),
    core_adapter text not null default 'srsepc' check (core_adapter = 'srsepc'),
    mcc text not null check (mcc = '001'),
    mnc text not null check (mnc ~ '^[0-9]{2,3}$'),
    tac integer not null check (tac between 1 and 65535),
    apn text not null check (apn ~ '^[a-z][a-z0-9-]{0,39}$'),
    primary key (version_id, studio_id),
    unique (version_id, studio_id, tac)
);

create table roguard_private.enodebs (
    version_id uuid not null,
    studio_id text not null check (studio_id ~ '^[A-Za-z0-9_-]{1,80}$'),
    epc_studio_id text not null,
    epc_tac integer not null,
    name text not null check (char_length(name) between 1 and 80),
    enb_id integer not null check (enb_id between 0 and 1048575),
    n_prb smallint not null check (n_prb in (6, 15, 25, 50, 100)),
    channel_bandwidth_khz integer generated always as (
        case n_prb when 6 then 1400 when 15 then 3000 when 25 then 5000
            when 50 then 10000 when 100 then 20000 end
    ) stored,
    tx_gain double precision check (tx_gain between 0 and 100),
    primary key (version_id, studio_id),
    unique (version_id, epc_studio_id, enb_id),
    unique (version_id, studio_id, enb_id, epc_tac, channel_bandwidth_khz),
    foreign key (version_id, epc_studio_id, epc_tac)
        references roguard_private.epc_nodes (version_id, studio_id, tac)
);

create table roguard_private.cells (
    version_id uuid not null,
    studio_id text not null check (studio_id ~ '^[A-Za-z0-9_-]{1,80}$'),
    enodeb_studio_id text not null,
    enb_id integer not null,
    channel_bandwidth_khz integer not null,
    name text not null check (char_length(name) between 1 and 80),
    cell_id smallint not null check (cell_id between 0 and 255),
    eci integer generated always as (enb_id * 256 + cell_id) stored
        check (eci between 0 and 268435455),
    pci smallint not null check (pci between 0 and 503),
    tac integer not null,
    band smallint not null default 7 check (band = 7),
    duplex_mode text not null default 'fdd' check (duplex_mode = 'fdd'),
    dl_earfcn integer not null check (dl_earfcn between 2750 and 3449),
    ul_earfcn integer check (ul_earfcn = dl_earfcn + 18000),
    rf_port smallint not null check (rf_port between 0 and 2),
    root_seq_idx smallint not null check (root_seq_idx between 0 and 837),
    ho_active boolean not null default false check (not ho_active),
    rf_attenuation_db double precision not null check (rf_attenuation_db between 0 and 80),
    primary key (version_id, studio_id),
    unique (version_id, enodeb_studio_id, cell_id),
    unique (version_id, enodeb_studio_id, rf_port),
    foreign key (version_id, enodeb_studio_id, enb_id, tac, channel_bandwidth_khz)
        references roguard_private.enodebs (version_id, studio_id, enb_id, epc_tac, channel_bandwidth_khz),
    -- Band 7 downlink is 2620 to 2690 MHz. The paired uplink has the same margins.
    check (
        (dl_earfcn - 2750) * 100 >= channel_bandwidth_khz / 2
        and (3450 - dl_earfcn) * 100 >= channel_bandwidth_khz / 2
    )
);

create table roguard_private.neighbor_relations (
    version_id uuid not null,
    from_cell_studio_id text not null,
    to_cell_studio_id text not null,
    relation_kind text not null default 'declared' check (relation_kind = 'declared'),
    primary key (version_id, from_cell_studio_id, to_cell_studio_id),
    foreign key (version_id, from_cell_studio_id) references roguard_private.cells (version_id, studio_id),
    foreign key (version_id, to_cell_studio_id) references roguard_private.cells (version_id, studio_id),
    check (from_cell_studio_id <> to_cell_studio_id)
);

create table roguard_private.sensor_registry (
    id uuid primary key default gen_random_uuid(),
    environment_id uuid not null references roguard_private.environments (id),
    studio_source_id uuid not null,
    auth_user_id uuid not null unique references auth.users (id),
    label text not null check (char_length(label) between 1 and 100),
    created_at timestamptz not null default now(),
    revoked_at timestamptz check (revoked_at >= created_at)
);

create table roguard_private.audit_logs (
    id bigint generated always as identity primary key,
    environment_id uuid not null,
    topology_id uuid not null,
    change_request_id uuid not null,
    version_id uuid,
    actor_profile_id uuid not null references roguard_private.profiles (id),
    action text not null check (action in ('approved', 'rejected', 'restored')),
    details jsonb not null default '{}'::jsonb check (jsonb_typeof(details) = 'object'),
    occurred_at timestamptz not null default now(),
    foreign key (environment_id, topology_id) references roguard_private.topologies (environment_id, id),
    foreign key (topology_id, change_request_id)
        references roguard_private.topology_change_requests (topology_id, id),
    foreign key (topology_id, change_request_id, version_id)
        references roguard_private.topology_versions (topology_id, change_request_id, id),
    check ((action in ('approved', 'restored')) = (version_id is not null))
);

create index memberships_by_profile
    on roguard_private.environment_memberships (profile_id, environment_id) where revoked_at is null;
create index requests_by_topology_status
    on roguard_private.topology_change_requests (topology_id, status, created_at desc);
create unique index versions_one_ordinary_publish_per_revision
    on roguard_private.topology_versions (topology_id, studio_revision)
    where restored_from_version_id is null;
create index versions_by_studio_revision
    on roguard_private.topology_versions (topology_id, studio_revision desc);
create index cells_by_observed_radio
    on roguard_private.cells (version_id, dl_earfcn, pci);
create index neighbors_by_target
    on roguard_private.neighbor_relations (version_id, to_cell_studio_id);
create index sensors_by_source
    on roguard_private.sensor_registry (environment_id, studio_source_id) where revoked_at is null;
create index audit_by_topology_time
    on roguard_private.audit_logs (environment_id, topology_id, occurred_at desc);

-- Tie the immutable version to the approval decision and its exact candidate.
create function roguard_private.check_version_approval() returns trigger
language plpgsql set search_path = '' as $$
begin
    if not exists (
        select 1 from roguard_private.topology_change_requests as request
        where request.id = new.change_request_id
          and request.topology_id = new.topology_id
          and request.status = 'approved'
          and request.studio_revision = new.studio_revision
          and request.candidate_document = new.document
          and request.decided_by = new.approved_by
          and request.decided_at = new.approved_at
          and request.restored_from_version_id is not distinct from new.restored_from_version_id
    ) then
        raise exception 'Version does not match an approved change request' using errcode = '23514';
    end if;

    if new.restored_from_version_id is not null and not exists (
        select 1 from roguard_private.topology_versions as previous
        where previous.id = new.restored_from_version_id
          and previous.topology_id = new.topology_id
          and previous.version < new.version
          and previous.studio_revision = new.studio_revision
          and previous.document = new.document
          and previous.content_sha256 = new.content_sha256
    ) then
        raise exception 'Restore must copy an older approved version of this topology' using errcode = '23514';
    end if;

    return new;
end;
$$;

create trigger version_requires_approval before insert on roguard_private.topology_versions
    for each row execute function roguard_private.check_version_approval();

create function roguard_private.protect_decided_request() returns trigger
language plpgsql set search_path = '' as $$
begin
    if old.status <> 'pending' then
        raise exception 'A decided request is immutable' using errcode = '55000';
    end if;
    if tg_op = 'DELETE' then
        return old;
    end if;
    return new;
end;
$$;

create trigger immutable_decision before update or delete on roguard_private.topology_change_requests
    for each row execute function roguard_private.protect_decided_request();

-- Ordinary writers must create a new version instead of editing approved rows.
create function roguard_private.reject_history_mutation() returns trigger
language plpgsql set search_path = '' as $$
begin
    raise exception 'Approved history is immutable' using errcode = '55000';
end;
$$;

do $$
declare
    table_name text;
begin
    foreach table_name in array array['topology_versions', 'epc_nodes', 'enodebs', 'cells',
                                     'neighbor_relations', 'audit_logs']
    loop
        execute format(
            'create trigger immutable_history before update or delete on roguard_private.%I
             for each row execute function roguard_private.reject_history_mutation()', table_name);
    end loop;

    foreach table_name in array array['profiles', 'environments', 'environment_memberships',
                                     'topologies', 'topology_change_requests', 'topology_versions',
                                     'epc_nodes', 'enodebs', 'cells', 'neighbor_relations',
                                     'sensor_registry', 'audit_logs']
    loop
        execute format('alter table roguard_private.%I enable row level security', table_name);
    end loop;
end;
$$;

-- No API policies or grants until the authorization phase.
revoke all on all tables in schema roguard_private from public, anon, authenticated, service_role;
revoke all on all sequences in schema roguard_private from public, anon, authenticated, service_role;
revoke all on all functions in schema roguard_private from public, anon, authenticated, service_role;

comment on column roguard_private.enodebs.tx_gain is
    'Optional Studio configured gain (0 to 100). The approved v1 wire document does not carry it.';
comment on column roguard_private.cells.eci is
    'Configured 28-bit LTE identity derived from eNodeB ID and cell ID, not an observation.';
comment on table roguard_private.neighbor_relations is
    'Reserved for explicit declarations in a future contract. Studio v1 publishes no neighbors.';
