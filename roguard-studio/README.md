# srsRAN Studio — LTE Network Workbench

Installing on a friend's computer? Start with the [shared fork setup guide](docs/SHARING.md).

A local Next.js workbench and FastAPI control plane for this repository's existing srsRAN 4G build. EPC, eNodeB and UE are native processes; **cells are owned eNodeB configurations**. The direct execution adapter preserves one EPC/eNodeB/cell/UE. The new native FC32 I/Q broker executes two or three co-channel cells across one to three eNodeBs, with one EPC and UE. See [native multi-cell runtime and evidence](docs/MULTICELL_RUNTIME.md).

The advanced topology extension adds independent UEs, isolated carrier/core environments, a tested four-cell profile, versioned templates and exact-profile compatibility validation. Start with the [advanced developer guide](docs/ADVANCED_NETWORK_DEVELOPER_GUIDE.md), [capability matrix](docs/NETWORK_CAPABILITY_MATRIX.md) and [implementation report](docs/NETWORK_TOPOLOGY_IMPLEMENTATION_REPORT.md). The original adapter remains available. Open5GS execution is explicitly unavailable pending isolated provisioning and native acceptance; selecting it never substitutes srsEPC.

Read the [native audit](docs/NATIVE_AUDIT.md), [capability matrix](docs/CAPABILITIES.md), [current verification](docs/WORKBENCH_VALIDATION.md), and [multi-cell adapter plan](docs/MULTICELL_PLAN.md). The bundled srsEPC does not support S1 handover; cross-eNodeB connected handover requires an independently integrated capable core.

## Start

From the repository root:

```bash
./roguard-studio/scripts/start.sh
```

Open **http://127.0.0.1:3000**. API documentation: http://127.0.0.1:8000/docs. Ctrl+C shuts down Studio and its owned LTE processes. The launcher chooses free ports if 3000 or 8000 is occupied; use its printed URLs; the launcher never stops unrelated services. Run as your ordinary Linux user, not with sudo.

Dependencies are local to each checkout and are not included in Git. Before the first start, install them into `roguard-studio/.venv` and `frontend/node_modules`:

```bash
python3 -m venv roguard-studio/.venv
roguard-studio/.venv/bin/pip install -r roguard-studio/backend/requirements.lock.txt
npm ci --prefix roguard-studio/frontend
./roguard-studio/scripts/start.sh
```

This uses the existing `build/{srsepc,srsenb,srsue}/src/` executables and `build/lib/src/phy/rf/libsrsran_rf_zmq.so*`. It does not run CMake, reinstall srsRAN, change file capabilities, install a root helper, alter a host namespace or modify upstream C++/configuration examples. The feature branch is `feat/roguard-lte-studio`.

If Runtime validation reports missing EPC/eNodeB/UE binaries or an unavailable
ZeroMQ plugin, build the native runtime from the repository root, then restart
Studio and validate again:

```bash
cmake -S . -B build -DENABLE_ZEROMQ=ON -DENABLE_RF_PLUGINS=ON \
  -DENABLE_UHD=OFF -DENABLE_BLADERF=OFF -DENABLE_SOAPYSDR=OFF
cmake --build build --parallel 2
```

See the [shared fork setup guide](docs/SHARING.md) for build dependencies.
Studio renews its local browser session automatically after a backend restart.
If an older open tab keeps reporting `401 (Unauthorized)`, reload it after
restarting with `./roguard-studio/scripts/start.sh` and use the printed URL.

## Full frontend tutorial

Read the [Frontend User Guide and Integration Tutorial](docs/FRONTEND_TUTORIAL.md) for a complete browser walkthrough, component configuration tables, frontend–backend architecture, experiments, troubleshooting, and developer extension instructions.

## First experiment

