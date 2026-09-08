/**
 * PayForceSettlementServiceTest
 * -----------------------------
 * Covers PayForceSettlementService end to end.
 *
 * reconcile / reconcileAll: the Reconciled verdict, the Mismatch verdict, the two blank-amount
 * cases the deployed Variance__c formula dictates, the two-decimal-place rounding rule pinned at
 * the unit level where Currency(16,2) storage cannot flatten it first, all three refusals, and the
 * bulk guarantees - one query and one update for a whole set, and no update at all when every
 * verdict is already right.
 *
 * buildBatchForDate / buildBatchesForDate: the sum of a day of captured payments, everything the
 * sum has to exclude (another status, another day, another merchant), create versus update, the
 * untouched deposit, the zero batch, the gateway brand copied off the active connection, the stale
 * verdict cleared when the expected amount moves, the duplicate-batch tie-break, the three
 * refusals, and the bulk guarantees - three queries and one insert for five merchants.
 *
 * THE ASSERTIONS THAT ARE THE POINT OF THIS CLASS
 *   `reconcileAllJudgesTheWholeSetInOneQueryAndOneUpdate` and
 *   `buildBatchesForDateServesFiveMerchantsInThreeQueriesAndOneInsert` measure the governor deltas
 *   directly. UNIVERSAL RULE 1 is not a style note here: if either method ever grows a query or a
 *   DML inside its loop, these two fail rather than the org discovering it at scale.
 *   `verdictForComparesAtTwoDecimalPlaces` is the only place the rounding rule can be tested at all,
 *   because both amount fields are deployed as Currency(16,2) and the database rounds a third
 *   decimal away before any record could carry it.
 *
 * Every record comes from PayForceTestDataFactory. Where a fixture needs a value the factory does
 * not take as an argument - a payment settled on a day other than today - the factory-built record
 * is adjusted with a single bulk update rather than hand-rolled, and rather than widening a factory
 * signature every other GatewayForce unit shares.
 */
@isTest
private class PayForceSettlementServiceTest {
    // ---------------------------------------------------------------- the landscape

    private static final String PRIMARY_MERCHANT_NAME = 'Halcyon Hardware';
    private static final String SECONDARY_MERCHANT_NAME = 'Ironwood Interiors';

    /** The brand on the factory gateway, and the value expected on a batch built for that merchant. */
    /*
     * The brand the shared factory puts on a connection. It is Other because Stripe now has a
     * dedicated adapter, and this test is about the batch copying whatever brand it finds, not
     * about any one processor.
     */
    private static final String FACTORY_GATEWAY_BRAND = 'Other';

    private static final String STATUS_PENDING = 'Pending';
    private static final String STATUS_RECONCILED = 'Reconciled';
    private static final String STATUS_MISMATCH = 'Mismatch';

    /**
     * Two merchants: the primary carries an ACTIVE gateway connection, so a batch built for it
     * should pick up the Stripe brand; the secondary carries an inactive one, so a batch built for
     * it should carry no brand at all.
     */
    @TestSetup
    static void createSettlementLandscape() {
        Merchant__c primary = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(primary, true);

        Merchant__c secondary = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(secondary, false);

        // The factory names every merchant "GatewayForce Test Merchant NNN", which makes the two
        // indistinguishable. Renamed with one bulk update so each test can fetch the one it means.
        update new List<Merchant__c>{
            new Merchant__c(Id = primary.Id, Name = PRIMARY_MERCHANT_NAME),
            new Merchant__c(Id = secondary.Id, Name = SECONDARY_MERCHANT_NAME)
        };
    }

    // ================================================================================
    // reconcile - the verdicts
    // ================================================================================

    @isTest
    static void reconcileMarksAMatchingBatchReconciled() {
        Merchant__c merchant = merchantNamed(PRIMARY_MERCHANT_NAME);
        Settlement_Batch__c batch = PayForceTestDataFactory.settlementBatch(merchant, Date.today(), 500.00, 500.00);
        System.assertEquals(STATUS_PENDING, batch.Reconciliation_Status__c, 'The factory builds a Pending batch.');

        Test.startTest();
        Settlement_Batch__c judged = PayForceSettlementService.reconcile(batch.Id);
        Test.stopTest();

        System.assertEquals(
            STATUS_RECONCILED,
            judged.Reconciliation_Status__c,
            'Equal amounts reconcile, and the returned record carries the new verdict without a re-query.'
        );
        System.assertEquals(
            STATUS_RECONCILED,
            batchById(batch.Id).Reconciliation_Status__c,
            'The verdict is persisted, not only applied in memory.'
        );
    }

