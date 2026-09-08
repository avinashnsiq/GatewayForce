/**
 * PayForceSettlementControllerTest
 * --------------------------------
 * Covers PayForceSettlementController end to end.
 *
 * getSettlements: the unfiltered page, every column of the row wrapper, the newest-payout-first
 * ordering and its tie-break, each of the three status filters and their case-insensitivity, the
 * rejected filter, the page-size clamp, paging through the result set, the page-number clamp, the
 * empty page, and the three-query budget.
 *
 * getSettlementTrend: the zero-fill, the expected and deposited sums per day, the computed variance,
 * the default, the floor and the ninety-day cap, and the single-query budget.
 *
 * reconcileBatch: the Reconciled path, the Mismatch path, the audit row it writes, and its three
 * refusals - a null id, an id of the wrong sObject type, and a batch that no longer exists.
 *
 * THE ASSERTION THAT IS THE POINT OF THIS CLASS
 *   `getSettlementsDerivesTheTransactionCountFromCapturedPaymentsOnly`. Settlement_Batch__c carries
 *   no transaction-count field - every field on the deployed object was read and there is none - so
 *   the count on a row is derived by joining Captured Payment__c to the batch on merchant and day.
 *   That test surrounds the batch it checks with a refunded payment on the same day, an authorised
 *   one on the same day, a captured one for another merchant and a captured one on another day, and
 *   proves each is excluded. A join this implicit is exactly the kind that silently starts counting
 *   the wrong population.
 *
 * Every record comes from PayForceTestDataFactory. Where a fixture needs a value the factory does
 * not take as an argument - a merchant name a test can find, a reconciliation verdict already
 * decided, a payment settled yesterday - the factory-built record is adjusted with a single bulk
 * update rather than hand-rolled, and rather than widening a factory signature every other GatewayForce
 * unit shares.
 */
@isTest
private class PayForceSettlementControllerTest {
    // ---------------------------------------------------------------- the landscape

    private static final String AURORA_NAME = 'Aurora Bakery';
    private static final String BOREALIS_NAME = 'Borealis Books';

    private static final String STATUS_PENDING = 'Pending';
    private static final String STATUS_RECONCILED = 'Reconciled';
    private static final String STATUS_MISMATCH = 'Mismatch';

    private static final Integer TOTAL_BATCHES = 4;

    // Captured payment amounts. Every one is unique so a fixture can be found by its value.
    private static final Decimal AURORA_TODAY_ONE = 110.00;
    private static final Decimal AURORA_TODAY_TWO = 120.00;
    private static final Decimal AURORA_TODAY_THREE = 130.00;
    private static final Decimal AURORA_TODAY_REFUNDED = 140.00;
    private static final Decimal AURORA_TODAY_AUTHORIZED = 150.00;
    private static final Decimal AURORA_YESTERDAY = 160.00;
    private static final Decimal BOREALIS_TODAY_ONE = 170.00;
    private static final Decimal BOREALIS_TODAY_TWO = 180.00;

