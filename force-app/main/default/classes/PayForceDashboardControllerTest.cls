/**
 * PayForceDashboardControllerTest
 * -------------------------------
 * Covers PayForceDashboardController - getKpis, getRevenueTrend, getMethodBreakdown and
 * getActivityFeed.
 *
 * Every fixture is built through PayForceTestDataFactory (UNIVERSAL RULE 7). Nothing here
 * hand-rolls an sObject, and no picklist value appears that was not read out of the deployed
 * field metadata - the factory's own PAYMENT_STATUSES / METHOD_TYPES / WEBHOOK_EVENT_TYPES sets
 * are the reference for what is legal.
 *
 * THE ONE PLACE THIS TEST TOUCHES A RECORD DIRECTLY, AND WHY
 *   The factory always stamps Payment_Method_Type__c = 'Credit Card', and getMethodBreakdown
 *   exists precisely to split payments across method types. Rather than editing the shared
 *   factory - which several units are extending in parallel, so an edit here would be a merge
 *   hazard for all of them - the method-type tests build the payments through the factory and
 *   then retype them in ONE bulk update. The value written is always taken from
 *   PayForceTestDataFactory.METHOD_TYPES, so it can still never drift from the deployed
 *   restricted picklist.
 *
 * WHAT IS ACTUALLY WORTH ASSERTING HERE, and is
 *   - the 30-day window really excludes older rows, proved with Test.setCreatedDate rather than
 *     assumed;
 *   - the four-query ceiling on getKpis, asserted against Limits.getQueries() so a fifth query
 *     added later fails the build instead of quietly shipping;
 *   - netVolume subtracts Processed refunds only, because Total_Refunded__c rolls up on that
 *     filter and a Submitted refund is not money that has left;
 *   - the trend really is zero-filled and really is oldest-first - a chart that drops quiet days
 *     draws a straight line across them and misreports the week;
 *   - the trend day cap and the feed item cap, at and past the boundary;
 *   - every iconKey emitted belongs to the five the contract allows;
 *   - the feed merge is a true top-N across three sources, not N/3 from each.
 *
 * DML BUDGET
 *   Each factory call is one DML statement, so the bulk-ish tests are sized to stay well inside
 *   the 150-statement limit: the largest builds 56 records.
 */
@isTest
private class PayForceDashboardControllerTest {
    // ------------------------------------------------------------------ deployed picklist values
    // Mirrored from the factory's own value sets, which were read from objects/<Object>/fields/.
    private static final String STATUS_PENDING = 'Pending';
    private static final String STATUS_AUTHORIZED = 'Authorized';
    private static final String STATUS_CAPTURED = 'Captured';
    private static final String STATUS_FAILED = 'Failed';
    private static final String STATUS_REFUNDED = 'Refunded';
    private static final String STATUS_DISPUTED = 'Disputed';

    private static final String REFUND_SUBMITTED = 'Submitted';
    private static final String REFUND_PROCESSED = 'Processed';

    private static final String METHOD_CREDIT_CARD = 'Credit Card';
    private static final String METHOD_PAYPAL = 'PayPal';
    private static final String METHOD_ACH = 'ACH';
    private static final String METHOD_DEBIT_CARD = 'Debit Card';

    private static final String EVENT_PAYOUT_SETTLED = 'payout.settled';
    private static final String EVENT_CHARGEBACK_CREATED = 'chargeback.created';
    private static final String EVENT_PAYMENT_CAPTURED = 'payment.captured';

    /** Far enough outside the 30-day window that no boundary rounding can pull it back in. */
    private static final Integer WELL_OUTSIDE_WINDOW_DAYS = 45;

    // ------------------------------------------------------------------ shared fixtures

    private static Merchant__c merchant;
    private static Gateway_Connection__c gateway;

    /** Merchant plus an active gateway - the parents every payment fixture needs. */
    private static void setUpTenant() {
        merchant = PayForceTestDataFactory.merchant();
        gateway = PayForceTestDataFactory.gateway(merchant, true);
    }

    /**
     * Retypes already-inserted payments onto a deployed Payment_Method_Type__c value in one
     * update. See the class header for why this is done here rather than in the shared factory.
     */
    private static void retype(Map<String, Payment__c> paymentsByMethodType) {
        List<Payment__c> toUpdate = new List<Payment__c>();
        for (String methodType : paymentsByMethodType.keySet()) {
            // Payment_Method_Type__c is a restricted picklist, so an unlisted value would come
            // back from the platform as INVALID_OR_NULL_FOR_RESTRICTED_PICKLIST with no clue
            // which fixture caused it. Fail here instead, naming the value.
            System.assert(
                PayForceTestDataFactory.METHOD_TYPES.contains(methodType),
                'the fixture asked for "' + methodType + '", which is not a deployed Payment_Method_Type__c value'
            );
            Payment__c p = paymentsByMethodType.get(methodType);
            p.Payment_Method_Type__c = methodType;
            toUpdate.add(p);
        }
        update toUpdate;
    }

    // ==================================================================================
    // getKpis
    // ==================================================================================

