#!/usr/bin/env python3
"""Exercise production macOS scenes with fake content/configuration, without an App build."""
from pathlib import Path
import subprocess
import tempfile


def main():
    root = Path(__file__).resolve().parents[2]
    with tempfile.TemporaryDirectory(prefix="vox-menu-scene-") as temporary:
        directory = Path(temporary)
        scenes = directory / "MacOSAppScenes.swift"
        # 同次编译使用真实 SPM 菜单源码与纯耗时模型，无需链接完整模型/存储依赖。
        scenes_text = (root / "VoxPocket/VoxPocket/MacOSAppScenes.swift").read_text()
        for module in ("CoreModels", "PlatformUI", "Preferences", "UIShared"):
            scenes_text = scenes_text.replace(f"import {module}\n", "")
        scenes.write_text(scenes_text)
        menu_bar_content = directory / "VoxMenuBarContent.swift"
        menu_bar_content.write_text(
            (root / "Packages/VoxPresentation/Sources/PlatformUI/VoxMenuBarContent.swift")
            .read_text()
            .replace("import CoreModels\n", "")
        )
        menu_bar_chart_model = directory / "VoxMenuBarTimingChartModel.swift"
        menu_bar_chart_model.write_text(
            (root / "Packages/VoxPresentation/Sources/PlatformUI/VoxMenuBarTimingChartModel.swift")
            .read_text()
            .replace("import CoreModels\n", "")
        )
        menu_bar_chart_view = directory / "VoxMenuBarDualLineChartView.swift"
        menu_bar_chart_view.write_text(
            (root / "Packages/VoxPresentation/Sources/PlatformUI/VoxMenuBarDualLineChartView.swift")
            .read_text()
            .replace("import CoreModels\n", "")
        )
        timing_store = directory / "PipelineTimingStore.swift"
        timing_store.write_text(
            (root / "Packages/VoxPresentation/Sources/UIShared/Models/PipelineTimingStore.swift")
            .read_text()
            .replace("import CoreModels\n", "")
        )
        binary = directory / "menu-scene-probe"
        subprocess.run([
            "swiftc", "-parse-as-library", "-swift-version", "6",
            str(scenes),
            str(menu_bar_content),
            str(menu_bar_chart_model),
            str(menu_bar_chart_view),
            str(timing_store),
            str(root / "Packages/VoxDomain/Sources/CoreModels/PipelineTimingRecord.swift"),
            str(root / "Packages/VoxInfrastructure/Sources/Preferences/PreferencesStore.swift"),
            str(root / "Packages/VoxInfrastructure/Sources/Preferences/StageModelSettings.swift"),
            str(root / "Packages/VoxInfrastructure/Sources/Preferences/VolcengineCredentialStore.swift"),
            str(root / "Packages/VoxInfrastructure/Sources/Preferences/OpenAICompatibleLLMCredentialStore.swift"),
            str(root / "VoxPocket/VoxPocket/AppStartup.swift"),
            str(root / "VoxPocket/VoxPocket/AppStartupView.swift"),
            str(root / "scripts/tests/menu_bar_launch_probe.swift"),
            "-o", str(binary),
        ], check=True, timeout=60)
        for arguments in [[], ["--configuration-fails"]]:
            subprocess.run([str(binary), *arguments], check=True, timeout=15)


if __name__ == "__main__":
    main()
