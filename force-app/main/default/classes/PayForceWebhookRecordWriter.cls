/**
 * PayForceWebhookRecordWriter
 * ---------------------------
 * The default handler: takes values out of a payload and puts them on a record, entirely from
 * configuration.
 *
 * NOTHING HERE NAMES AN OBJECT OR A FIELD
 *   The route says which object; the field mappings say which fields and where their values come
 *   from. Everything is resolved through the global describe at run time, so this one class can
 *   write a Payment__c today and an object that does not exist yet tomorrow, without being opened.
 *   That is the whole reason most routes need no handler class of their own.
 *
 * INSERT OR UPDATE, DECIDED BY THE DATA
 *   Match_Field__c names the field that identifies a record - usually the gateway's own id, kept in
 *   an External Id field. A row already carrying the incoming value is updated; otherwise one is
 *   inserted. Gateways retry, and send several events about the same object over its life, so a
 *   handler that only inserted would turn one payment into four rows that each know part of the
 *   story.
 *
 *   The lookup is a query, not an upsert against an External Id, because Match_Field__c can name
 *   any field - an upsert would silently require the field to be an External Id and fail, at run
 *   time, on configuration that looks perfectly reasonable.
 *
 * WHAT IT REFUSES
 *   An object or field that does not exist, or that the running user cannot write, is thrown rather
 *   than skipped. A webhook that quietly drops half a payment because a field was renamed is worse
 *   than one that records a failure a human can read: the money has moved either way, and only one
 *   of those two leaves a trace of what was missed.
 */