    @isTest
    static void getKpisReturnsFullyZeroedFiguresWhenTheOrgHasNoData() {
        Test.startTest();
        PayForceDashboardController.Kpis figures = PayForceDashboardController.getKpis();
        Test.stopTest();

        System.assertNotEquals(null, figures, 'getKpis must always return a wrapper, never null');
        System.assertEquals(0.00, figures.grossVolume, 'no payments means no gross volume');
        System.assertEquals(0.00, figures.netVolume, 'no payments means no net volume');
        System.assertEquals(0, figures.transactionCount, 'no payments means no transactions');
        System.assertEquals(0.00, figures.successRate, 'an empty denominator must give 0.00, not a divide-by-zero');
        System.assertEquals(0.00, figures.refundedAmount, 'no refunds means nothing refunded');
        System.assertEquals(0, figures.refundCount, 'no refunds means no refund count');
        System.assertEquals(0.00, figures.pendingSettlementAmount, 'no batches means nothing pending');
        System.assertEquals(0, figures.disputeCount, 'no chargebacks means no disputes');
    }

    @isTest
    static void getKpisAggregatesVolumeSuccessRefundsSettlementAndDisputes() {
        setUpTenant();

        Payment__c capturedOne = PayForceTestDataFactory.payment(merchant, gateway, 100.00, STATUS_CAPTURED);
        PayForceTestDataFactory.payment(merchant, gateway, 200.00, STATUS_CAPTURED);
        PayForceTestDataFactory.payment(merchant, gateway, 50.00, STATUS_AUTHORIZED);
        PayForceTestDataFactory.payment(merchant, gateway, 75.00, STATUS_FAILED);
        PayForceTestDataFactory.payment(merchant, gateway, 25.00, STATUS_PENDING);

        // Processed, so it feeds Payment__c.Total_Refunded__c and therefore netVolume.
        PayForceTestDataFactory.refund(capturedOne, 30.00, REFUND_PROCESSED);
        PayForceTestDataFactory.settlementBatch(merchant, Date.today(), 500.00, null);
        PayForceTestDataFactory.chargeback(capturedOne, STATUS_PENDING);

        Test.startTest();
        PayForceDashboardController.Kpis figures = PayForceDashboardController.getKpis();
        Test.stopTest();

        System.assertEquals(
            300.00,
            figures.grossVolume,
            'gross volume is the two Captured payments only - an Authorized hold is not settled volume'
        );
        System.assertEquals(270.00, figures.netVolume, 'net volume is 300.00 gross less the 30.00 Processed refund');
        System.assertEquals(5, figures.transactionCount, 'every payment created in the window counts, whatever its status');
        System.assertEquals(
            60.00,
            figures.successRate,
            'three of five payments authorised or better, so the rate is 60.00 percent'
        );
        System.assertEquals(30.00, figures.refundedAmount, 'one Processed refund of 30.00');
        System.assertEquals(1, figures.refundCount, 'one Processed refund');
        System.assertEquals(500.00, figures.pendingSettlementAmount, 'the batch is still at Reconciliation Status Pending');
        System.assertEquals(1, figures.disputeCount, 'one chargeback was filed');
    }

    @isTest
    static void getKpisNetVolumeSubtractsProcessedRefundsOnly() {
        setUpTenant();
        Payment__c captured = PayForceTestDataFactory.capturedPayment(merchant, gateway, 200.00);

        PayForceTestDataFactory.refund(captured, 50.00, REFUND_SUBMITTED);
        PayForceTestDataFactory.refund(captured, 25.00, REFUND_PROCESSED);

        Test.startTest();
        PayForceDashboardController.Kpis figures = PayForceDashboardController.getKpis();
        Test.stopTest();

        System.assertEquals(200.00, figures.grossVolume, 'gross volume is unaffected by refunds');
        System.assertEquals(
            175.00,
            figures.netVolume,
            'only the 25.00 Processed refund has left the business; the 50.00 Submitted one has not'
        );
        System.assertEquals(25.00, figures.refundedAmount, 'refundedAmount counts Processed refunds only');
        System.assertEquals(1, figures.refundCount, 'refundCount counts Processed refunds only');
    }

    @isTest
    static void getKpisIgnoresEverythingOlderThanThirtyDays() {
        setUpTenant();

        // In window.
        PayForceTestDataFactory.capturedPayment(merchant, gateway, 100.00);
        PayForceTestDataFactory.settlementBatch(merchant, Date.today(), 100.00, null);

        // Aged out of the window.
        DateTime aged = System.now().addDays(-WELL_OUTSIDE_WINDOW_DAYS);
        Payment__c oldPayment = PayForceTestDataFactory.capturedPayment(merchant, gateway, 900.00);
        Refund__c oldRefund = PayForceTestDataFactory.refund(oldPayment, 400.00, REFUND_PROCESSED);
        Chargeback__c oldDispute = PayForceTestDataFactory.chargeback(oldPayment, STATUS_PENDING);
        PayForceTestDataFactory.settlementBatch(merchant, Date.today().addDays(-WELL_OUTSIDE_WINDOW_DAYS), 400.00, null);

        Test.setCreatedDate(oldPayment.Id, aged);
        Test.setCreatedDate(oldRefund.Id, aged);
        Test.setCreatedDate(oldDispute.Id, aged);

        Test.startTest();
        PayForceDashboardController.Kpis figures = PayForceDashboardController.getKpis();
        Test.stopTest();

        System.assertEquals(100.00, figures.grossVolume, 'the 900.00 payment is 45 days old and must not be counted');
        System.assertEquals(100.00, figures.netVolume, 'the aged payment and its aged refund both fall outside the window');
        System.assertEquals(1, figures.transactionCount, 'only the in-window payment counts');
        System.assertEquals(0.00, figures.refundedAmount, 'the 400.00 refund is 45 days old');
        System.assertEquals(0, figures.refundCount, 'the aged refund must not be counted');
        System.assertEquals(0, figures.disputeCount, 'the aged chargeback must not be counted');
        System.assertEquals(
            100.00,
            figures.pendingSettlementAmount,
            'settlement is windowed on Batch_Date__c, so the batch dated 45 days ago drops out'
        );
    }