    @isTest
    static void reconcileMarksADifferingBatchMismatch() {
        Merchant__c merchant = merchantNamed(PRIMARY_MERCHANT_NAME);
        Settlement_Batch__c batch = PayForceTestDataFactory.settlementBatch(merchant, Date.today(), 500.00, 499.99);

        Test.startTest();
        Settlement_Batch__c judged = PayForceSettlementService.reconcile(batch.Id);
        Test.stopTest();

        System.assertEquals(STATUS_MISMATCH, judged.Reconciliation_Status__c, 'A one-cent gap is a mismatch.');

        Settlement_Batch__c stored = batchById(batch.Id);
        System.assertEquals(STATUS_MISMATCH, stored.Reconciliation_Status__c, 'The verdict is persisted.');
        System.assertEquals(
            -0.01,
            stored.Variance__c,
            'The deployed Variance__c formula agrees with the verdict: the payout came up a cent short.'
        );
    }

    @isTest
    static void reconcileTreatsAMissingDepositAsMismatch() {
        Merchant__c merchant = merchantNamed(PRIMARY_MERCHANT_NAME);
        Settlement_Batch__c batch = PayForceTestDataFactory.settlementBatch(merchant, Date.today(), 500.00, null);

        Test.startTest();
        Settlement_Batch__c judged = PayForceSettlementService.reconcile(batch.Id);
        Test.stopTest();

        System.assertEquals(
            STATUS_MISMATCH,
            judged.Reconciliation_Status__c,
            'A blank deposit reads as zero, exactly as the BlankAsZero Variance__c formula does, so 500.00 is still owed.'
        );
    }

    @isTest
    static void reconcileTreatsTwoBlankAmountsAsReconciled() {
        Merchant__c merchant = merchantNamed(PRIMARY_MERCHANT_NAME);
        Settlement_Batch__c batch = PayForceTestDataFactory.settlementBatch(merchant, Date.today(), null, null);

        Test.startTest();
        Settlement_Batch__c judged = PayForceSettlementService.reconcile(batch.Id);
        Test.stopTest();

        System.assertEquals(
            STATUS_RECONCILED,
            judged.Reconciliation_Status__c,
            'Nothing expected and nothing deposited is a consistent batch, and Variance__c is 0.00 on it.'
        );
        System.assertEquals(0.00, batchById(batch.Id).Variance__c, 'Variance__c confirms there is no gap to explain.');
    }

    @isTest
    static void reconcileNeverReturnsABatchToPending() {
        Merchant__c merchant = merchantNamed(PRIMARY_MERCHANT_NAME);
        Settlement_Batch__c matching = PayForceTestDataFactory.settlementBatch(merchant, Date.today(), 25.00, 25.00);
        Settlement_Batch__c differing = PayForceTestDataFactory.settlementBatch(
            merchant,
            Date.today().addDays(-1),
            25.00,
            0.00
        );

        Test.startTest();
        Map<Id, Settlement_Batch__c> judged = PayForceSettlementService.reconcileAll(
            new Set<Id>{ matching.Id, differing.Id }
        );
        Test.stopTest();

        System.assertNotEquals(
            STATUS_PENDING,
            judged.get(matching.Id).Reconciliation_Status__c,
            'Pending means not yet judged; a judged batch never goes back to it.'
        );
        System.assertNotEquals(
            STATUS_PENDING,
            judged.get(differing.Id).Reconciliation_Status__c,
            'Pending means not yet judged; a judged batch never goes back to it.'
        );
    }

    /**
     * The rounding rule, at the only level it can be tested. Expected_Amount__c and
     * Deposited_Amount__c are Currency(16,2), so a third decimal never survives an insert - the
     * database would have rounded these values before any record could carry them.
     */
    @isTest
    static void verdictForComparesAtTwoDecimalPlaces() {
        Test.startTest();
        String bothRoundDown = PayForceSettlementService.verdictFor(500.004, 500.001);
        String theyRoundApart = PayForceSettlementService.verdictFor(500.004, 500.006);
        String blankAgainstZero = PayForceSettlementService.verdictFor(null, 0.00);
        String subCentAgainstBlank = PayForceSettlementService.verdictFor(0.001, null);
        String bothBlank = PayForceSettlementService.verdictFor(null, null);
        Test.stopTest();

        System.assertEquals(
            STATUS_RECONCILED,
            bothRoundDown,
            '500.004 and 500.001 are both 500.00 at two decimal places, so they match.'
        );
        System.assertEquals(
            STATUS_MISMATCH,
            theyRoundApart,
            '500.004 rounds to 500.00 and 500.006 rounds HALF_UP to 500.01, so they do not match.'
        );
        System.assertEquals(STATUS_RECONCILED, blankAgainstZero, 'A blank amount reads as zero.');
        System.assertEquals(STATUS_RECONCILED, subCentAgainstBlank, '0.001 rounds to 0.00, which equals a blank.');
        System.assertEquals(STATUS_RECONCILED, bothBlank, 'Two blanks are equal.');
    }