    /**
     * Four batches over two merchants and two days, one in each of the three reconciliation states
     * plus a second Pending one, and a spread of payments underneath them.
     *
     * The two batches whose verdict is pre-decided carry amounts that agree with that verdict, so
     * nothing in this landscape is internally inconsistent: a reader can check the fixture by eye.
     */
    @TestSetup
    static void createSettlementLandscape() {
        Merchant__c aurora = PayForceTestDataFactory.merchant();
        Gateway_Connection__c auroraGateway = PayForceTestDataFactory.gateway(aurora, true);

        Merchant__c borealis = PayForceTestDataFactory.merchant();
        Gateway_Connection__c borealisGateway = PayForceTestDataFactory.gateway(borealis, false);

        // The factory names every merchant "GatewayForce Test Merchant NNN", which makes the two
        // indistinguishable to a row assertion. Renamed with one bulk update.
        update new List<Merchant__c>{
            new Merchant__c(Id = aurora.Id, Name = AURORA_NAME),
            new Merchant__c(Id = borealis.Id, Name = BOREALIS_NAME)
        };

        Date today = Date.today();
        Date yesterday = today.addDays(-1);

        PayForceTestDataFactory.settlementBatch(aurora, today, 300.00, 300.00);
        PayForceTestDataFactory.settlementBatch(aurora, yesterday, 200.00, 150.00);
        Settlement_Batch__c reconciled = PayForceTestDataFactory.settlementBatch(borealis, today, 100.00, 100.00);
        Settlement_Batch__c mismatched = PayForceTestDataFactory.settlementBatch(borealis, yesterday, 50.00, 20.00);

        // The factory always leaves a batch at Pending - deciding a verdict is the job of the code
        // under test, and a fixture that pre-decided it everywhere would make the filter tests prove
        // nothing. Two of the four are advanced here so the status filter has something to filter.
        update new List<Settlement_Batch__c>{
            new Settlement_Batch__c(Id = reconciled.Id, Reconciliation_Status__c = STATUS_RECONCILED),
            new Settlement_Batch__c(Id = mismatched.Id, Reconciliation_Status__c = STATUS_MISMATCH)
        };

        PayForceTestDataFactory.capturedPayment(aurora, auroraGateway, AURORA_TODAY_ONE);
        PayForceTestDataFactory.capturedPayment(aurora, auroraGateway, AURORA_TODAY_TWO);
        PayForceTestDataFactory.capturedPayment(aurora, auroraGateway, AURORA_TODAY_THREE);
        // Refunded carries a Processed_Date__c of today as well, so it is a real "right day, wrong
        // status" case rather than one the date window would have excluded anyway.
        PayForceTestDataFactory.payment(aurora, auroraGateway, AURORA_TODAY_REFUNDED, 'Refunded');
        PayForceTestDataFactory.payment(aurora, auroraGateway, AURORA_TODAY_AUTHORIZED, 'Authorized');
        PayForceTestDataFactory.capturedPayment(borealis, borealisGateway, BOREALIS_TODAY_ONE);
        PayForceTestDataFactory.capturedPayment(borealis, borealisGateway, BOREALIS_TODAY_TWO);

        // Captured, but settled yesterday. The factory stamps Processed_Date__c with System.now() and
        // takes no date argument, so the day is moved with a single-field update.
        Payment__c settledYesterday = PayForceTestDataFactory.capturedPayment(aurora, auroraGateway, AURORA_YESTERDAY);
        update new Payment__c(
            Id = settledYesterday.Id,
            // Noon local: far enough from either midnight that no offset can slide it onto the
            // neighbouring day and quietly break an assertion.
            Processed_Date__c = DateTime.newInstance(yesterday, Time.newInstance(12, 0, 0, 0))
        );
    }

    // ================================================================================
    // getSettlements - the page and the row shape
    // ================================================================================

    @isTest
    static void getSettlementsReturnsEveryBatchOnOneDefaultPage() {
        Test.startTest();
        PayForcePage page = PayForceSettlementController.getSettlements(null, null, null);
        Test.stopTest();

        System.assertEquals(TOTAL_BATCHES, page.totalCount, 'Every batch in the landscape should be counted.');
        System.assertEquals(TOTAL_BATCHES, page.records.size(), 'Four rows fit inside the default page size.');
        System.assertEquals(1, page.pageNumber, 'A null page number is page one.');
        System.assertEquals(25, page.pageSize, 'A null page size is the documented default of 25.');
        System.assertEquals(false, page.hasNext, 'One page holds the whole result set.');
        System.assertEquals(false, page.hasPrevious, 'Page one has nothing before it.');
    }