1. Open Network Builder. Use the starter design, create an empty project, or choose **New from template** in the project menu.
2. Add EPC, LTE eNodeB and UE processes. Each new eNodeB owns a default Cell. Single-chain S1 and reciprocal RF transport relationships are supplied automatically; these are configuration, never attachment evidence.
3. Expand an eNodeB and select its child Cell. Configure PCI, cell ID, TAC, DL/optional paired UL EARFCN and PRACH root sequence. Bandwidth and ZeroMQ endpoints belong to the eNodeB inspector.
4. Use **Add Cell** inside the eNodeB to design additional cells. Two or three total co-channel cells can execute with the broker; validate the documented limits first. No floating Cell process or security-labeled process is offered.
5. Open **Native files** in the inspector and generate a redacted preview, model-to-file trace and differences against the applied run. Previewing never changes a running configuration.
6. Save and validate, then select **Start simulation**. Check readiness in **Simulation Runtime** and measurements in **Native Measurements**. Open **ZeroMQ / RF Transport** from **Simulation Runtime** and use the bottom diagnostics panel for process logs and event history.
7. Switch Designed / Applied / Observed topology layers. The UE serving-cell display matches native attached PCI/EARFCN to a unique applied cell; ECI is not independently measured and ambiguous matches stay unresolved.
8. Edit a supported parameter, save, and restart the full dependency chain. Saving alone leaves the applied configuration and observed serving cell unchanged.
9. Capture and export an experiment, then stop the network. Use **Saved experiments** in the project menu to reopen earlier captures. Roguard's authenticated integration exports evidence automatically when configured.

Old projects remain readable: legacy security-labeled process kinds migrate to neutral eNodeBs and flat cell settings become owned cells on read. Original saved records and run evidence are retained. Explicitly removing all cells does not silently create a replacement. Existing scenario/analyst APIs remain compatibility interfaces, while security interpretation belongs to Roguard.

## Isolation prerequisites

The runner uses `unshare --user --map-root-user --net --mount --fork`. It mounts a private `/run`, creates an owned `rgstudio-ue` namespace, and brings up its private loopback. EPC and eNodeB share the private parent network; the UE's TUN is placed in its own namespace using the installed `gw.netns` setting. RF endpoints stay on private loopback. There is no physical radio transmission and no external network route.

`/dev/net/tun`, SCTP, `unshare`, `ip`, `mount`, `stdbuf`, and permitted unprivileged namespaces are required. Socket diagnostics additionally use `ss`. Ubuntu policies, containers and coding-agent sandboxes can restrict user namespaces or hide TUN. Validation displays those restrictions. Run Studio normally from your host terminal; it will not silently switch to a root execution path or alter system security settings.

## Verification

```bash
roguard-studio/.venv/bin/python -m pytest -c roguard-studio/pytest.ini roguard-studio/tests
npm --prefix roguard-studio/frontend run typecheck
npm --prefix roguard-studio/frontend run build
```

The following **opt-in** checks run real LTE and require the prerequisites above:

```bash
roguard-studio/.venv/bin/python roguard-studio/tests/real_smoke.py
roguard-studio/.venv/bin/python roguard-studio/tests/real_reliability.py
# Start Studio in another terminal, then:
npm --prefix roguard-studio/frontend run test:e2e
# For an alternate frontend port: STUDIO_TEST_URL=http://127.0.0.1:<port> npm --prefix roguard-studio/frontend run test:e2e
```

The browser tests use installed Google Chrome by default. Set `ROGUARD_CHROMIUM` to an existing Chromium executable to override it. The real tests generate their own synthetic projects and preserve their evidence in the local workspace. `real_api.py` additionally tests a real PCI change through the API, pre-authorization, analyst approval, redacted export and non-destructive restore.

See [acceptance evidence](docs/ACCEPTANCE.md), [architecture and security](docs/ARCHITECTURE.md), [capabilities and limitations](docs/CAPABILITIES.md), and [measurement provenance](docs/MEASUREMENTS.md). Runtime records and credentials live in the ignored private `var/` directory. Back up that directory while Studio is stopped to preserve your full local workspace; exported experiment archives omit credentials.

## Roguard live integration

Studio exposes an optional authenticated read-only machine interface at `/integration/v1/` (snapshot, durable replay and SSE). Set `STUDIO_INTEGRATION_TOKEN` to an independent random token of at least 32 characters before starting the backend. It cannot access Studio control routes or subscriber/configuration/log exports. The separate Roguard repository's persistent Simulation Bridge connects automatically and serves `/app` in its Customer Dashboard (`/app/simulation` redirects there).

