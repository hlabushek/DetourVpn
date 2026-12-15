package org.example.vpnpoc;

import static org.junit.Assert.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;
import javax.xml.parsers.DocumentBuilderFactory;
import org.junit.Test;
import org.w3c.dom.Element;

/** TEST ONLY. Resource contract and native presentation, not a running launcher. */
public class HomeWidgetTest {
    private static Element xml(String path) throws Exception {
        return DocumentBuilderFactory.newInstance().newDocumentBuilder()
                .parse(Paths.get("src/main", path).toFile()).getDocumentElement();
    }

    @Test public void actualProvidersArePrivateAndPointToTwoDistinctLayouts() throws Exception {
        var manifest = xml("AndroidManifest.xml");
        var receivers = manifest.getElementsByTagName("receiver");
        int found = 0;
        for (int i = 0; i < receivers.getLength(); i++) {
            var receiver = (Element) receivers.item(i);
            String name = receiver.getAttribute("android:name");
            if (!name.contains("DetourWidgets$")) continue;
            boolean wide = name.endsWith("$Route");
            assertTrue(wide || name.endsWith("$Orbit"));
            assertEquals("false", receiver.getAttribute("android:exported"));
            String resource = wide ? "widget_route" : "widget_orbit";
            var metadata = (Element) receiver.getElementsByTagName("meta-data").item(0);
            assertEquals("@xml/" + resource, metadata.getAttribute("android:resource"));
            var provider = xml("res/xml/" + resource + ".xml");
            assertEquals("0", provider.getAttribute("android:updatePeriodMillis"));
            assertEquals(wide ? "4" : "2", provider.getAttribute("android:targetCellWidth"));
            assertEquals("2", provider.getAttribute("android:targetCellHeight"));
            assertEquals("@layout/" + resource, provider.getAttribute("android:initialLayout"));
            var layout = xml("res/layout/" + resource + ".xml");
            assertEquals("@+id/widget_card", layout.getAttribute("android:id"));
            assertEquals(3, layout.getElementsByTagName("TextView").getLength());
            found++;
        }
        assertEquals(2, found);
    }

    @Test public void immutableClickTargetsOnlyPrivateActivityWithFreshChecks() throws Exception {
        var activities = xml("AndroidManifest.xml").getElementsByTagName("activity");
        boolean found = false;
        for (int i = 0; i < activities.getLength(); i++) {
            var activity = (Element) activities.item(i);
            if (activity.getAttribute("android:name").endsWith(".WidgetActionActivity")) {
                assertEquals("false", activity.getAttribute("android:exported"));
                assertEquals(0, activity.getElementsByTagName("intent-filter").getLength());
                found = true;
            }
        }
        assertTrue(found);
        String path = "src/main/java/org/example/vpnpoc/";
        String provider = new String(Files.readAllBytes(Paths.get(path + "DetourWidgets.java")),
                StandardCharsets.UTF_8);
        String action = new String(Files.readAllBytes(Paths.get(path + "WidgetActionActivity.java")),
                StandardCharsets.UTF_8);
        assertTrue(provider.contains("new Intent(context, WidgetActionActivity.class)"));
        assertTrue(provider.contains("tap, PendingIntent.FLAG_IMMUTABLE"));
        assertFalse(provider.contains("putExtra("));
        String dispatch = new String(Files.readAllBytes(Paths.get(path + "QuickActions.java")), StandardCharsets.UTF_8);
        assertTrue(action.contains("QuickActions.submit("));
        assertTrue(dispatch.contains("isDeviceLocked()") && dispatch.contains("state.matches(tap.action())"));
        assertTrue(dispatch.contains("VpnService.prepare(app)"));
        assertTrue(dispatch.contains("app.tileRequest.offer("));
        assertFalse(action.contains("provider.connect("));
    }

    @Test public void staleTapAndMismatchedConnectionCannotActOrShowOldServer() {
        String location = "Финляндия · Хельсинки";
        for (ConnectionState.Kind kind : ConnectionState.Kind.values()) {
            var state = new WidgetState(kind, "active", "active", location);
            assertEquals(kind == ConnectionState.Kind.CONNECTED ? location : null, state.location);
            assertFalse(state.matches("toggle"));
            assertFalse(state.matches(null));
            assertTrue(state.matches(state.action()));
        }
        var changed = new WidgetState(ConnectionState.Kind.CONNECTED, "new", "old", location);
        assertNull(changed.location);
        assertFalse(changed.matches("connect"));
        assertFalse(new WidgetState(ConnectionState.Kind.DISCONNECTED, null, null, null)
                .matches("disconnect"));
        assertNull(new WidgetState(null, null, null, null).action());
        assertNull(new WidgetState(ConnectionState.Kind.CONNECTED, "new", "new", "a.example:8080")
                .location);
    }
}