    @isTest
    static void getSettlementsMapsEveryColumnOfTheRow() {
        Settlement_Batch__c auroraToday = batchFor(AURORA_NAME, Date.today());
        Settlement_Batch__c auroraYesterday = batchFor(AURORA_NAME, Date.today().addDays(-1));

        Test.startTest();
        PayForcePage page = PayForceSettlementController.getSettlements(null, 1, 200);
        Test.stopTest();

        PayForceSettlementController.SettlementRow row = rowFor(page, auroraToday.Id);
        System.assertNotEquals(null, row, 'The batch for Aurora today should be on the page.');
        System.assertEquals(auroraToday.Id, row.id, 'id is the Settlement_Batch__c Id.');
        System.assert(row.name.startsWith('SB-'), 'name is the SB- autonumber, not: ' + row.name);
        System.assertEquals(AURORA_NAME, row.merchantName, 'merchantName comes from Merchant__r.Name.');
        System.assertEquals(Date.today(), row.batchDate, 'batchDate is Batch_Date__c.');
        System.assertEquals('Stripe', row.gateway, 'gateway is the Gateway__c brand picklist.');
        System.assertEquals(300.00, row.expectedAmount, 'expectedAmount is Expected_Amount__c.');
        System.assertEquals(300.00, row.depositedAmount, 'depositedAmount is Deposited_Amount__c.');
        System.assertEquals(0.00, row.variance, 'variance is the deployed Variance__c formula.');
        System.assertEquals(STATUS_PENDING, row.status, 'status is Reconciliation_Status__c.');
        System.assertEquals(3, row.transactionCount, 'Three captured payments settled for Aurora today.');

        PayForceSettlementController.SettlementRow shortPaid = rowFor(page, auroraYesterday.Id);
        System.assertEquals(200.00, shortPaid.expectedAmount, 'expectedAmount is Expected_Amount__c.');
        System.assertEquals(150.00, shortPaid.depositedAmount, 'depositedAmount is Deposited_Amount__c.');
        System.assertEquals(-50.00, shortPaid.variance, 'A short-paid batch has a negative variance.');
        System.assertEquals(1, shortPaid.transactionCount, 'One captured payment settled for Aurora yesterday.');
    }

    @isTest
    static void getSettlementsOrdersTheNewestPayoutFirst() {
        Test.startTest();
        PayForcePage page = PayForceSettlementController.getSettlements(null, 1, 200);
        Test.stopTest();

        List<PayForceSettlementController.SettlementRow> rows = rowsOf(page);
        System.assertEquals(TOTAL_BATCHES, rows.size(), 'All four rows are on this page.');
        System.assertEquals(Date.today(), rows[0].batchDate, 'Todays payouts come first.');
        System.assertEquals(Date.today(), rows[1].batchDate, 'Todays payouts come first.');
        System.assertEquals(Date.today().addDays(-1), rows[2].batchDate, 'Yesterdays payouts follow.');
        System.assertEquals(Date.today().addDays(-1), rows[3].batchDate, 'Yesterdays payouts follow.');
        System.assert(
            rows[0].name.compareTo(rows[1].name) > 0,
            'Same-day rows are tie-broken on the batch number, descending: ' + rows[0].name + ' then ' + rows[1].name
        );
    }

    @isTest
    static void getSettlementsReturnsAnEmptyPageWhenThereAreNoBatches() {
        delete [SELECT Id FROM Settlement_Batch__c];

        Test.startTest();
        PayForcePage page = PayForceSettlementController.getSettlements(null, 3, 25);
        Test.stopTest();

        System.assertEquals(0, page.totalCount, 'Nothing is left to count.');
        System.assertEquals(0, page.records.size(), 'An empty result set is one empty page.');
        System.assertEquals(1, page.pageNumber, 'Page three of an empty list is page one.');
        System.assertEquals(false, page.hasNext, 'There is nowhere to page to.');
        System.assertEquals(false, page.hasPrevious, 'There is nowhere to page back to.');
    }

    // ================================================================================
    // getSettlements - the derived transaction count
    // ================================================================================

    @isTest
    static void getSettlementsDerivesTheTransactionCountFromCapturedPaymentsOnly() {
        Settlement_Batch__c auroraToday = batchFor(AURORA_NAME, Date.today());
        Settlement_Batch__c borealisToday = batchFor(BOREALIS_NAME, Date.today());
        Settlement_Batch__c borealisYesterday = batchFor(BOREALIS_NAME, Date.today().addDays(-1));

        Test.startTest();
        PayForcePage page = PayForceSettlementController.getSettlements(null, 1, 200);
        Test.stopTest();

        System.assertEquals(
            3,
            rowFor(page, auroraToday.Id).transactionCount,
            'Aurora settled three captured payments today. The refunded one and the authorised one on the same day, ' +
            'the captured one on the other merchant and the captured one settled yesterday are all excluded.'
        );
        System.assertEquals(
            2,
            rowFor(page, borealisToday.Id).transactionCount,
            'Borealis settled two captured payments today, and none of Auroras are counted against it.'
        );
        System.assertEquals(
            0,
            rowFor(page, borealisYesterday.Id).transactionCount,
            'Borealis settled nothing yesterday, which is a count of zero rather than a null.'
        );
    }

