begin;

alter table roguard_private.topology_change_requests
    add column base_active_version_id uuid,
    add constraint requests_base_active_version_fk foreign key (topology_id, base_active_version_id)
        references roguard_private.topology_versions (topology_id, id);

-- Publication previously left the active pointer untouched. Record that
-- pre-review baseline for any candidates already submitted.
alter table roguard_private.topology_change_requests disable trigger immutable_candidate;
update roguard_private.topology_change_requests r set base_active_version_id = t.active_version_id
from roguard_private.topologies t where r.topology_id = t.id and r.status = 'pending';
alter table roguard_private.topology_change_requests enable trigger immutable_candidate;

create function roguard_private.capture_review_base() returns trigger
language plpgsql set search_path = '' as $$
begin
    if new.status = 'pending' and new.candidate_version_id is not null then
        -- Same lock order as publication and review.
        select t.active_version_id into new.base_active_version_id
            from roguard_private.topologies t where t.id = new.topology_id for update;
    end if;
    return new;
end;
$$;
create trigger capture_review_base before insert on roguard_private.topology_change_requests
    for each row execute function roguard_private.capture_review_base();

create table roguard_private.change_request_evidence (
    change_request_id uuid primary key references roguard_private.topology_change_requests (id),
    evidence_reference text check (evidence_reference ~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,199}$')
);
alter table roguard_private.change_request_evidence enable row level security;
create trigger immutable_evidence before update or delete on roguard_private.change_request_evidence
    for each row execute function roguard_private.reject_history_mutation();

-- v1 remains compatible. v2 explicitly represents directed, declared
-- neighbors and carries no claim about radio observations or handover.
alter table roguard_private.topology_versions drop constraint topology_versions_schema_version_check;
do $$
declare
    constraint_name name;
begin
    select conname into strict constraint_name from pg_constraint
        where conrelid = 'roguard_private.topology_versions'::regclass
          and contype = 'c' and pg_get_constraintdef(oid) like '%neighbor_relations%';
    execute format('alter table roguard_private.topology_versions drop constraint %I', constraint_name);
end;
$$;

alter table roguard_private.topology_versions
    add constraint topology_document_scope check ((
        schema_version in ('roguard.lte-baseline.v1','roguard.lte-baseline.v2')
        and jsonb_typeof(document) = 'object'
        and document ->> 'schema_version' = schema_version
        and document @> '{"technology":"lte","runtime":"srsran_4g","transport":"zeromq","band":7}'::jsonb
        and document ->> 'execution_adapter' in ('legacy','matrix-iq-v2')
        and jsonb_typeof(document -> 'neighbor_relations') = 'array'
        and (schema_version = 'roguard.lte-baseline.v2' or document -> 'neighbor_relations' = '[]'::jsonb)
    ) is true);

alter function roguard_private.validate_candidate(jsonb) rename to validate_candidate_v1;
create function roguard_private.validate_candidate(p_doc jsonb)
returns void language plpgsql set search_path = '' as $$
declare
    relation jsonb;
    cell_ids text[];
