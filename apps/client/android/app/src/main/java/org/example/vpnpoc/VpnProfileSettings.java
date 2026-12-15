package org.example.vpnpoc;

import android.content.Context;
import android.content.SharedPreferences;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeSet;
import java.util.function.Predicate;

/** A device-local preset. Applying it never starts, stops or widens a running tunnel. */
record VpnProfileSettings(String node, String dns, String mode, List<String> packages,
        List<String> domains) {
    private static final String NODE_KEY = "profile_selected_node";
    private static final String NODE_KNOWN = "profile_selected_node_known";

    static SharedPreferences routing(Context context) {
        return context.getSharedPreferences("routing", Context.MODE_PRIVATE);
    }

    static String selectedNode(Context context) {
        var prefs = routing(context);
        if (prefs.getBoolean(NODE_KNOWN, false)) return prefs.getString(NODE_KEY, null);
        return context.getSharedPreferences("connection", Context.MODE_PRIVATE)
                .getString("selected_node", null);
    }

    private static void stageNode(SharedPreferences.Editor editor, String node) {
        checkedNode(node);
        editor.putBoolean(NODE_KNOWN, true);
        if (node == null) editor.remove(NODE_KEY);
        else editor.putString(NODE_KEY, node);
    }

    static void writeNode(Context context, String node) {
        var editor = routing(context).edit();
        stageNode(editor, node);
        if (!editor.commit()) throw new IllegalStateException();
    }

    static VpnProfileSettings read(Context context) {
        var prefs = routing(context);
        var selected = prefs.getStringSet("selected", null);
        if (selected == null) selected = prefs.getStringSet("excluded", Set.of());
        var dns = DnsChoice.storedOrNull(prefs.getString("dns", null));
        return new VpnProfileSettings(selectedNode(context), dns == null ? "" : dns,
                prefs.getString("mode", "exclude"),
                new ArrayList<>(new TreeSet<>(selected)),
                new ArrayList<>(new TreeSet<>(prefs.getStringSet("domains", Set.of()))));
    }

    static VpnProfileSettings validate(Map<?, ?> raw, String ownPackage,
            boolean domainSupported, Predicate<String> installed) {
        if (raw == null || !raw.keySet().equals(Set.of("node", "dns", "mode", "packages", "domains")))
            throw new IllegalArgumentException();
        Object incomingNode = raw.get("node");
        if (incomingNode != null && !(incomingNode instanceof String))
            throw new IllegalArgumentException();
        String node = checkedNode((String) incomingNode);
        if (!(raw.get("dns") instanceof String dnsInput)
                || !(raw.get("mode") instanceof String mode))
            throw new IllegalArgumentException();
        String dns = DnsChoice.canonicalOrNull(dnsInput);
        ClientProfile.routingModeFor(mode);
        var packages = strings(raw.get("packages"), 63, 225);
        var effective = ClientProfile.packagesForMode(mode, packages, ownPackage);
        var domains = strings(raw.get("domains"), 128, 256);
        if (!domainSupported && !domains.isEmpty()) throw new IllegalArgumentException();
        if (effective.size() > 63 || (mode.equals("include") && effective.isEmpty() && domains.isEmpty()))
            throw new IllegalArgumentException();
        // An include list must contain an enforceable app or domain. In all-apps
        // mode the remembered list is dormant.
        if (!mode.equals("all") && packages.stream().anyMatch(pkg -> !installed.test(pkg)))
            throw new IllegalArgumentException();
        var canonical = new TreeSet<String>();
        for (String domain : domains)
            if (!canonical.add(DomainRule.parse(domain).canonical()))
                throw new IllegalArgumentException();
        return new VpnProfileSettings(node, dns == null ? "" : dns, mode, List.copyOf(packages),
                List.copyOf(canonical));
    }

    void apply(Context context) {
        var editor = routing(context).edit();
        stageNode(editor, node);
        editor.putString("dns", dns).putString("mode", mode)
                .putStringSet("selected", new TreeSet<>(packages))
                .putStringSet("domains", new TreeSet<>(domains)).remove("excluded");
        if (!mode.equals("all")) editor.putString("last_split_mode", mode);
        if (!editor.commit()) throw new IllegalStateException();
    }

    Map<String, Object> wire() {
        var out = new HashMap<String, Object>();
        out.put("node", node);
        out.put("dns", dns);
        out.put("mode", mode);
        out.put("packages", packages);
        out.put("domains", domains);
        return out;
    }

    private static String checkedNode(String value) {
        if (value != null && !value.matches("[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"))
            throw new IllegalArgumentException();
        return value;
    }

    private static List<String> strings(Object raw, int count, int maxLength) {
        if (!(raw instanceof List<?> list) || list.size() > count)
            throw new IllegalArgumentException();
        var result = new TreeSet<String>();
        for (Object value : list)
            if (!(value instanceof String text) || text.length() > maxLength || !result.add(text))
                throw new IllegalArgumentException();
        return new ArrayList<>(result);
    }
}
