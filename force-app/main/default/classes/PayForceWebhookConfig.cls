/**
 * PayForceWebhookConfig
 * ---------------------
 * Reads the Custom Metadata the webhook is configured by, and is the one place that knows it is
 * Custom Metadata at all.
 *
 * WHY A SEAM AND NOT A QUERY IN THE ROUTER
 *   Custom Metadata rows cannot be inserted by a test. A router that queried them directly could
 *   only ever be tested against whatever happens to be deployed, which is the opposite of a test -
 *   it would pass or fail for reasons the test did not state. Every read goes through here, and
 *   ``configOverride` lets a test state the configuration it is about.
 *
 * WHY THE LISTS ARE CACHED
 *   One delivery asks for its gateway once and its routes once, and a gateway with a dozen routes
 *   asks for mappings once per route that matches. Custom Metadata reads are free of SOQL limits
 *   but not of time, and a webhook is on a clock the gateway is holding.
 */
public without sharing class PayForceWebhookConfig {

    /**
     * Replaces the deployed configuration for the length of one test.
     *
     * Not named `configOverride`, which Apex reserves.
     */
    @TestVisible
    private static Map<String, List<SObject>> configOverride;

    private static Map<String, Object> cache = new Map<String, Object>();

    // ================================================================================
    // GATEWAYS
    // ================================================================================

    /**
     * The gateway a URL segment selects, or null.
     *
     * Matched case-insensitively because a URL is typed by whoever configured the gateway's
     * dashboard, and /Stripe failing where /stripe works is an outage nobody would look for here.
     */
    public static Webhook_Gateway__mdt gatewayFor(String key) {
        if (String.isBlank(key)) {
            return null;
        }
        String needle = key.trim().toLowerCase();
        for (Webhook_Gateway__mdt gateway : gateways()) {
            if (needle.equals(String.valueOf(gateway.Gateway_Key__c).trim().toLowerCase())) {
                return gateway;
            }
        }
        return null;
    }

    public static List<Webhook_Gateway__mdt> gateways() {
        if (configOverride != null) {
            return (List<Webhook_Gateway__mdt>) rowsFrom('gateways', Webhook_Gateway__mdt.class);
        }
        if (!cache.containsKey('gateways')) {
            cache.put('gateways', [
                SELECT DeveloperName, Gateway_Key__c, Is_Active__c, Verifier_Class__c,
                       Event_Id_Path__c, Event_Type_Path__c, Data_Path__c, Merchant_Path__c
                FROM Webhook_Gateway__mdt
            ]);
        }
        return (List<Webhook_Gateway__mdt>) cache.get('gateways');
    }

    // ================================================================================
    // ROUTES
    // ================================================================================

    /**
     * Every active route of this gateway that answers to this event type, in Sequence order.
     *
     * All of them, not the first: one event routinely means several things at once - record the
     * payment, close the request, notify somebody - and making those one handler is how a handler
     * class becomes a place nobody wants to touch. Matching several rows is what keeps each of them
     * about one thing.
     */
    public static List<Webhook_Route__mdt> routesFor(String gatewayKey, String eventType) {
        List<Webhook_Route__mdt> matched = new List<Webhook_Route__mdt>();
        if (String.isBlank(gatewayKey) || String.isBlank(eventType)) {
            return matched;
        }
        String gateway = gatewayKey.trim().toLowerCase();
        String type = eventType.trim().toLowerCase();

        for (Webhook_Route__mdt route : routes()) {
            if (route.Is_Active__c != true) {
                continue;
            }
            if (!gateway.equals(String.valueOf(route.Gateway_Key__c).trim().toLowerCase())) {
                continue;
            }
            if (matches(type, route.Event_Type__c)) {
                matched.add(route);
            }
        }
        sortBySequence(matched);
        return matched;
    }

    /**
     * Exact, or a prefix when the pattern ends in *.
     *
     * The wildcard is what stops a gateway's next release from needing a deployment here:
     * payment_intent.* was already answering to an event type that did not exist when it was
     * written.
     */
    @TestVisible
    private static Boolean matches(String eventType, String pattern) {
        if (String.isBlank(pattern)) {
            return false;
        }
        String needle = pattern.trim().toLowerCase();
        if (needle == '*') {
            return true;
        }
        if (needle.endsWith('*')) {
            return eventType.startsWith(needle.removeEnd('*'));
        }
        return eventType.equals(needle);
    }

    public static List<Webhook_Route__mdt> routes() {
        if (configOverride != null) {
            return (List<Webhook_Route__mdt>) rowsFrom('routes', Webhook_Route__mdt.class);
        }
        if (!cache.containsKey('routes')) {
            cache.put('routes', [
                SELECT DeveloperName, Gateway_Key__c, Event_Type__c, Handler_Class__c,
                       Target_Object__c, Match_Field__c, Sequence__c, Is_Active__c, Stop_On_Error__c
                FROM Webhook_Route__mdt
            ]);
        }
        return (List<Webhook_Route__mdt>) cache.get('routes');
    }

    // ================================================================================
    // FIELD MAPPINGS
    // ================================================================================

    public static List<Webhook_Field_Mapping__mdt> mappingsFor(String routeName) {
        List<Webhook_Field_Mapping__mdt> mine = new List<Webhook_Field_Mapping__mdt>();
        if (String.isBlank(routeName)) {
            return mine;
        }
        for (Webhook_Field_Mapping__mdt mapping : mappings()) {
            if (mapping.Is_Active__c == true && routeName.equalsIgnoreCase(mapping.Route_Name__c)) {
                mine.add(mapping);
            }
        }
        return mine;
    }

    public static List<Webhook_Field_Mapping__mdt> mappings() {
        if (configOverride != null) {
            return (List<Webhook_Field_Mapping__mdt>) rowsFrom('mappings', Webhook_Field_Mapping__mdt.class);
        }
        if (!cache.containsKey('mappings')) {
            cache.put('mappings', [
                SELECT DeveloperName, Route_Name__c, Source_Path__c, Target_Field__c,
                       Value_Type__c, Default_Value__c, Value_Map__c, Is_Active__c
                FROM Webhook_Field_Mapping__mdt
            ]);
        }
        return (List<Webhook_Field_Mapping__mdt>) cache.get('mappings');
    }

    // ================================================================================

    /** Ascending Sequence, then DeveloperName, so the order is total and not merely usually right. */
    private static void sortBySequence(List<Webhook_Route__mdt> routes) {
        for (Integer i = 1; i < routes.size(); i++) {
            Webhook_Route__mdt held = routes[i];
            Integer j = i - 1;
            while (j >= 0 && isAfter(routes[j], held)) {
                routes[j + 1] = routes[j];
                j--;
            }
            routes[j + 1] = held;
        }
    }

    private static Boolean isAfter(Webhook_Route__mdt left, Webhook_Route__mdt right) {
        Decimal a = (left.Sequence__c == null) ? 0 : left.Sequence__c;
        Decimal b = (right.Sequence__c == null) ? 0 : right.Sequence__c;
        if (a != b) {
            return a > b;
        }
        return String.valueOf(left.DeveloperName) > String.valueOf(right.DeveloperName);
    }

    private static List<SObject> rowsFrom(String key, Type rowType) {
        List<SObject> rows = configOverride.get(key);
        return (rows == null) ? emptyOf(rowType) : rows;
    }

    private static List<SObject> emptyOf(Type rowType) {
        if (rowType == Webhook_Gateway__mdt.class) {
            return new List<Webhook_Gateway__mdt>();
        }
        if (rowType == Webhook_Route__mdt.class) {
            return new List<Webhook_Route__mdt>();
        }
        return new List<Webhook_Field_Mapping__mdt>();
    }
}
