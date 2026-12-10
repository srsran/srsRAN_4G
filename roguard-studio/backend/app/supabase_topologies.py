"""User-scoped PostgREST access to the agreed topology read RPCs."""
import os
from dataclasses import dataclass
from typing import Annotated, Literal
from urllib.parse import urlsplit
from uuid import UUID

import httpx
from fastapi import APIRouter, Depends, Header, Path, Query, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from fastapi.routing import APIRoute
from pydantic import AwareDatetime, Field, StringConstraints, TypeAdapter

from .models import Strict, Topology
from .topology_conversion import BaselineDocument, Identifier, project_topology

ERRORS = {
    'INVALID_REQUEST': (400, 'Check the request fields.'),
    'AUTH_REQUIRED': (401, 'Sign in to Supabase and retry.'),
    'FORBIDDEN': (403, 'You do not have permission for this operation.'),
    'ENVIRONMENT_NOT_FOUND': (404, 'The environment is unavailable to this user.'),
    'TOPOLOGY_NOT_FOUND': (404, 'The topology is unavailable to this user.'),
    'VERSION_NOT_FOUND': (404, 'The requested topology version was not found.'),
    'BASELINE_NOT_FOUND': (404, 'The requested approved baseline was not found.'),
    'BASE_VERSION_CONFLICT': (409, 'The latest topology version changed. Reload and retry.'),
    'STUDIO_REVISION_CONFLICT': (409, 'The saved Studio revision changed. Reload and retry.'),
    'IDEMPOTENCY_CONFLICT': (409, 'This request key is already associated with another submission.'),
    'REVISION_ALREADY_PUBLISHED': (409, 'This Studio revision has already been submitted.'),
    'INVALID_TOPOLOGY': (422, 'The topology does not meet the publication contract.'),
    'UNSUPPORTED_PROFILE': (422, 'This topology profile is unsupported.'),
    'UNSUPPORTED_SCHEMA_VERSION': (422, 'This topology schema version is unsupported.'),
    'BASELINE_STORE_UNAVAILABLE': (503, 'The baseline service is unavailable. Try again later.'),
}


class BaselineError(Exception):
    def __init__(self, code: str, message: str | None = None, *, publication_attempted: bool | None = None):
        self.status, default_message = ERRORS[code]
        self.code = code
        self.message = message or default_message
        self.publication_attempted = publication_attempted
        super().__init__(self.message)

    def response(self):
        error = {'code': self.code, 'message': self.message}
        if self.publication_attempted is not None:
            error['details'] = {'publication_attempted': self.publication_attempted}
        return JSONResponse({'error': error}, status_code=self.status)


class BaselineRoute(APIRoute):
    def get_route_handler(self):
        handle = super().get_route_handler()

        async def wrapped(request: Request):
            try:
                return await handle(request)
            except BaselineError as error:
                return error.response()
            except RequestValidationError:
                return BaselineError('INVALID_REQUEST').response()

        return wrapped


@dataclass(frozen=True, repr=False)
class SupabaseSettings:
    url: str
    publishable_key: str

    @classmethod
    def from_env(cls):
        url = os.environ.get('STUDIO_SUPABASE_URL', '').strip()
        key = os.environ.get('STUDIO_SUPABASE_PUBLISHABLE_KEY', '').strip()
        try:
            origin = urlsplit(url)
            valid = (origin.hostname and origin.port != 0 and origin.path in ('', '/')
                     and not (origin.username is not None or origin.password is not None
                              or origin.query or origin.fragment)
                     and (origin.scheme == 'https' or
                          origin.scheme == 'http' and origin.hostname in ('localhost', '127.0.0.1', '::1')))
        except ValueError:
            valid = False
        if not valid or not key.startswith('sb_publishable_') or any(char.isspace() for char in url + key):
            raise BaselineError('BASELINE_STORE_UNAVAILABLE')
        return cls(url.rstrip('/'), key)


class TopologySummary(Strict):
    topology_id: UUID
    studio_source_id: UUID
    studio_topology_id: Identifier
    created_at: AwareDatetime
    active_version_id: UUID | None
    latest_version: int = Field(ge=0, strict=True)


class VersionIdentity(Strict):
    topology_id: UUID
    version_id: UUID
    version: int = Field(gt=0, strict=True)
    studio_revision: int = Field(gt=0, strict=True)
    content_sha256: str = Field(pattern=r'^[a-f0-9]{64}$')


class VersionSummary(VersionIdentity):
    publication_status: Literal['pending', 'approved', 'rejected']
    recorded_at: AwareDatetime


class VersionSnapshot(VersionSummary):
    document: BaselineDocument
    active: bool


class ApprovedSnapshot(VersionIdentity):
    environment_id: UUID
    studio_source_id: UUID
    studio_topology_id: Identifier
    approved_at: AwareDatetime
    document: BaselineDocument
    active: bool


class PublicationRequest(Strict):
    topology_id: UUID | None
    studio_revision: int = Field(gt=0, strict=True)
    expected_version: int = Field(ge=0, strict=True)
    request_key: UUID
    reason: Annotated[str, StringConstraints(strip_whitespace=True, min_length=5, max_length=500)]


class PublicationPreparation(Strict):
    environment_id: UUID
    studio_revision: int = Field(gt=0, strict=True)


