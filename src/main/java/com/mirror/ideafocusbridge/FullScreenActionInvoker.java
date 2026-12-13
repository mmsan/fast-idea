package com.mirror.ideafocusbridge;

import com.intellij.openapi.actionSystem.ActionPlaces;
import com.intellij.openapi.actionSystem.AnAction;
import com.intellij.openapi.actionSystem.AnActionEvent;
import com.intellij.openapi.actionSystem.DataContext;
import com.intellij.openapi.actionSystem.Presentation;
import com.intellij.openapi.actionSystem.ex.ActionUtil;

import java.awt.event.InputEvent;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;

/** Executes the full-screen action synchronously with an explicit project context. */
final class FullScreenActionInvoker {
    private static final ActionMethods METHODS = resolveMethods();

    private FullScreenActionInvoker() {}

    /** Executes the API available in this IDE with normal platform action callbacks. */
    static void perform(AnAction action, DataContext context) {
        if (METHODS == null) throw new IllegalStateException("No compatible IDEA action API is available");

        try {
            AnActionEvent event = (AnActionEvent) (METHODS.uiKind() != null
                    ? METHODS.createEvent().invoke(null, context, null, ActionPlaces.UNKNOWN, METHODS.uiKind(), null)
                    : METHODS.createEvent().invoke(null, ActionPlaces.UNKNOWN, null, context));
            METHODS.performAction().invoke(null, action, event);
        } catch (InvocationTargetException e) {
            if (e.getCause() instanceof RuntimeException failure) throw failure;
            if (e.getCause() instanceof Error failure) throw failure;
            throw new IllegalStateException("Could not execute the IDEA action", e.getCause());
        } catch (ReflectiveOperationException e) {
            throw new IllegalStateException("Could not execute the IDEA action", e);
        }
    }

    /** Resolves the public action API once so the same ZIP can load on IDEA 2024.1. */
    private static ActionMethods resolveMethods() {
        try {
            Class<?> uiKind = Class.forName("com.intellij.openapi.actionSystem.ActionUiKind");
            Method createEvent = AnActionEvent.class.getMethod("createEvent", DataContext.class, Presentation.class,
                    String.class, uiKind, InputEvent.class);
            Method performAction = ActionUtil.class.getMethod("performAction", AnAction.class, AnActionEvent.class);
            return new ActionMethods(createEvent, performAction, uiKind.getField("NONE").get(null));
        } catch (ClassNotFoundException | NoSuchMethodException | NoSuchFieldException ignored) {
            // IDEA 2024.1 exposes the earlier synchronous action methods.
        } catch (IllegalAccessException e) {
            BridgeLog.warn("Could not access the IDEA action API", e);
            return null;
        }

        try {
            Method createEvent = AnActionEvent.class.getMethod("createFromDataContext", String.class,
                    Presentation.class, DataContext.class);
            Method performAction = ActionUtil.class.getMethod("performActionDumbAwareWithCallbacks", AnAction.class,
                    AnActionEvent.class);
            return new ActionMethods(createEvent, performAction, null);
        } catch (NoSuchMethodException e) {
            BridgeLog.warn("Could not resolve a compatible IDEA action API", e);
            return null;
        }
    }

    private record ActionMethods(Method createEvent, Method performAction, Object uiKind) {}
}
