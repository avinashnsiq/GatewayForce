/**
 * PayForceAuditLoggerTest
 * -----------------------
 * Covers both public methods of PayForceAuditLogger - log and logAsync - plus the failure path
 * each of them is required to swallow.
 *
 * All data is built through PayForceTestDataFactory. Every test method asserts.
 */
@isTest
private class PayForceAuditLoggerTest {
    /** Every value the contract allows in Audit_Log__c.Event_Type__c. */
    private static final Set<String> CONTRACT_EVENT_TYPES = new Set<String>{
        'Create',
        'Update',
        'Delete',
        'Login',
        'Gateway Config Change',
        'Credential Rotation',
        'Refund Approval',
        'Payment Processed',
        'Webhook Received',
        'Other'
    };

    private static final String INVALID_EVENT_TYPE = 'Not A Real GatewayForce Event Type';

    private static List<Audit_Log__c> entriesFor(Id recordId) {
        String recordIdText = String.valueOf(recordId);
        return [
            SELECT Event_Type__c, Affected_Record__c, Affected_Object__c, Detail__c, Actor_User__c, Timestamp__c
            FROM Audit_Log__c
            WHERE Affected_Record__c = :recordIdText
        ];
    }

    // ---------------------------------------------------------------- log, happy path

    @isTest
    static void logWritesEveryAuditFieldOnTheEntry() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        DateTime beforeCall = System.now();

        Test.startTest();
        PayForceAuditLogger.log('Gateway Config Change', m.Id, 'Gateway_Connection__c', 'Sandbox connection activated.');
        Test.stopTest();

        List<Audit_Log__c> entries = entriesFor(m.Id);
        System.assertEquals(1, entries.size(), 'log should write exactly one Audit_Log__c row');