    // ================================================================================
    // reconcile - the refusals
    // ================================================================================

    @isTest
    static void reconcileRejectsANullBatchId() {
        Test.startTest();
        try {
            PayForceSettlementService.reconcile(null);
            System.assert(false, 'A null batch id should have been refused.');
        } catch (PayForceSettlementService.SettlementException e) {
            System.assert(
                e.getMessage().containsIgnoreCase('required'),
                'The message should say a batch is required, not: ' + e.getMessage()
            );
        }
        Test.stopTest();
    }

    @isTest
    static void reconcileRejectsAnIdThatIsNotASettlementBatch() {
        Merchant__c merchant = merchantNamed(PRIMARY_MERCHANT_NAME);
        Payment__c payment = PayForceTestDataFactory.capturedPayment(merchant, null, 10.00);

        Test.startTest();
        try {
            PayForceSettlementService.reconcile(payment.Id);
            System.assert(false, 'A payment id is not a settlement batch id and should have been refused.');
        } catch (PayForceSettlementService.SettlementException e) {
            System.assert(
                e.getMessage().containsIgnoreCase('not a settlement batch'),
                'The message should name the mistake, not: ' + e.getMessage()
            );
        }
        Test.stopTest();
    }

    @isTest
    static void reconcileRejectsABatchThatNoLongerExists() {
        Merchant__c merchant = merchantNamed(PRIMARY_MERCHANT_NAME);
        Settlement_Batch__c batch = PayForceTestDataFactory.settlementBatch(merchant, Date.today(), 10.00, 10.00);
        Id deletedId = batch.Id;
        delete batch;

        Test.startTest();
        try {
            PayForceSettlementService.reconcile(deletedId);
            System.assert(false, 'A deleted batch should have been refused.');
        } catch (PayForceSettlementService.SettlementException e) {
            System.assert(
                e.getMessage().containsIgnoreCase('no longer exists'),
                'The message should cover both deletion and no access, not: ' + e.getMessage()
            );
        }
        Test.stopTest();
    }

    // ================================================================================
    // reconcileAll - the bulk guarantees
    // ================================================================================

    @isTest
    static void reconcileAllJudgesTheWholeSetInOneQueryAndOneUpdate() {
        Merchant__c merchant = merchantNamed(PRIMARY_MERCHANT_NAME);
        List<Settlement_Batch__c> batches = new List<Settlement_Batch__c>{
            PayForceTestDataFactory.settlementBatch(merchant, Date.today(), 100.00, 100.00),
            PayForceTestDataFactory.settlementBatch(merchant, Date.today().addDays(-1), 200.00, 150.00),
            PayForceTestDataFactory.settlementBatch(merchant, Date.today().addDays(-2), 300.00, null),
            PayForceTestDataFactory.settlementBatch(merchant, Date.today().addDays(-3), null, null),
            PayForceTestDataFactory.settlementBatch(merchant, Date.today().addDays(-4), 0.00, 0.00)
        };
        Set<Id> batchIds = new Map<Id, Settlement_Batch__c>(batches).keySet();

        Test.startTest();
        Integer queriesBefore = Limits.getQueries();
        Integer dmlBefore = Limits.getDmlStatements();
        Map<Id, Settlement_Batch__c> judged = PayForceSettlementService.reconcileAll(batchIds);
        Integer queriesAfter = Limits.getQueries();
        Integer dmlAfter = Limits.getDmlStatements();
        Test.stopTest();

        System.assertEquals(1, queriesAfter - queriesBefore, 'Five batches cost exactly one SOQL query.');
        System.assertEquals(1, dmlAfter - dmlBefore, 'Five batches cost exactly one DML statement.');
        System.assertEquals(5, judged.size(), 'Every batch asked for comes back.');

        System.assertEquals(STATUS_RECONCILED, judged.get(batches[0].Id).Reconciliation_Status__c, '100.00 = 100.00.');
        System.assertEquals(STATUS_MISMATCH, judged.get(batches[1].Id).Reconciliation_Status__c, '200.00 != 150.00.');
        System.assertEquals(
            STATUS_MISMATCH,
            judged.get(batches[2].Id).Reconciliation_Status__c,
            '300.00 against no deposit at all.'
        );
        System.assertEquals(
            STATUS_RECONCILED,
            judged.get(batches[3].Id).Reconciliation_Status__c,
            'Nothing expected, nothing deposited.'
        );
        System.assertEquals(
            STATUS_RECONCILED,
            judged.get(batches[4].Id).Reconciliation_Status__c,
            'An explicit zero on both sides matches.'
        );

        Map<Id, Settlement_Batch__c> stored = new Map<Id, Settlement_Batch__c>(
            [SELECT Id, Reconciliation_Status__c FROM Settlement_Batch__c WHERE Id IN :batchIds]
        );
        for (Id batchId : batchIds) {
            System.assertEquals(
                judged.get(batchId).Reconciliation_Status__c,
                stored.get(batchId).Reconciliation_Status__c,
                'Every verdict in the returned map was actually written.'
            );
        }
    }

