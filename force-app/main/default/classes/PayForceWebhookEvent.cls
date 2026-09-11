/**
 * PayForceWebhookEvent
 * --------------------
 * One delivery, normalised: whatever a gateway posted, described the same way for everything
 * downstream.
 *
 * WHY A PATH READER RATHER THAN A TYPED SHAPE
 *   Every gateway nests its payload differently and none of them ask permission before adding a
 *   field. An Apex class shaped like Stripe's event would be a second gateway's rewrite, so this
 *   one holds the parsed body as it arrived and reads out of it by dotted path - the paths coming
 *   from Custom Metadata rather than from code. `data.object.amount` is a configuration value here,
 *   not an expression, which is the whole reason a new gateway needs no new class.
 *
 *   Array indexes are path segments too: `charges.data.0.id`. Gateways nest lists as readily as
 *   objects, and a reader that handled only maps would send half of them back to bespoke code.
 *
 * RELATIVE PATHS
 *   A handler asks for `amount`, not `data.object.amount`. The gateway's Data_Path__c says where
 *   the subject of the event lives, and dataValue() resolves against it - so a mapping written for
 *   one gateway keeps meaning the same thing when another puts the same field two levels deeper.
 *
 * TYPE COERCION LIVES HERE
 *   Because the only thing that knows a value should be a Decimal is a configuration row that says
 *   so. asDecimal, asCents and the rest take the string the gateway sent and produce something a
 *   field will accept, returning null rather than throwing on anything unconvertible - a payload is
 *   somebody else's output and a webhook that 500s on an unexpected character is a webhook that
 *   gets retried forever.
 */
