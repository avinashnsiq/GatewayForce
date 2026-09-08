/**
 * GatewayConnectionTriggerHandlerTest
 * -----------------------------------
 * Proves the single-active-gateway guardrail, rule by rule, plus the bulk case.
 *
 *   Rule 1  two activations for one merchant in one DML  -> the later one is rejected
 *   Rule 2  activating stands down every other connection on that merchant
 *   Rule 3  a connection may only be activated from status Tested or Active
 *   Rule 4  Is_Default__c follows Is_Active__c, up and down
 *   Bulk    200 records in one insert, constant query count, one active per merchant
 *   Isolation  one merchant's activation never touches another merchant
 *
 * Data comes from PayForceTestDataFactory. The two exceptions are unsavedMerchant() and
 * unsavedConnection() below: every factory method inserts, and the bulk case needs its records
 * UNSAVED so that whole lists go in one DML each. Calling the factory in a loop would be DML inside
 * a loop - the one thing this platform never does - and 200 factory calls would blow the governor
 * limit before the trigger ever ran. Both helpers mirror their factory counterpart field for field,
 * minus the insert.
 *
 * The expected error strings are written out literally here rather than read off the handler, so
 * these assertions verify the contract text itself and not just that the handler agrees with itself.
 *
 * Every test method asserts. No card number, CVV or gateway secret appears anywhere in this file.
 */
@isTest
private class GatewayConnectionTriggerHandlerTest {
    private static final String ERROR_MULTIPLE_ACTIVE = 'Only one gateway connection can be active per merchant.';
    private static final String ERROR_STATUS_NOT_READY = 'Activate this connection only after its status is Tested or Active.';

    /** Keeps connection names distinguishable inside one transaction. */
    private static Integer nameCounter = 0;

    /** Millisecond stamp, computed once per transaction, keeps the unique Org_ID__c collision free. */
    private static final String RUN_STAMP = String.valueOf(DateTime.now().getTime()).right(10);

    /**
     * An in-memory Merchant__c, not inserted. Same required fields as
     * PayForceTestDataFactory.merchant(): Name, Pricing_Tier__c and Subscription_Status__c, plus the
     * unique external id Org_ID__c. The bulk case needs twenty merchants and twenty incumbent
     * connections in front of a 200 record insert, and calling the factory twenty times would be DML
     * inside a loop - something this platform does not do anywhere, tests included.
     */
    private static Merchant__c unsavedMerchant() {
        nameCounter++;
        String suffix = String.valueOf(nameCounter);
        return new Merchant__c(
            Name = 'Bulk Merchant ' + suffix,
            Legal_Name__c = 'Bulk Merchant ' + suffix + ' Pty Ltd',
            Org_ID__c = 'BULK' + RUN_STAMP + suffix,
            Primary_Contact_Email__c = 'bulk' + suffix + '@gatewayforce.test.invalid',
            Default_Currency__c = 'USD',
            Pricing_Tier__c = 'Growth',
            Subscription_Status__c = 'Active'
        );
    }

    /**
     * An in-memory Gateway_Connection__c, not inserted. Same shape as
     * PayForceTestDataFactory.gateway(): Stripe sandbox, a Named Credential API name and never a
     * secret of any kind on the record itself.
     */
    private static Gateway_Connection__c unsavedConnection(Merchant__c m, Boolean active, String status) {
        nameCounter++;
        return new Gateway_Connection__c(
            Name = 'Bulk Connection ' + nameCounter,
            Merchant__c = m.Id,
            Gateway_Name__c = 'Stripe',
            Environment__c = 'Sandbox',
            Named_Credential_API_Name__c = 'PayForce_Stripe_Sandbox',
            Connection_Status__c = status,
            Is_Active__c = active,
            Is_Default__c = false,
            Routing_Priority__c = 1
        );
    }

    private static Gateway_Connection__c reload(Id connectionId) {
        return [
            SELECT Id, Name, Is_Active__c, Is_Default__c, Connection_Status__c, Routing_Priority__c, Merchant__c
            FROM Gateway_Connection__c
            WHERE Id = :connectionId
        ];
    }

    private static Map<Id, Gateway_Connection__c> reloadAll(Set<Id> connectionIds) {
        return new Map<Id, Gateway_Connection__c>(
            [SELECT Id, Is_Active__c, Is_Default__c, Merchant__c FROM Gateway_Connection__c WHERE Id IN :connectionIds]
        );
    }

    // ================================================================ rule 2 + rule 4