    @isTest
    static void getKpisSuccessRateIsAPercentRoundedToTwoPlaces() {
        setUpTenant();
        PayForceTestDataFactory.payment(merchant, gateway, 100.00, STATUS_CAPTURED);
        PayForceTestDataFactory.payment(merchant, gateway, 100.00, STATUS_FAILED);
        PayForceTestDataFactory.payment(merchant, gateway, 100.00, STATUS_FAILED);

        Test.startTest();
        PayForceDashboardController.Kpis figures = PayForceDashboardController.getKpis();
        Test.stopTest();

        System.assertEquals(3, figures.transactionCount, 'three payments were created');
        System.assertEquals(
            33.33,
            figures.successRate,
            'one success in three is 33.333... percent, which must come back rounded to 33.33'
        );
    }

    @isTest
    static void getKpisCountsRefundedAndDisputedPaymentsAsSettledVolume() {
        setUpTenant();
        PayForceTestDataFactory.payment(merchant, gateway, 100.00, STATUS_REFUNDED);
        PayForceTestDataFactory.payment(merchant, gateway, 60.00, STATUS_DISPUTED);
        PayForceTestDataFactory.payment(merchant, gateway, 40.00, STATUS_AUTHORIZED);

        Test.startTest();
        PayForceDashboardController.Kpis figures = PayForceDashboardController.getKpis();
        Test.stopTest();

        System.assertEquals(
            160.00,
            figures.grossVolume,
            'Refunded and Disputed payments both took the money once, so both are settled volume'
        );
        System.assertEquals(
            100.00,
            figures.successRate,
            'none of the three failed, so every one of them counts towards the success rate'
        );
    }

    @isTest
    static void getKpisUsesNoMoreThanFourQueries() {
        setUpTenant();
        Payment__c captured = PayForceTestDataFactory.capturedPayment(merchant, gateway, 100.00);
        PayForceTestDataFactory.refund(captured, 10.00, REFUND_PROCESSED);
        PayForceTestDataFactory.settlementBatch(merchant, Date.today(), 100.00, null);
        PayForceTestDataFactory.chargeback(captured, STATUS_PENDING);

        Test.startTest();
        Integer before = Limits.getQueries();
        PayForceDashboardController.Kpis figures = PayForceDashboardController.getKpis();
        Integer used = Limits.getQueries() - before;
        Test.stopTest();

        System.assertNotEquals(null, figures, 'the call must still have produced a result');
        System.assert(
            used <= 4,
            'the contract caps getKpis at four SOQL queries for all eight figures, but it used ' + used
        );
    }

    // ==================================================================================
    // getRevenueTrend
    // ==================================================================================

    @isTest
    static void getRevenueTrendZeroFillsDaysWithNoPayments() {
        setUpTenant();
        PayForceTestDataFactory.capturedPayment(merchant, gateway, 120.00);

        Test.startTest();
        List<PayForceDashboardController.TrendPoint> points = PayForceDashboardController.getRevenueTrend(7);
        Test.stopTest();

        System.assertEquals(7, points.size(), 'seven days asked for means seven points, gaps included');

        Integer daysCarryingMoney = 0;
        for (PayForceDashboardController.TrendPoint point : points) {
            System.assertNotEquals(null, point.amount, 'a zero-filled day still carries an amount, never null');
            System.assertNotEquals(null, point.isoDate, 'every point names its day');
            System.assert(String.isNotBlank(point.dayLabel), 'every point carries an axis label');
            if (point.amount > 0) {
                daysCarryingMoney++;
            }
        }

        System.assertEquals(1, daysCarryingMoney, 'only today saw a payment; the other six days are zero-filled');
        System.assertEquals(Date.today(), points[6].isoDate, 'the newest point is today');
        System.assertEquals(120.00, points[6].amount, 'the captured volume for today lands on the newest point');
        System.assertEquals(0.00, points[0].amount, 'the oldest day saw nothing and must read 0.00, not null');
    }

    @isTest
    static void getRevenueTrendIsOldestFirstAndCoversAContiguousRange() {
        Test.startTest();
        List<PayForceDashboardController.TrendPoint> points = PayForceDashboardController.getRevenueTrend(5);
        Test.stopTest();

        System.assertEquals(5, points.size(), 'five days asked for, five points returned');
        System.assertEquals(Date.today().addDays(-4), points[0].isoDate, 'the range ends today, so it starts four days back');
        System.assertEquals(Date.today(), points[4].isoDate, 'oldest first means today is last');

        for (Integer i = 1; i < points.size(); i++) {
            System.assertEquals(
                points[i - 1].isoDate.addDays(1),
                points[i].isoDate,
                'the range must be contiguous with no day skipped at index ' + i
            );
        }
    }