public without sharing class PayForceWebhookEvent {

    /** The gateway key from the URL - 'stripe'. Never a class name, never branched on in code. */
    public String gatewayKey { get; private set; }

    /** The gateway's own id for this delivery, if it publishes one. The dedupe key. */
    public String eventId { get; private set; }

    /** What happened, in the gateway's own vocabulary. Routes match on it. */
    public String eventType { get; private set; }

    /** The whole body as parsed, for anything a path has not been written for yet. */
    public Map<String, Object> payload { get; private set; }

    /** The subject of the event - payload resolved at the gateway's Data_Path__c. */
    public Map<String, Object> data { get; private set; }

    /** The merchant the delivery names, when it names one. Null is normal. */
    public String merchantKey { get; private set; }

    /** Exactly what was posted, for the ledger. Never re-serialised: a signature covers the bytes. */
    public String rawBody { get; private set; }

    private PayForceWebhookEvent() {
    }

    /**
     * Builds an event from a body and the gateway's own description of where things live.
     *
     * @param gateway the Webhook_Gateway__mdt row, which supplies every path used here
     * @return null when the body is not a JSON object at all - the one shape this cannot read
     */
    public static PayForceWebhookEvent parse(String gatewayKey, String body, Webhook_Gateway__mdt gateway) {
        Map<String, Object> parsed = asMap(safeDeserialize(body));
        if (parsed == null) {
            return null;
        }

        PayForceWebhookEvent event = new PayForceWebhookEvent();
        event.gatewayKey = gatewayKey;
        event.rawBody = body;
        event.payload = parsed;
        event.eventId = asText(valueAt(parsed, gateway == null ? null : gateway.Event_Id_Path__c));
        event.eventType = asText(valueAt(parsed, gateway == null ? null : gateway.Event_Type_Path__c));
        event.merchantKey = asText(valueAt(parsed, gateway == null ? null : gateway.Merchant_Path__c));

        String dataPath = (gateway == null) ? null : gateway.Data_Path__c;
        Map<String, Object> subject = String.isBlank(dataPath) ? parsed : asMap(valueAt(parsed, dataPath));
        // A Data_Path__c pointing at something that is not an object leaves the root as the subject,
        // which is wrong configuration rather than a reason to drop a real delivery.
        event.data = (subject == null) ? parsed : subject;
        return event;
    }

    /** Used by tests and by handlers that build an event from something already parsed. */
    @TestVisible
    public static PayForceWebhookEvent forTest(
        String gatewayKey, String eventId, String eventType, Map<String, Object> data
    ) {
        PayForceWebhookEvent event = new PayForceWebhookEvent();
        event.gatewayKey = gatewayKey;
        event.eventId = eventId;
        event.eventType = eventType;
        event.payload = (data == null) ? new Map<String, Object>() : data;
        event.data = event.payload;
        event.rawBody = JSON.serialize(event.payload);
        return event;
    }

    // ================================================================================
    // READING
    // ================================================================================

    /** A path relative to the event's subject - what a field mapping asks for. */
    public Object dataValue(String path) {
        return valueAt(data, path);
    }

    /** A path from the root of the payload, for the rare mapping that has to reach outside data. */
    public Object rootValue(String path) {
        return valueAt(payload, path);
    }

    /**
     * Walks a dotted path through nested maps and lists.
     *
     * A numeric segment indexes a list; anything else is a map key. Missing at any depth returns
     * null rather than throwing, because a gateway adding or removing a field must not be able to
     * take the endpoint down.
     */
    public static Object valueAt(Object root, String path) {
        if (root == null || String.isBlank(path)) {
            return null;
        }
        Object current = root;
        for (String segment : path.trim().split('\\.')) {
            if (current == null) {
                return null;
            }
            if (current instanceof Map<String, Object>) {
                current = ((Map<String, Object>) current).get(segment);
            } else if (current instanceof List<Object>) {
                Integer index = asInteger(segment);
                List<Object> items = (List<Object>) current;
                if (index == null || index < 0 || index >= items.size()) {
                    return null;
                }
                current = items[index];
            } else {
                // A scalar with path left to walk: the path is longer than the payload is deep.
                return null;
            }
        }
        return current;
    }

    // ================================================================================
    // COERCION
    // ================================================================================

    public static String asText(Object value) {
        if (value == null) {
            return null;
        }
        return (value instanceof String) ? (String) value : String.valueOf(value);
    }

    public static Decimal asDecimal(Object value) {
        if (value == null) {
            return null;
        }
        if (value instanceof Decimal) {
            return (Decimal) value;
        }
        if (value instanceof Integer || value instanceof Long || value instanceof Double) {
            return Decimal.valueOf(String.valueOf(value));
        }
        try {
            return Decimal.valueOf(String.valueOf(value).trim());
        } catch (Exception e) {
            return null;
        }
    }

    /**
     * Minor units to major: 1999 becomes 19.99.
     *
     * Its own type because nearly every gateway sends money this way and nearly every Salesforce
     * currency field wants the other, and a division scattered through handlers is a rounding bug
     * waiting for the one place it was forgotten.
     */
    public static Decimal asMajorUnits(Object value) {
        Decimal minor = asDecimal(value);
        return (minor == null) ? null : (minor / 100).setScale(2, System.RoundingMode.HALF_UP);
    }

    public static Integer asInteger(Object value) {
        Decimal parsed = asDecimal(value);
        return (parsed == null) ? null : parsed.intValue();
    }

    public static Boolean asBoolean(Object value) {
        if (value == null) {
            return null;
        }
        if (value instanceof Boolean) {
            return (Boolean) value;
        }
        String text = String.valueOf(value).trim().toLowerCase();
        if (text == 'true' || text == '1' || text == 'yes') {
            return true;
        }
        if (text == 'false' || text == '0' || text == 'no') {
            return false;
        }
        return null;
    }

    /** Seconds since the epoch - how gateways send timestamps when they are not sending ISO text. */
    public static Datetime asEpochSeconds(Object value) {
        Decimal seconds = asDecimal(value);
        return (seconds == null) ? null : Datetime.newInstance(seconds.longValue() * 1000);
    }

    public static Datetime asDatetime(Object value) {
        if (value == null) {
            return null;
        }
        if (value instanceof Datetime) {
            return (Datetime) value;
        }
        String text = String.valueOf(value).trim();
        try {
            return (Datetime) JSON.deserialize('"' + text + '"', Datetime.class);
        } catch (Exception e) {
            return null;
        }
    }

    public static Date asDate(Object value) {
        Datetime moment = asDatetime(value);
        return (moment == null) ? null : moment.date();
    }

    /** The subtree as JSON text, for storing something structured in a long text field. */
    public static String asJson(Object value) {
        return (value == null) ? null : JSON.serialize(value);
    }

    // ================================================================================

    private static Object safeDeserialize(String body) {
        if (String.isBlank(body)) {
            return null;
        }
        try {
            return JSON.deserializeUntyped(body);
        } catch (Exception e) {
            return null;
        }
    }

    private static Map<String, Object> asMap(Object value) {
        return (value instanceof Map<String, Object>) ? (Map<String, Object>) value : null;
    }
}
