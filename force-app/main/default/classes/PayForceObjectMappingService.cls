/**
 * Lets an admin wire an object to a payment amount from inside the app.
 *
 * WHY A CUSTOM OBJECT AND NOT CUSTOM METADATA
 *   A mapping is configuration, and custom metadata is where configuration belongs, because it
 *   travels between orgs with the app. That was the first design. It had to be abandoned: custom
 *   metadata can only be written through the Metadata API, which is asynchronous, and in this org
 *   those deployments queue and never run. Three separate enqueued deployments sat at Pending
 *   indefinitely with no error surfaced anywhere Apex can read.
 *
 *   An editor that cannot tell the admin whether the save worked is not an editor. Payment_Object_
 *   Mapping__c is written with ordinary DML: the row exists the moment the call returns, the UI can
 *   show it, and a failure is an exception rather than a job id that goes nowhere. The cost is real
 *   and worth stating - mappings are now data, so they do not travel in a package and have to be
 *   re-created or migrated per org.
 *
 * WHAT IS VALIDATED
 *   The object and field names stored here are later used to build a SOQL projection in
 *   PayForceLinkService. Anything that does not describe is refused on the way in rather than
 *   producing a query that throws at the moment somebody tries to raise a link.
 */
public with sharing class PayForceObjectMappingService {

    /** Standard objects a payment realistically hangs off. Everything custom is offered anyway. */
    private static final Set<String> STANDARD_ALLOWED = new Set<String>{
        'opportunity', 'order', 'case', 'account', 'contract', 'invoice', 'quote', 'asset'
    };

    /** Field types that can carry an amount. Anything else would be a nonsense choice. */
    private static final Set<Schema.DisplayType> AMOUNT_TYPES = new Set<Schema.DisplayType>{
        Schema.DisplayType.CURRENCY, Schema.DisplayType.DOUBLE, Schema.DisplayType.INTEGER,
        Schema.DisplayType.PERCENT, Schema.DisplayType.LONG
    };

    /** Field types that can carry a human-readable reference, such as an invoice number. */
    private static final Set<Schema.DisplayType> REFERENCE_TYPES = new Set<Schema.DisplayType>{
        Schema.DisplayType.STRING, Schema.DisplayType.TEXTAREA, Schema.DisplayType.EMAIL,
        Schema.DisplayType.PHONE, Schema.DisplayType.URL, Schema.DisplayType.PICKLIST,
        Schema.DisplayType.REFERENCE, Schema.DisplayType.ID
    };

    // ------------------------------------------------------------------ wrappers

    public class MappingRow {
        @AuraEnabled public String developerName;
        @AuraEnabled public String label;
        @AuraEnabled public String objectApiName;
        @AuraEnabled public String objectLabel;
        @AuraEnabled public String amountField;
        @AuraEnabled public String referenceField;
        @AuraEnabled public Boolean enabled;
    }

    public class FieldOption {
        @AuraEnabled public String apiName;
        @AuraEnabled public String label;
        @AuraEnabled public String type;
    }

    public class SaveResult {
        @AuraEnabled public Id jobId;
        @AuraEnabled public String developerName;
        @AuraEnabled public String message;
    }

    // ------------------------------------------------------------------ read

    /**
     * Every mapping, enabled or not. The Config Hub needs to show a disabled one so the admin can
     * switch it back on rather than wondering where it went.
     */
    @AuraEnabled(cacheable=true)
    public static List<MappingRow> getMappings() {
        Map<String, String> objectLabels = new Map<String, String>();
        List<MappingRow> rows = new List<MappingRow>();

        for (Payment_Object_Mapping__c m : [
            SELECT Id, Name, Object_API_Name__c, Amount_Field_API_Name__c,
                   Reference_Field_API_Name__c, Is_Enabled__c
            FROM Payment_Object_Mapping__c
            ORDER BY Name
        ]) {
            MappingRow row = new MappingRow();
            row.developerName = m.Id;
            row.label = m.Name;
            row.objectApiName = m.Object_API_Name__c;
            row.amountField = m.Amount_Field_API_Name__c;
            row.referenceField = m.Reference_Field_API_Name__c;
            row.enabled = m.Is_Enabled__c;
            row.objectLabel = labelFor(m.Object_API_Name__c, objectLabels);
            rows.add(row);
        }
        return rows;
    }

    /** Objects a payment can be raised from: anything custom, plus the usual standard suspects. */
    @AuraEnabled(cacheable=true)
    public static List<FieldOption> getObjectOptions() {
        Map<String, FieldOption> bySortKey = new Map<String, FieldOption>();
        for (Schema.SObjectType t : Schema.getGlobalDescribe().values()) {
            Schema.DescribeSObjectResult d = t.getDescribe();
            if (!d.isQueryable() || d.isDeprecatedAndHidden() || d.isCustomSetting()) {
                continue;
            }
            String api = d.getName();
            if (!d.isCustom() && !STANDARD_ALLOWED.contains(api.toLowerCase())) {
                continue;
            }
            FieldOption o = new FieldOption();
            o.apiName = api;
            o.label = d.getLabel();
            o.type = d.isCustom() ? 'Custom' : 'Standard';
            bySortKey.put(d.getLabel() + '|' + api, o);
        }

        List<String> keys = new List<String>(bySortKey.keySet());
        keys.sort();
        List<FieldOption> out = new List<FieldOption>();
        for (String k : keys) {
            out.add(bySortKey.get(k));
        }
        return out;
    }

    /**
     * The fields on one object that could hold an amount.
     *
     * Only numeric types are offered. Letting an admin point the amount at a text field would
     * produce a mapping that reads back nothing and a link that silently asks for zero.
     */
    @AuraEnabled(cacheable=true)
    public static List<FieldOption> getAmountFields(String objectApiName) {
        return fieldsOfType(objectApiName, AMOUNT_TYPES);
    }

    /** The fields on one object that could hold a reference the payer would recognise. */
    @AuraEnabled(cacheable=true)
    public static List<FieldOption> getReferenceFields(String objectApiName) {
        return fieldsOfType(objectApiName, REFERENCE_TYPES);
    }

    private static List<FieldOption> fieldsOfType(String objectApiName, Set<Schema.DisplayType> wanted) {
        List<FieldOption> out = new List<FieldOption>();
        if (String.isBlank(objectApiName)) {
            return out;
        }
        Schema.SObjectType t = Schema.getGlobalDescribe().get(objectApiName);
        if (t == null) {
            return out;
        }

        Map<String, FieldOption> bySortKey = new Map<String, FieldOption>();
        for (Schema.SObjectField f : t.getDescribe().fields.getMap().values()) {
            Schema.DescribeFieldResult d = f.getDescribe();
            if (!d.isAccessible() || !wanted.contains(d.getType())) {
                continue;
            }
            FieldOption o = new FieldOption();
            o.apiName = d.getName();
            o.label = d.getLabel();
            o.type = String.valueOf(d.getType()).toLowerCase().capitalize();
            bySortKey.put(d.getLabel() + '|' + d.getName(), o);
        }

        List<String> keys = new List<String>(bySortKey.keySet());
        keys.sort();
        for (String k : keys) {
            out.add(bySortKey.get(k));
        }
        return out;
    }

    // ------------------------------------------------------------------ write

    /**
     * Creates or updates one mapping. Synchronous: when this returns, the row is readable.
     *
     * One mapping per object, enforced here rather than by a unique index, so that re-saving an
     * object the admin already mapped updates it instead of quietly creating a second row that
     * shadows the first.
     *
     * @param developerName the mapping record Id to update, or blank to create
     */
    @AuraEnabled
    public static SaveResult saveMapping(
        String developerName, String objectApiName, String amountField,
        String referenceField, Boolean enabled
    ) {
        requireMetadataAdmin();

        if (String.isBlank(objectApiName)) {
            throw new AuraHandledException('Choose an object first.');
        }
        Schema.SObjectType t = Schema.getGlobalDescribe().get(objectApiName);
        if (t == null) {
            throw new AuraHandledException('There is no object called ' + objectApiName + ' in this org.');
        }
        if (String.isBlank(amountField)) {
            throw new AuraHandledException('Choose the field that holds the amount.');
        }

        // Validated rather than trusted: these names end up in a SOQL projection, so a value that
        // does not describe has no business being stored.
        Map<String, Schema.SObjectField> fields = t.getDescribe().fields.getMap();
        if (!fields.containsKey(amountField.toLowerCase())) {
            throw new AuraHandledException(objectApiName + ' has no field called ' + amountField + '.');
        }
        if (String.isNotBlank(referenceField) && !fields.containsKey(referenceField.toLowerCase())) {
            throw new AuraHandledException(objectApiName + ' has no field called ' + referenceField + '.');
        }

        String label = t.getDescribe().getLabel();
        Payment_Object_Mapping__c row = new Payment_Object_Mapping__c(
            Name = label.length() > 80 ? label.substring(0, 80) : label,
            Object_API_Name__c = objectApiName,
            Amount_Field_API_Name__c = amountField,
            Reference_Field_API_Name__c = String.isBlank(referenceField) ? null : referenceField,
            Is_Enabled__c = enabled == true
        );

        if (String.isNotBlank(developerName)) {
            row.Id = (Id) developerName;
        } else {
            for (Payment_Object_Mapping__c existing : [
                SELECT Id FROM Payment_Object_Mapping__c WHERE Object_API_Name__c = :objectApiName LIMIT 1
            ]) {
                row.Id = existing.Id;
            }
        }

        try {
            upsert row;
        } catch (DmlException e) {
            throw new AuraHandledException('Could not save the mapping: ' + e.getDmlMessage(0));
        }

        SaveResult out = new SaveResult();
        out.developerName = row.Id;
        out.message = label + ' is now mapped to ' + amountField + '.';
        return out;
    }

    /** Stops a mapping taking effect without losing what it said. */
    @AuraEnabled
    public static SaveResult disableMapping(String developerName) {
        requireMetadataAdmin();
        if (String.isBlank(developerName)) {
            throw new AuraHandledException('No mapping was named.');
        }

        List<Payment_Object_Mapping__c> rows = [
            SELECT Id, Name, Is_Enabled__c FROM Payment_Object_Mapping__c WHERE Id = :developerName LIMIT 1
        ];
        if (rows.isEmpty()) {
            throw new AuraHandledException('That mapping no longer exists.');
        }
        rows[0].Is_Enabled__c = false;
        update rows[0];

        SaveResult out = new SaveResult();
        out.developerName = rows[0].Id;
        out.message = rows[0].Name + ' is disabled. No record of that type can raise a payment link now.';
        return out;
    }

    /** Removes a mapping outright. Possible here in a way it never was under custom metadata. */
    @AuraEnabled
    public static SaveResult deleteMapping(String developerName) {
        requireMetadataAdmin();
        if (String.isBlank(developerName)) {
            throw new AuraHandledException('No mapping was named.');
        }
        List<Payment_Object_Mapping__c> rows = [
            SELECT Id, Name FROM Payment_Object_Mapping__c WHERE Id = :developerName LIMIT 1
        ];
        if (rows.isEmpty()) {
            throw new AuraHandledException('That mapping no longer exists.');
        }
        String name = rows[0].Name;
        delete rows[0];

        SaveResult out = new SaveResult();
        out.message = name + ' removed.';
        return out;
    }

    // ------------------------------------------------------------------ helpers

    private static Metadata.CustomMetadataValue value(String field, Object v) {
        Metadata.CustomMetadataValue mv = new Metadata.CustomMetadataValue();
        mv.field = field;
        mv.value = v;
        return mv;
    }

    /**
     * A developer name derived from the object, so re-saving the same object updates its mapping
     * instead of quietly creating a second one that shadows the first.
     */
    private static String developerNameFor(String objectApiName) {
        String base = objectApiName.replaceAll('[^A-Za-z0-9]', '_');
        while (base.contains('__')) {
            base = base.replace('__', '_');
        }
        base = base.removeEnd('_');
        return base.length() > 40 ? base.substring(0, 40) : base;
    }

    private static String labelFor(String objectApiName, Map<String, String> cache) {
        if (String.isBlank(objectApiName)) {
            return null;
        }
        if (cache.containsKey(objectApiName)) {
            return cache.get(objectApiName);
        }
        Schema.SObjectType t = Schema.getGlobalDescribe().get(objectApiName);
        String label = (t == null) ? objectApiName + ' (missing)' : t.getDescribe().getLabel();
        cache.put(objectApiName, label);
        return label;
    }

    /**
     * Writing custom metadata changes how the app behaves for everyone, so it is gated the same way
     * the credential store is. The Metadata API enforces its own permission; failing here first
     * gives the admin a sentence instead of a platform stack trace.
     */
    private static void requireMetadataAdmin() {
        Boolean allowed = ![
            SELECT Id FROM PermissionSetAssignment
            WHERE AssigneeId = :UserInfo.getUserId()
              AND (PermissionSet.PermissionsCustomizeApplication = true
                   OR PermissionSet.PermissionsModifyAllData = true)
            LIMIT 1
        ].isEmpty();

        if (!allowed) {
            throw new AuraHandledException(
                'You need Customize Application or Modify All Data to change object mappings.'
            );
        }
    }
}