    @isTest
    static void getRevenueTrendCapsTheRequestedDaysAtNinety() {
        Test.startTest();
        List<PayForceDashboardController.TrendPoint> capped = PayForceDashboardController.getRevenueTrend(500);
        List<PayForceDashboardController.TrendPoint> atTheCap = PayForceDashboardController.getRevenueTrend(90);
        List<PayForceDashboardController.TrendPoint> justUnder = PayForceDashboardController.getRevenueTrend(89);
        Test.stopTest();

        System.assertEquals(90, capped.size(), '500 days must be capped at the contract maximum of 90');
        System.assertEquals(90, atTheCap.size(), 'exactly 90 is legal and must not be reduced');
        System.assertEquals(89, justUnder.size(), 'a value below the cap is honoured unchanged');
    }

    @isTest
    static void getRevenueTrendFallsBackToThirtyDaysForNullAndNonPositiveInput() {
        Test.startTest();
        List<PayForceDashboardController.TrendPoint> nullDays = PayForceDashboardController.getRevenueTrend(null);
        List<PayForceDashboardController.TrendPoint> zeroDays = PayForceDashboardController.getRevenueTrend(0);
        List<PayForceDashboardController.TrendPoint> negativeDays = PayForceDashboardController.getRevenueTrend(-12);
        List<PayForceDashboardController.TrendPoint> oneDay = PayForceDashboardController.getRevenueTrend(1);
        Test.stopTest();

        System.assertEquals(30, nullDays.size(), 'a null day count falls back to the documented 30-day default');
        System.assertEquals(30, zeroDays.size(), 'zero days is meaningless, so the default applies');
        System.assertEquals(30, negativeDays.size(), 'a negative day count falls back to the default too');
        System.assertEquals(1, oneDay.size(), 'one day is a legal request and must not be widened');
        System.assertEquals(Date.today(), oneDay[0].isoDate, 'a one-day trend is today');
    }

    @isTest
    static void getRevenueTrendCountsSettledVolumeOnly() {
        setUpTenant();
        PayForceTestDataFactory.payment(merchant, gateway, 100.00, STATUS_CAPTURED);
        PayForceTestDataFactory.payment(merchant, gateway, 500.00, STATUS_AUTHORIZED);
        PayForceTestDataFactory.payment(merchant, gateway, 900.00, STATUS_FAILED);
        PayForceTestDataFactory.payment(merchant, gateway, 700.00, STATUS_PENDING);

        Test.startTest();
        List<PayForceDashboardController.TrendPoint> points = PayForceDashboardController.getRevenueTrend(3);
        Test.stopTest();

        System.assertEquals(
            100.00,
            points[2].amount,
            'only the Captured payment moved money - an Authorized hold, a failure and a pending row must not appear'
        );
    }

    @isTest
    static void getRevenueTrendExcludesPaymentsOutsideTheRequestedRange() {
        setUpTenant();
        Payment__c older = PayForceTestDataFactory.capturedPayment(merchant, gateway, 250.00);
        Test.setCreatedDate(older.Id, System.now().addDays(-10));

        Test.startTest();
        List<PayForceDashboardController.TrendPoint> shortRange = PayForceDashboardController.getRevenueTrend(3);
        List<PayForceDashboardController.TrendPoint> longRange = PayForceDashboardController.getRevenueTrend(30);
        Test.stopTest();

        Decimal shortRangeTotal = 0;
        for (PayForceDashboardController.TrendPoint point : shortRange) {
            shortRangeTotal += point.amount;
        }
        System.assertEquals(0.00, shortRangeTotal, 'a payment from ten days ago is outside a three-day window');

        Decimal longRangeTotal = 0;
        for (PayForceDashboardController.TrendPoint point : longRange) {
            longRangeTotal += point.amount;
        }
        System.assertEquals(250.00, longRangeTotal, 'the same payment is inside a thirty-day window');
    }

    // ==================================================================================
    // getMethodBreakdown
    // ==================================================================================

    @isTest
    static void getMethodBreakdownGroupsByTypeAndSharesByValue() {
        setUpTenant();
        Payment__c card = PayForceTestDataFactory.capturedPayment(merchant, gateway, 300.00);
        Payment__c paypal = PayForceTestDataFactory.capturedPayment(merchant, gateway, 100.00);
        retype(new Map<String, Payment__c>{ METHOD_CREDIT_CARD => card, METHOD_PAYPAL => paypal });

        Test.startTest();
        List<PayForceDashboardController.MethodShare> shares = PayForceDashboardController.getMethodBreakdown();
        Test.stopTest();

        System.assertEquals(2, shares.size(), 'two distinct method types were used');
        System.assertEquals(METHOD_CREDIT_CARD, shares[0].methodType, 'the largest slice by value sorts first');
        System.assertEquals(300.00, shares[0].amount, 'the card slice carries its summed amount');
        System.assertEquals(1, shares[0].transactionCount, 'one card payment');
        System.assertEquals(75.00, shares[0].sharePercent, '300 of 400 is a 75.00 percent share of value');
        System.assertEquals(METHOD_PAYPAL, shares[1].methodType, 'the smaller slice sorts second');
        System.assertEquals(25.00, shares[1].sharePercent, '100 of 400 is a 25.00 percent share of value');

        Decimal totalShare = shares[0].sharePercent + shares[1].sharePercent;
        System.assert(
            Math.abs(totalShare - 100) <= 0.01,
            'the shares must add up to 100 percent within one rounding step, but came to ' + totalShare
        );
    }