class TopologyReads:
    def __init__(self, settings: SupabaseSettings, *, transport: httpx.AsyncBaseTransport | None = None):
        self.settings = settings
        self.transport = transport

    async def _read(self, function, arguments, response_type, token):
        headers = {'apikey': self.settings.publishable_key, 'Authorization': 'Bearer ' + token}
        async with httpx.AsyncClient(base_url=self.settings.url, headers=headers, timeout=5,
                                     follow_redirects=False, trust_env=False, transport=self.transport) as client:
            for attempt in range(2):
                try:
                    response = await client.post(f'/rest/v1/rpc/{function}', json=arguments)
                except httpx.TransportError:
                    if not attempt:
                        continue
                    raise BaselineError('BASELINE_STORE_UNAVAILABLE') from None
                if response.status_code not in (502, 503, 504) or attempt:
                    break
        if not response.is_success:
            raise self._error(response)
        try:
            return TypeAdapter(response_type).validate_python(response.json())
        except ValueError:
            raise BaselineError('BASELINE_STORE_UNAVAILABLE') from None

    @staticmethod
    def _error(response):
        try:
            body = response.json()
        except ValueError:
            body = None
        status = response.status_code
        if status == 401:
            return BaselineError('AUTH_REQUIRED')
        if status == 403:
            return BaselineError('FORBIDDEN')
        if isinstance(body, dict) and body.get('code') == f'PT{status}':
            code = body.get('message')
            if isinstance(code, str) and code in ERRORS and ERRORS[code][0] == status:
                return BaselineError(code)
        return BaselineError('BASELINE_STORE_UNAVAILABLE')

    async def list_topologies(self, token, environment_id):
        return await self._read('list_topologies', {'p_environment_id': str(environment_id)},
                                list[TopologySummary], token)

    async def list_topology_versions(self, token, topology_id):
        return await self._read('list_topology_versions', {'p_topology_id': str(topology_id)},
                                list[VersionSummary], token)

    async def get_topology_snapshot(self, token, topology_id, version):
        return await self._read('get_topology_snapshot', {'p_topology_id': str(topology_id), 'p_version': version},
                                VersionSnapshot, token)

    async def get_approved_topology(self, token, environment_id, studio_source_id, studio_topology_id, version):
        arguments = {'p_environment_id': str(environment_id), 'p_studio_source_id': str(studio_source_id),
                     'p_studio_topology_id': studio_topology_id}
        if version is None:
            function = 'get_active_topology'
        else:
            function = 'get_approved_topology_v1'
            arguments['p_version'] = version
        return await self._read(function, arguments, ApprovedSnapshot, token)


def topology_reads():
    return TopologyReads(SupabaseSettings.from_env())


def cloud_token(token: Annotated[str | None, Header(alias='X-Studio-Cloud-Token')] = None) -> str:
    if not token or len(token) > 8192 or not token.isascii() or any(char.isspace() for char in token):
        raise BaselineError('AUTH_REQUIRED')
    return token


CloudToken = Annotated[str, Depends(cloud_token)]
Reads = Annotated[TopologyReads, Depends(topology_reads)]
PositiveVersion = Annotated[int, Query(gt=0, le=2147483647)]
StudioTopologyId = Annotated[str, Path(pattern=r'^[A-Za-z0-9_-]{1,80}$')]

router = APIRouter(route_class=BaselineRoute)


@router.get('/api/supabase/list_topologies')
async def list_topologies(environment_id: UUID, token: CloudToken, reads: Reads):
    return await reads.list_topologies(token, environment_id)


@router.get('/api/supabase/list_topology_versions')
async def list_topology_versions(topology_id: UUID, token: CloudToken, reads: Reads):
    return await reads.list_topology_versions(token, topology_id)


@router.get('/api/supabase/get_topology_snapshot')
async def get_topology_snapshot(topology_id: UUID, version: PositiveVersion, token: CloudToken, reads: Reads):
    return await reads.get_topology_snapshot(token, topology_id, version)


@router.get('/api/supabase/get_active_topology')
async def get_active_topology(environment_id: UUID, studio_source_id: UUID, studio_topology_id: Identifier,
                              token: CloudToken, reads: Reads):
    return await reads.get_approved_topology(token, environment_id, studio_source_id, studio_topology_id, None)


@router.get('/api/supabase/get_approved_topology_v1')
async def get_approved_topology(environment_id: UUID, studio_source_id: UUID, studio_topology_id: Identifier,
                                version: PositiveVersion, token: CloudToken, reads: Reads):
    return await reads.get_approved_topology(token, environment_id, studio_source_id, studio_topology_id, version)


@router.post('/api/topologies/{studio_topology_id}/publish')
async def publish_topology(studio_topology_id: StudioTopologyId, body: PublicationRequest, token: CloudToken):
    raise BaselineError('BASELINE_STORE_UNAVAILABLE', 'Publication requires the approved managed gateway.',
                        publication_attempted=False)


@router.post('/api/topologies/{studio_topology_id}/publish/prepare')
async def prepare_publication(studio_topology_id: StudioTopologyId, body: PublicationPreparation,
                              request: Request, token: CloudToken, reads: Reads):
    store = request.app.state.store
    saved = store.get('topology', studio_topology_id)
    if saved is None:
        raise BaselineError('TOPOLOGY_NOT_FOUND', 'Save this Studio topology before publishing.')
    if saved.get('revision') != body.studio_revision:
        raise BaselineError('STUDIO_REVISION_CONFLICT')
    try:
        project_topology(Topology.model_validate(saved))
    except ValueError:
        raise BaselineError('INVALID_TOPOLOGY', 'Review the saved design and correct unsupported LTE settings or relationships.') from None

    source_id = UUID(store.source_id)
    topologies = await reads.list_topologies(token, body.environment_id)
    existing = next((entry for entry in topologies if entry.studio_source_id == source_id
                     and entry.studio_topology_id == studio_topology_id), None)
    return {'topology_id': existing.topology_id if existing else None,
            'expected_version': existing.latest_version if existing else 0}