See [integration audit, contracts, configuration, startup and native demo](docs/ROGUARD_INTEGRATION.md) and the [version 1 source event schema](docs/integration-event.v1.schema.json). `STUDIO_DATA_DIR` optionally selects a separate persistence directory; native execution still uses the existing private run directory and single-chain engine.

Studio's default backend also reads `STUDIO_INTEGRATION_TOKEN` from the private `roguard-studio/.env` file when no explicit environment value is supplied. The Roguard setup helper creates matching local credentials; restart an already-running Studio backend once after first configuration. An explicit environment value (including empty to disable integration) takes precedence.

The Roguard dashboard on port 3001 also needs its separate simulation bridge
on port 8100. From the sibling `rogue-bs-detection` repository, run
`npm run dev:local` to configure and start both services. If the dashboard is
already running, `python3 scripts/start-local.py --backend-only` starts the
bridge while leaving the dashboard running. Keep that terminal open.
A `502` from `/api/simulation/state` or `/api/simulation/stream` means the
dashboard could not reach the bridge; starting Studio alone does not start it.
After first-time integration setup, restart Studio to load its credential;
this stops any active LTE run, which must then be started again.

## Save Studio projects to Supabase Postgres

Configure the Studio backend to use Supabase Postgres for its database. **Save project** and **Open saved project** then use Postgres directly. Runs, captured experiments, metrics, audit records and the Studio integration journal also use this database. Live processes, native run files and local credentials still use the Studio machine.

1. In the Supabase dashboard, open **Connect** and copy the **Direct connection** URI. Fill in your database password and URL-encode special characters in it. Add the URI as `STUDIO_POSTGRES_URL` in the private `roguard-studio/.env` file. The backend requires TLS. Supabase's direct endpoint requires IPv6 connectivity unless the project has the IPv4 add-on.
2. From `roguard-studio`, install the updated Python dependencies and deploy the SQL migrations. The Supabase CLI will prompt for the necessary credentials.

   ```sh
   .venv/bin/python -m pip install -r backend/requirements.lock.txt
   supabase login
   supabase link --project-ref YOUR_PROJECT_REF --skip-pooler
   supabase db push --dry-run
   supabase db push
   ```

   For a dashboard-based setup on a fresh project, run `supabase/migrations/20261211100000_create_studio_persistence.sql` in **SQL Editor**. Use the same database owner for the migration and the Studio connection. Prefer the CLI if you plan to manage migration history with it.
3. Restart Studio. On the first connection to an empty Studio database, the backend copies the existing local SQLite records and integration journal, if present. Keep `var/studio.sqlite3` as a backup. Run one Studio backend per workspace database.

With no `STUDIO_POSTGRES_URL`, Studio uses `var/studio.sqlite3` or the directory configured by `STUDIO_DATA_DIR`. The **Publish Topology to Supabase** action below is the review workflow. A normal project save uses the database connection and needs no Supabase user access token.

## Supabase topology reads

For an approved Supabase environment, export the variables shown in
[the configuration example](supabase.env.example) before starting Studio.
The `/api/supabase/` read routes use the same names as the topology read RPCs
in the [RPC contract](docs/contracts/supabase-rpc.md). Each request needs a
local Studio session and the caller's Supabase access token in
`X-Studio-Cloud-Token`. Studio forwards the user's token so Supabase applies
the RPC grants and environment membership checks.

Publication is disabled until the managed gateway is approved and available.
The Studio backend does not accept a service-role key. Backend adapter tests
use a mock HTTP transport and do not require shared Supabase access.

Use **Load Topology from Supabase** in the project menu to enter an authorized
environment ID and preview its active baseline or a historical version. The
contract provides no environment-listing RPC. Loading opens a local draft and
requires confirmation before replacing unsaved changes. Review the local-only
settings shown in the preview before running the draft.

Use **Cloud topology status** to refresh the submitted or loaded base and the
active approved version independently. Review the latest version before
updating a stale base. Approval and rejection are handled through the RoGuard
administrator workflow.


