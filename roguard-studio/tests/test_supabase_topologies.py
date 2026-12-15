import json
from pathlib import Path
from uuid import UUID

import httpx
import pytest

from app.supabase_topologies import BaselineError, SupabaseSettings, TopologyReads, topology_reads

CLOUD_ID = UUID('d31391f5-26fc-499f-aecb-362240f11e05')
TOKEN = 'fixture-user-access-token'
KEY = 'sb_publishable_fixture'
URL = 'https://test-project.example'
STAMP = '2026-12-10T16:30:00Z'
LOCAL_ID = 'fixture-studio'
IDENTITY = {
    'topology_id': str(CLOUD_ID), 'version_id': str(CLOUD_ID), 'version': 1,
    'studio_revision': 2, 'content_sha256': 'a' * 64,
}
SCOPE = {'environment_id': str(CLOUD_ID), 'studio_source_id': str(CLOUD_ID), 'studio_topology_id': LOCAL_ID}
DOCUMENT = json.loads((Path(__file__).resolve().parents[1] / 'docs/contracts/topology-example.json').read_text())


@pytest.mark.asyncio
@pytest.mark.parametrize(('method', 'args', 'rpc', 'body', 'result'), [
    ('list_topologies', (CLOUD_ID,), 'list_topologies', {'p_environment_id': str(CLOUD_ID)},
     [{'topology_id': str(CLOUD_ID), 'studio_source_id': str(CLOUD_ID), 'studio_topology_id': LOCAL_ID,
       'created_at': STAMP, 'active_version_id': None, 'latest_version': 1}]),
    ('list_topology_versions', (CLOUD_ID,), 'list_topology_versions', {'p_topology_id': str(CLOUD_ID)},
     [{**IDENTITY, 'publication_status': 'pending', 'recorded_at': STAMP}]),
    ('get_topology_snapshot', (CLOUD_ID, 1), 'get_topology_snapshot',
     {'p_topology_id': str(CLOUD_ID), 'p_version': 1},
     {**IDENTITY, 'publication_status': 'pending', 'document': DOCUMENT, 'active': False, 'recorded_at': STAMP}),
    ('get_approved_topology', (CLOUD_ID, CLOUD_ID, LOCAL_ID, None), 'get_active_topology',
     {f'p_{key}': value for key, value in SCOPE.items()},
     {**IDENTITY, **SCOPE, 'document': DOCUMENT, 'active': True, 'approved_at': STAMP}),
    ('get_approved_topology', (CLOUD_ID, CLOUD_ID, LOCAL_ID, 1), 'get_approved_topology_v1',
     {**{f'p_{key}': value for key, value in SCOPE.items()}, 'p_version': 1},
     {**IDENTITY, **SCOPE, 'document': DOCUMENT, 'active': False, 'approved_at': STAMP}),
])
async def test_rpc_contract_and_user_context(method, args, rpc, body, result):
    def respond(request):
        assert str(request.url) == f'{URL}/rest/v1/rpc/{rpc}'
        assert request.method == 'POST'
        assert request.headers['apikey'] == KEY
        assert request.headers['authorization'] == f'Bearer {TOKEN}'
        assert json.loads(request.content) == body
        return httpx.Response(200, json=result)

    reads = TopologyReads(SupabaseSettings(URL, KEY), transport=httpx.MockTransport(respond))
    response = await getattr(reads, method)(TOKEN, *args)
    if isinstance(result, list):
        assert str(response[0].topology_id) == result[0]['topology_id']
    else:
        assert response.active == result['active']
        assert response.document.model_dump(mode='json') == DOCUMENT


@pytest.mark.asyncio
@pytest.mark.parametrize(('status', 'payload', 'code', 'calls'), [
    (401, {'message': 'private auth diagnostics'}, 'AUTH_REQUIRED', 1),
    (403, {'message': 'private permission diagnostics'}, 'FORBIDDEN', 1),
    (404, {'code': 'PT404', 'message': 'TOPOLOGY_NOT_FOUND'}, 'TOPOLOGY_NOT_FOUND', 1),
    (409, {'code': 'PT409', 'message': 'BASE_VERSION_CONFLICT'}, 'BASE_VERSION_CONFLICT', 1),
    (200, {'unrecognized': 'private payload'}, 'BASELINE_STORE_UNAVAILABLE', 1),
    (503, {'message': 'private connectivity diagnostics'}, 'BASELINE_STORE_UNAVAILABLE', 2),
])
async def test_safe_errors(status, payload, code, calls):
    requests = []

    def respond(request):
        requests.append(request)
        return httpx.Response(status, json=payload)

    reads = TopologyReads(SupabaseSettings(URL, KEY), transport=httpx.MockTransport(respond))
    with pytest.raises(BaselineError) as error:
        await reads.list_topology_versions(TOKEN, CLOUD_ID)
    assert error.value.code == code
    assert 'private' not in str(error.value)
    assert len(requests) == calls


