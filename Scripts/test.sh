#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/modules
run_suite() {
    local executable=".build/$1-tests"
    shift
    xcrun swiftc -swift-version 5 -module-cache-path .build/modules Sources/Core/*.swift "$@" -o "$executable"
    "$executable"
}

model=(Sources/App/{GroupSource,AppModel,WriterClient,SyncDocument,SyncedPreferences,SearchBindings,NetworkRule}.swift)
run_suite core "${model[@]}" Tests/main.swift
run_suite dav -parse-as-library "${model[@]}" Sources/App/{WebDAV,DAVSyncController}.swift Tests/WebDAV/main.swift
run_suite network -parse-as-library "${model[@]}" Sources/App/{OfficeNetworkMonitor,NetworkSwitchController}.swift Tests/Network/main.swift
run_suite system-hosts -parse-as-library "${model[@]}" Tests/SystemHosts/main.swift
run_suite editor -parse-as-library Sources/App/{HostsSearchIndex,HostsLineRuler,HostsDuplicates}.swift Tests/Editor/main.swift

if [[ "${1:-}" == "--benchmark" ]]; then
    run_suite performance -Osize -whole-module-optimization "${model[@]}" Sources/App/HostsDuplicates.swift Tests/Performance/main.swift
fi

if [[ "${1:-}" == "--ui" ]]; then
    sources=()
    for source in Sources/App/*.swift; do
        if [[ "$source" != Sources/App/main.swift ]]; then sources+=("$source"); fi
    done
    run_suite workspace "${sources[@]}" Tests/Workspace/*.swift
fi