        Audit_Log__c entry = entries[0];
        System.assertEquals('Gateway Config Change', entry.Event_Type__c, 'Event_Type__c should be stored verbatim');
        System.assertEquals(String.valueOf(m.Id), entry.Affected_Record__c, 'Affected_Record__c should hold the record id');
        System.assertEquals('Gateway_Connection__c', entry.Affected_Object__c, 'Affected_Object__c should hold the object API name');
        System.assertEquals('Sandbox connection activated.', entry.Detail__c, 'Detail__c should hold the detail argument');
        System.assertEquals(UserInfo.getUserId(), entry.Actor_User__c, 'Actor_User__c should be the running user');
        System.assertNotEquals(null, entry.Timestamp__c, 'Timestamp__c should be populated');
        System.assert(
            entry.Timestamp__c >= beforeCall.addSeconds(-5) && entry.Timestamp__c <= System.now().addSeconds(5),
            'Timestamp__c should be the time of the call, was ' + entry.Timestamp__c
        );
    }

    @isTest
    static void logAcceptsThePaymentProcessedEventType() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Payment_Request__c pr = PayForceTestDataFactory.request(m, 249.99);

        Test.startTest();
        PayForceAuditLogger.log('Payment Processed', pr.Id, 'Payment_Request__c', 'Authorised against token tok_test_opaque_1.');
        Test.stopTest();

        List<Audit_Log__c> entries = entriesFor(pr.Id);
        System.assertEquals(1, entries.size(), 'Payment Processed should be an accepted event type');
        System.assertEquals('Payment Processed', entries[0].Event_Type__c, 'Event type should round trip unchanged');
        System.assertEquals('Payment_Request__c', entries[0].Affected_Object__c, 'Object API name should round trip unchanged');
    }

    @isTest
    static void logNormalisesABlankEventTypeToOther() {
        Merchant__c m = PayForceTestDataFactory.merchant();

        Test.startTest();
        PayForceAuditLogger.log(null, m.Id, 'Merchant__c', 'Null event type.');
        PayForceAuditLogger.log('   ', m.Id, 'Merchant__c', 'Whitespace event type.');
        Test.stopTest();

        List<Audit_Log__c> entries = entriesFor(m.Id);
        System.assertEquals(2, entries.size(), 'Both blank event types should still produce an audit row');
        for (Audit_Log__c entry : entries) {
            System.assertEquals('Other', entry.Event_Type__c, 'A blank event type should fall back to Other');
        }
    }

    @isTest
    static void logAcceptsANullAffectedRecordId() {
        Test.startTest();
        PayForceAuditLogger.log('Login', null, 'User', 'Merchant portal sign in with no target record.');
        Test.stopTest();

        List<Audit_Log__c> entries = [
            SELECT Event_Type__c, Affected_Record__c, Affected_Object__c, Actor_User__c
            FROM Audit_Log__c
            WHERE Event_Type__c = 'Login'
        ];
        System.assertEquals(1, entries.size(), 'A null record id should not stop the audit row being written');
        System.assertEquals(null, entries[0].Affected_Record__c, 'Affected_Record__c should be null when no record id is supplied');
        System.assertEquals('User', entries[0].Affected_Object__c, 'Affected_Object__c should still be written');
        System.assertEquals(UserInfo.getUserId(), entries[0].Actor_User__c, 'Actor_User__c should still be the running user');
    }

    @isTest
    static void logTruncatesOversizeObjectNameAndDetail() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        String oversizeObjectName = 'Merchant__c'.repeat(20); // 220 characters, field holds 100
        String oversizeDetail = 'GatewayForce'.repeat(5000); // 40000 characters, field holds 32768

        Test.startTest();
        PayForceAuditLogger.log('Update', m.Id, oversizeObjectName, oversizeDetail);
        Test.stopTest();

        List<Audit_Log__c> entries = entriesFor(m.Id);
        System.assertEquals(1, entries.size(), 'An oversize argument should be trimmed, not dropped');
        System.assertEquals(100, entries[0].Affected_Object__c.length(), 'Affected_Object__c should be trimmed to its 100 character length');
        System.assertEquals(32768, entries[0].Detail__c.length(), 'Detail__c should be trimmed to its 32768 character length');
        System.assert(entries[0].Affected_Object__c.startsWith('Merchant__c'), 'Trimming should keep the leading characters');
    }

    // ---------------------------------------------------------------- log, failure path

    @isTest
    static void logSwallowsTheFailureAndWritesNothing() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Boolean threw = false;

        Test.startTest();
        try {
            // Event_Type__c is a restricted picklist, so this insert is rejected by the platform.
            PayForceAuditLogger.log(INVALID_EVENT_TYPE, m.Id, 'Merchant__c', 'This entry cannot be stored.');
        } catch (Exception e) {
            threw = true;
        }
        Test.stopTest();

        System.assertEquals(false, threw, 'PayForceAuditLogger.log must never throw, it caught nothing');
        System.assertEquals(0, entriesFor(m.Id).size(), 'A rejected audit entry should leave no row behind');
    }

    // ---------------------------------------------------------------- logAsync, happy path

    @isTest
    static void logAsyncWritesTheEntryInASeparateTransaction() {
        Merchant__c m = PayForceTestDataFactory.merchant();

        Test.startTest();
        PayForceAuditLogger.logAsync('Credential Rotation', m.Id, 'Credential_Reference__c', 'Named credential rotated.');
        System.assertEquals(0, entriesFor(m.Id).size(), 'The future should not have run before Test.stopTest');
        Test.stopTest();

        List<Audit_Log__c> entries = entriesFor(m.Id);
        System.assertEquals(1, entries.size(), 'logAsync should write exactly one Audit_Log__c row');
        System.assertEquals('Credential Rotation', entries[0].Event_Type__c, 'Event_Type__c should survive the future hop');
        System.assertEquals('Credential_Reference__c', entries[0].Affected_Object__c, 'Affected_Object__c should survive the future hop');
        System.assertEquals('Named credential rotated.', entries[0].Detail__c, 'Detail__c should survive the future hop');
        System.assertEquals(UserInfo.getUserId(), entries[0].Actor_User__c, 'Actor_User__c should be the running user');
        System.assertNotEquals(null, entries[0].Timestamp__c, 'Timestamp__c should be populated by the future');
    }

    // ---------------------------------------------------------------- logAsync, failure path

    @isTest
    static void logAsyncSwallowsTheFailureAndWritesNothing() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Boolean threw = false;

        Test.startTest();
        try {
            PayForceAuditLogger.logAsync(INVALID_EVENT_TYPE, m.Id, 'Merchant__c', 'This entry cannot be stored.');
        } catch (Exception e) {
            threw = true;
        }
        Test.stopTest(); // the future runs here, and must not surface an exception either

        System.assertEquals(false, threw, 'PayForceAuditLogger.logAsync must never throw');
        System.assertEquals(0, entriesFor(m.Id).size(), 'A rejected asynchronous audit entry should leave no row behind');
    }

    // ---------------------------------------------------------------- picklist domain

    @isTest
    static void everyContractEventTypeExistsOnTheRestrictedPicklist() {
        Set<String> deployedValues = new Set<String>();
        for (Schema.PicklistEntry entry : Audit_Log__c.Event_Type__c.getDescribe().getPicklistValues()) {
            if (entry.isActive()) {
                deployedValues.add(entry.getValue());
            }
        }

        System.assertEquals(
            CONTRACT_EVENT_TYPES,
            deployedValues,
            'Audit_Log__c.Event_Type__c should expose exactly the ten contract event types'
        );
        System.assert(
            !deployedValues.contains(INVALID_EVENT_TYPE),
            'The invalid value used by the failure path tests must genuinely not be a picklist member'
        );
    }
}