    @isTest
    static void reconcileAllSkipsTheUpdateWhenEveryVerdictIsAlreadyRight() {
        Merchant__c merchant = merchantNamed(PRIMARY_MERCHANT_NAME);
        Settlement_Batch__c matching = PayForceTestDataFactory.settlementBatch(merchant, Date.today(), 100.00, 100.00);
        Settlement_Batch__c differing = PayForceTestDataFactory.settlementBatch(
            merchant,
            Date.today().addDays(-1),
            100.00,
            90.00
        );
        Set<Id> batchIds = new Set<Id>{ matching.Id, differing.Id };

        // First pass writes both verdicts.
        PayForceSettlementService.reconcileAll(batchIds);

        Test.startTest();
        Integer dmlBefore = Limits.getDmlStatements();
        Map<Id, Settlement_Batch__c> judged = PayForceSettlementService.reconcileAll(batchIds);
        Integer dmlAfter = Limits.getDmlStatements();
        Test.stopTest();

        System.assertEquals(0, dmlAfter - dmlBefore, 'Re-running over a settled book writes nothing at all.');
        System.assertEquals(
            STATUS_RECONCILED,
            judged.get(matching.Id).Reconciliation_Status__c,
            'The verdict is still reported even though nothing needed writing.'
        );
        System.assertEquals(
            STATUS_MISMATCH,
            judged.get(differing.Id).Reconciliation_Status__c,
            'The verdict is still reported even though nothing needed writing.'
        );
    }

    @isTest
    static void reconcileAllReturnsAnEmptyMapWithoutQueryingForNoIds() {
        Test.startTest();
        Integer queriesBefore = Limits.getQueries();
        Map<Id, Settlement_Batch__c> fromNull = PayForceSettlementService.reconcileAll(null);
        Map<Id, Settlement_Batch__c> fromEmpty = PayForceSettlementService.reconcileAll(new Set<Id>());
        Integer queriesAfter = Limits.getQueries();
        Test.stopTest();

        System.assertEquals(true, fromNull.isEmpty(), 'A null set judges nothing.');
        System.assertEquals(true, fromEmpty.isEmpty(), 'An empty set judges nothing.');
        System.assertEquals(0, queriesAfter - queriesBefore, 'Neither call should spend a query.');
    }

    @isTest
    static void reconcileAllOmitsAnIdThatResolvesToNothing() {
        Merchant__c merchant = merchantNamed(PRIMARY_MERCHANT_NAME);
        Settlement_Batch__c live = PayForceTestDataFactory.settlementBatch(merchant, Date.today(), 10.00, 10.00);
        Settlement_Batch__c doomed = PayForceTestDataFactory.settlementBatch(
            merchant,
            Date.today().addDays(-1),
            10.00,
            10.00
        );
        Id deletedId = doomed.Id;
        delete doomed;

        Test.startTest();
        Map<Id, Settlement_Batch__c> judged = PayForceSettlementService.reconcileAll(
            new Set<Id>{ live.Id, deletedId }
        );
        Test.stopTest();

        System.assertEquals(1, judged.size(), 'Only the batch that still exists comes back.');
        System.assertEquals(true, judged.containsKey(live.Id), 'The live batch was judged.');
        System.assertEquals(false, judged.containsKey(deletedId), 'The deleted batch is simply absent.');
    }