    // ================================================================================
    // getSettlements - the status filter
    // ================================================================================

    @isTest
    static void getSettlementsFiltersByEachDeployedStatus() {
        Test.startTest();
        PayForcePage pending = PayForceSettlementController.getSettlements(STATUS_PENDING, 1, 25);
        PayForcePage reconciled = PayForceSettlementController.getSettlements(STATUS_RECONCILED, 1, 25);
        PayForcePage mismatched = PayForceSettlementController.getSettlements(STATUS_MISMATCH, 1, 25);
        Test.stopTest();

        System.assertEquals(2, pending.totalCount, 'Two batches are still waiting to be judged.');
        System.assertEquals(1, reconciled.totalCount, 'One batch is reconciled.');
        System.assertEquals(1, mismatched.totalCount, 'One batch is a mismatch.');
        System.assertEquals(
            BOREALIS_NAME,
            rowsOf(reconciled)[0].merchantName,
            'The reconciled batch is the one belonging to Borealis.'
        );
        System.assertEquals(
            STATUS_MISMATCH,
            rowsOf(mismatched)[0].status,
            'Every row returned under a filter carries that status.'
        );
    }

    @isTest
    static void getSettlementsMatchesAStatusFilterCaseInsensitively() {
        Test.startTest();
        PayForcePage page = PayForceSettlementController.getSettlements('  mismatch  ', 1, 25);
        Test.stopTest();

        System.assertEquals(1, page.totalCount, 'A lowercase, padded filter still resolves to the deployed value.');
        System.assertEquals(STATUS_MISMATCH, rowsOf(page)[0].status, 'And it is stored and matched in its own casing.');
    }

    @isTest
    static void getSettlementsRejectsAStatusThatIsNotDeployed() {
        Test.startTest();
        try {
            PayForceSettlementController.getSettlements('Settled', 1, 25);
            System.assert(false, 'A status that is not on the deployed picklist should have been refused.');
        } catch (AuraHandledException e) {
            System.assert(
                e.getMessage().contains('Settled'),
                'The message should quote what was asked for, not: ' + e.getMessage()
            );
            System.assert(
                e.getMessage().contains('Mismatch, Pending, Reconciled'),
                'The message should list the deployed values, not: ' + e.getMessage()
            );
        }
        Test.stopTest();
    }

    // ================================================================================
    // getSettlements - paging
    // ================================================================================

    @isTest
    static void getSettlementsClampsThePageSizeToItsDocumentedRange() {
        Test.startTest();
        PayForcePage tooSmall = PayForceSettlementController.getSettlements(null, 1, 0);
        PayForcePage tooLarge = PayForceSettlementController.getSettlements(null, 1, 5000);
        Test.stopTest();

        System.assertEquals(1, tooSmall.pageSize, 'A page size below one is pulled up to one.');
        System.assertEquals(1, tooSmall.records.size(), 'And the query honours the clamped size.');
        System.assertEquals(true, tooSmall.hasNext, 'Three more batches sit after a one-row page.');
        System.assertEquals(200, tooLarge.pageSize, 'A page size above two hundred is pulled down to two hundred.');
        System.assertEquals(TOTAL_BATCHES, tooLarge.records.size(), 'Everything still fits on one page.');
    }