    @isTest
    static void getMethodBreakdownCoversCapturedAndAuthorizedPaymentsOnly() {
        setUpTenant();
        Payment__c card = PayForceTestDataFactory.payment(merchant, gateway, 100.00, STATUS_CAPTURED);
        Payment__c paypal = PayForceTestDataFactory.payment(merchant, gateway, 50.00, STATUS_AUTHORIZED);
        Payment__c ach = PayForceTestDataFactory.payment(merchant, gateway, 999.00, STATUS_FAILED);
        Payment__c debit = PayForceTestDataFactory.payment(merchant, gateway, 777.00, STATUS_REFUNDED);
        retype(
            new Map<String, Payment__c>{
                METHOD_CREDIT_CARD => card,
                METHOD_PAYPAL => paypal,
                METHOD_ACH => ach,
                METHOD_DEBIT_CARD => debit
            }
        );

        Test.startTest();
        List<PayForceDashboardController.MethodShare> shares = PayForceDashboardController.getMethodBreakdown();
        Test.stopTest();

        Map<String, PayForceDashboardController.MethodShare> byType = new Map<String, PayForceDashboardController.MethodShare>();
        for (PayForceDashboardController.MethodShare share : shares) {
            byType.put(share.methodType, share);
        }

        System.assertEquals(2, shares.size(), 'only the Captured and the Authorized payment qualify');
        System.assert(byType.containsKey(METHOD_CREDIT_CARD), 'the Captured card payment must appear');
        System.assert(byType.containsKey(METHOD_PAYPAL), 'the Authorized PayPal payment must appear');
        System.assert(!byType.containsKey(METHOD_ACH), 'a Failed payment is not part of the method mix');
        System.assert(!byType.containsKey(METHOD_DEBIT_CARD), 'a Refunded payment is outside the Captured/Authorized filter');
        System.assertEquals(66.67, byType.get(METHOD_CREDIT_CARD).sharePercent, '100 of 150 rounds to a 66.67 percent share');
        System.assertEquals(33.33, byType.get(METHOD_PAYPAL).sharePercent, '50 of 150 rounds to a 33.33 percent share');
    }

    @isTest
    static void getMethodBreakdownLabelsThePaymentsThatCarryNoMethodType() {
        setUpTenant();
        Payment__c untyped = PayForceTestDataFactory.capturedPayment(merchant, gateway, 80.00);
        untyped.Payment_Method_Type__c = null;
        update untyped;

        Test.startTest();
        List<PayForceDashboardController.MethodShare> shares = PayForceDashboardController.getMethodBreakdown();
        Test.stopTest();

        System.assertEquals(1, shares.size(), 'the null method type is a real group, not one to drop');
        System.assertEquals(
            'Unspecified',
            shares[0].methodType,
            'Payment_Method_Type__c is optional on the object, so the blank group needs a label'
        );
        System.assertEquals(80.00, shares[0].amount, 'the unspecified group still carries its money');
        System.assertEquals(100.00, shares[0].sharePercent, 'the only group holds the whole book');
    }

    @isTest
    static void getMethodBreakdownReturnsAnEmptyListWhenThereIsNothingToShow() {
        setUpTenant();
        PayForceTestDataFactory.payment(merchant, gateway, 100.00, STATUS_FAILED);

        Test.startTest();
        List<PayForceDashboardController.MethodShare> shares = PayForceDashboardController.getMethodBreakdown();
        Test.stopTest();

        System.assertNotEquals(null, shares, 'an empty breakdown is an empty list, never null');
        System.assertEquals(0, shares.size(), 'a Failed payment contributes nothing to the method mix');
    }

    // ==================================================================================
    // getActivityFeed
    // ==================================================================================