    // ================================================================================
    // buildBatchForDate - the sum
    // ================================================================================

    @isTest
    static void buildBatchForDateCreatesABatchSummingThatDaysCapturedPayments() {
        Merchant__c merchant = merchantNamed(PRIMARY_MERCHANT_NAME);
        Gateway_Connection__c gateway = activeGatewayFor(merchant.Id);
        PayForceTestDataFactory.capturedPayment(merchant, gateway, 100.00);
        PayForceTestDataFactory.capturedPayment(merchant, gateway, 200.50);
        PayForceTestDataFactory.capturedPayment(merchant, gateway, 49.50);

        Test.startTest();
        Settlement_Batch__c built = PayForceSettlementService.buildBatchForDate(merchant.Id, Date.today());
        Test.stopTest();

        System.assertNotEquals(null, built.Id, 'The batch was inserted, so it carries an Id.');

        Settlement_Batch__c stored = batchById(built.Id);
        System.assertEquals(350.00, stored.Expected_Amount__c, 'Expected_Amount__c is the sum of the days captures.');
        System.assertEquals(Date.today(), stored.Batch_Date__c, 'The batch is dated the day it was built for.');
        System.assertEquals(merchant.Id, stored.Merchant__c, 'The batch hangs off the merchant it was built for.');
        System.assertEquals(STATUS_PENDING, stored.Reconciliation_Status__c, 'A fresh batch has not been judged yet.');
        System.assertEquals(null, stored.Deposited_Amount__c, 'Nothing has been deposited against it yet.');
        System.assertEquals(FACTORY_GATEWAY_BRAND, stored.Gateway__c, 'The brand is copied off the merchants active connection.');
        System.assert(stored.Name.startsWith('SB-'), 'Name is the SB- autonumber, not: ' + stored.Name);
    }

    @isTest
    static void buildBatchForDateIgnoresOtherStatusesOtherDaysAndOtherMerchants() {
        Merchant__c primary = merchantNamed(PRIMARY_MERCHANT_NAME);
        Merchant__c secondary = merchantNamed(SECONDARY_MERCHANT_NAME);
        Gateway_Connection__c gateway = activeGatewayFor(primary.Id);
        Date yesterday = Date.today().addDays(-1);

        PayForceTestDataFactory.capturedPayment(primary, gateway, 100.00);
        // A hold, not settled money, and it carries no Processed_Date__c at all.
        PayForceTestDataFactory.payment(primary, gateway, 999.00, 'Authorized');
        // Captured, but on the other merchant.
        PayForceTestDataFactory.capturedPayment(secondary, null, 555.00);
        // Captured, but settled yesterday.
        Payment__c settledYesterday = PayForceTestDataFactory.capturedPayment(primary, gateway, 777.00);
        settleOn(new List<Payment__c>{ settledYesterday }, yesterday);

        Test.startTest();
        Settlement_Batch__c todaysBatch = PayForceSettlementService.buildBatchForDate(primary.Id, Date.today());
        Settlement_Batch__c yesterdaysBatch = PayForceSettlementService.buildBatchForDate(primary.Id, yesterday);
        Test.stopTest();

        System.assertEquals(
            100.00,
            batchById(todaysBatch.Id).Expected_Amount__c,
            'Only the captured payment settled today for this merchant counts.'
        );
        System.assertEquals(
            777.00,
            batchById(yesterdaysBatch.Id).Expected_Amount__c,
            'The payment settled yesterday lands in yesterdays batch, on Processed_Date__c rather than CreatedDate.'
        );
    }

    @isTest
    static void buildBatchForDateCreatesAZeroBatchWhenNothingWasCaptured() {
        Merchant__c merchant = merchantNamed(PRIMARY_MERCHANT_NAME);

        Test.startTest();
        Settlement_Batch__c built = PayForceSettlementService.buildBatchForDate(merchant.Id, Date.today().addDays(-7));
        Test.stopTest();

        Settlement_Batch__c stored = batchById(built.Id);
        System.assertEquals(0.00, stored.Expected_Amount__c, 'A quiet day is a batch expecting nothing, not no batch.');
        System.assertEquals(STATUS_PENDING, stored.Reconciliation_Status__c, 'It still has to be judged.');
    }

