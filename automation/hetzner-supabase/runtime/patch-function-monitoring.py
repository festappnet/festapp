#!/usr/bin/env python3
"""Instrument the canonical router without changing worker responses or auth."""
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
source = path.read_text()
legacy_marker = "/* festapp-monitoring-v1 */"
marker = "/* festapp-monitoring-v2 */"
monitor_import = 'import { monitorEdgeRequest } from "../_shared/monitoring.ts";\n'
legacy_dispatch = "return await worker.fetch(req)"
dispatch = "return handleWorkerResponse(await worker.fetch(userReq))"
old_dispatch = (
    "return handleWorkerResponse(await monitorEdgeRequest(service_name, userReq, "
    "(request) => worker.fetch(request), envVarsObj, (work) => EdgeRuntime.waitUntil(work))) "
    + legacy_marker
)
result = "return await callWorker(req)"
monitored_result = (
    "return await monitorEdgeRequest(service_name, req, callWorker, envVarsObj, "
    "(work) => EdgeRuntime.waitUntil(work)) " + marker
)

if marker in source:
    if source.count(monitored_result) != 1 or source.count(dispatch) != 1 or legacy_marker in source:
        raise SystemExit("instrumented Function dispatch contract changed")
elif source.count(result) == 1 and source.count(dispatch) + source.count(old_dispatch) == 1:
    source = source.replace(old_dispatch, dispatch).replace(result, monitored_result)
elif source.count(legacy_dispatch) == 1 and dispatch not in source:
    source = source.replace(
        legacy_dispatch,
        "return await monitorEdgeRequest(service_name, req, (request) => worker.fetch(request), "
        "envVarsObj, (work) => EdgeRuntime.waitUntil(work)) " + legacy_marker,
    )
elif legacy_marker not in source or "return await monitorEdgeRequest(service_name, req, (request) => worker.fetch(request), " not in source:
    raise SystemExit("upstream Function dispatch contract changed")

if monitor_import not in source:
    source = monitor_import + source
path.write_text(source)