    @isTest
    static void getActivityFeedMergesAllThreeSourcesNewestFirst() {
        setUpTenant();
        Payment__c payment = PayForceTestDataFactory.capturedPayment(merchant, gateway, 140.00);
        Refund__c refundRecord = PayForceTestDataFactory.refund(payment, 40.00, REFUND_PROCESSED);
        Webhook_Event__c webhookEvent = PayForceTestDataFactory.webhookEvent(payment, null, EVENT_PAYMENT_CAPTURED);

        // Distinct, known stamps so the merge order can be asserted exactly. Records inserted in
        // one transaction otherwise share a CreatedDate and the ordering assertion would be
        // testing the tie-break rather than the merge.
        DateTime now = System.now();
        Test.setCreatedDate(payment.Id, now.addMinutes(-30));
        Test.setCreatedDate(refundRecord.Id, now.addMinutes(-10));
        Test.setCreatedDate(webhookEvent.Id, now.addMinutes(-20));

        Test.startTest();
        List<PayForceDashboardController.ActivityItem> feed = PayForceDashboardController.getActivityFeed(10);
        Test.stopTest();

        System.assertEquals(3, feed.size(), 'one row from each of the three sources');
        System.assertEquals(refundRecord.Id, feed[0].recordId, 'the refund is the newest of the three');
        System.assertEquals(webhookEvent.Id, feed[1].recordId, 'the webhook event sits in the middle');
        System.assertEquals(payment.Id, feed[2].recordId, 'the payment is the oldest of the three');

        for (Integer i = 1; i < feed.size(); i++) {
            System.assert(
                feed[i - 1].occurredAt >= feed[i].occurredAt,
                'the merged feed must be non-increasing in time at index ' + i
            );
        }

        System.assertEquals('refund', feed[0].iconKey, 'a Refund__c row is a refund');
        System.assertEquals('webhook', feed[1].iconKey, 'an ordinary webhook event is a webhook');
        System.assertEquals('payment', feed[2].iconKey, 'a Captured payment is a payment');
        System.assertEquals('refund-' + refundRecord.Id, feed[0].id, 'the feed key is the source prefix plus the record Id');
        System.assertEquals('payment-' + payment.Id, feed[2].id, 'the feed key is distinct from recordId by design');
    }

    @isTest
    static void getActivityFeedCapsAtFiftyItems() {
        setUpTenant();

        List<Payment__c> payments = new List<Payment__c>();
        for (Integer i = 0; i < 18; i++) {
            payments.add(PayForceTestDataFactory.capturedPayment(merchant, gateway, 10.00 + i));
        }
        for (Integer i = 0; i < 18; i++) {
            PayForceTestDataFactory.refund(payments[0], 1.00 + i, REFUND_SUBMITTED);
        }
        for (Integer i = 0; i < 18; i++) {
            PayForceTestDataFactory.webhookEvent(payments[0], null, EVENT_PAYMENT_CAPTURED);
        }

        Test.startTest();
        List<PayForceDashboardController.ActivityItem> capped = PayForceDashboardController.getActivityFeed(500);
        List<PayForceDashboardController.ActivityItem> atTheCap = PayForceDashboardController.getActivityFeed(50);
        Test.stopTest();

        System.assertEquals(50, capped.size(), '54 rows exist but the contract caps the feed at 50');
        System.assertEquals(50, atTheCap.size(), 'exactly 50 is legal and must not be reduced');
    }

    @isTest
    static void getActivityFeedFallsBackToTwentyForNullAndNonPositiveLimits() {
        setUpTenant();
        for (Integer i = 0; i < 25; i++) {
            PayForceTestDataFactory.capturedPayment(merchant, gateway, 5.00 + i);
        }

        Test.startTest();
        List<PayForceDashboardController.ActivityItem> nullLimit = PayForceDashboardController.getActivityFeed(null);
        List<PayForceDashboardController.ActivityItem> zeroLimit = PayForceDashboardController.getActivityFeed(0);
        List<PayForceDashboardController.ActivityItem> oneItem = PayForceDashboardController.getActivityFeed(1);
        Test.stopTest();

        System.assertEquals(20, nullLimit.size(), 'a null limit falls back to the documented default of 20');
        System.assertEquals(20, zeroLimit.size(), 'a zero limit is meaningless, so the default applies');
        System.assertEquals(1, oneItem.size(), 'a limit of one is legal and must be honoured exactly');
    }

    @isTest
    static void getActivityFeedIconKeysAllComeFromTheAllowedSet() {
        setUpTenant();
        Payment__c captured = PayForceTestDataFactory.capturedPayment(merchant, gateway, 100.00);
        Payment__c disputed = PayForceTestDataFactory.payment(merchant, gateway, 60.00, STATUS_DISPUTED);
        PayForceTestDataFactory.refund(captured, 10.00, REFUND_PROCESSED);
        PayForceTestDataFactory.webhookEvent(captured, null, EVENT_PAYOUT_SETTLED);
        PayForceTestDataFactory.webhookEvent(captured, null, EVENT_CHARGEBACK_CREATED);
        PayForceTestDataFactory.webhookEvent(captured, null, EVENT_PAYMENT_CAPTURED);

        Test.startTest();
        List<PayForceDashboardController.ActivityItem> feed = PayForceDashboardController.getActivityFeed(50);
        Test.stopTest();

        System.assertEquals(6, feed.size(), 'two payments, one refund and three webhook events');

        Map<Id, String> iconByRecord = new Map<Id, String>();
        for (PayForceDashboardController.ActivityItem item : feed) {
            System.assert(
                PayForceDashboardController.ALLOWED_ICON_KEYS.contains(item.iconKey),
                'iconKey "' + item.iconKey + '" is not one of the five the contract allows'
            );
            System.assert(String.isNotBlank(item.title), 'every feed item carries a title');
            System.assert(String.isNotBlank(item.subtitle), 'every feed item carries a subtitle');
            System.assertNotEquals(null, item.occurredAt, 'every feed item carries a timestamp');
            iconByRecord.put(item.recordId, item.iconKey);
        }

        System.assertEquals('payment', iconByRecord.get(captured.Id), 'a Captured payment shows the payment icon');
        System.assertEquals('dispute', iconByRecord.get(disputed.Id), 'a Disputed payment shows the dispute icon');
    }