    @isTest
    static void buildBatchForDateLeavesTheGatewayBlankWhenThereIsNoActiveConnection() {
        Merchant__c secondary = merchantNamed(SECONDARY_MERCHANT_NAME);

        Test.startTest();
        Settlement_Batch__c built = PayForceSettlementService.buildBatchForDate(secondary.Id, Date.today());
        Test.stopTest();

        System.assertEquals(
            null,
            batchById(built.Id).Gateway__c,
            'This merchants only connection is inactive, and Gateway__c is optional, so it stays blank.'
        );
    }

    // ================================================================================
    // buildBatchForDate - create versus update
    // ================================================================================

    @isTest
    static void buildBatchForDateUpdatesTheExistingBatchRatherThanCreatingASecond() {
        Merchant__c merchant = merchantNamed(PRIMARY_MERCHANT_NAME);
        Gateway_Connection__c gateway = activeGatewayFor(merchant.Id);
        Settlement_Batch__c existing = PayForceTestDataFactory.settlementBatch(merchant, Date.today(), 10.00, 250.00);
        PayForceTestDataFactory.capturedPayment(merchant, gateway, 250.00);

        Test.startTest();
        Settlement_Batch__c built = PayForceSettlementService.buildBatchForDate(merchant.Id, Date.today());
        Test.stopTest();

        System.assertEquals(existing.Id, built.Id, 'The existing batch for that merchant and date is reused.');

        Settlement_Batch__c stored = batchById(existing.Id);
        System.assertEquals(250.00, stored.Expected_Amount__c, 'The expected amount is rewritten from the payments.');
        System.assertEquals(250.00, stored.Deposited_Amount__c, 'The deposit is the banks side and is never touched.');
        System.assertEquals(
            1,
            [SELECT COUNT() FROM Settlement_Batch__c WHERE Merchant__c = :merchant.Id AND Batch_Date__c = TODAY],
            'No second batch was created for the same merchant and date.'
        );
    }

    @isTest
    static void buildBatchForDateWritesNothingWhenTheExpectedAmountIsUnchanged() {
        Merchant__c merchant = merchantNamed(PRIMARY_MERCHANT_NAME);
        Gateway_Connection__c gateway = activeGatewayFor(merchant.Id);
        PayForceTestDataFactory.settlementBatch(merchant, Date.today(), 100.00, null);
        PayForceTestDataFactory.capturedPayment(merchant, gateway, 100.00);

        Test.startTest();
        Integer dmlBefore = Limits.getDmlStatements();
        PayForceSettlementService.buildBatchForDate(merchant.Id, Date.today());
        Integer dmlAfter = Limits.getDmlStatements();
        Test.stopTest();

        System.assertEquals(0, dmlAfter - dmlBefore, 'Re-running the build over an unchanged day costs no DML.');
    }

    @isTest
    static void buildBatchForDateClearsAStaleVerdictWhenTheExpectedAmountChanges() {
        Merchant__c merchant = merchantNamed(PRIMARY_MERCHANT_NAME);
        Gateway_Connection__c gateway = activeGatewayFor(merchant.Id);
        Settlement_Batch__c existing = PayForceTestDataFactory.settlementBatch(merchant, Date.today(), 10.00, 10.00);
        PayForceSettlementService.reconcile(existing.Id);
        System.assertEquals(
            STATUS_RECONCILED,
            batchById(existing.Id).Reconciliation_Status__c,
            'The batch starts this test already judged.'
        );

        // A late capture lands, so the expected amount the verdict was reached against no longer holds.
        PayForceTestDataFactory.capturedPayment(merchant, gateway, 30.00);

        Test.startTest();
        Settlement_Batch__c rebuilt = PayForceSettlementService.buildBatchForDate(merchant.Id, Date.today());
        Test.stopTest();

        System.assertEquals(
            STATUS_PENDING,
            rebuilt.Reconciliation_Status__c,
            'A verdict reached against an amount that has changed is cleared, in memory as well as in the database.'
        );

        Settlement_Batch__c stored = batchById(existing.Id);
        System.assertEquals(30.00, stored.Expected_Amount__c, 'The new sum was written.');
        System.assertEquals(STATUS_PENDING, stored.Reconciliation_Status__c, 'The stale verdict was cleared.');
        System.assertEquals(10.00, stored.Deposited_Amount__c, 'The deposit is still untouched.');
    }

