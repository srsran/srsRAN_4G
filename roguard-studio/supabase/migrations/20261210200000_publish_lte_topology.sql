begin;

-- Pending submissions use the existing request table. Approved versions retain
-- their original table and active pointer until a separate approval transaction.
alter table roguard_private.topology_change_requests
    add column candidate_version_id uuid unique,
    add column candidate_version integer check (candidate_version > 0),
    add column content_sha256 text check (content_sha256 ~ '^[0-9a-f]{64}$'),
    add constraint candidate_version_fields check (
        num_nonnulls(candidate_version_id, candidate_version, content_sha256) in (0, 3)
    ),
    add constraint candidate_version_number unique (topology_id, candidate_version);

create function roguard_private.fail_rpc(p_state text, p_code text, p_details jsonb default null)
returns void language plpgsql set search_path = '' as $$
begin
    raise exception using errcode = p_state, message = p_code, detail = coalesce(p_details::text, 'null');
end;
$$;

-- Contract object keys and logical IDs are ASCII, so C ordering agrees with
-- UTF-16 ordering. Use the shortest float rendering and ECMAScript's decimal
-- thresholds for the bounded numeric values in the contract.
create function roguard_private.canonical_json(p_value jsonb)
returns text language plpgsql immutable strict set search_path = '' set extra_float_digits = 3 as $$
declare
    number double precision;
    rendered text;
begin
    case jsonb_typeof(p_value)
        when 'object' then
            return (select '{' || coalesce(string_agg(to_jsonb(key)::text || ':' ||
                        roguard_private.canonical_json(value), ',' order by key collate "C"), '') || '}'
                    from jsonb_each(p_value));
        when 'array' then
            return (select '[' || coalesce(string_agg(roguard_private.canonical_json(value),
                        ',' order by position), '') || ']'
                    from jsonb_array_elements(p_value) with ordinality as item(value, position));
        when 'number' then
            number := p_value::text::double precision;
            if number = 0 then return '0'; end if;
            rendered := number::text;
            if abs(number) >= 0.000001 and abs(number) < 1e21 then
                return trim_scale(rendered::numeric)::text;
            end if;
            return regexp_replace(rendered, 'e([+-])0+', 'e\1');
        else return p_value::text;
    end case;
end;
$$;

create function roguard_private.document_hash(p_value jsonb)
returns text language sql immutable strict set search_path = '' as $$
    select encode(sha256(convert_to(roguard_private.canonical_json(p_value), 'UTF8')), 'hex')
$$;

create function roguard_private.has_fields(p_document jsonb, p_fields text[])
returns boolean language sql immutable set search_path = '' as $$
    select case when jsonb_typeof(p_document) = 'object'
        then p_document ?& p_fields and p_document - p_fields = '{}'::jsonb
        else false end
$$;

create function roguard_private.valid_integer(p_value jsonb, p_min integer, p_max integer)
returns boolean language sql immutable set search_path = '' as $$
    select case when jsonb_typeof(p_value) = 'number' then
        p_value::text::numeric between p_min and p_max
        and trunc(p_value::text::numeric) = p_value::text::numeric
        else false end
$$;