    @isTest
    static void getSettlementsPagesThroughTheResultSet() {
        Test.startTest();
        PayForcePage first = PayForceSettlementController.getSettlements(null, 1, 2);
        PayForcePage second = PayForceSettlementController.getSettlements(null, 2, 2);
        Test.stopTest();

        System.assertEquals(2, first.records.size(), 'Page one holds two rows.');
        System.assertEquals(true, first.hasNext, 'Two more rows follow page one.');
        System.assertEquals(false, first.hasPrevious, 'Page one has nothing before it.');

        System.assertEquals(2, second.records.size(), 'Page two holds the other two rows.');
        System.assertEquals(false, second.hasNext, 'Page two is the last page.');
        System.assertEquals(true, second.hasPrevious, 'Page two has page one before it.');

        Set<Id> firstIds = new Set<Id>();
        for (PayForceSettlementController.SettlementRow row : rowsOf(first)) {
            firstIds.add(row.id);
        }
        for (PayForceSettlementController.SettlementRow row : rowsOf(second)) {
            System.assertEquals(false, firstIds.contains(row.id), 'No row appears on both pages.');
        }
    }

    @isTest
    static void getSettlementsClampsAPageNumberPastTheEndOfTheResultSet() {
        Test.startTest();
        PayForcePage page = PayForceSettlementController.getSettlements(null, 99, 2);
        Test.stopTest();

        System.assertEquals(2, page.pageNumber, 'Page 99 of a four-row list is clamped to the last populated page.');
        System.assertEquals(2, page.records.size(), 'And that page is served rather than coming back empty.');
        System.assertEquals(false, page.hasNext, 'The last page has nothing after it.');
        System.assertEquals(true, page.hasPrevious, 'The last page has a page before it.');
    }

    @isTest
    static void getSettlementsCostsThreeQueriesWhateverThePage() {
        Test.startTest();
        Integer queriesBefore = Limits.getQueries();
        PayForceSettlementController.getSettlements(null, 1, 200);
        Integer queriesAfter = Limits.getQueries();
        Test.stopTest();

        System.assertEquals(
            3,
            queriesAfter - queriesBefore,
            'One COUNT, one page of rows, and one aggregate for the derived transaction counts.'
        );
    }

    // ================================================================================
    // getSettlementTrend
    // ================================================================================

    @isTest
    static void getSettlementTrendZeroFillsEveryDayOldestFirst() {
        Test.startTest();
        List<PayForceSettlementController.SettlementTrendPoint> points = PayForceSettlementController.getSettlementTrend(
            7
        );
        Test.stopTest();

        System.assertEquals(7, points.size(), 'Seven days asked for is seven points, gaps included.');
        System.assertEquals(Date.today().addDays(-6), points[0].isoDate, 'Oldest first.');
        System.assertEquals(Date.today(), points[6].isoDate, 'Today is the last point.');
        System.assertNotEquals('', points[0].dayLabel, 'Every point carries an axis label.');

        System.assertEquals(0.00, points[0].expectedAmount, 'A day with no batches expects nothing.');
        System.assertEquals(0.00, points[0].depositedAmount, 'A day with no batches received nothing.');
        System.assertEquals(0.00, points[0].variance, 'And so has no variance.');
    }

    @isTest
    static void getSettlementTrendSumsExpectedAgainstDepositedPerDay() {
        Test.startTest();
        List<PayForceSettlementController.SettlementTrendPoint> points = PayForceSettlementController.getSettlementTrend(
            2
        );
        Test.stopTest();

        System.assertEquals(2, points.size(), 'Two days asked for is two points.');

        PayForceSettlementController.SettlementTrendPoint yesterday = points[0];
        System.assertEquals(Date.today().addDays(-1), yesterday.isoDate, 'The first point is yesterday.');
        System.assertEquals(250.00, yesterday.expectedAmount, 'Yesterday expected 200.00 plus 50.00.');
        System.assertEquals(170.00, yesterday.depositedAmount, 'Yesterday received 150.00 plus 20.00.');
        System.assertEquals(-80.00, yesterday.variance, 'Yesterday came up 80.00 short.');

        PayForceSettlementController.SettlementTrendPoint today = points[1];
        System.assertEquals(Date.today(), today.isoDate, 'The second point is today.');
        System.assertEquals(400.00, today.expectedAmount, 'Today expects 300.00 plus 100.00.');
        System.assertEquals(400.00, today.depositedAmount, 'Today received 300.00 plus 100.00.');
        System.assertEquals(0.00, today.variance, 'Today balances.');
    }

