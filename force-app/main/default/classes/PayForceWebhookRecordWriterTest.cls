/**
 * Tests for PayForceWebhookRecordWriter - the handler that writes records without naming one.
 *
 * The object under test here is really the claim in its header: that an object and its fields can
 * come entirely from configuration. So these tests name the object in the fixture, never in an
 * expectation that only works for that object - swap Payment__c for anything else with the same
 * shape of fields and they would still read correctly.
 */
@IsTest
private class PayForceWebhookRecordWriterTest {

    private static Webhook_Route__mdt routeTo(String objectName, String matchField) {
        return new Webhook_Route__mdt(
            DeveloperName = 'Writer_Test',
            Gateway_Key__c = 'acme',
            Event_Type__c = 'settlement.completed',
            Target_Object__c = objectName,
            Match_Field__c = matchField,
            Is_Active__c = true
        );
    }

    private static Webhook_Field_Mapping__mdt mapping(String source, String target, String kind, String fallback) {
        return mapping(source, target, kind, fallback, null);
    }

    private static Webhook_Field_Mapping__mdt mapping(
        String source, String target, String kind, String fallback, String valueMap
    ) {
        return new Webhook_Field_Mapping__mdt(
            DeveloperName = 'Writer_Test_' + target.replace('__c', ''),
            Route_Name__c = 'Writer_Test',
            Source_Path__c = source,
            Target_Field__c = target,
            Value_Type__c = kind,
            Default_Value__c = fallback,
            Value_Map__c = valueMap,
            Is_Active__c = true
        );
    }

    private static void configure(List<Webhook_Field_Mapping__mdt> mappings) {
        PayForceWebhookConfig.configOverride = new Map<String, List<SObject>>{
            'gateways' => new List<Webhook_Gateway__mdt>(),
            'routes' => new List<Webhook_Route__mdt>(),
            'mappings' => mappings
        };
    }

    private static PayForceWebhookEvent settlement(String handle, Integer minorTotal) {
        return PayForceWebhookEvent.forTest('acme', 'evt_1', 'settlement.completed', new Map<String, Object>{
            'handle' => handle,
            'minor_total' => minorTotal,
            'when' => 1757500000,
            'channels' => new List<Object>{ 'bank_transfer' }
        });
    }

    // ================================================================================

    /** A record written to an object this class does not name, from paths it does not know. */
    @IsTest
    static void itWritesAnObjectItWasNeverToldAbout() {
        configure(new List<Webhook_Field_Mapping__mdt>{
            mapping('handle', 'Gateway_Transaction_Token__c', 'Text', null),
            mapping('minor_total', 'Amount__c', 'Cents', null),
            mapping('when', 'Processed_Date__c', 'UnixSeconds', null),
            mapping(null, 'Status__c', 'Text', 'Captured')
        });

        Test.startTest();
        String note = new PayForceWebhookRecordWriter().handle(
            settlement('acme_txn_write', 4999),
            routeTo('Payment__c', 'Gateway_Transaction_Token__c')
        );
        Test.stopTest();

        Assert.isTrue(note.startsWith('inserted'), note);
        Payment__c written = [
            SELECT Amount__c, Status__c, Gateway_Transaction_Token__c, Processed_Date__c
            FROM Payment__c
            WHERE Gateway_Transaction_Token__c = 'acme_txn_write'
        ];
        Assert.areEqual(49.99, written.Amount__c, 'Minor units, converted because a mapping said Cents.');
        Assert.areEqual('Captured', written.Status__c, 'A default is converted like any other value.');
        Assert.areEqual(Datetime.newInstance(1757500000L * 1000), written.Processed_Date__c);
    }

    /**
     * The second delivery about one object updates the first record.
     *
     * Gateways retry, and send several events about the same payment over its life. A writer that
     * only inserted would turn one payment into four rows that each knew part of the story.
     */
    @IsTest
    static void aSecondDeliveryAboutTheSameThingUpdatesRatherThanDuplicates() {
        configure(new List<Webhook_Field_Mapping__mdt>{
            mapping('handle', 'Gateway_Transaction_Token__c', 'Text', null),
            mapping('minor_total', 'Amount__c', 'Cents', null)
        });
        Webhook_Route__mdt route = routeTo('Payment__c', 'Gateway_Transaction_Token__c');

        Test.startTest();
        new PayForceWebhookRecordWriter().handle(settlement('acme_txn_twice', 1000), route);
        String second = new PayForceWebhookRecordWriter().handle(settlement('acme_txn_twice', 2500), route);
        Test.stopTest();

        Assert.isTrue(second.startsWith('updated'), second);
        List<Payment__c> rows = [
            SELECT Amount__c FROM Payment__c WHERE Gateway_Transaction_Token__c = 'acme_txn_twice'
        ];
        Assert.areEqual(1, rows.size(), 'One payment, not two.');
        Assert.areEqual(25.00, rows[0].Amount__c, 'And it carries the later figure.');
    }

