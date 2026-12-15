package org.example.vpnpoc;

/** ADR-219. One explicit tap, never a toggle inferred from an unverified state. */
final class QuickLaunch {
    enum Route { IGNORE, SETUP, CONTROLLER, HEADLESS, CANCEL, CLOSE }

    record Tap(String action, long generation, long at) {
        boolean fresh(long current, long now, boolean unlocked) {
            return unlocked && current == generation && now >= at && now - at < QuickTileRequest.VALID_MS;
        }

        Route route(WidgetState state, boolean ui, boolean starting, boolean setup) {
            if (!state.matches(action)) return Route.IGNORE;
            if ("disconnect".equals(action)) {
                if (starting) return Route.CANCEL;
                return ui ? Route.CONTROLLER : Route.CLOSE;
            }
            if (starting) return Route.IGNORE;
            if (setup) return Route.SETUP;
            return ui ? Route.CONTROLLER : Route.HEADLESS;
        }

        // A service creation callback can arrive after stop, relock, or another owner.
        boolean admit(long current, long now, boolean unlocked, boolean owned) {
            return "connect".equals(action) && !owned && fresh(current, now, unlocked);
        }
    }

    private QuickLaunch() { }
}