    @isTest
    static void webhookEventTypesRouteOntoTheRightIcons() {
        Test.startTest();
        String settled = PayForceDashboardController.iconForWebhookEvent(EVENT_PAYOUT_SETTLED);
        String chargeback = PayForceDashboardController.iconForWebhookEvent(EVENT_CHARGEBACK_CREATED);
        String ordinary = PayForceDashboardController.iconForWebhookEvent(EVENT_PAYMENT_CAPTURED);
        Test.stopTest();

        System.assertEquals('settlement', settled, 'a settled payout is a settlement, not a generic webhook');
        System.assertEquals('dispute', chargeback, 'a created chargeback is a dispute');
        System.assertEquals('webhook', ordinary, 'anything else stays a plain webhook');

        // Every deployed Webhook_Event__c.Event_Type__c value must map to a legal icon.
        for (String eventType : PayForceTestDataFactory.WEBHOOK_EVENT_TYPES) {
            String icon = PayForceDashboardController.iconForWebhookEvent(eventType);
            System.assert(
                PayForceDashboardController.ALLOWED_ICON_KEYS.contains(icon),
                'deployed event type "' + eventType + '" mapped to the illegal icon key "' + icon + '"'
            );
        }
    }

    @isTest
    static void getActivityFeedSubtitlesCarryStatusMoneyAndParent() {
        setUpTenant();
        Payment__c payment = PayForceTestDataFactory.capturedPayment(merchant, gateway, 140.00);
        Refund__c refundRecord = PayForceTestDataFactory.refund(payment, 40.00, REFUND_PROCESSED);

        Payment__c reloaded = [SELECT Id, Name FROM Payment__c WHERE Id = :payment.Id];

        Test.startTest();
        List<PayForceDashboardController.ActivityItem> feed = PayForceDashboardController.getActivityFeed(10);
        Test.stopTest();

        Map<Id, PayForceDashboardController.ActivityItem> byRecord = new Map<Id, PayForceDashboardController.ActivityItem>();
        for (PayForceDashboardController.ActivityItem item : feed) {
            byRecord.put(item.recordId, item);
        }

        PayForceDashboardController.ActivityItem paymentItem = byRecord.get(payment.Id);
        System.assertNotEquals(null, paymentItem, 'the payment must appear in the feed');
        System.assertEquals('Payment ' + reloaded.Name, paymentItem.title, 'the payment title names the auto-number');
        System.assert(paymentItem.subtitle.contains(STATUS_CAPTURED), 'the payment subtitle leads with its status');
        System.assert(paymentItem.subtitle.contains('USD 140.00'), 'the payment subtitle carries currency and amount');
        System.assert(
            paymentItem.subtitle.contains(merchant.Name),
            'the payment subtitle names the merchant when the Lookup is populated'
        );

        PayForceDashboardController.ActivityItem refundItem = byRecord.get(refundRecord.Id);
        System.assertNotEquals(null, refundItem, 'the refund must appear in the feed');
        System.assert(refundItem.subtitle.contains(REFUND_PROCESSED), 'the refund subtitle leads with its status');
        System.assert(
            refundItem.subtitle.contains('USD 40.00'),
            'a refund has no currency field of its own, so it borrows the parent payment currency'
        );
        System.assert(refundItem.subtitle.contains(reloaded.Name), 'the refund subtitle names the payment it sits against');
    }

    @isTest
    static void getActivityFeedCopesWithAPaymentThatHasNoMerchantOrCurrency() {
        setUpTenant();
        // Merchant__c is a nullable Lookup and Currency__c is an optional picklist, so both of
        // these are states the object genuinely allows and the subtitle builder has to survive.
        Payment__c orphan = PayForceTestDataFactory.payment(null, gateway, 55.00, STATUS_CAPTURED);
        orphan.Currency__c = null;
        update orphan;

        Test.startTest();
        List<PayForceDashboardController.ActivityItem> feed = PayForceDashboardController.getActivityFeed(10);
        Test.stopTest();

        System.assertEquals(1, feed.size(), 'the payment is still a feed item without a merchant');
        System.assert(String.isNotBlank(feed[0].subtitle), 'a missing merchant must not blank out the whole subtitle');
        System.assert(feed[0].subtitle.contains('55.00'), 'the amount survives even with no currency prefix to attach');
        System.assert(!feed[0].subtitle.contains('USD'), 'a null Currency__c must not print a stray currency code');
        System.assertEquals('payment', feed[0].iconKey, 'the icon is unaffected by the missing parents');
    }

    @isTest
    static void getActivityFeedReturnsAnEmptyListWhenThereIsNoActivity() {
        Test.startTest();
        List<PayForceDashboardController.ActivityItem> feed = PayForceDashboardController.getActivityFeed(10);
        Test.stopTest();

        System.assertNotEquals(null, feed, 'an empty feed is an empty list, never null');
        System.assertEquals(0, feed.size(), 'nothing has happened, so nothing is reported');
    }

