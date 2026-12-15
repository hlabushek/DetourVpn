package org.example.vpnpoc;

import static org.junit.Assert.*;
import java.nio.file.Paths;
import javax.xml.parsers.DocumentBuilderFactory;
import org.example.vpnclient.R;
import org.junit.Test;
import org.w3c.dom.Element;

/** TEST ONLY. Resource geometry and transition selection, not evidence of a launcher drawing frames. */
public class EclipseMotionTest {
    private static Element drawable(String suffix) throws Exception {
        return DocumentBuilderFactory.newInstance().newDocumentBuilder()
                .parse(Paths.get("src/main/res/drawable/widget_eclipse_" + suffix + ".xml").toFile())
                .getDocumentElement();
    }

    @Test public void onlyVerifiedStateUsesTealAndMotionIsOptional() {
        for (ConnectionState.Kind kind : ConnectionState.Kind.values()) {
            var pose = EclipseMotion.pose(kind);
            assertEquals(kind == ConnectionState.Kind.CONNECTED, pose == EclipseMotion.ON);
            assertEquals(pose.still, pose.resource(null, true));
            assertEquals(pose.still, pose.resource(kind, true));
            for (ConnectionState.Kind from : ConnectionState.Kind.values())
                assertEquals(pose.still, pose.resource(from, false));
        }
        assertEquals(EclipseMotion.OFF, EclipseMotion.pose(null));
        assertEquals(EclipseMotion.WAITING, EclipseMotion.pose(ConnectionState.Kind.CONNECTING));
        assertEquals(EclipseMotion.WAITING, EclipseMotion.pose(ConnectionState.Kind.RECOVERING));
        assertEquals(R.drawable.widget_eclipse_off_to_waiting,
                EclipseMotion.WAITING.resource(ConnectionState.Kind.DISCONNECTED, true));
        assertEquals(R.drawable.widget_eclipse_waiting_to_on,
                EclipseMotion.ON.resource(ConnectionState.Kind.CONNECTING, true));
        assertEquals(R.drawable.widget_eclipse_on_to_off,
                EclipseMotion.OFF.resource(ConnectionState.Kind.CONNECTED, true));
    }

    @Test public void eachTransitionFollowsTheSameFrontArcAndRestsAtTheCorrectEndpoint() throws Exception {
        String[] scenes = {"off", "waiting", "on"};
        String[] positions = {"26.258,89.912", "67.895,87.561", "166.571,14.59"};
        for (int i = 0; i < scenes.length; i++) {
            var bead = (Element) drawable(scenes[i]).getElementsByTagName("group").item(0);
            assertEquals("bead", bead.getAttribute("android:name"));
            assertEquals(positions[i], bead.getAttribute("android:translateX") + ","
                    + bead.getAttribute("android:translateY"));
            for (int j = 0; j < scenes.length; j++) {
                if (i == j) continue;
                var selector = drawable(scenes[i] + "_to_" + scenes[j]);
                String destination = "@drawable/widget_eclipse_" + scenes[j];
                for (String tag : new String[] {"item", "animated-vector"}) {
                    var entries = selector.getElementsByTagName(tag);
                    assertEquals(tag.equals("item") ? 2 : 1, entries.getLength());
                    for (int k = 0; k < entries.getLength(); k++)
                        assertEquals(destination, ((Element) entries.item(k)).getAttribute("android:drawable"));
                }
                var motion = (Element) selector.getElementsByTagName("objectAnimator").item(0);
                assertEquals("M" + positions[i] + " A81,23.5 -25 0," + (i < j ? 0 : 1)
                        + " " + positions[j], motion.getAttribute("android:pathData"));
                assertFalse(motion.hasAttribute("android:repeatCount"));
                int duration = Integer.parseInt(motion.getAttribute("android:duration"));
                assertTrue(duration > 0 && duration <= 600);
            }
        }
    }

    @Test public void bothBrandPathsAreWhiteWithoutABackgroundMask() throws Exception {
        var paths = drawable("mark").getElementsByTagName("path");
        assertEquals(2, paths.getLength());
        for (int i = 0; i < paths.getLength(); i++)
            assertEquals("#FFFFFFFF", ((Element) paths.item(i)).getAttribute("android:fillColor"));
    }
}