begin
    if p_doc ->> 'schema_version' is distinct from 'roguard.lte-baseline.v2' then
        perform roguard_private.validate_candidate_v1(p_doc);
        return;
    end if;
    if jsonb_typeof(p_doc -> 'neighbor_relations') is distinct from 'array' then
        perform roguard_private.fail_rpc('PT422','INVALID_TOPOLOGY','{"path":"/neighbor_relations"}');
    end if;
    perform roguard_private.validate_candidate_v1(p_doc ||
        '{"schema_version":"roguard.lte-baseline.v1","neighbor_relations":[]}'::jsonb);
    if jsonb_array_length(p_doc -> 'neighbor_relations') > 12 then
        perform roguard_private.fail_rpc('PT422','INVALID_TOPOLOGY','{"path":"/neighbor_relations"}');
    end if;
    select array_agg(c ->> 'id') into cell_ids from jsonb_array_elements(p_doc -> 'enodebs') e
        cross join lateral jsonb_array_elements(e -> 'cells') c;
    for relation in select value from jsonb_array_elements(p_doc -> 'neighbor_relations') loop
        if not roguard_private.has_fields(relation,array['from_cell_id','to_cell_id','relation_kind'])
           or not coalesce(
               roguard_private.valid_string(relation -> 'from_cell_id','^[A-Za-z0-9_-]{1,80}$')
               and roguard_private.valid_string(relation -> 'to_cell_id','^[A-Za-z0-9_-]{1,80}$')
               and relation ->> 'from_cell_id' = any(cell_ids)
               and relation ->> 'to_cell_id' = any(cell_ids)
               and relation -> 'from_cell_id' <> relation -> 'to_cell_id'
               and relation -> 'relation_kind' = '"declared"'::jsonb,false) then
            perform roguard_private.fail_rpc('PT422','INVALID_TOPOLOGY','{"path":"/neighbor_relations"}');
        end if;
    end loop;
    if exists (select 1 from jsonb_array_elements(p_doc -> 'neighbor_relations') n
               group by n -> 'from_cell_id', n -> 'to_cell_id' having count(*) > 1) then
        perform roguard_private.fail_rpc('PT422','INVALID_TOPOLOGY','{"path":"/neighbor_relations"}');
    end if;
end;
$$;

alter function roguard_private.sort_candidate(jsonb) rename to sort_candidate_v1;
create function roguard_private.sort_candidate(p_doc jsonb)
returns jsonb language sql immutable set search_path = '' as $$
    select roguard_private.sort_candidate_v1(p_doc) || jsonb_build_object('neighbor_relations',
        (select coalesce(jsonb_agg(n order by (n ->> 'from_cell_id') collate "C",
                                 (n ->> 'to_cell_id') collate "C"),'[]'::jsonb)
         from jsonb_array_elements(p_doc -> 'neighbor_relations') n))
$$;

create function public.submit_topology_change(
    p_topology_id uuid,p_studio_source_id uuid,p_studio_topology_id text,p_studio_revision integer,
    p_expected_version integer,p_request_key uuid,p_actor_id uuid,p_reason text,p_document jsonb,
    p_environment_id uuid default null,p_evidence_reference text default null
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
    receipt jsonb;
    evidence text;
    request_id uuid;
begin
    if p_evidence_reference is not null
       and p_evidence_reference !~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,199}$' then
        perform roguard_private.fail_rpc('PT400','INVALID_EVIDENCE_REFERENCE');
    end if;
    receipt := public.publish_topology(p_topology_id,p_studio_source_id,p_studio_topology_id,
        p_studio_revision,p_expected_version,p_request_key,p_actor_id,p_reason,p_document,p_environment_id);
    request_id := (receipt ->> 'change_request_id')::uuid;
    if request_id is not null then
        -- The writer holds the topology row lock through transaction commit.
        -- An older request may have no evidence row. Bind evidence only while pending.
        insert into roguard_private.change_request_evidence (change_request_id,evidence_reference)
            select r.id,p_evidence_reference from roguard_private.topology_change_requests r
            where r.id = request_id and r.status = 'pending'
            on conflict (change_request_id) do nothing;
        select e.evidence_reference into evidence from roguard_private.change_request_evidence e
            where e.change_request_id = request_id;
        if evidence is distinct from p_evidence_reference then
            perform roguard_private.fail_rpc('PT409','IDEMPOTENCY_CONFLICT');
        end if;
        receipt := receipt || jsonb_build_object('evidence_reference',evidence);
    end if;
    return receipt;
end;
$$;