@pytest.mark.asyncio
@pytest.mark.parametrize('recover', [True, False])
async def test_read_timeout_retry(recover):
    requests = []

    def respond(request):
        requests.append(request.content)
        if len(requests) == 1 or not recover:
            raise httpx.ReadTimeout('fixture timeout', request=request)
        return httpx.Response(200, json=[])

    reads = TopologyReads(SupabaseSettings(URL, KEY), transport=httpx.MockTransport(respond))
    if recover:
        assert await reads.list_topologies(TOKEN, CLOUD_ID) == []
    else:
        with pytest.raises(BaselineError, match='unavailable'):
            await reads.list_topologies(TOKEN, CLOUD_ID)
    assert len(requests) == 2 and requests[0] == requests[1]


def test_configuration_requires_safe_origin_and_publishable_key(monkeypatch):
    monkeypatch.setenv('STUDIO_SUPABASE_URL', URL)
    monkeypatch.setenv('STUDIO_SUPABASE_PUBLISHABLE_KEY', KEY)
    assert SupabaseSettings.from_env().url == URL
    monkeypatch.setenv('STUDIO_SUPABASE_PUBLISHABLE_KEY', 'sb_secret_fixture')
    with pytest.raises(BaselineError):
        SupabaseSettings.from_env()
    monkeypatch.setenv('STUDIO_SUPABASE_PUBLISHABLE_KEY', KEY)
    monkeypatch.setenv('STUDIO_SUPABASE_URL', 'http://insecure.example')
    with pytest.raises(BaselineError):
        SupabaseSettings.from_env()


def test_private_supabase_file_is_used_when_launcher_environment_is_unset(tmp_path, monkeypatch):
    monkeypatch.setattr('app.supabase_topologies.STUDIO', tmp_path)
    monkeypatch.delenv('STUDIO_SUPABASE_URL', raising=False)
    monkeypatch.delenv('STUDIO_SUPABASE_PUBLISHABLE_KEY', raising=False)
    (tmp_path / '.env.supabase').write_text(
        f'STUDIO_SUPABASE_URL={URL}\nSTUDIO_SUPABASE_PUBLISHABLE_KEY={KEY}\n')
    assert SupabaseSettings.from_env() == SupabaseSettings(URL, KEY)
    monkeypatch.setenv('STUDIO_SUPABASE_URL', '')
    with pytest.raises(BaselineError):
        SupabaseSettings.from_env()


def test_routes_require_local_session_and_cloud_token_and_block_writes(client):
    requests = []

    def respond(request):
        requests.append(request)
        return httpx.Response(200, json=[])

    client.app.dependency_overrides[topology_reads] = lambda: TopologyReads(
        SupabaseSettings(URL, KEY), transport=httpx.MockTransport(respond))
    url = f'/api/supabase/list_topologies?environment_id={CLOUD_ID}'
    assert client.get(url).json()['error']['code'] == 'AUTH_REQUIRED'
    headers = {'X-Studio-Cloud-Token': TOKEN}
    assert client.get(url, headers=headers).json() == []
    assert client.get('/api/supabase/list_topologies?environment_id=invalid',
                      headers=headers).json()['error']['code'] == 'INVALID_REQUEST'
    url = f'/api/topologies/{LOCAL_ID}/publish'
    body = {'topology_id': None, 'studio_revision': 1, 'expected_version': 0,
            'request_key': str(CLOUD_ID), 'reason': 'Illustrative publication'}
    malformed = client.post(url, json={**body, 'actor_id': 'private fixture'}, headers=headers)
    assert malformed.status_code == 400
    assert 'private fixture' not in malformed.text
    for _ in range(2):
        response = client.post(url, json=body, headers=headers)
        assert response.status_code == 503
        assert response.json()['error']['code'] == 'BASELINE_STORE_UNAVAILABLE'
    assert len(requests) == 1
    client.cookies.clear()
    assert client.get(f'/api/supabase/list_topologies?environment_id={CLOUD_ID}', headers=headers).status_code == 401