    @isTest
    static void activatingAConnectionStandsDownThePreviousDefault() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c incumbent = PayForceTestDataFactory.gateway(m, true);
        Gateway_Connection__c challenger = PayForceTestDataFactory.gateway(m, false);

        Test.startTest();
        challenger.Is_Active__c = true;
        update challenger;
        Test.stopTest();

        Gateway_Connection__c standDown = reload(incumbent.Id);
        Gateway_Connection__c promoted = reload(challenger.Id);

        System.assertEquals(false, standDown.Is_Active__c, 'The previous connection should have been deactivated');
        System.assertEquals(false, standDown.Is_Default__c, 'The previous connection should have lost the default flag');
        System.assertEquals(true, promoted.Is_Active__c, 'The newly activated connection should be active');
        System.assertEquals(
            true,
            promoted.Is_Default__c,
            'Rule 4: activating a connection should also make it the default, without the caller setting it'
        );
        System.assertEquals(
            1,
            [SELECT COUNT() FROM Gateway_Connection__c WHERE Merchant__c = :m.Id AND Is_Active__c = true],
            'A merchant must never end a transaction with more than one active connection'
        );
    }

    @isTest
    static void activatingOnInsertStandsDownTheStoredDefault() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c incumbent = PayForceTestDataFactory.gateway(m, true);

        Test.startTest();
        Gateway_Connection__c fresh = unsavedConnection(m, true, 'Tested');
        insert fresh;
        Test.stopTest();

        System.assertEquals(false, reload(incumbent.Id).Is_Active__c, 'An insert must stand down the stored active connection too');
        System.assertEquals(true, reload(fresh.Id).Is_Active__c, 'The inserted connection should be active');
        System.assertEquals(true, reload(fresh.Id).Is_Default__c, 'The inserted connection should have become the default');
    }

    @isTest
    static void deactivatingAConnectionAlsoClearsItsDefaultFlag() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c live = PayForceTestDataFactory.gateway(m, true);
        System.assertEquals(true, reload(live.Id).Is_Default__c, 'Precondition: the connection starts as the default');

        Test.startTest();
        live.Is_Active__c = false;
        update live;
        Test.stopTest();

        Gateway_Connection__c after = reload(live.Id);
        System.assertEquals(false, after.Is_Active__c, 'The connection should be deactivated');
        System.assertEquals(
            false,
            after.Is_Default__c,
            'Rule 4: default follows active downward, so a switched off connection cannot stay the default'
        );
    }

    // ================================================================ rule 1

    @isTest
    static void twoActivationsForOneMerchantInOneDmlAreRejected() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        List<Gateway_Connection__c> pair = new List<Gateway_Connection__c>{
            unsavedConnection(m, true, 'Tested'),
            unsavedConnection(m, true, 'Tested')
        };

        Boolean rejected = false;
        String message = '';

        Test.startTest();
        try {
            insert pair;
        } catch (DmlException e) {
            rejected = true;
            message = e.getMessage();
        }
        Test.stopTest();

        System.assertEquals(true, rejected, 'Two activations for one merchant in one DML must not be allowed to commit');
        System.assert(
            message.contains(ERROR_MULTIPLE_ACTIVE),
            'Rule 1 should report "' + ERROR_MULTIPLE_ACTIVE + '", got: ' + message
        );
        System.assertEquals(
            0,
            [SELECT COUNT() FROM Gateway_Connection__c WHERE Merchant__c = :m.Id],
            'The whole all-or-none DML should have rolled back'
        );
    }

    @isTest
    static void twoActivationsForOneMerchantAreRejectedOnUpdateToo() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c first = PayForceTestDataFactory.gateway(m, false);
        Gateway_Connection__c second = PayForceTestDataFactory.gateway(m, false);

        first.Is_Active__c = true;
        second.Is_Active__c = true;

        Boolean rejected = false;
        String message = '';

        Test.startTest();
        try {
            update new List<Gateway_Connection__c>{ first, second };
        } catch (DmlException e) {
            rejected = true;
            message = e.getMessage();
        }
        Test.stopTest();

        System.assertEquals(true, rejected, 'Rule 1 applies to updates as well as inserts');
        System.assert(
            message.contains(ERROR_MULTIPLE_ACTIVE),
            'Rule 1 should report "' + ERROR_MULTIPLE_ACTIVE + '", got: ' + message
        );
        System.assertEquals(
            0,
            [SELECT COUNT() FROM Gateway_Connection__c WHERE Merchant__c = :m.Id AND Is_Active__c = true],
            'Neither connection should have been activated'
        );
    }

    @isTest
    static void twoMerchantsMayEachActivateInTheSameDml() {
        Merchant__c alpha = PayForceTestDataFactory.merchant();
        Merchant__c beta = PayForceTestDataFactory.merchant();

        List<Gateway_Connection__c> pair = new List<Gateway_Connection__c>{
            unsavedConnection(alpha, true, 'Tested'),
            unsavedConnection(beta, true, 'Tested')
        };

        Test.startTest();
        insert pair;
        Test.stopTest();

        System.assertEquals(true, reload(pair[0].Id).Is_Active__c, 'Rule 1 is scoped per merchant, not per DML');
        System.assertEquals(true, reload(pair[1].Id).Is_Active__c, 'The second merchant should be free to activate as well');
        System.assertEquals(true, reload(pair[0].Id).Is_Default__c, 'Each activation should carry its own default flag');
        System.assertEquals(true, reload(pair[1].Id).Is_Default__c, 'Each activation should carry its own default flag');
    }

    // ================================================================ rule 3

    @isTest
    static void activatingADraftConnectionIsRejectedOnInsert() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c draft = unsavedConnection(m, true, 'Draft');

        Boolean rejected = false;
        String message = '';

        Test.startTest();
        try {
            insert draft;
        } catch (DmlException e) {
            rejected = true;
            message = e.getMessage();
        }
        Test.stopTest();

        System.assertEquals(true, rejected, 'A Draft connection must not be insertable in the active state');
        System.assert(
            message.contains(ERROR_STATUS_NOT_READY),
            'Rule 3 should report "' + ERROR_STATUS_NOT_READY + '", got: ' + message
        );
        System.assertEquals(
            0,
            [SELECT COUNT() FROM Gateway_Connection__c WHERE Merchant__c = :m.Id],
            'The rejected row should not have committed'
        );
    }

    @isTest
    static void activatingADraftConnectionIsRejectedOnUpdate() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c connection = PayForceTestDataFactory.gateway(m, false);

        // Dropping back to Draft while switched off is legal - rule 3 only guards the activation.
        connection.Connection_Status__c = 'Draft';
        update connection;
        System.assertEquals('Draft', reload(connection.Id).Connection_Status__c, 'Precondition: the connection is Draft');

        Boolean rejected = false;
        String message = '';

        Test.startTest();
        try {
            connection.Is_Active__c = true;
            update connection;
        } catch (DmlException e) {
            rejected = true;
            message = e.getMessage();
        }
        Test.stopTest();

        System.assertEquals(true, rejected, 'A Draft connection must not be activatable');
        System.assert(
            message.contains(ERROR_STATUS_NOT_READY),
            'Rule 3 should report "' + ERROR_STATUS_NOT_READY + '", got: ' + message
        );
        System.assertEquals(false, reload(connection.Id).Is_Active__c, 'The connection should still be switched off');
    }

    @isTest
    static void activatingAnInactiveConnectionIsRejected() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c retired = unsavedConnection(m, false, 'Inactive');
        insert retired;

        Boolean rejected = false;
        String message = '';

        Test.startTest();
        try {
            retired.Is_Active__c = true;
            update retired;
        } catch (DmlException e) {
            rejected = true;
            message = e.getMessage();
        }
        Test.stopTest();

        System.assertEquals(true, rejected, 'Status Inactive is not one of the two activatable statuses');
        System.assert(
            message.contains(ERROR_STATUS_NOT_READY),
            'Rule 3 should report "' + ERROR_STATUS_NOT_READY + '", got: ' + message
        );
        System.assertEquals(false, reload(retired.Id).Is_Active__c, 'The connection should still be switched off');
    }

    @isTest
    static void activatingFromStatusActiveIsAllowed() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c connection = unsavedConnection(m, false, 'Active');
        insert connection;

        Test.startTest();
        connection.Is_Active__c = true;
        update connection;
        Test.stopTest();

        Gateway_Connection__c after = reload(connection.Id);
        System.assertEquals(true, after.Is_Active__c, 'Status Active is the second activatable status and must be accepted');
        System.assertEquals(true, after.Is_Default__c, 'The accepted activation should also take the default flag');
    }

    // ================================================================ bulk

    @isTest
    static void bulkInsertOfTwoHundredConnectionsCostsAConstantNumberOfQueries() {
        final Integer MERCHANT_COUNT = 20;
        final Integer PER_MERCHANT = 10;

        // Setup is bulk too: two DML statements for the whole fixture, none inside a loop.
        List<Merchant__c> merchants = new List<Merchant__c>();
        for (Integer i = 0; i < MERCHANT_COUNT; i++) {
            merchants.add(unsavedMerchant());
        }
        insert merchants;

        List<Gateway_Connection__c> incumbentConnections = new List<Gateway_Connection__c>();
        for (Merchant__c m : merchants) {
            incumbentConnections.add(unsavedConnection(m, true, 'Tested'));
        }
        insert incumbentConnections;

        Set<Id> incumbentIds = new Map<Id, Gateway_Connection__c>(incumbentConnections).keySet();
        Set<Id> merchantIds = new Map<Id, Merchant__c>(merchants).keySet();

        // 200 records in one DML: one activation per merchant, nine idle connections behind it.
        List<Gateway_Connection__c> bulkRecords = new List<Gateway_Connection__c>();
        for (Merchant__c m : merchants) {
            bulkRecords.add(unsavedConnection(m, true, 'Tested'));
            for (Integer j = 1; j < PER_MERCHANT; j++) {
                bulkRecords.add(unsavedConnection(m, false, 'Tested'));
            }
        }
        System.assertEquals(200, bulkRecords.size(), 'The bulk case must be exactly 200 records');

        Test.startTest();
        Integer queriesBefore = Limits.getQueries();
        Integer dmlBefore = Limits.getDmlStatements();
        insert bulkRecords;
        Integer queriesUsed = Limits.getQueries() - queriesBefore;
        Integer dmlUsed = Limits.getDmlStatements() - dmlBefore;
        Test.stopTest();

        System.assert(
            queriesUsed <= 2,
            'A 200 record insert spanning 20 merchants must cost a constant number of queries, used ' + queriesUsed
        );
        System.assert(
            dmlUsed <= 2,
            'The insert plus one stand-down update is all the DML this should take, used ' + dmlUsed
        );

        Map<Id, Gateway_Connection__c> incumbents = reloadAll(incumbentIds);
        System.assertEquals(MERCHANT_COUNT, incumbents.size(), 'Every incumbent should still exist');
        for (Gateway_Connection__c incumbent : incumbents.values()) {
            System.assertEquals(false, incumbent.Is_Active__c, 'Every incumbent should have been stood down in the one update');
            System.assertEquals(false, incumbent.Is_Default__c, 'Every incumbent should have lost the default flag');
        }

        System.assertEquals(
            220,
            [SELECT COUNT() FROM Gateway_Connection__c WHERE Merchant__c IN :merchantIds],
            'All 200 new records plus the 20 incumbents should be stored'
        );
        System.assertEquals(
            MERCHANT_COUNT,
            [SELECT COUNT() FROM Gateway_Connection__c WHERE Merchant__c IN :merchantIds AND Is_Active__c = true],
            'Exactly one connection per merchant should be active'
        );
        System.assertEquals(
            MERCHANT_COUNT,
            [SELECT COUNT() FROM Gateway_Connection__c WHERE Merchant__c IN :merchantIds AND Is_Default__c = true],
            'Exactly one connection per merchant should be the default'
        );

        List<AggregateResult> perMerchant = [
            SELECT Merchant__c merchantId, COUNT(Id) liveCount
            FROM Gateway_Connection__c
            WHERE Merchant__c IN :merchantIds AND Is_Active__c = true
            GROUP BY Merchant__c
        ];
        System.assertEquals(MERCHANT_COUNT, perMerchant.size(), 'Every merchant should have kept exactly one live connection');
        for (AggregateResult row : perMerchant) {
            System.assertEquals(1, (Integer) row.get('liveCount'), 'No merchant may hold two active connections');
        }
    }

    // ================================================================ merchant isolation

    @isTest
    static void oneMerchantsActivationDoesNotTouchAnotherMerchant() {
        Merchant__c alpha = PayForceTestDataFactory.merchant();
        Merchant__c beta = PayForceTestDataFactory.merchant();

        Gateway_Connection__c alphaLive = PayForceTestDataFactory.gateway(alpha, true);
        Gateway_Connection__c betaLive = PayForceTestDataFactory.gateway(beta, true);
        Gateway_Connection__c alphaSpare = PayForceTestDataFactory.gateway(alpha, false);

        Test.startTest();
        alphaSpare.Is_Active__c = true;
        update alphaSpare;
        Test.stopTest();

        System.assertEquals(false, reload(alphaLive.Id).Is_Active__c, 'The old connection on the SAME merchant should stand down');
        System.assertEquals(true, reload(alphaSpare.Id).Is_Active__c, 'The promoted connection should be active');

        Gateway_Connection__c betaAfter = reload(betaLive.Id);
        System.assertEquals(true, betaAfter.Is_Active__c, 'Another merchant\'s active connection must not be touched');
        System.assertEquals(true, betaAfter.Is_Default__c, 'Another merchant\'s default flag must not be touched');
    }

    @isTest
    static void anInScopeSiblingIsStoodDownWithoutASecondActivation() {
        // The nasty case: one DML both promotes a connection and edits the merchant's current
        // active connection for an unrelated reason. The stored-record query cannot reach that
        // sibling because it is in the trigger set, so it has to be corrected in memory.
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c live = PayForceTestDataFactory.gateway(m, true);
        Gateway_Connection__c spare = PayForceTestDataFactory.gateway(m, false);

        spare.Is_Active__c = true;
        live.Routing_Priority__c = 9;

        Test.startTest();
        update new List<Gateway_Connection__c>{ spare, live };
        Test.stopTest();

        Gateway_Connection__c liveAfter = reload(live.Id);
        System.assertEquals(false, liveAfter.Is_Active__c, 'A sibling edited in the same DML must still be stood down');
        System.assertEquals(false, liveAfter.Is_Default__c, 'That sibling must lose the default flag as well');
        System.assertEquals(true, reload(spare.Id).Is_Active__c, 'The promoted connection should be active');
        System.assertEquals(
            1,
            [SELECT COUNT() FROM Gateway_Connection__c WHERE Merchant__c = :m.Id AND Is_Active__c = true],
            'The merchant must still hold exactly one active connection'
        );
    }

    // ================================================================ no-op and guard paths

    @isTest
    static void anUnrelatedEditToTheActiveConnectionRunsNoQueries() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c live = PayForceTestDataFactory.gateway(m, true);

        Test.startTest();
        live.Routing_Priority__c = 5;
        Integer queriesBefore = Limits.getQueries();
        update live;
        Integer queriesUsed = Limits.getQueries() - queriesBefore;
        Test.stopTest();

        System.assertEquals(0, queriesUsed, 'A record that stays active must not re-run the stand-down query');
        Gateway_Connection__c after = reload(live.Id);
        System.assertEquals(true, after.Is_Active__c, 'The connection should still be active');
        System.assertEquals(true, after.Is_Default__c, 'The connection should still be the default');
        System.assertEquals(5, after.Routing_Priority__c.intValue(), 'The unrelated edit should have been saved');
    }

    @isTest
    static void handlerToleratesAnEmptyAndANullTriggerSet() {
        Test.startTest();
        Integer queriesBefore = Limits.getQueries();
        GatewayConnectionTriggerHandler.handleBeforeInsert(new List<Gateway_Connection__c>());
        GatewayConnectionTriggerHandler.handleBeforeUpdate(new List<Gateway_Connection__c>(), new Map<Id, Gateway_Connection__c>());
        GatewayConnectionTriggerHandler.handleBeforeInsert(null);
        GatewayConnectionTriggerHandler.handleBeforeUpdate(null, null);
        Integer queriesUsed = Limits.getQueries() - queriesBefore;
        Test.stopTest();

        System.assertEquals(0, queriesUsed, 'An empty or null trigger set must not query anything');
    }

    @isTest
    static void aConnectionWithoutAMerchantStillTakesTheDefaultFlagAndIsSkippedByTheCascade() {
        // Merchant__c is a required master-detail, so the platform rejects a merchantless row before
        // the trigger ever fires. The handler is called directly here to prove it degrades safely
        // rather than throwing a null pointer on the merchant-scoped rules.
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c incumbent = PayForceTestDataFactory.gateway(m, true);

        Gateway_Connection__c orphan = unsavedConnection(m, true, 'Tested');
        orphan.Merchant__c = null;
        Gateway_Connection__c legitimate = unsavedConnection(m, true, 'Tested');

        Test.startTest();
        GatewayConnectionTriggerHandler.handleBeforeInsert(new List<Gateway_Connection__c>{ orphan, legitimate });
        Test.stopTest();

        System.assertEquals(true, orphan.Is_Default__c, 'Rule 4 should still apply to a record with no merchant');
        System.assertEquals(true, legitimate.Is_Default__c, 'The merchant-scoped record should have won the active slot');
        System.assertEquals(true, legitimate.Is_Active__c, 'The merchant-scoped record should still be active');
        System.assertEquals(
            false,
            reload(incumbent.Id).Is_Active__c,
            'The stored incumbent should have been stood down by the cascade'
        );
    }
}