public without sharing class PayForceWebhookRecordWriter implements PayForceWebhookHandler {

    public String handle(PayForceWebhookEvent event, Webhook_Route__mdt route) {
        String objectName = resolveObjectName(route);
        SObjectType sobjectType = Schema.getGlobalDescribe().get(objectName);
        if (sobjectType == null) {
            throw new WriterException(
                'Target_Object__c "' + route.Target_Object__c + '" is not an object in this org.'
            );
        }
        Map<String, SObjectField> fields = sobjectType.getDescribe().fields.getMap();

        List<Webhook_Field_Mapping__mdt> mappings = PayForceWebhookConfig.mappingsFor(route.DeveloperName);
        if (mappings.isEmpty()) {
            throw new WriterException(
                'Route "' + route.DeveloperName + '" has no active field mappings, so there is nothing to write.'
            );
        }

        Map<String, Object> values = new Map<String, Object>();
        for (Webhook_Field_Mapping__mdt mapping : mappings) {
            SObjectField field = fieldFor(fields, mapping.Target_Field__c, objectName);
            Object value = valueFor(event, mapping);
            if (value != null) {
                values.put(field.getDescribe().getName(), value);
            }
        }
        if (values.isEmpty()) {
            return 'nothing to write - no mapped path resolved to a value';
        }

        SObject existing = findExisting(event, route, sobjectType, fields, objectName);
        SObject record = (existing == null) ? sobjectType.newSObject() : existing;
        for (String field : values.keySet()) {
            record.put(field, values.get(field));
        }

        if (existing == null) {
            insert record;
            return 'inserted ' + objectName + ' ' + record.Id;
        }
        update record;
        return 'updated ' + objectName + ' ' + record.Id;
    }

    // ================================================================================

    /**
     * The object name, with this package's namespace supplied if the configuration left it off.
     *
     * A merchant writing `Payment__c` in a namespaced org means this package's Payment__c, and
     * making them write the prefix would be asking them to know an implementation detail of how the
     * app was packaged. A name that already carries a namespace, or belongs to another one, is used
     * exactly as written.
     */
    private String resolveObjectName(Webhook_Route__mdt route) {
        String name = String.isBlank(route.Target_Object__c) ? null : route.Target_Object__c.trim();
        if (String.isBlank(name)) {
            throw new WriterException(
                'Route "' + route.DeveloperName + '" uses the default handler but names no Target_Object__c.'
            );
        }
        if (Schema.getGlobalDescribe().containsKey(name)) {
            return name;
        }
        String namespaced = namespacePrefix() + name;
        return Schema.getGlobalDescribe().containsKey(namespaced) ? namespaced : name;
    }

    private SObjectField fieldFor(Map<String, SObjectField> fields, String named, String objectName) {
        if (String.isBlank(named)) {
            throw new WriterException('A field mapping on ' + objectName + ' names no Target_Field__c.');
        }
        String name = named.trim().toLowerCase();
        SObjectField field = fields.get(name);
        if (field == null) {
            field = fields.get((namespacePrefix() + named.trim()).toLowerCase());
        }
        if (field == null) {
            throw new WriterException('"' + named + '" is not a field on ' + objectName + '.');
        }
        DescribeFieldResult described = field.getDescribe();
        if (!described.isCreateable() && !described.isUpdateable()) {
            throw new WriterException(
                '"' + described.getName() + '" on ' + objectName + ' cannot be written by this user.'
            );
        }
        return field;
    }

    /**
     * Reads one value out of the payload and converts it to what the mapping says it is.
     *
     * The default is run through the same conversion as a real value rather than written straight
     * in, so a Default_Value__c of "0" on a Decimal field is a number and not a string that happens
     * to look like one - a difference that only shows up as a run-time error much later.
     */
    private Object valueFor(PayForceWebhookEvent event, Webhook_Field_Mapping__mdt mapping) {
        Object raw = event.dataValue(mapping.Source_Path__c);
        if (raw == null && String.isNotBlank(mapping.Default_Value__c)) {
            raw = mapping.Default_Value__c;
        }
        if (raw == null) {
            return null;
        }
        // Translated before conversion, not after: the map speaks the gateway's vocabulary, which is
        // what arrived. Translating a Decimal back into words to look it up would be nonsense.
        raw = translate(raw, mapping.Value_Map__c);

        String type = String.isBlank(mapping.Value_Type__c) ? 'text' : mapping.Value_Type__c.trim().toLowerCase();
        if (type == 'decimal' || type == 'number' || type == 'currency') {
            return PayForceWebhookEvent.asDecimal(raw);
        }
        if (type == 'cents' || type == 'minorunits') {
            return PayForceWebhookEvent.asMajorUnits(raw);
        }
        if (type == 'integer') {
            return PayForceWebhookEvent.asInteger(raw);
        }
        if (type == 'boolean' || type == 'checkbox') {
            return PayForceWebhookEvent.asBoolean(raw);
        }
        if (type == 'datetime') {
            return PayForceWebhookEvent.asDatetime(raw);
        }
        if (type == 'unixseconds' || type == 'epochseconds') {
            return PayForceWebhookEvent.asEpochSeconds(raw);
        }
        if (type == 'date') {
            return PayForceWebhookEvent.asDate(raw);
        }
        if (type == 'json') {
            return PayForceWebhookEvent.asJson(raw);
        }
        return PayForceWebhookEvent.asText(raw);
    }

    /**
     * Applies the mapping's Value_Map__c, if it has one.
     *
     * WHY THIS IS CONFIGURATION AND NOT A HANDLER
     *   Every gateway names things its own way and none of them consulted this org's picklists.
     *   Stripe says card, Razorpay says upi, the field wants Credit Card - and a restricted picklist
     *   rejects the whole record over it, which is how this arrived: a live delivery failing with
     *   "bad value for restricted picklist field: card".
     *
     *   The two ways out without this were both bad. Writing the gateway's value keeps failing.
     *   Blanking Source_Path__c so a fixed default applies does work, but throws away the real value
     *   - every payment becomes Credit Card whether it was a card or a bank transfer. Neither is a
     *   translation, and a translation is what the problem actually needs.
     *
     * THE * KEY
     *   A fallback for anything unlisted, which is what makes a restricted picklist safe: a gateway
     *   adding a payment method next year lands on something the field accepts rather than failing
     *   the delivery. Without a *, an unlisted value passes through untouched - right for a free-text
     *   field, where translating only some values and dropping the rest would be worse.
     */
    private Object translate(Object raw, String valueMap) {
        if (raw == null || String.isBlank(valueMap)) {
            return raw;
        }
        String needle = String.valueOf(raw).trim().toLowerCase();
        String fallback = null;

        for (String pair : valueMap.split(';')) {
            if (!pair.contains('=')) {
                continue;
            }
            String key = pair.substringBefore('=').trim();
            String value = pair.substringAfter('=').trim();
            if (key == '*') {
                fallback = value;
            } else if (key.toLowerCase() == needle) {
                return value;
            }
        }
        return (fallback == null) ? raw : fallback;
    }

    /** The record this event is already about, or null to insert a new one. */
    private SObject findExisting(
        PayForceWebhookEvent event,
        Webhook_Route__mdt route,
        SObjectType sobjectType,
        Map<String, SObjectField> fields,
        String objectName
    ) {
        if (String.isBlank(route.Match_Field__c)) {
            return null;
        }
        SObjectField matchField = fieldFor(fields, route.Match_Field__c, objectName);
        String matchName = matchField.getDescribe().getName();

        // The value to match on is whatever the mapping for that same field resolves to, so the
        // identity of a record is defined once - in the mapping - rather than twice.
        Object matchValue = null;
        for (Webhook_Field_Mapping__mdt mapping : PayForceWebhookConfig.mappingsFor(route.DeveloperName)) {
            String target = String.isBlank(mapping.Target_Field__c) ? '' : mapping.Target_Field__c.trim();
            if (matchName.equalsIgnoreCase(target) || matchName.equalsIgnoreCase(namespacePrefix() + target)) {
                matchValue = valueFor(event, mapping);
                break;
            }
        }
        if (matchValue == null) {
            return null;
        }

        String soql = 'SELECT Id FROM ' + objectName + ' WHERE ' + matchName + ' = :matchValue LIMIT 1';
        List<SObject> found = Database.query(soql);
        return found.isEmpty() ? null : found[0];
    }

    /** This package's namespace, read off a class in it rather than written down. */
    private String namespacePrefix() {
        String self = PayForceWebhookRecordWriter.class.getName();
        return self.contains('.') ? self.substringBefore('.') + '__' : '';
    }

    public class WriterException extends Exception {
    }
}