def test_prepare_validates_saved_revision_and_resolves_only_matching_studio_source(client):
    from app.topology_conversion import import_snapshot

    draft = import_snapshot({'document': DOCUMENT, **IDENTITY}, local_id=LOCAL_ID).topology
    store = client.app.state.store
    saved = store.save_topology(draft.model_dump())
    responses = []

    def respond(request):
        responses.append(json.loads(request.content))
        if request.url.path.endswith('/get_topology_snapshot'):
            return httpx.Response(200, json={**IDENTITY, 'topology_id': str(UUID(int=2)), 'version': 3,
                                             'document': DOCUMENT, 'publication_status': 'approved',
                                             'active': True, 'recorded_at': STAMP})
        return httpx.Response(200, json=[
            {'topology_id': str(CLOUD_ID), 'studio_source_id': str(CLOUD_ID),
             'studio_topology_id': LOCAL_ID, 'created_at': STAMP, 'active_version_id': None, 'latest_version': 9},
            {'topology_id': str(UUID(int=2)), 'studio_source_id': store.source_id,
             'studio_topology_id': LOCAL_ID, 'created_at': STAMP, 'active_version_id': None, 'latest_version': 3},
        ])

    client.app.dependency_overrides[topology_reads] = lambda: TopologyReads(
        SupabaseSettings(URL, KEY), transport=httpx.MockTransport(respond))
    path = f'/api/topologies/{LOCAL_ID}/publish/prepare'
    headers = {'X-Studio-Cloud-Token': TOKEN}
    body = {'environment_id': str(CLOUD_ID), 'studio_revision': saved['revision'],
            'topology_id': str(UUID(int=2)), 'base_version': 3}
    assert client.post(path, json=body, headers=headers).json() == {
        'topology_id': str(UUID(int=2)), 'expected_version': 3,
    }
    assert client.post(path, json={**body, 'studio_revision': 2}, headers=headers).status_code == 409
    stale = client.post(path, json={**body, 'base_version': 1}, headers=headers)
    assert stale.json()['error']['code'] == 'BASE_VERSION_CONFLICT'
    saved['nodes'] = []
    saved['links'] = []
    saved = store.save_topology(saved)
    invalid = client.post(path, json={**body, 'studio_revision': saved['revision']}, headers=headers)
    assert invalid.status_code == 422
    assert invalid.json()['error']['code'] == 'INVALID_TOPOLOGY'
    assert responses.count({'p_topology_id': str(UUID(int=2)), 'p_version': 3}) == 2


def test_load_uses_authorized_scope_and_preserves_local_identity(client):
    from app.models import Topology
    from app.topology_conversion import import_snapshot, project_topology

    store = client.app.state.store
    design = import_snapshot({'document': DOCUMENT, **IDENTITY}, local_id=LOCAL_ID).topology
    design.nodes[-1].config.device_id = 'local-ue-device'
    for _ in range(3):
        design = Topology.model_validate(store.save_topology(design.model_dump()))
    scope = {**SCOPE, 'studio_source_id': store.source_id}
    calls = []

    def respond(request):
        assert request.headers['authorization'] == f'Bearer {TOKEN}'
        method = request.url.path.rsplit('/', 1)[-1]
        calls.append(method)
        if method == 'list_topologies':
            return httpx.Response(200, json=[{
                'topology_id': str(CLOUD_ID), 'studio_source_id': store.source_id,
                'studio_topology_id': LOCAL_ID, 'created_at': STAMP,
                'active_version_id': str(UUID(int=2)), 'latest_version': 2,
            }])
        if method == 'get_topology_snapshot':
            return httpx.Response(200, json={**IDENTITY, 'document': DOCUMENT,
                                             'publication_status': 'approved', 'active': False, 'recorded_at': STAMP})
        assert method == 'get_active_topology'
        return httpx.Response(200, json={**IDENTITY, **scope, 'version': 2, 'version_id': str(UUID(int=2)),
                                         'document': DOCUMENT, 'active': True, 'approved_at': STAMP})

    client.app.dependency_overrides[topology_reads] = lambda: TopologyReads(
        SupabaseSettings(URL, KEY), transport=httpx.MockTransport(respond))
    headers = {'X-Studio-Cloud-Token': TOKEN}
    path = '/api/supabase/load_topology'
    params = {'environment_id': str(CLOUD_ID), 'topology_id': str(CLOUD_ID)}
    denied = client.get(path, params={**params, 'topology_id': str(UUID(int=100))}, headers=headers)
    assert denied.status_code == 404
    assert calls == ['list_topologies']
    historical = client.get(path, params={**params, 'version': 1}, headers=headers).json()
    assert historical['version'] == 1
    assert historical['active_version_id'] == str(UUID(int=2))
    assert historical['can_update'] is True
    assert historical['topology']['id'] == LOCAL_ID
    assert historical['topology']['revision'] == 3
    assert historical['topology']['nodes'][-1]['config']['device_id'] == 'local-ue-device'
    assert historical['local_only_fields']
    assert project_topology(historical['topology']).model_dump(mode='json') == DOCUMENT
    active = client.get(path, params=params, headers=headers).json()
    assert active['version'] == 2
    assert active['active_version_id'] == active['version_id']
    assert active['publication_status'] == 'approved'
    assert store.get('topology', LOCAL_ID) == design.model_dump()
    assert client.get('/api/simulations').json()['state'] == 'stopped'
    assert client.post('/api/supabase/approve_topology_change', headers=headers, json={}).status_code == 404