    @isTest
    static void buildBatchForDateWritesToTheOldestOfTwoBatchesForTheSameDay() {
        Merchant__c merchant = merchantNamed(PRIMARY_MERCHANT_NAME);
        Gateway_Connection__c gateway = activeGatewayFor(merchant.Id);
        // Nothing in the deployed metadata prevents a duplicate, so the tie-break is pinned here.
        Settlement_Batch__c first = PayForceTestDataFactory.settlementBatch(merchant, Date.today(), 10.00, null);
        Settlement_Batch__c second = PayForceTestDataFactory.settlementBatch(merchant, Date.today(), 20.00, null);
        PayForceTestDataFactory.capturedPayment(merchant, gateway, 75.00);

        Test.startTest();
        Settlement_Batch__c built = PayForceSettlementService.buildBatchForDate(merchant.Id, Date.today());
        Test.stopTest();

        System.assertEquals(first.Id, built.Id, 'The oldest batch for the merchant-day is the canonical one.');
        System.assertEquals(75.00, batchById(first.Id).Expected_Amount__c, 'The sum went to the canonical batch.');
        System.assertEquals(20.00, batchById(second.Id).Expected_Amount__c, 'The duplicate was left exactly as it was.');
    }

    // ================================================================================
    // buildBatchForDate - the refusals
    // ================================================================================

    @isTest
    static void buildBatchForDateRejectsAMissingMerchant() {
        Test.startTest();
        try {
            PayForceSettlementService.buildBatchForDate(null, Date.today());
            System.assert(false, 'A null merchant id should have been refused.');
        } catch (PayForceSettlementService.SettlementException e) {
            System.assert(
                e.getMessage().containsIgnoreCase('merchant is required'),
                'The message should name the missing argument, not: ' + e.getMessage()
            );
        }
        Test.stopTest();
    }

    @isTest
    static void buildBatchForDateRejectsAnIdThatIsNotAMerchant() {
        Merchant__c merchant = merchantNamed(PRIMARY_MERCHANT_NAME);
        Payment__c payment = PayForceTestDataFactory.capturedPayment(merchant, null, 10.00);

        Test.startTest();
        try {
            PayForceSettlementService.buildBatchForDate(payment.Id, Date.today());
            System.assert(false, 'A payment id is not a merchant id and should have been refused.');
        } catch (PayForceSettlementService.SettlementException e) {
            System.assert(
                e.getMessage().containsIgnoreCase('not a merchant'),
                'The message should name the mistake, not: ' + e.getMessage()
            );
        }
        Test.stopTest();
    }

    @isTest
    static void buildBatchForDateRejectsAMissingDate() {
        Merchant__c merchant = merchantNamed(PRIMARY_MERCHANT_NAME);

        Test.startTest();
        try {
            PayForceSettlementService.buildBatchForDate(merchant.Id, null);
            System.assert(false, 'A null batch date should have been refused.');
        } catch (PayForceSettlementService.SettlementException e) {
            System.assert(
                e.getMessage().containsIgnoreCase('batch date is required'),
                'The message should name the missing argument, not: ' + e.getMessage()
            );
        }
        Test.stopTest();
    }

    // ================================================================================
    // buildBatchesForDate - the bulk guarantees
    // ================================================================================

    @isTest
    static void buildBatchesForDateServesFiveMerchantsInThreeQueriesAndOneInsert() {
        List<Merchant__c> merchants = new List<Merchant__c>();
        for (Integer i = 0; i < 5; i++) {
            Merchant__c merchant = PayForceTestDataFactory.merchant();
            merchants.add(merchant);
            PayForceTestDataFactory.capturedPayment(merchant, null, 40.00 + i);
        }
        Set<Id> merchantIds = new Map<Id, Merchant__c>(merchants).keySet();

        Test.startTest();
        Integer queriesBefore = Limits.getQueries();
        Integer dmlBefore = Limits.getDmlStatements();
        Map<Id, Settlement_Batch__c> built = PayForceSettlementService.buildBatchesForDate(merchantIds, Date.today());
        Integer queriesAfter = Limits.getQueries();
        Integer dmlAfter = Limits.getDmlStatements();
        Test.stopTest();

        System.assertEquals(
            3,
            queriesAfter - queriesBefore,
            'Five merchants cost three queries: the capture aggregate, the existing batches, and the gateway brands.'
        );
        System.assertEquals(1, dmlAfter - dmlBefore, 'Five new batches are one insert, not five.');
        System.assertEquals(5, built.size(), 'One batch per merchant asked for.');

        Map<Id, Settlement_Batch__c> stored = new Map<Id, Settlement_Batch__c>(
            [
                SELECT Id, Merchant__c, Expected_Amount__c
                FROM Settlement_Batch__c
                WHERE Merchant__c IN :merchantIds AND Batch_Date__c = TODAY
            ]
        );
        System.assertEquals(5, stored.size(), 'Five batches were actually written.');
        for (Integer i = 0; i < merchants.size(); i++) {
            Settlement_Batch__c batch = built.get(merchants[i].Id);
            System.assertNotEquals(null, batch, 'Merchant ' + i + ' should have a batch.');
            System.assertNotEquals(null, batch.Id, 'The inserted Id is populated on the returned record.');
            System.assertEquals(
                (40.00 + i).setScale(2),
                stored.get(batch.Id).Expected_Amount__c,
                'Each merchant got its own captured total, not another merchants.'
            );
        }
    }

