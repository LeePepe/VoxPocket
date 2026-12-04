#!/usr/bin/env python3
"""Run the real app startup unit tests without a launchable/signed app test host."""
from pathlib import Path
import subprocess
import tempfile


def extract_proxy_session_section(service_container_source: str) -> str:
    marker = "// MARK: - 会话用例代理"
    if marker not in service_container_source:
        raise SystemExit("ProxySessionUseCase marker not found in ServiceContainer.swift")
    return service_container_source.split(marker, 1)[1]


def main():
    root = Path(__file__).resolve().parents[2]
    proxy_source = extract_proxy_session_section(
        (root / "VoxPocket/VoxPocket/ServiceContainer.swift").read_text()
    )
    with tempfile.TemporaryDirectory(prefix="vox-startup-unit-") as temporary:
        package = Path(temporary)
        sources = package / "Sources/VoxPocket"
        tests = package / "Tests/VoxPocketTests"
        sources.mkdir(parents=True)
        tests.mkdir(parents=True)
        (package / "Package.swift").write_text('''// swift-tools-version: 6.2
import PackageDescription
let package = Package(name: "StartupRegression", platforms: [.macOS(.v15)], targets: [
    .target(name: "VoxPocket"),
    .testTarget(name: "VoxPocketTests", dependencies: ["VoxPocket"])
])
''')
        (sources / "AppStartup.swift").symlink_to(root / "VoxPocket/VoxPocket/AppStartup.swift")
        (sources / "AppStartupView.swift").symlink_to(root / "VoxPocket/VoxPocket/AppStartupView.swift")
        (sources / "AppPersistenceStartup.swift").symlink_to(root / "VoxPocket/VoxPocket/AppPersistenceStartup.swift")
        (sources / "Session.swift").symlink_to(
            root / "Packages/VoxDomain/Sources/CoreModels/Session.swift"
        )
        (sources / "SessionState.swift").symlink_to(
            root / "Packages/VoxDomain/Sources/CoreModels/SessionState.swift"
        )
        (sources / "SessionUseCase.swift").write_text(
            (root / "Packages/VoxApplication/Sources/UseCases/SessionUseCase.swift")
            .read_text()
            .replace("import CoreModels\n", "")
        )
        (sources / "InMemorySessionUseCase.swift").write_text(
            (root / "Packages/VoxApplication/Sources/UseCases/InMemorySessionUseCase.swift")
            .read_text()
            .replace("import CoreModels\n", "")
        )
        (sources / "ProxySessionUseCase.swift").write_text(
            "import Foundation\nimport os\nimport Combine\n\n" + proxy_source
        )
        (sources / "FakeLLMAppConfig.swift").write_text('''
@MainActor enum LLMAppConfig {
    static func loadRuntimeConfiguration() async throws {
        preconditionFailure("Startup tests must inject their configuration loader")
    }
}
''')
        (tests / "AppStartupTests.swift").symlink_to(root / "VoxPocket/VoxPocketTests/AppStartupTests.swift")
        (tests / "AppPersistenceStartupTests.swift").symlink_to(root / "VoxPocket/VoxPocketTests/AppPersistenceStartupTests.swift")
        subprocess.run(["swift", "test", "--package-path", str(package)], check=True, timeout=120)


if __name__ == "__main__":
    main()