create function public.get_pending_change_requests(p_environment_id uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
    reviewer_role text := roguard_private.member_role(p_environment_id,auth.uid());
begin
    if reviewer_role is null then perform roguard_private.fail_rpc('PT404','ENVIRONMENT_NOT_FOUND'); end if;
    if reviewer_role <> 'admin' then perform roguard_private.fail_rpc('PT403','FORBIDDEN'); end if;
    return (select coalesce(jsonb_agg(roguard_private.pending_receipt(r) || jsonb_build_object(
        'document',r.candidate_document,'requested_by',r.requested_by,'reason',r.reason,
        'base_active_version_id',r.base_active_version_id,'active_version_id',t.active_version_id,
        'stale',r.base_active_version_id is distinct from t.active_version_id,
        'evidence_reference',e.evidence_reference) order by r.created_at,r.id),'[]'::jsonb)
        from roguard_private.topology_change_requests r
        join roguard_private.topologies t on t.id = r.topology_id
        left join roguard_private.change_request_evidence e on e.change_request_id = r.id
        where t.environment_id = p_environment_id and r.status = 'pending' and r.candidate_version_id is not null);
end;
$$;

create function roguard_private.review_change(p_request_id uuid,p_comment text,p_approve boolean)
returns jsonb language plpgsql set search_path = '' as $$
declare
    reviewer uuid := auth.uid();
    reviewer_role text;
    target roguard_private.topologies;
    request roguard_private.topology_change_requests;
    version_key uuid;
    decision_time timestamptz;
    comment text := btrim(p_comment);
    active_number integer;
    evidence text;
begin
    if p_request_id is null or comment is null or char_length(comment) not between 5 and 500 then
        perform roguard_private.fail_rpc('PT400','INVALID_REQUEST');
    end if;
    select t.* into target from roguard_private.topologies t
        join roguard_private.topology_change_requests r on r.topology_id = t.id
        where r.id = p_request_id and r.candidate_version_id is not null;
    reviewer_role := roguard_private.member_role(target.environment_id,reviewer);
    if reviewer_role is null then perform roguard_private.fail_rpc('PT404','CHANGE_REQUEST_NOT_FOUND'); end if;
    if reviewer_role <> 'admin' then perform roguard_private.fail_rpc('PT403','FORBIDDEN'); end if;

    -- Serialize decisions with publication and with other decisions on this topology.
    select t.* into target from roguard_private.topologies t where t.id = target.id for update;
    if roguard_private.member_role(target.environment_id,reviewer) is distinct from 'admin' then
        perform roguard_private.fail_rpc('PT403','FORBIDDEN');
    end if;
    select r.* into request from roguard_private.topology_change_requests r
        where r.id = p_request_id and r.topology_id = target.id for update;
    if request.status <> 'pending' then
        perform roguard_private.fail_rpc('PT409','CHANGE_ALREADY_DECIDED',jsonb_build_object('status',request.status));
    end if;
    if p_approve then
        select v.version into active_number from roguard_private.topology_versions v
            where v.id = target.active_version_id;
        if request.base_active_version_id is distinct from target.active_version_id
           or request.candidate_version <= coalesce(active_number,0) then
            perform roguard_private.fail_rpc('PT409','ACTIVE_BASE_CONFLICT',
                jsonb_build_object('base_active_version_id',request.base_active_version_id,
                    'active_version_id',target.active_version_id));
        end if;
        perform roguard_private.validate_candidate(request.candidate_document);
        if roguard_private.document_hash(roguard_private.sort_candidate(request.candidate_document))
           is distinct from request.content_sha256 then
            perform roguard_private.fail_rpc('PT422','INVALID_TOPOLOGY');
        end if;
        version_key := request.candidate_version_id;
    end if;

    decision_time := clock_timestamp();
    update roguard_private.topology_change_requests
       set status = case when p_approve then 'approved' else 'rejected' end,
           decided_by = reviewer, decided_at = decision_time, decision_reason = comment
       where id = request.id returning * into request;

    if p_approve then
        insert into roguard_private.topology_versions (
            id,topology_id,version,studio_revision,schema_version,document,content_sha256,
            change_request_id,approved_by,approved_at
        ) values (version_key,target.id,request.candidate_version,request.studio_revision,
            request.candidate_document ->> 'schema_version',request.candidate_document,request.content_sha256,
            request.id,reviewer,decision_time);

        insert into roguard_private.epc_nodes
            (version_id,studio_id,name,core_adapter,mcc,mnc,tac,apn)
        select version_key,p ->> 'id',p ->> 'name',p ->> 'core_adapter',p ->> 'mcc',p ->> 'mnc',
               (p -> 'tac')::integer,p ->> 'apn'
        from jsonb_array_elements(request.candidate_document -> 'epc_nodes') p;

        insert into roguard_private.enodebs
            (version_id,studio_id,epc_studio_id,epc_tac,name,enb_id,n_prb)
        select version_key,e ->> 'id',p.studio_id,p.tac,e ->> 'name',
               (e -> 'enb_id')::integer,(e -> 'n_prb')::smallint
        from jsonb_array_elements(request.candidate_document -> 'enodebs') e
        join roguard_private.epc_nodes p on p.version_id = version_key and p.studio_id = e ->> 'epc_id';

        insert into roguard_private.cells
            (version_id,studio_id,enodeb_studio_id,enb_id,channel_bandwidth_khz,name,
             cell_id,pci,tac,dl_earfcn,ul_earfcn,rf_port,root_seq_idx,ho_active,rf_attenuation_db)
        select version_key,c ->> 'id',enb.studio_id,enb.enb_id,enb.channel_bandwidth_khz,c ->> 'name',
               (c -> 'cell_id')::smallint,(c -> 'pci')::smallint,(c -> 'tac')::integer,
               (c -> 'dl_earfcn')::integer,(c ->> 'ul_earfcn')::integer,(c -> 'rf_port')::smallint,
               (c -> 'root_seq_idx')::smallint,(c -> 'ho_active')::boolean,(c -> 'rf_attenuation_db')::double precision
        from jsonb_array_elements(request.candidate_document -> 'enodebs') e
        cross join lateral jsonb_array_elements(e -> 'cells') c
        join roguard_private.enodebs enb on enb.version_id = version_key and enb.studio_id = e ->> 'id';

        insert into roguard_private.neighbor_relations
            (version_id,from_cell_studio_id,to_cell_studio_id,relation_kind)
        select version_key,n ->> 'from_cell_id',n ->> 'to_cell_id',n ->> 'relation_kind'
        from jsonb_array_elements(request.candidate_document -> 'neighbor_relations') n;

        update roguard_private.topologies set active_version_id = version_key where id = target.id;
    end if;

    select e.evidence_reference into evidence from roguard_private.change_request_evidence e
        where e.change_request_id = request.id;
    insert into roguard_private.audit_logs
        (environment_id,topology_id,change_request_id,version_id,actor_profile_id,action,details,occurred_at)
    values (target.environment_id,target.id,request.id,version_key,reviewer,request.status,
        jsonb_build_object('review_comment',comment,'evidence_reference',evidence,
            'prior_active_version_id',target.active_version_id,'candidate_version_id',request.candidate_version_id),
        decision_time);
    return roguard_private.pending_receipt(request) || jsonb_build_object(
        'reviewer_id',reviewer,'decided_at',decision_time,'review_comment',comment,'evidence_reference',evidence,
        'active_version_id',case when p_approve then version_key else target.active_version_id end);
end;
$$;

create function public.approve_topology_change(p_request_id uuid,p_comment text)
returns jsonb language sql security definer set search_path = '' as $$
    select roguard_private.review_change(p_request_id,p_comment,true)
$$;
create function public.reject_topology_change(p_request_id uuid,p_comment text)
returns jsonb language sql security definer set search_path = '' as $$
    select roguard_private.review_change(p_request_id,p_comment,false)
$$;

revoke all on roguard_private.change_request_evidence from public,anon,authenticated,service_role;
revoke all on all functions in schema roguard_private from public,anon,authenticated,service_role;
revoke all on function public.submit_topology_change(uuid,uuid,text,integer,integer,uuid,uuid,text,jsonb,uuid,text)
    from public,anon,authenticated,service_role;
grant execute on function public.submit_topology_change(uuid,uuid,text,integer,integer,uuid,uuid,text,jsonb,uuid,text)
    to service_role;
revoke all on function public.get_pending_change_requests(uuid),
    public.approve_topology_change(uuid,text),public.reject_topology_change(uuid,text)
    from public,anon,authenticated,service_role;
grant execute on function public.get_pending_change_requests(uuid),
    public.approve_topology_change(uuid,text),public.reject_topology_change(uuid,text) to authenticated;

comment on table roguard_private.neighbor_relations is
    'Approved declared neighbor relationships from v2, scoped to a topology version. V1 has none.';
commit;