create function roguard_private.valid_string(p_value jsonb, p_pattern text)
returns boolean language sql immutable set search_path = '' as $$
    select coalesce(jsonb_typeof(p_value) = 'string' and (p_value #>> '{}') ~ p_pattern, false)
$$;

create function roguard_private.valid_attenuation(p_value jsonb)
returns boolean language sql immutable set search_path = '' as $$
    select case when jsonb_typeof(p_value) = 'number' then
        p_value::text::numeric between 0 and 80
        else false end
$$;

create function roguard_private.validate_candidate(p_doc jsonb)
returns void language plpgsql set search_path = '' as $$
declare
    core jsonb;
    enb jsonb;
    cell jsonb;
    ue jsonb;
    ids text[] := '{}';
    cell_ids integer[];
    width integer;
    carrier integer;
    port integer;
    count_cells integer := 0;
    epcs integer;
    enbs integer;
    ues integer;
begin
    if not roguard_private.has_fields(p_doc, array['schema_version','technology','runtime','transport',
         'band','name','execution_adapter','epc_nodes','enodebs','ues','neighbor_relations'])
       or not coalesce(p_doc @> '{"technology":"lte","runtime":"srsran_4g","transport":"zeromq","band":7}'::jsonb
         and p_doc -> 'neighbor_relations' = '[]'::jsonb
         and p_doc -> 'execution_adapter' in ('"legacy"'::jsonb,'"matrix-iq-v2"'::jsonb)
         and roguard_private.valid_string(p_doc -> 'name','^[^[:cntrl:]]{1,100}$')
         and jsonb_typeof(p_doc -> 'epc_nodes') = 'array'
         and jsonb_typeof(p_doc -> 'enodebs') = 'array'
         and jsonb_typeof(p_doc -> 'ues') = 'array', false) then
        perform roguard_private.fail_rpc('PT422','INVALID_TOPOLOGY', '{"path":"/"}');
    end if;
    if p_doc -> 'schema_version' <> '"roguard.lte-baseline.v1"'::jsonb then
        perform roguard_private.fail_rpc('PT422','UNSUPPORTED_SCHEMA_VERSION');
    end if;
    epcs := jsonb_array_length(p_doc -> 'epc_nodes');
    enbs := jsonb_array_length(p_doc -> 'enodebs');
    ues := jsonb_array_length(p_doc -> 'ues');
    if epcs not between 1 and 2 or enbs not between 1 and 4
       or ues not between 1 and 98 or epcs + enbs + ues > 100 then
        perform roguard_private.fail_rpc('PT422','UNSUPPORTED_PROFILE');
    end if;

    for core in select value from jsonb_array_elements(p_doc -> 'epc_nodes') loop
        if not roguard_private.has_fields(core,array['id','name','core_adapter','mcc','mnc','tac','apn'])
           or not (core @> '{"core_adapter":"srsepc","mcc":"001"}'::jsonb
             and roguard_private.valid_string(core -> 'mnc','^[0-9]{2,3}$')
             and roguard_private.valid_integer(core -> 'tac',1,65535)
             and roguard_private.valid_string(core -> 'apn','^[a-z][a-z0-9-]{0,39}$')
             and roguard_private.valid_string(core -> 'id','^[A-Za-z0-9_-]{1,80}$')
             and roguard_private.valid_string(core -> 'name','^[^[:cntrl:]]{1,80}$')) then
            perform roguard_private.fail_rpc('PT422','INVALID_TOPOLOGY','{"path":"/epc_nodes"}');
        end if;
        ids := array_append(ids,core ->> 'id');
    end loop;

    for enb in select value from jsonb_array_elements(p_doc -> 'enodebs') loop
        select value into core from jsonb_array_elements(p_doc -> 'epc_nodes')
            where value -> 'id' = enb -> 'epc_id' limit 1;
        if not roguard_private.has_fields(enb,array['id','name','epc_id','enb_id','n_prb','cells'])
           or core is null or not (roguard_private.valid_integer(enb -> 'enb_id',0,1048575)
             and enb -> 'n_prb' in ('6','15','25','50','100')
             and roguard_private.valid_string(enb -> 'id','^[A-Za-z0-9_-]{1,80}$')
             and roguard_private.valid_string(enb -> 'name','^[^[:cntrl:]]{1,80}$')
             and jsonb_typeof(enb -> 'cells') = 'array') then
            perform roguard_private.fail_rpc('PT422','INVALID_TOPOLOGY','{"path":"/enodebs"}');
        end if;
        if jsonb_array_length(enb -> 'cells') not between 1 and 3 then
            perform roguard_private.fail_rpc('PT422','UNSUPPORTED_PROFILE');
        end if;
        width := case (enb -> 'n_prb')::integer when 6 then 1400 when 15 then 3000
                 when 25 then 5000 when 50 then 10000 when 100 then 20000 end;
        ids := array_append(ids,enb ->> 'id');
        cell_ids := '{}';
        port := 0;
        for cell in select value from jsonb_array_elements(enb -> 'cells') loop
            if not roguard_private.has_fields(cell,array['id','name','cell_id','pci','tac','dl_earfcn',
                 'ul_earfcn','rf_port','root_seq_idx','ho_active','rf_attenuation_db'])
               or not (roguard_private.valid_string(cell -> 'id','^[A-Za-z0-9_-]{1,80}$')
                 and roguard_private.valid_string(cell -> 'name','^[^[:cntrl:]]{1,80}$')
                 and roguard_private.valid_integer(cell -> 'cell_id',0,255)
                 and roguard_private.valid_integer(cell -> 'pci',0,503)
                 and roguard_private.valid_integer(cell -> 'dl_earfcn',2750,3449)
                 and roguard_private.valid_integer(cell -> 'root_seq_idx',0,837)
                 and roguard_private.valid_attenuation(cell -> 'rf_attenuation_db')
                 and cell -> 'tac' = core -> 'tac' and cell -> 'rf_port' = to_jsonb(port)
                 and cell -> 'ho_active' = 'false'::jsonb) then
                perform roguard_private.fail_rpc('PT422','INVALID_TOPOLOGY','{"path":"/enodebs/cells"}');
            end if;
            carrier := (cell -> 'dl_earfcn')::integer;
            if (carrier-2750)*100 < width/2 or (3450-carrier)*100 < width/2
               or cell -> 'ul_earfcn' not in ('null'::jsonb,to_jsonb(carrier+18000))
               or (cell -> 'cell_id')::integer = any(cell_ids) then
                perform roguard_private.fail_rpc('PT422','INVALID_TOPOLOGY','{"path":"/enodebs/cells"}');
            end if;
            cell_ids := array_append(cell_ids,(cell -> 'cell_id')::integer);
            ids := array_append(ids,cell ->> 'id');
            port := port+1;
            count_cells := count_cells+1;
        end loop;
    end loop;

    for ue in select value from jsonb_array_elements(p_doc -> 'ues') loop
        if not roguard_private.has_fields(ue,array['id','name','epc_id','dl_earfcn','path_attenuation_db'])
           or not (roguard_private.valid_string(ue -> 'id','^[A-Za-z0-9_-]{1,80}$')
             and roguard_private.valid_string(ue -> 'name','^[^[:cntrl:]]{1,80}$')
             and roguard_private.valid_integer(ue -> 'dl_earfcn',2750,3449)
             and jsonb_typeof(ue -> 'path_attenuation_db') = 'object')
           or not exists (select 1 from jsonb_array_elements(p_doc -> 'enodebs') e
                cross join lateral jsonb_array_elements(e -> 'cells') c
                where e -> 'epc_id' = ue -> 'epc_id' and c -> 'dl_earfcn' = ue -> 'dl_earfcn') then
            perform roguard_private.fail_rpc('PT422','INVALID_TOPOLOGY','{"path":"/ues"}');
        end if;
        if (select count(*) from jsonb_each(ue -> 'path_attenuation_db')) > 20
           or exists (select 1 from jsonb_each(ue -> 'path_attenuation_db') as path(key, value)
                where not roguard_private.valid_attenuation(path.value)
                   or not exists (select 1 from jsonb_array_elements(p_doc -> 'enodebs') e
                        cross join lateral jsonb_array_elements(e -> 'cells') c
                        where e -> 'epc_id' = ue -> 'epc_id' and c -> 'dl_earfcn' = ue -> 'dl_earfcn'
                          and c ->> 'id' = path.key)) then
            perform roguard_private.fail_rpc('PT422','INVALID_TOPOLOGY','{"path":"/ues/path_attenuation_db"}');
        end if;
        ids := array_append(ids,ue ->> 'id');
    end loop;

    if (select count(distinct id) from unnest(ids) as id) <> cardinality(ids)
       or exists (select 1 from jsonb_array_elements(p_doc -> 'enodebs') e
                  group by e -> 'epc_id', e -> 'enb_id' having count(*) > 1)
       or exists (select 1 from jsonb_array_elements(p_doc -> 'epc_nodes') epc
                  where not exists (select 1 from jsonb_array_elements(p_doc -> 'enodebs') e
                                    where e -> 'epc_id' = epc -> 'id'))
       or exists (select 1 from jsonb_array_elements(p_doc -> 'enodebs') e
                  cross join lateral jsonb_array_elements(e -> 'cells') c
                  where not exists (select 1 from jsonb_array_elements(p_doc -> 'ues') u
                                    where u -> 'epc_id' = e -> 'epc_id' and u -> 'dl_earfcn' = c -> 'dl_earfcn')) then
        perform roguard_private.fail_rpc('PT422','INVALID_TOPOLOGY');
    end if;
    if count_cells > 4 or (p_doc ->> 'execution_adapter' = 'legacy' and (
        epcs <> 1 or ues <> 1 or count_cells > 3
        or exists (select 1 from jsonb_array_elements(p_doc -> 'ues') u where u -> 'path_attenuation_db' <> '{}')
        or exists (select 1 from jsonb_array_elements(p_doc -> 'enodebs') e
                   cross join lateral jsonb_array_elements(e -> 'cells') c
                   where (count_cells > 1 and e -> 'n_prb' <> '50')
                      or (count_cells = 1 and c -> 'rf_attenuation_db' <> '0'))
    )) then
        perform roguard_private.fail_rpc('PT422','UNSUPPORTED_PROFILE');
    end if;
    if exists (select 1 from jsonb_array_elements(p_doc -> 'enodebs') e
               cross join lateral jsonb_array_elements(e -> 'cells') c
               group by e -> 'id' having count(distinct c -> 'dl_earfcn') > 1
                   or count(distinct ((c -> 'pci')::integer % 3)) < count(*))
       or exists (select 1 from jsonb_array_elements(p_doc -> 'enodebs') e
                  cross join lateral jsonb_array_elements(e -> 'cells') c
                  group by e -> 'epc_id', c -> 'dl_earfcn'
                  having count(distinct e -> 'n_prb') > 1 or count(distinct c -> 'pci') < count(*)) then
        perform roguard_private.fail_rpc('PT422','UNSUPPORTED_PROFILE');
    end if;
end;
$$;

create function roguard_private.sort_candidate(p_doc jsonb)
returns jsonb language sql immutable set search_path = '' as $$
    select p_doc || jsonb_build_object(
        'epc_nodes', (select jsonb_agg(e order by (e ->> 'id') collate "C")
                      from jsonb_array_elements(p_doc -> 'epc_nodes') e),
        'ues', (select jsonb_agg(u order by (u ->> 'id') collate "C")
                from jsonb_array_elements(p_doc -> 'ues') u),
        'enodebs', (select jsonb_agg(e || jsonb_build_object('cells',
                       (select jsonb_agg(c order by (c -> 'rf_port')::integer)
                        from jsonb_array_elements(e -> 'cells') c))
                       order by (e ->> 'id') collate "C")
                    from jsonb_array_elements(p_doc -> 'enodebs') e)
    )
$$;

create view roguard_private.version_catalog as
    select topology_id, id as version_id, version, studio_revision, content_sha256,
           'approved'::text as publication_status, document, approved_at as recorded_at
    from roguard_private.topology_versions
    union all
    select r.topology_id, r.candidate_version_id, r.candidate_version, r.studio_revision,
           r.content_sha256, r.status, r.candidate_document, r.created_at
    from roguard_private.topology_change_requests r
    where r.candidate_version_id is not null
      and not exists (select 1 from roguard_private.topology_versions v where v.change_request_id = r.id);

create function roguard_private.member_role(p_environment uuid, p_actor uuid)
returns text language sql stable set search_path = '' as $$
    select m.role from roguard_private.environment_memberships m
    join roguard_private.environments e on e.id = m.environment_id
    join roguard_private.profiles p on p.id = m.profile_id
    where m.environment_id = p_environment and m.profile_id = p_actor
        and m.revoked_at is null and e.disabled_at is null and p.disabled_at is null
$$;

create function roguard_private.pending_receipt(r roguard_private.topology_change_requests)
returns jsonb language sql stable set search_path = '' as $$
    select jsonb_build_object('topology_id', r.topology_id, 'version_id', r.candidate_version_id,
        'version', r.candidate_version, 'studio_revision', r.studio_revision,
        'schema_version', r.candidate_document ->> 'schema_version', 'request_key', r.request_key,
        'change_request_id', r.id, 'content_sha256', r.content_sha256,
        'publication_status', r.status, 'submitted_at', r.created_at)
$$;

create function public.publish_topology(
    p_topology_id uuid, p_studio_source_id uuid, p_studio_topology_id text, p_studio_revision integer,
    p_expected_version integer, p_request_key uuid, p_actor_id uuid, p_reason text, p_document jsonb,
    p_environment_id uuid default null
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
    target roguard_private.topologies;
    previous roguard_private.version_catalog;
    request roguard_private.topology_change_requests;
    candidate jsonb;
    digest text;
    fingerprint text;
    actor_role text;
    latest integer;
    reason text := btrim(p_reason);
begin
    if p_studio_source_id is null or p_actor_id is null or p_request_key is null
       or p_expected_version is null or p_expected_version < 0 or p_studio_revision is null
       or p_studio_revision < 1 or p_studio_topology_id is null
       or p_studio_topology_id !~ '^[A-Za-z0-9_-]{1,80}$'
       or reason is null or char_length(reason) not between 5 and 500 then
        perform roguard_private.fail_rpc('PT400','INVALID_REQUEST');
    end if;

    if p_topology_id is null then
        actor_role := roguard_private.member_role(p_environment_id, p_actor_id);
        if actor_role is null then
            perform roguard_private.fail_rpc('PT404','TOPOLOGY_NOT_FOUND');
        end if;
        if actor_role not in ('publisher','admin') then
            perform roguard_private.fail_rpc('PT403','FORBIDDEN');
        end if;
        if not exists (select 1 from roguard_private.sensor_registry s
                       where s.environment_id = p_environment_id and s.studio_source_id = p_studio_source_id
                       and s.revoked_at is null)
           and not exists (select 1 from roguard_private.topologies t
                           where t.environment_id = p_environment_id and t.studio_source_id = p_studio_source_id) then
            perform roguard_private.fail_rpc('PT404','TOPOLOGY_NOT_FOUND');
        end if;
        insert into roguard_private.topologies (environment_id,studio_source_id,studio_topology_id)
            values (p_environment_id,p_studio_source_id,p_studio_topology_id)
            on conflict (environment_id,studio_source_id,studio_topology_id) do nothing;
        select t.* into target from roguard_private.topologies t
            where t.environment_id = p_environment_id and t.studio_source_id = p_studio_source_id
                and t.studio_topology_id = p_studio_topology_id for update;
    else
        select t.* into target from roguard_private.topologies t where t.id = p_topology_id
            and t.studio_source_id = p_studio_source_id and t.studio_topology_id = p_studio_topology_id
            and (p_environment_id is null or t.environment_id = p_environment_id) for update;
    end if;
    actor_role := roguard_private.member_role(target.environment_id, p_actor_id);
    if target.id is null or actor_role is null then
        perform roguard_private.fail_rpc('PT404','TOPOLOGY_NOT_FOUND');
    end if;
    if actor_role not in ('publisher','admin') then
        perform roguard_private.fail_rpc('PT403','FORBIDDEN');
    end if;

    perform roguard_private.validate_candidate(p_document);
    candidate := roguard_private.sort_candidate(p_document);
    digest := roguard_private.document_hash(candidate);
    fingerprint := roguard_private.document_hash(jsonb_build_object(
        'operation','publish','actor_id',p_actor_id,'topology_id',target.id,
        'studio_revision',p_studio_revision,'expected_version',p_expected_version,
        'reason',reason,'content_sha256',digest,'restore_target',null));
    select r.* into request from roguard_private.topology_change_requests r
        where r.topology_id = target.id and r.requested_by = p_actor_id and r.request_key = p_request_key;
    if found then
        if request.request_sha256 = fingerprint and request.candidate_version_id is not null then
            return roguard_private.pending_receipt(request);
        end if;
        perform roguard_private.fail_rpc('PT409','IDEMPOTENCY_CONFLICT');
    end if;

    select v.* into previous from roguard_private.version_catalog v
        where v.topology_id = target.id order by v.version desc limit 1;
    latest := coalesce(previous.version,0);
    if latest <> p_expected_version then
        perform roguard_private.fail_rpc('PT409','BASE_VERSION_CONFLICT',
            jsonb_build_object('expected_version',p_expected_version,'latest_version',latest));
    end if;
    if exists (select 1 from roguard_private.topology_change_requests r
               where r.topology_id = target.id and r.operation = 'publish'
                 and r.studio_revision > p_studio_revision) then
        perform roguard_private.fail_rpc('PT409','STUDIO_REVISION_CONFLICT');
    end if;
    if previous.content_sha256 = digest and previous.publication_status in ('pending','approved') then
        return jsonb_build_object('topology_id',target.id,'version_id',previous.version_id,
            'version',previous.version,'studio_revision',previous.studio_revision,
            'schema_version',candidate ->> 'schema_version','content_sha256',digest,
            'publication_status','unchanged');
    end if;
    if exists (select 1 from roguard_private.topology_change_requests r
               where r.topology_id = target.id and r.operation = 'publish'
                 and r.studio_revision = p_studio_revision
                 and roguard_private.document_hash(roguard_private.sort_candidate(r.candidate_document)) <> digest) then
        perform roguard_private.fail_rpc('PT409','REVISION_ALREADY_PUBLISHED');
    end if;

    insert into roguard_private.topology_change_requests (
        topology_id,request_key,request_sha256,operation,studio_revision,candidate_document,
        expected_version,requested_by,reason,status,candidate_version_id,candidate_version,content_sha256)
    values (target.id,p_request_key,fingerprint,'publish',p_studio_revision,candidate,
        p_expected_version,p_actor_id,reason,'pending',gen_random_uuid(),latest+1,digest)
    returning * into request;
    return roguard_private.pending_receipt(request);
end;
$$;

create function public.publish_topology_v1(
    p_topology_id uuid, p_studio_source_id uuid, p_studio_topology_id text, p_studio_revision integer,
    p_expected_version integer, p_request_key uuid, p_actor_id uuid, p_reason text, p_document jsonb
) returns jsonb language sql set search_path = '' as $$
    select public.publish_topology(p_topology_id,p_studio_source_id,p_studio_topology_id,p_studio_revision,
        p_expected_version,p_request_key,p_actor_id,p_reason,p_document)
$$;

create function public.get_publication_receipt_v1(
    p_topology_id uuid, p_studio_topology_id text, p_studio_source_id uuid, p_actor_id uuid,
    p_request_key uuid, p_studio_revision integer, p_expected_version integer, p_reason text
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
    target roguard_private.topologies;
    request roguard_private.topology_change_requests;
    actor_role text;
begin
    select t.* into target from roguard_private.topologies t where t.id = p_topology_id
        and t.studio_topology_id = p_studio_topology_id and t.studio_source_id = p_studio_source_id;
    actor_role := roguard_private.member_role(target.environment_id,p_actor_id);
    if actor_role is null then perform roguard_private.fail_rpc('PT404','TOPOLOGY_NOT_FOUND'); end if;
    if actor_role not in ('publisher','admin') then perform roguard_private.fail_rpc('PT403','FORBIDDEN'); end if;
    select r.* into request from roguard_private.topology_change_requests r
        where r.topology_id = target.id and r.requested_by = p_actor_id and r.request_key = p_request_key;
    if not found then return null; end if;
    if request.candidate_version_id is null or request.operation <> 'publish'
       or request.studio_revision is distinct from p_studio_revision
       or request.expected_version is distinct from p_expected_version
       or request.reason is distinct from btrim(p_reason) then
        perform roguard_private.fail_rpc('PT409','IDEMPOTENCY_CONFLICT');
    end if;
    return roguard_private.pending_receipt(request);
end;
$$;

-- A pending request may acquire a decision later. Its proposed contents,
-- provenance and assigned version must remain exactly as submitted.
create function roguard_private.protect_candidate() returns trigger
language plpgsql set search_path = '' as $$
begin
    if old.candidate_version_id is not null then
        if tg_op = 'DELETE' then
            raise exception 'Published candidate is immutable' using errcode = '55000';
        end if;
        if (to_jsonb(new) - array['status','decided_by','decided_at','decision_reason'])
            is distinct from (to_jsonb(old) - array['status','decided_by','decided_at','decision_reason']) then
            raise exception 'Published candidate is immutable' using errcode = '55000';
        end if;
    end if;
    if tg_op = 'DELETE' then return old; end if;
    return new;
end;
$$;

create trigger immutable_candidate before update or delete on roguard_private.topology_change_requests
    for each row execute function roguard_private.protect_candidate();

-- Bind future promotion to the identity that was returned upon submission.
create function roguard_private.check_candidate_version() returns trigger
language plpgsql set search_path = '' as $$
begin
    if exists (select 1 from roguard_private.topology_change_requests r
               where r.id = new.change_request_id and r.candidate_version_id is not null
               and (r.candidate_version_id <> new.id or r.candidate_version <> new.version
                    or r.content_sha256 <> new.content_sha256)) then
        raise exception 'Approved version must reuse the publication identity' using errcode = '23514';
    end if;
    return new;
end;
$$;

create trigger approved_version_reuses_candidate before insert on roguard_private.topology_versions
    for each row execute function roguard_private.check_candidate_version();

create function public.list_topologies(p_environment_id uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
    if roguard_private.member_role(p_environment_id,auth.uid()) is null then
        perform roguard_private.fail_rpc('PT404','ENVIRONMENT_NOT_FOUND');
    end if;
    return (select coalesce(jsonb_agg(jsonb_build_object(
        'topology_id',t.id,'studio_source_id',t.studio_source_id,'studio_topology_id',t.studio_topology_id,
        'created_at',t.created_at,'active_version_id',t.active_version_id,
        'latest_version',coalesce((select max(v.version) from roguard_private.version_catalog v
                                    where v.topology_id = t.id),0)) order by t.created_at,t.id),'[]'::jsonb)
        from roguard_private.topologies t where t.environment_id = p_environment_id);
end;
$$;

create function public.list_topology_versions(p_topology_id uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
    if not exists (select 1 from roguard_private.topologies t where t.id = p_topology_id
                   and roguard_private.member_role(t.environment_id,auth.uid()) is not null) then
        perform roguard_private.fail_rpc('PT404','TOPOLOGY_NOT_FOUND');
    end if;
    return (select coalesce(jsonb_agg(to_jsonb(v) - 'document' order by v.version desc),'[]'::jsonb)
        from roguard_private.version_catalog v where v.topology_id = p_topology_id);
end;
$$;

create function public.get_topology_snapshot(p_topology_id uuid,p_version integer)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
    snapshot jsonb;
begin
    if not exists (select 1 from roguard_private.topologies t where t.id = p_topology_id
                   and roguard_private.member_role(t.environment_id,auth.uid()) is not null) then
        perform roguard_private.fail_rpc('PT404','TOPOLOGY_NOT_FOUND');
    end if;
    select to_jsonb(v) || jsonb_build_object('active',coalesce(t.active_version_id = v.version_id,false))
        into snapshot from roguard_private.version_catalog v
        join roguard_private.topologies t on t.id = v.topology_id
        where v.topology_id = p_topology_id and v.version = p_version;
    if not found then perform roguard_private.fail_rpc('PT404','VERSION_NOT_FOUND'); end if;
    return snapshot;
end;
$$;

create function public.get_approved_topology_v1(
    p_environment_id uuid,p_studio_source_id uuid,p_studio_topology_id text,p_version integer default null
) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
    target roguard_private.topologies;
    version_row roguard_private.topology_versions;
begin
    if roguard_private.member_role(p_environment_id,auth.uid()) is null
       and not exists (select 1 from roguard_private.sensor_registry s
            join roguard_private.environments e on e.id = s.environment_id
            where s.environment_id = p_environment_id and s.studio_source_id = p_studio_source_id
                and e.disabled_at is null and s.revoked_at is null and s.auth_user_id = auth.uid()) then
        perform roguard_private.fail_rpc('PT404','TOPOLOGY_NOT_FOUND');
    end if;
    select t.* into target from roguard_private.topologies t
        where t.environment_id = p_environment_id and t.studio_source_id = p_studio_source_id
          and t.studio_topology_id = p_studio_topology_id;
    if not found then perform roguard_private.fail_rpc('PT404','TOPOLOGY_NOT_FOUND'); end if;
    select v.* into version_row from roguard_private.topology_versions v
        where v.topology_id = target.id and ((p_version is null and v.id = target.active_version_id)
              or (p_version is not null and v.version = p_version));
    if not found then perform roguard_private.fail_rpc('PT404','BASELINE_NOT_FOUND'); end if;
    return jsonb_build_object('environment_id',target.environment_id,'studio_source_id',target.studio_source_id,
        'studio_topology_id',target.studio_topology_id,'topology_id',target.id,'version_id',version_row.id,
        'version',version_row.version,'studio_revision',version_row.studio_revision,
        'approved_at',version_row.approved_at,'active',coalesce(target.active_version_id = version_row.id,false),
        'content_sha256',version_row.content_sha256,'document',version_row.document);
end;
$$;

create function public.get_active_topology(
    p_environment_id uuid,p_studio_source_id uuid,p_studio_topology_id text
) returns jsonb language sql stable set search_path = '' as $$
    select public.get_approved_topology_v1(p_environment_id,p_studio_source_id,p_studio_topology_id)
$$;

create function roguard_private.keyed_changes(p_before jsonb,p_after jsonb)
returns jsonb language sql immutable set search_path = '' as $$
    with before_items as (select item ->> 'id' as id,item from jsonb_array_elements(p_before) item),
         after_items as (select item ->> 'id' as id,item from jsonb_array_elements(p_after) item)
    select coalesce(jsonb_agg(jsonb_build_object('id',coalesce(b.id,a.id),
        'change',case when b.id is null then 'added' when a.id is null then 'removed' else 'modified' end,
        'before',b.item,'after',a.item) order by coalesce(b.id,a.id) collate "C"),'[]'::jsonb)
    from before_items b full join after_items a using (id) where b.item is distinct from a.item
$$;

create function public.compare_topology_versions(p_topology_id uuid,p_from_version integer,p_to_version integer)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
    before_row jsonb := public.get_topology_snapshot(p_topology_id,p_from_version);
    after_row jsonb := public.get_topology_snapshot(p_topology_id,p_to_version);
    b jsonb := before_row -> 'document';
    a jsonb := after_row -> 'document';
begin
    return jsonb_build_object('topology_id',p_topology_id,'from_version',p_from_version,'to_version',p_to_version,
        'from_content_sha256',before_row -> 'content_sha256','to_content_sha256',after_row -> 'content_sha256',
        'metadata_changed',(b - array['epc_nodes','enodebs','ues']) <> (a - array['epc_nodes','enodebs','ues']),
        'epc_nodes',roguard_private.keyed_changes(b -> 'epc_nodes',a -> 'epc_nodes'),
        'enodebs',roguard_private.keyed_changes(
            (select jsonb_agg(e - 'cells') from jsonb_array_elements(b -> 'enodebs') e),
            (select jsonb_agg(e - 'cells') from jsonb_array_elements(a -> 'enodebs') e)),
        'cells',roguard_private.keyed_changes(
            (select jsonb_agg(c || jsonb_build_object('enodeb_id',e ->> 'id'))
             from jsonb_array_elements(b -> 'enodebs') e cross join lateral jsonb_array_elements(e -> 'cells') c),
            (select jsonb_agg(c || jsonb_build_object('enodeb_id',e ->> 'id'))
             from jsonb_array_elements(a -> 'enodebs') e cross join lateral jsonb_array_elements(e -> 'cells') c)),
        'ues',roguard_private.keyed_changes(b -> 'ues',a -> 'ues'));
end;
$$;

revoke all on all tables in schema roguard_private from public, anon, authenticated, service_role;
revoke all on all functions in schema roguard_private from public, anon, authenticated, service_role;

do $$
declare
    signature regprocedure;
begin
    foreach signature in array array[
        'public.publish_topology(uuid,uuid,text,integer,integer,uuid,uuid,text,jsonb,uuid)'::regprocedure,
        'public.publish_topology_v1(uuid,uuid,text,integer,integer,uuid,uuid,text,jsonb)'::regprocedure,
        'public.get_publication_receipt_v1(uuid,text,uuid,uuid,uuid,integer,integer,text)'::regprocedure
    ] loop
        execute format('revoke all on function %s from public, anon, authenticated, service_role',signature);
        execute format('grant execute on function %s to service_role',signature);
    end loop;
    foreach signature in array array[
        'public.list_topologies(uuid)'::regprocedure,
        'public.list_topology_versions(uuid)'::regprocedure,
        'public.get_topology_snapshot(uuid,integer)'::regprocedure,
        'public.get_active_topology(uuid,uuid,text)'::regprocedure,
        'public.get_approved_topology_v1(uuid,uuid,text,integer)'::regprocedure,
        'public.compare_topology_versions(uuid,integer,integer)'::regprocedure
    ] loop
        execute format('revoke all on function %s from public, anon, authenticated, service_role',signature);
        execute format('grant execute on function %s to authenticated',signature);
    end loop;
end;
$$;

commit;
