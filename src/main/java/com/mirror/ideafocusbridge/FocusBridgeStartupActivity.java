package com.mirror.ideafocusbridge;

import com.intellij.openapi.project.Project;
import com.intellij.openapi.startup.StartupActivity;
import org.jetbrains.annotations.NotNull;

public final class FocusBridgeStartupActivity implements StartupActivity.DumbAware {
    @Override public void runActivity(@NotNull Project project) {
        FocusBridgeService bridge = FocusBridgeService.getInstance();
        bridge.start();
        bridge.projectOpened(project);
    }
}