    @isTest
    static void getSettlementTrendClampsTheWindowItWasAskedFor() {
        Test.startTest();
        List<PayForceSettlementController.SettlementTrendPoint> byDefault = PayForceSettlementController.getSettlementTrend(
            null
        );
        List<PayForceSettlementController.SettlementTrendPoint> fromZero = PayForceSettlementController.getSettlementTrend(
            0
        );
        List<PayForceSettlementController.SettlementTrendPoint> fromNegative = PayForceSettlementController.getSettlementTrend(
            -5
        );
        List<PayForceSettlementController.SettlementTrendPoint> capped = PayForceSettlementController.getSettlementTrend(
            500
        );
        List<PayForceSettlementController.SettlementTrendPoint> single = PayForceSettlementController.getSettlementTrend(
            1
        );
        Test.stopTest();

        System.assertEquals(30, byDefault.size(), 'A null window is the documented default of 30 days.');
        System.assertEquals(30, fromZero.size(), 'Zero means you decide, which is the default rather than one day.');
        System.assertEquals(30, fromNegative.size(), 'So does a negative.');
        System.assertEquals(90, capped.size(), 'The window is capped at 90 days.');
        System.assertEquals(1, single.size(), 'One day is a legal window and gives one point.');
        System.assertEquals(Date.today(), single[0].isoDate, 'And that point is today.');
    }

    @isTest
    static void getSettlementTrendCostsOneQuery() {
        Test.startTest();
        Integer queriesBefore = Limits.getQueries();
        PayForceSettlementController.getSettlementTrend(90);
        Integer queriesAfter = Limits.getQueries();
        Test.stopTest();

        System.assertEquals(1, queriesAfter - queriesBefore, 'The zero-fill is done in memory, not by querying per day.');
    }

    // ================================================================================
    // reconcileBatch
    // ================================================================================

    @isTest
    static void reconcileBatchReconcilesAMatchingBatchAndReturnsTheRow() {
        Settlement_Batch__c batch = batchFor(AURORA_NAME, Date.today());

        Test.startTest();
        PayForceSettlementController.SettlementRow row = PayForceSettlementController.reconcileBatch(batch.Id);
        Test.stopTest();

        System.assertEquals(STATUS_RECONCILED, row.status, '300.00 expected against 300.00 deposited reconciles.');
        System.assertEquals(batch.Id, row.id, 'The row returned is the batch that was reconciled.');
        System.assertEquals(AURORA_NAME, row.merchantName, 'The row is fully shaped, not a stub.');
        System.assertEquals(0.00, row.variance, 'The variance on a reconciled batch is zero.');
        System.assertEquals(3, row.transactionCount, 'The derived count is on the refreshed row too.');
        System.assertEquals(
            STATUS_RECONCILED,
            storedBatch(batch.Id).Reconciliation_Status__c,
            'The verdict was persisted, not only returned.'
        );
    }

    @isTest
    static void reconcileBatchFlagsAShortPaidBatchAsAMismatch() {
        Settlement_Batch__c batch = batchFor(AURORA_NAME, Date.today().addDays(-1));

        Test.startTest();
        PayForceSettlementController.SettlementRow row = PayForceSettlementController.reconcileBatch(batch.Id);
        Test.stopTest();

        System.assertEquals(STATUS_MISMATCH, row.status, '200.00 expected against 150.00 deposited is a mismatch.');
        System.assertEquals(-50.00, row.variance, 'The row carries the size of the gap.');
        System.assertEquals(
            STATUS_MISMATCH,
            storedBatch(batch.Id).Reconciliation_Status__c,
            'The verdict was persisted.'
        );
    }