    @isTest
    static void buildBatchesForDateReturnsAnEmptyMapWithoutQueryingForNoMerchants() {
        Test.startTest();
        Integer queriesBefore = Limits.getQueries();
        Map<Id, Settlement_Batch__c> fromNull = PayForceSettlementService.buildBatchesForDate(null, Date.today());
        Map<Id, Settlement_Batch__c> fromEmpty = PayForceSettlementService.buildBatchesForDate(
            new Set<Id>(),
            Date.today()
        );
        Integer queriesAfter = Limits.getQueries();
        Test.stopTest();

        System.assertEquals(true, fromNull.isEmpty(), 'A null merchant set builds nothing.');
        System.assertEquals(true, fromEmpty.isEmpty(), 'An empty merchant set builds nothing.');
        System.assertEquals(0, queriesAfter - queriesBefore, 'Neither call should spend a query.');
    }

    @isTest
    static void buildBatchesForDateRejectsAMissingDateEvenWithNoMerchants() {
        Test.startTest();
        try {
            PayForceSettlementService.buildBatchesForDate(new Set<Id>(), null);
            System.assert(false, 'A null batch date is a caller bug whether or not there are merchants.');
        } catch (PayForceSettlementService.SettlementException e) {
            System.assert(
                e.getMessage().containsIgnoreCase('batch date is required'),
                'The message should name the missing argument, not: ' + e.getMessage()
            );
        }
        Test.stopTest();
    }

    // ================================================================================
    // HELPERS
    // ================================================================================

    /** The renamed landscape merchant, fetched by the name @TestSetup gave it. */
    private static Merchant__c merchantNamed(String name) {
        return [SELECT Id, Name FROM Merchant__c WHERE Name = :name LIMIT 1];
    }

    /** The one active connection the landscape gives the primary merchant. */
    private static Gateway_Connection__c activeGatewayFor(Id merchantId) {
        return [
            SELECT Id, Name, Merchant__c, Gateway_Name__c
            FROM Gateway_Connection__c
            WHERE Merchant__c = :merchantId AND Is_Active__c = TRUE
            LIMIT 1
        ];
    }

    /** Every field a settlement assertion reads, including the Variance__c formula. */
    private static Settlement_Batch__c batchById(Id batchId) {
        return [
            SELECT
                Id,
                Name,
                Merchant__c,
                Batch_Date__c,
                Gateway__c,
                Expected_Amount__c,
                Deposited_Amount__c,
                Variance__c,
                Reconciliation_Status__c
            FROM Settlement_Batch__c
            WHERE Id = :batchId
        ];
    }

    /**
     * Moves factory-built payments onto a specific settlement day.
     *
     * PayForceTestDataFactory.capturedPayment stamps Processed_Date__c with System.now() and takes
     * no date argument. Rather than widening a signature every other GatewayForce unit shares, the
     * factory record is adjusted here with one bulk update - never a query or a DML in the loop.
     *
     * Noon local time, deliberately: far enough from either midnight that no rounding or offset can
     * slide the payment onto the neighbouring day and quietly break the assertion.
     */
    private static void settleOn(List<Payment__c> payments, Date day) {
        DateTime middleOfTheDay = DateTime.newInstance(day, Time.newInstance(12, 0, 0, 0));
        List<Payment__c> adjustments = new List<Payment__c>();
        for (Payment__c payment : payments) {
            adjustments.add(new Payment__c(Id = payment.Id, Processed_Date__c = middleOfTheDay));
        }
        update adjustments;
    }
}