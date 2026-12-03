#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
mkdir -p .build/core-checks
if [[ "${1:-}" == "--monitor-core" ]]; then
    xcrun swiftc -module-cache-path .build/core-checks/ModuleCache -parse-as-library -D MONITOR_CHECKS App/MonitorCore.swift -o .build/core-checks/check-monitor
    exec .build/core-checks/check-monitor
elif [[ "${1:-}" == "--monitor-image" ]]; then
    xcrun swiftc -module-cache-path .build/core-checks/ModuleCache -parse-as-library -D MONITOR_IMAGE_CHECKS App/MonitorCore.swift App/MonitorRendering.swift -framework CoreImage -framework CoreVideo -framework Metal -o .build/core-checks/check-monitor-image
    exec .build/core-checks/check-monitor-image
elif [[ "${1:-}" == "--color-validation" ]]; then
    xcrun swiftc -module-cache-path .build/core-checks/ModuleCache -parse-as-library -D COLOR_VALIDATION_CHECKS \
        App/MonitorCore.swift App/MonitorRendering.swift App/ColorValidationCore.swift App/ColorValidationProbe.swift App/ColorValidationLive.swift \
        -framework CoreImage -framework CoreVideo -framework Metal -o .build/core-checks/check-color-validation
    exec .build/core-checks/check-color-validation resources/3DLUT/N-Log_BT2020_to_REC709_BT1886_size_33.cube
fi
xcrun swiftc -module-cache-path .build/core-checks/ModuleCache -parse-as-library -D CORE_CHECKS \
    App/StreamCore.swift -o .build/core-checks/check-core
exec .build/core-checks/check-core "$@"