    @isTest
    static void reconcileBatchWritesAnAuditRow() {
        Settlement_Batch__c batch = batchFor(AURORA_NAME, Date.today());

        Test.startTest();
        PayForceSettlementController.reconcileBatch(batch.Id);
        Test.stopTest();

        List<Audit_Log__c> entries = [
            SELECT Id, Event_Type__c, Affected_Record__c, Affected_Object__c, Detail__c, Actor_User__c
            FROM Audit_Log__c
            WHERE Affected_Record__c = :String.valueOf(batch.Id)
        ];
        System.assertEquals(1, entries.size(), 'Reconciling a batch writes exactly one audit row.');

        Audit_Log__c entry = entries[0];
        System.assertEquals('Update', entry.Event_Type__c, 'Update is one of the ten deployed audit event types.');
        System.assertEquals('Settlement_Batch__c', entry.Affected_Object__c, 'The audit names the object it touched.');
        System.assertEquals(UserInfo.getUserId(), entry.Actor_User__c, 'The audit records who did it.');
        System.assert(
            entry.Detail__c.contains(batch.Name),
            'The detail should name the batch, not: ' + entry.Detail__c
        );
        System.assert(
            entry.Detail__c.contains(STATUS_RECONCILED),
            'The detail should record the verdict, not: ' + entry.Detail__c
        );
    }

    @isTest
    static void reconcileBatchRejectsANullId() {
        Test.startTest();
        try {
            PayForceSettlementController.reconcileBatch(null);
            System.assert(false, 'A null batch id should have been refused.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'Select a settlement batch before reconciling it.',
                e.getMessage(),
                'The user gets an instruction rather than a stack trace.'
            );
        }
        Test.stopTest();
    }

    @isTest
    static void reconcileBatchRejectsAnIdThatIsNotASettlementBatch() {
        Payment__c payment = [SELECT Id FROM Payment__c LIMIT 1];

        Test.startTest();
        try {
            PayForceSettlementController.reconcileBatch(payment.Id);
            System.assert(false, 'A payment id is not a settlement batch id and should have been refused.');
        } catch (AuraHandledException e) {
            System.assert(
                e.getMessage().containsIgnoreCase('not a settlement batch'),
                'The services own message is surfaced unchanged, not: ' + e.getMessage()
            );
        }
        Test.stopTest();
    }

    @isTest
    static void reconcileBatchRejectsABatchThatNoLongerExists() {
        Settlement_Batch__c batch = batchFor(BOREALIS_NAME, Date.today());
        Id deletedId = batch.Id;
        delete batch;

        Test.startTest();
        try {
            PayForceSettlementController.reconcileBatch(deletedId);
            System.assert(false, 'A deleted batch should have been refused.');
        } catch (AuraHandledException e) {
            System.assert(
                e.getMessage().containsIgnoreCase('no longer exists'),
                'The message covers deletion and no access alike, not: ' + e.getMessage()
            );
        }
        Test.stopTest();
    }

    // ================================================================================
    // HELPERS
    // ================================================================================

    /** The landscape batch for one merchant on one day. */
    private static Settlement_Batch__c batchFor(String merchantName, Date batchDate) {
        return [
            SELECT Id, Name, Batch_Date__c, Expected_Amount__c, Deposited_Amount__c, Reconciliation_Status__c
            FROM Settlement_Batch__c
            WHERE Merchant__r.Name = :merchantName AND Batch_Date__c = :batchDate
            LIMIT 1
        ];
    }

    /** The batch as the database now holds it, for asserting that a verdict was actually written. */
    private static Settlement_Batch__c storedBatch(Id batchId) {
        return [
            SELECT Id, Reconciliation_Status__c, Expected_Amount__c, Deposited_Amount__c, Variance__c
            FROM Settlement_Batch__c
            WHERE Id = :batchId
        ];
    }

    /**
     * PayForcePage types `records` as List<Object> by contract, so every row has to be cast back on
     * the way out. Done in one place rather than at every assertion.
     */
    private static List<PayForceSettlementController.SettlementRow> rowsOf(PayForcePage page) {
        List<PayForceSettlementController.SettlementRow> rows = new List<PayForceSettlementController.SettlementRow>();
        for (Object record : page.records) {
            rows.add((PayForceSettlementController.SettlementRow) record);
        }
        return rows;
    }

    /** The row for one batch, or null when the page does not carry it. */
    private static PayForceSettlementController.SettlementRow rowFor(PayForcePage page, Id batchId) {
        for (PayForceSettlementController.SettlementRow row : rowsOf(page)) {
            if (row.id == batchId) {
                return row;
            }
        }
        return null;
    }
}