    /** With no Match_Field__c there is nothing to recognise, so every delivery is a new record. */
    @IsTest
    static void withNoMatchFieldEveryDeliveryInserts() {
        configure(new List<Webhook_Field_Mapping__mdt>{
            mapping('handle', 'Gateway_Transaction_Token__c', 'Text', null),
            // Amount__c is required on this object, so a mapping has to supply it - the writer
            // offers no way around a required field and should not: the record would be rejected
            // either way, and failing here says which mapping is missing.
            mapping('minor_total', 'Amount__c', 'Cents', null)
        });
        Webhook_Route__mdt route = routeTo('Payment__c', null);

        Test.startTest();
        new PayForceWebhookRecordWriter().handle(settlement('acme_txn_dup', 100), route);
        new PayForceWebhookRecordWriter().handle(settlement('acme_txn_dup', 100), route);
        Test.stopTest();

        Assert.areEqual(
            2,
            [SELECT COUNT() FROM Payment__c WHERE Gateway_Transaction_Token__c = 'acme_txn_dup'],
            'Stated plainly rather than guessed at: no match field means no matching.'
        );
    }

    /** A path that resolves to nothing leaves the field alone rather than blanking it. */
    @IsTest
    static void anUnresolvedPathWithNoDefaultIsLeftAlone() {
        configure(new List<Webhook_Field_Mapping__mdt>{
            mapping('handle', 'Gateway_Transaction_Token__c', 'Text', null),
            mapping('minor_total', 'Amount__c', 'Cents', null),
            mapping('nothing.here', 'Gateway_Response_Code__c', 'Text', null)
        });

        Test.startTest();
        new PayForceWebhookRecordWriter().handle(
            settlement('acme_txn_sparse', 500), routeTo('Payment__c', null)
        );
        Test.stopTest();

        Payment__c written = [
            SELECT Amount__c, Gateway_Response_Code__c
            FROM Payment__c
            WHERE Gateway_Transaction_Token__c = 'acme_txn_sparse'
        ];
        Assert.areEqual(5.00, written.Amount__c, 'The mapping that did resolve still wrote.');
        Assert.isNull(written.Gateway_Response_Code__c, 'And the one that did not left its field alone.');
    }

    // ================================================================================
    // REFUSALS - loudly, because a webhook that quietly drops half a payment is worse
    // ================================================================================

    @IsTest
    static void anObjectThatDoesNotExistIsARefusal() {
        configure(new List<Webhook_Field_Mapping__mdt>{
            mapping('handle', 'Gateway_Transaction_Token__c', 'Text', null)
        });

        Test.startTest();
        try {
            new PayForceWebhookRecordWriter().handle(settlement('x', 1), routeTo('Not_An_Object__c', null));
            Assert.fail('Expected a refusal.');
        } catch (Exception e) {
            Assert.isTrue(e.getMessage().contains('is not an object'), e.getMessage());
        }
        Test.stopTest();
    }

    @IsTest
    static void aFieldThatDoesNotExistIsARefusal() {
        configure(new List<Webhook_Field_Mapping__mdt>{
            mapping('handle', 'Not_A_Field__c', 'Text', null)
        });

        Test.startTest();
        try {
            new PayForceWebhookRecordWriter().handle(settlement('x', 1), routeTo('Payment__c', null));
            Assert.fail('Expected a refusal.');
        } catch (Exception e) {
            Assert.isTrue(e.getMessage().contains('is not a field'), e.getMessage());
        }
        Test.stopTest();
    }

    @IsTest
    static void aRouteWithNoMappingsIsARefusal() {
        configure(new List<Webhook_Field_Mapping__mdt>());

        Test.startTest();
        try {
            new PayForceWebhookRecordWriter().handle(settlement('x', 1), routeTo('Payment__c', null));
            Assert.fail('Expected a refusal.');
        } catch (Exception e) {
            Assert.isTrue(e.getMessage().contains('no active field mappings'), e.getMessage());
        }
        Test.stopTest();
    }

    @IsTest
    static void aRouteWithNoTargetObjectIsARefusal() {
        configure(new List<Webhook_Field_Mapping__mdt>{
            mapping('handle', 'Gateway_Transaction_Token__c', 'Text', null)
        });

        Test.startTest();
        try {
            new PayForceWebhookRecordWriter().handle(settlement('x', 1), routeTo(null, null));
            Assert.fail('Expected a refusal.');
        } catch (Exception e) {
            Assert.isTrue(e.getMessage().contains('names no Target_Object__c'), e.getMessage());
        }
        Test.stopTest();
    }

    // ================================================================================
    // VALUE MAPPING - the gateway's vocabulary is not this org's
    // ================================================================================