    // ==================================================================================
    // HELPERS AND BULK BEHAVIOUR
    // ==================================================================================

    @isTest
    static void clampToRangeAppliesTheFallbackRatherThanTheMinimum() {
        Test.startTest();
        Integer nullInput = PayForceDashboardController.clampToRange(null, 1, 90, 30);
        Integer belowMinimum = PayForceDashboardController.clampToRange(-4, 1, 90, 30);
        Integer atMinimum = PayForceDashboardController.clampToRange(1, 1, 90, 30);
        Integer inRange = PayForceDashboardController.clampToRange(45, 1, 90, 30);
        Integer atMaximum = PayForceDashboardController.clampToRange(90, 1, 90, 30);
        Integer aboveMaximum = PayForceDashboardController.clampToRange(91, 1, 90, 30);
        Test.stopTest();

        System.assertEquals(30, nullInput, 'null means "you decide", so the fallback applies');
        System.assertEquals(30, belowMinimum, 'a nonsense value gets the fallback, not a one-day chart');
        System.assertEquals(1, atMinimum, 'a deliberate minimum is honoured');
        System.assertEquals(45, inRange, 'an in-range value passes through untouched');
        System.assertEquals(90, atMaximum, 'the maximum itself is legal');
        System.assertEquals(90, aboveMaximum, 'anything above the maximum is capped at it');
    }

    @isTest
    static void everyDashboardMethodStaysWithinLimitsOnALargerDataSet() {
        setUpTenant();

        List<Payment__c> payments = new List<Payment__c>();
        List<String> statusCycle = new List<String>{ STATUS_CAPTURED, STATUS_AUTHORIZED, STATUS_FAILED, STATUS_REFUNDED };
        // Deliberately three methods against four statuses. Equal-length cycles would correlate
        // perfectly - every Captured row would be a card row - and the breakdown assertion below
        // would prove nothing about grouping.
        List<String> methodCycle = new List<String>{ METHOD_CREDIT_CARD, METHOD_PAYPAL, METHOD_ACH };

        for (Integer i = 0; i < 40; i++) {
            payments.add(
                PayForceTestDataFactory.payment(merchant, gateway, 10.00 + i, statusCycle[Math.mod(i, statusCycle.size())])
            );
        }
        // One bulk update rather than 40 - the point of this test is that the controller is
        // bulk-safe, and a fixture that burned 40 DML statements would prove the opposite.
        for (Integer i = 0; i < payments.size(); i++) {
            payments[i].Payment_Method_Type__c = methodCycle[Math.mod(i, methodCycle.size())];
        }
        update payments;

        PayForceTestDataFactory.refund(payments[0], 5.00, REFUND_PROCESSED);
        PayForceTestDataFactory.settlementBatch(merchant, Date.today(), 1000.00, 999.00);
        PayForceTestDataFactory.chargeback(payments[0], STATUS_PENDING);

        Test.startTest();
        Integer before = Limits.getQueries();
        PayForceDashboardController.Kpis figures = PayForceDashboardController.getKpis();
        List<PayForceDashboardController.TrendPoint> trend = PayForceDashboardController.getRevenueTrend(90);
        List<PayForceDashboardController.MethodShare> shares = PayForceDashboardController.getMethodBreakdown();
        List<PayForceDashboardController.ActivityItem> feed = PayForceDashboardController.getActivityFeed(50);
        Integer used = Limits.getQueries() - before;
        Test.stopTest();

        System.assertEquals(40, figures.transactionCount, 'all forty payments were created inside the window');
        System.assertEquals(90, trend.size(), 'the ninety-day trend is still fully zero-filled at volume');
        System.assertEquals(3, shares.size(), 'three method types appear across the Captured and Authorized rows');
        System.assertEquals(41, feed.size(), 'forty payments plus one refund, with no webhook events in this fixture');
        System.assert(
            used <= 9,
            'the four dashboard methods together must cost at most 4 + 1 + 1 + 3 queries, but used ' + used
        );

        // The ten Captured payments (10, 14 ... 46) and the ten Refunded ones (13, 17 ... 49) are
        // the settled book: 280.00 + 310.00.
        System.assertEquals(590.00, figures.grossVolume, 'gross volume is every Captured and Refunded payment');
        System.assertEquals(585.00, figures.netVolume, 'net volume is gross less the single 5.00 Processed refund');

        Decimal trendTotal = 0;
        for (PayForceDashboardController.TrendPoint point : trend) {
            trendTotal += point.amount;
        }
        System.assertEquals(
            figures.grossVolume,
            trendTotal,
            'the trend and the KPI tile must agree - both are built from the same settled-volume statuses'
        );

        Decimal totalShare = 0;
        Set<String> feedKeys = new Set<String>();
        for (PayForceDashboardController.MethodShare share : shares) {
            totalShare += share.sharePercent;
        }
        for (PayForceDashboardController.ActivityItem item : feed) {
            feedKeys.add(item.id);
        }
        System.assert(
            Math.abs(totalShare - 100) <= 0.05,
            'the method shares must still add up to 100 percent across three groups, but came to ' + totalShare
        );
        System.assertEquals(feed.size(), feedKeys.size(), 'every feed item must carry a unique iterator key');
    }
}