    /**
     * The case this arrived from: Stripe says "card", Payment_Method_Type__c is a restricted
     * picklist that says "Credit Card", and without a translation the whole record is rejected.
     */
    @IsTest
    static void aValueMapTranslatesTheGatewaysVocabularyIntoThePicklists() {
        configure(new List<Webhook_Field_Mapping__mdt>{
            mapping('handle', 'Gateway_Transaction_Token__c', 'Text', null),
            mapping('minor_total', 'Amount__c', 'Cents', null),
            mapping('channels.0', 'Payment_Method_Type__c', 'Text', null,
                'card=Credit Card;bank_transfer=Bank Transfer')
        });

        Test.startTest();
        new PayForceWebhookRecordWriter().handle(
            settlement('acme_txn_mapped', 500), routeTo('Payment__c', null)
        );
        Test.stopTest();

        Payment__c written = [
            SELECT Payment_Method_Type__c FROM Payment__c
            WHERE Gateway_Transaction_Token__c = 'acme_txn_mapped'
        ];
        Assert.areEqual('Bank Transfer', written.Payment_Method_Type__c,
            'The fixture sends bank_transfer, and the picklist only accepts Bank Transfer.');
    }

    /**
     * The * key is what makes a restricted picklist safe: a gateway adding a payment method next
     * year lands on something the field accepts instead of failing the delivery.
     */
    @IsTest
    static void theStarKeyCatchesAValueNobodyMapped() {
        configure(new List<Webhook_Field_Mapping__mdt>{
            mapping('handle', 'Gateway_Transaction_Token__c', 'Text', null),
            mapping('minor_total', 'Amount__c', 'Cents', null),
            mapping('channels.0', 'Payment_Method_Type__c', 'Text', null,
                'card=Credit Card;*=Cash')
        });

        Test.startTest();
        new PayForceWebhookRecordWriter().handle(
            settlement('acme_txn_star', 500), routeTo('Payment__c', null)
        );
        Test.stopTest();

        Assert.areEqual(
            'Cash',
            [SELECT Payment_Method_Type__c FROM Payment__c
             WHERE Gateway_Transaction_Token__c = 'acme_txn_star'].Payment_Method_Type__c,
            'bank_transfer is unlisted, so the fallback applied.'
        );
    }

    /** With no *, an unlisted value passes through - right for a free-text field. */
    @IsTest
    static void withoutAStarAnUnlistedValuePassesThrough() {
        configure(new List<Webhook_Field_Mapping__mdt>{
            mapping('handle', 'Gateway_Transaction_Token__c', 'Text', null),
            mapping('minor_total', 'Amount__c', 'Cents', null),
            mapping('channels.0', 'Gateway_Response_Code__c', 'Text', null, 'card=CRD')
        });

        Test.startTest();
        new PayForceWebhookRecordWriter().handle(
            settlement('acme_txn_passthru', 500), routeTo('Payment__c', null)
        );
        Test.stopTest();

        Assert.areEqual(
            'bank_transfer',
            [SELECT Gateway_Response_Code__c FROM Payment__c
             WHERE Gateway_Transaction_Token__c = 'acme_txn_passthru'].Gateway_Response_Code__c,
            'Untranslated rather than blanked: dropping what was not listed would lose real data.'
        );
    }

    /** Keys are matched case-insensitively - gateways are not consistent about case either. */
    @IsTest
    static void valueMapKeysAreCaseInsensitive() {
        configure(new List<Webhook_Field_Mapping__mdt>{
            mapping('handle', 'Gateway_Transaction_Token__c', 'Text', null),
            mapping('minor_total', 'Amount__c', 'Cents', null),
            mapping('channels.0', 'Payment_Method_Type__c', 'Text', null, 'BANK_TRANSFER=Bank Transfer')
        });

        Test.startTest();
        new PayForceWebhookRecordWriter().handle(
            settlement('acme_txn_case', 500), routeTo('Payment__c', null)
        );
        Test.stopTest();

        Assert.areEqual(
            'Bank Transfer',
            [SELECT Payment_Method_Type__c FROM Payment__c
             WHERE Gateway_Transaction_Token__c = 'acme_txn_case'].Payment_Method_Type__c
        );
    }

    /** A mapping with no Value_Map__c behaves exactly as it always did. */
    @IsTest
    static void noValueMapChangesNothing() {
        configure(new List<Webhook_Field_Mapping__mdt>{
            mapping('handle', 'Gateway_Transaction_Token__c', 'Text', null),
            mapping('minor_total', 'Amount__c', 'Cents', null)
        });

        Test.startTest();
        new PayForceWebhookRecordWriter().handle(
            settlement('acme_txn_nomap', 4999), routeTo('Payment__c', null)
        );
        Test.stopTest();

        Assert.areEqual(
            49.99,
            [SELECT Amount__c FROM Payment__c
             WHERE Gateway_Transaction_Token__c = 'acme_txn_nomap'].Amount__c
        );
    }
}
