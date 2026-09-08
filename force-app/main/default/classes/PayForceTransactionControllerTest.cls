/**
 * PayForceTransactionControllerTest
 * ---------------------------------
 * Covers PayForceTransactionController end to end.
 *
 * getTransactions: the unfiltered page, every column of the row wrapper, each of the three search
 * targets (payment number, gateway transaction token, merchant name) and their case-insensitivity,
 * the status and method filters including a combined query, both rejected-filter branches, the
 * page-size clamp, paging through a result set, the two page-number clamps, and the empty page.
 *
 * getTransactionKpis: all eight figures against a landscape whose statuses and amounts are known.
 *
 * captureAuthorizedPayment: the success path with PayForceGatewayMock, the refusal of a payment that
 * is not Authorized, a null id, an id that resolves to nothing, a merchant with no active gateway
 * connection, a non-2xx decline and a 200-that-is-really-a-decline.
 *
 * THE SECURITY TESTS ARE THE POINT OF THIS CLASS.
 *   `getTransactionsBindsTheSearchTermInsteadOfConcatenatingIt` fires three SOQL injection payloads
 *   at the search box and proves each returns nothing while the same query with no search term
 *   returns every row. If the WHERE clause were ever built by concatenation, the first payload would
 *   return the whole table and that test would fail loudly.
 *   `getTransactionsTreatsALikeWildcardAsALiteralCharacter` proves the LIKE metacharacter escaping:
 *   a typed "%" matches nothing, while a typed "tok_" still matches the literal underscore in every
 *   gateway token.
 *   `captureAuthorizedPaymentSettlesAnAuthorizedPayment` inspects the request the mock received and
 *   proves that only the opaque transaction token travelled - no card number, no CVV, no secret.
 *
 * Every record comes from PayForceTestDataFactory. Where a fixture needs a value the factory does
 * not take as an argument, the factory-built record is adjusted with a single-field update rather
 * than hand-rolled or than widening a signature that every other GatewayForce unit shares.
 */
@isTest
private class PayForceTransactionControllerTest {
    // ---------------------------------------------------------------- the landscape

    /** Amounts double as the lookup key for a fixture: every one of them is unique. */
    private static final Decimal CAPTURED_SMALL = 100.00;
    private static final Decimal CAPTURED_MEDIUM = 200.00;
    private static final Decimal CAPTURED_PAYPAL = 300.00;
    private static final Decimal AUTHORIZED_SMALL = 50.00;
    private static final Decimal AUTHORIZED_MEDIUM = 75.00;
    private static final Decimal FAILED_AMOUNT = 25.00;
    private static final Decimal REFUNDED_AMOUNT = 10.00;
    private static final Decimal UNROUTABLE_AMOUNT = 500.00;

    private static final Integer TOTAL_PAYMENTS = 8;

    private static final String SEARCHABLE_MERCHANT_NAME = 'Zephyr Coffee Roasters';
    private static final String RELATED_RECORD_REFERENCE = 'REF-0000000000012';
    private static final String PAYPAL_METHOD_TYPE = 'PayPal';
    private static final String CREDIT_CARD_METHOD_TYPE = 'Credit Card';

    /**
     * Three shapes of SOQL injection. Each one would widen or break the query if the search term
     * were concatenated into it; behind a bind variable each is nothing but text to match.
     */
    private static final List<String> INJECTION_PAYLOADS = new List<String>{
        '\' OR Name != null OR Name LIKE \'',
        '%\' OR Id != null OR Name LIKE \'%',
        'x\') OR (Name LIKE \'%'
    };

    @TestSetup
    static void createTransactionLandscape() {
        Merchant__c routable = PayForceTestDataFactory.merchant();
        Gateway_Connection__c activeGateway = PayForceTestDataFactory.gateway(routable, true);

        Merchant__c unroutable = PayForceTestDataFactory.merchant();
        Gateway_Connection__c inactiveGateway = PayForceTestDataFactory.gateway(unroutable, false);

        // The factory names every merchant "GatewayForce Test Merchant NNN", which makes the two
        // indistinguishable to a merchant-name search. This one - still a factory record - is
        // renamed with a single-field update so the search test has an unambiguous target.
        update new Merchant__c(Id = unroutable.Id, Name = SEARCHABLE_MERCHANT_NAME);

        PayForceTestDataFactory.capturedPayment(routable, activeGateway, CAPTURED_SMALL);
        PayForceTestDataFactory.capturedPayment(routable, activeGateway, CAPTURED_MEDIUM);
        Payment__c paypalPayment = PayForceTestDataFactory.capturedPayment(routable, activeGateway, CAPTURED_PAYPAL);
        PayForceTestDataFactory.payment(routable, activeGateway, AUTHORIZED_SMALL, 'Authorized');
        PayForceTestDataFactory.payment(routable, activeGateway, AUTHORIZED_MEDIUM, 'Authorized');
        Payment__c failedPayment = PayForceTestDataFactory.payment(routable, activeGateway, FAILED_AMOUNT, 'Failed');
        PayForceTestDataFactory.payment(routable, activeGateway, REFUNDED_AMOUNT, 'Refunded');
        // Authorized, but its merchant has no active gateway connection - the capture path has to
        // refuse this one before it reaches the wire.
        PayForceTestDataFactory.payment(unroutable, inactiveGateway, UNROUTABLE_AMOUNT, 'Authorized');

        // Two single-field adjustments to factory-built rows, batched into one DML statement:
        //   - PayForceTestDataFactory.payment() stamps every payment Credit Card and takes no
        //     method-type argument. The factory is shared by every GatewayForce unit, so the method
        //     filter gets its second value here instead of by widening a signature others depend on.
        //   - Related_Record_Id__c is left null by the factory, and the row wrapper falls back to it
        //     when there is no Source_Record__c to name.
        List<Payment__c> adjustments = new List<Payment__c>{
            new Payment__c(Id = paypalPayment.Id, Payment_Method_Type__c = PAYPAL_METHOD_TYPE),
            new Payment__c(Id = failedPayment.Id, Related_Record_Id__c = RELATED_RECORD_REFERENCE)
        };
        update adjustments;
    }

    // ================================================================================
    // getTransactions - the unfiltered page and the row shape
    // ================================================================================

    @isTest
    static void getTransactionsReturnsEveryPaymentOnOneDefaultPage() {
        Test.startTest();
        PayForcePage page = PayForceTransactionController.getTransactions(null, null, null, null, null);
        Test.stopTest();

        System.assertEquals(TOTAL_PAYMENTS, page.totalCount, 'Every payment in the landscape should be counted.');
        System.assertEquals(TOTAL_PAYMENTS, page.records.size(), 'Eight rows fit inside the default page size.');
        System.assertEquals(1, page.pageNumber, 'A null page number is page one.');
        System.assertEquals(25, page.pageSize, 'A null page size is the documented default of 25.');
        System.assertEquals(false, page.hasNext, 'One page holds the whole result set.');
        System.assertEquals(false, page.hasPrevious, 'Page one has nothing before it.');
    }

    @isTest
    static void getTransactionsMapsEveryColumnOfTheRow() {
        Test.startTest();
        PayForcePage page = PayForceTransactionController.getTransactions(null, null, null, 1, 200);
        Test.stopTest();

        PayForceTransactionController.TransactionRow captured = rowForAmount(page, CAPTURED_PAYPAL);
        System.assertNotEquals(null, captured, 'The 300.00 captured payment should be on the page.');
        System.assertNotEquals(null, captured.id, 'The row carries the payment Id.');
        System.assert(captured.name.startsWith('PAY-'), 'Name is the PAY- autonumber, not: ' + captured.name);
        System.assert(
            captured.merchantName.startsWith('GatewayForce Test Merchant'),
            'merchantName comes from Merchant__r.Name, not: ' + captured.merchantName
        );
        System.assertEquals(CAPTURED_PAYPAL, captured.amount, 'amount is Payment__c.Amount__c.');
        System.assertEquals('USD', captured.currencyCode, 'currencyCode is Payment__c.Currency__c.');
        System.assertEquals('Captured', captured.status, 'status is Payment__c.Status__c.');
        System.assertEquals(PAYPAL_METHOD_TYPE, captured.methodType, 'methodType is Payment_Method_Type__c.');
        System.assertEquals('Other', captured.gatewayName, 'gatewayName prefers Gateway_Connection__r.Gateway_Name__c.');
        System.assert(
            captured.transactionToken.startsWith('tok_'),
            'transactionToken is the opaque gateway token, not: ' + captured.transactionToken
        );
        System.assertNotEquals(null, captured.createdDate, 'createdDate is CreatedDate.');
        System.assertNotEquals(null, captured.capturedDate, 'A captured payment carries Processed_Date__c.');

        PayForceTransactionController.TransactionRow failed = rowForAmount(page, FAILED_AMOUNT);
        System.assertNotEquals(null, failed, 'The 25.00 failed payment should be on the page.');
        System.assertEquals('Failed', failed.status, 'status is Payment__c.Status__c.');
        System.assertEquals(null, failed.capturedDate, 'A failed payment never got a Processed_Date__c.');
        System.assertEquals(
            RELATED_RECORD_REFERENCE,
            failed.relatedReference,
            'relatedReference falls back to Related_Record_Id__c when there is no Source_Record__c.'
        );

        PayForceTransactionController.TransactionRow unrelated = rowForAmount(page, CAPTURED_SMALL);
        System.assertEquals(null, unrelated.relatedReference, 'A payment with no related record has no reference.');
    }

    // ================================================================================
    // getTransactions - search
    // ================================================================================

    @isTest
    static void getTransactionsFindsAPaymentByItsPaymentNumber() {
        Payment__c target = paymentWithAmount(CAPTURED_MEDIUM);

        Test.startTest();
        PayForcePage page = PayForceTransactionController.getTransactions(target.Name, null, null, 1, 25);
        Test.stopTest();

        System.assertEquals(1, page.totalCount, 'A payment number matches exactly one payment.');
        System.assertEquals(target.Id, rowsOf(page)[0].id, 'The matched row is the payment searched for.');
    }

    @isTest
    static void getTransactionsFindsAPaymentByItsGatewayTransactionToken() {
        Payment__c target = paymentWithAmount(AUTHORIZED_MEDIUM);

        Test.startTest();
        PayForcePage page = PayForceTransactionController.getTransactions(
            target.Gateway_Transaction_Token__c,
            null,
            null,
            1,
            25
        );
        Test.stopTest();

        System.assertEquals(1, page.totalCount, 'A gateway transaction token matches exactly one payment.');
        System.assertEquals(target.Id, rowsOf(page)[0].id, 'The matched row is the payment searched for.');
    }

    @isTest
    static void getTransactionsFindsPaymentsByMerchantNameCaseInsensitively() {
        Test.startTest();
        // Lower case on purpose: SOQL LIKE is case-insensitive on text, which is what the contract
        // asks for, and no UPPER() is wrapped round the field to get it.
        PayForcePage page = PayForceTransactionController.getTransactions('zephyr coffee', null, null, 1, 25);
        Test.stopTest();

        System.assertEquals(1, page.totalCount, 'One payment belongs to the renamed merchant.');
        System.assertEquals(
            SEARCHABLE_MERCHANT_NAME,
            rowsOf(page)[0].merchantName,
            'The match came through Merchant__r.Name.'
        );
        System.assertEquals(UNROUTABLE_AMOUNT, rowsOf(page)[0].amount, 'It is that merchant only payment.');
    }

    @isTest
    static void getTransactionsMatchesOnAPartialTermNotJustAWholeValue() {
        Test.startTest();
        PayForcePage page = PayForceTransactionController.getTransactions('PAY-', null, null, 1, 200);
        Test.stopTest();

        System.assertEquals(TOTAL_PAYMENTS, page.totalCount, 'Every payment number starts with the PAY- prefix.');
    }

    @isTest
    static void getTransactionsReturnsAnEmptyPageWhenNothingMatches() {
        Test.startTest();
        PayForcePage page = PayForceTransactionController.getTransactions('no-such-transaction-anywhere', null, null, 4, 25);
        Test.stopTest();

        System.assertEquals(0, page.totalCount, 'Nothing matches that term.');
        System.assertEquals(0, page.records.size(), 'An empty result set is an empty page, never null.');
        System.assertEquals(1, page.pageNumber, 'Page four of an empty result set is clamped back to page one.');
        System.assertEquals(false, page.hasNext, 'There is nowhere to page forward to.');
        System.assertEquals(false, page.hasPrevious, 'There is nowhere to page back to.');
    }

    // ================================================================================
    // getTransactions - the injection guards
    // ================================================================================

    @isTest
    static void getTransactionsBindsTheSearchTermInsteadOfConcatenatingIt() {
        Test.startTest();
        PayForcePage unfiltered = PayForceTransactionController.getTransactions(null, null, null, 1, 200);
        System.assertEquals(TOTAL_PAYMENTS, unfiltered.totalCount, 'The landscape is there to be broken into.');

        for (String payload : INJECTION_PAYLOADS) {
            PayForcePage page = PayForceTransactionController.getTransactions(payload, null, null, 1, 200);
            // Concatenated, the first payload alone would return the whole table. Bound, it is a
            // string of characters that appears in no payment number, token or merchant name.
            System.assertEquals(0, page.totalCount, 'Injection payload leaked rows: ' + payload);
            System.assertEquals(0, page.records.size(), 'Injection payload leaked rows: ' + payload);
        }
        Test.stopTest();
    }

    @isTest
    static void getTransactionsTreatsALikeWildcardAsALiteralCharacter() {
        Test.startTest();
        PayForcePage everything = PayForceTransactionController.getTransactions('%', null, null, 1, 200);
        PayForcePage literalUnderscore = PayForceTransactionController.getTransactions('tok_', null, null, 1, 200);
        Test.stopTest();

        System.assertEquals(
            0,
            everything.totalCount,
            'A typed percent sign is escaped, so it matches a literal percent sign - which nothing has.'
        );
        System.assertEquals(
            TOTAL_PAYMENTS,
            literalUnderscore.totalCount,
            'An escaped underscore still matches the literal underscore in every tok_ token.'
        );
    }

    // ================================================================================
    // getTransactions - filters
    // ================================================================================

    @isTest
    static void getTransactionsFiltersByStatus() {
        Test.startTest();
        PayForcePage captured = PayForceTransactionController.getTransactions(null, 'Captured', null, 1, 200);
        PayForcePage lowerCased = PayForceTransactionController.getTransactions(null, 'captured', null, 1, 200);
        PayForcePage authorized = PayForceTransactionController.getTransactions(null, 'Authorized', null, 1, 200);
        Test.stopTest();

        System.assertEquals(3, captured.totalCount, 'Three payments are Captured.');
        System.assertEquals(3, lowerCased.totalCount, 'A filter value is resolved case-insensitively.');
        System.assertEquals(3, authorized.totalCount, 'Three payments are Authorized.');
        for (PayForceTransactionController.TransactionRow row : rowsOf(captured)) {
            System.assertEquals('Captured', row.status, 'The status filter let a foreign status through.');
        }
    }

    @isTest
    static void getTransactionsFiltersByMethodType() {
        Test.startTest();
        PayForcePage paypal = PayForceTransactionController.getTransactions(null, null, PAYPAL_METHOD_TYPE, 1, 200);
        PayForcePage cards = PayForceTransactionController.getTransactions(null, null, CREDIT_CARD_METHOD_TYPE, 1, 200);
        Test.stopTest();

        System.assertEquals(1, paypal.totalCount, 'One payment was moved onto PayPal.');
        System.assertEquals(CAPTURED_PAYPAL, rowsOf(paypal)[0].amount, 'It is the 300.00 payment.');
        System.assertEquals(TOTAL_PAYMENTS - 1, cards.totalCount, 'The other seven are still Credit Card.');
    }

    @isTest
    static void getTransactionsCombinesSearchStatusAndMethodFilters() {
        Test.startTest();
        PayForcePage matching = PayForceTransactionController.getTransactions(
            'Zephyr',
            'Authorized',
            CREDIT_CARD_METHOD_TYPE,
            1,
            25
        );
        PayForcePage contradictory = PayForceTransactionController.getTransactions(
            'Zephyr',
            'Captured',
            CREDIT_CARD_METHOD_TYPE,
            1,
            25
        );
        Test.stopTest();

        System.assertEquals(1, matching.totalCount, 'All three filters are ANDed and one row satisfies them.');
        System.assertEquals(UNROUTABLE_AMOUNT, rowsOf(matching)[0].amount, 'It is the 500.00 payment.');
        System.assertEquals(0, contradictory.totalCount, 'That merchant has no captured payment.');
    }

    @isTest
    static void getTransactionsRejectsAStatusThatIsNotDeployed() {
        Test.startTest();
        try {
            PayForceTransactionController.getTransactions(null, 'Settled', null, 1, 25);
            System.assert(false, 'An undeployed status filter should have been rejected.');
        } catch (AuraHandledException e) {
            System.assert(
                e.getMessage().contains('is not a valid status filter'),
                'The message should name the filter. Got: ' + e.getMessage()
            );
            System.assert(
                e.getMessage().contains('Captured'),
                'The message should list the deployed values. Got: ' + e.getMessage()
            );
        }
        Test.stopTest();
    }

    @isTest
    static void getTransactionsRejectsAMethodTypeThatIsNotDeployed() {
        Test.startTest();
        try {
            PayForceTransactionController.getTransactions(null, null, 'Cheque', 1, 25);
            System.assert(false, 'An undeployed payment method filter should have been rejected.');
        } catch (AuraHandledException e) {
            System.assert(
                e.getMessage().contains('is not a valid payment method filter'),
                'The message should name the filter. Got: ' + e.getMessage()
            );
            System.assert(
                e.getMessage().contains('Bank Transfer'),
                'The message should list the deployed values. Got: ' + e.getMessage()
            );
        }
        Test.stopTest();
    }

    // ================================================================================
    // getTransactions - paging
    // ================================================================================

    @isTest
    static void getTransactionsClampsPageSizeToTheDocumentedRange() {
        Test.startTest();
        PayForcePage tooLarge = PayForceTransactionController.getTransactions(null, null, null, 1, 5000);
        PayForcePage tooSmall = PayForceTransactionController.getTransactions(null, null, null, 1, 0);
        PayForcePage negative = PayForceTransactionController.getTransactions(null, null, null, 1, -40);
        Test.stopTest();

        System.assertEquals(200, tooLarge.pageSize, 'A page size above the ceiling is clamped to 200.');
        System.assertEquals(TOTAL_PAYMENTS, tooLarge.records.size(), 'A 200-row page holds all eight rows.');
        System.assertEquals(1, tooSmall.pageSize, 'A page size of zero is clamped up to one.');
        System.assertEquals(1, tooSmall.records.size(), 'A one-row page holds one row.');
        System.assertEquals(true, tooSmall.hasNext, 'Seven rows still sit after a one-row first page.');
        System.assertEquals(1, negative.pageSize, 'A negative page size is clamped up to one.');
    }

    @isTest
    static void getTransactionsPagesThroughTheWholeResultSet() {
        Test.startTest();
        PayForcePage first = PayForceTransactionController.getTransactions(null, null, null, 1, 3);
        PayForcePage second = PayForceTransactionController.getTransactions(null, null, null, 2, 3);
        PayForcePage third = PayForceTransactionController.getTransactions(null, null, null, 3, 3);
        Test.stopTest();

        System.assertEquals(3, first.records.size(), 'Page one holds three rows.');
        System.assertEquals(false, first.hasPrevious, 'Page one has nothing before it.');
        System.assertEquals(true, first.hasNext, 'Page one has more after it.');

        System.assertEquals(3, second.records.size(), 'Page two holds three rows.');
        System.assertEquals(true, second.hasPrevious, 'Page two has page one before it.');
        System.assertEquals(true, second.hasNext, 'Page two has page three after it.');

        System.assertEquals(2, third.records.size(), 'The last page is short.');
        System.assertEquals(true, third.hasPrevious, 'The last page has pages before it.');
        System.assertEquals(false, third.hasNext, 'The last page has nothing after it.');

        Set<Id> seen = new Set<Id>();
        for (PayForceTransactionController.TransactionRow row : rowsOf(first)) {
            seen.add(row.id);
        }
        for (PayForceTransactionController.TransactionRow row : rowsOf(second)) {
            seen.add(row.id);
        }
        for (PayForceTransactionController.TransactionRow row : rowsOf(third)) {
            seen.add(row.id);
        }
        System.assertEquals(
            TOTAL_PAYMENTS,
            seen.size(),
            'A stable sort means three pages cover every payment exactly once.'
        );
    }

    @isTest
    static void getTransactionsClampsAPageNumberThatCannotBeServed() {
        Test.startTest();
        PayForcePage pastTheEnd = PayForceTransactionController.getTransactions(null, null, null, 99, 3);
        PayForcePage zero = PayForceTransactionController.getTransactions(null, null, null, 0, 3);
        // Large enough that pageNumber * pageSize overflows a 32-bit Integer. Without the Long
        // arithmetic in the controller this becomes a negative OFFSET and a QueryException.
        PayForcePage overflowing = PayForceTransactionController.getTransactions(null, null, null, 2000000000, 200);
        Test.stopTest();

        System.assertEquals(3, pastTheEnd.pageNumber, 'Page 99 of a three-page result set is clamped to page three.');
        System.assertEquals(2, pastTheEnd.records.size(), 'Page three is the short last page.');
        System.assertEquals(1, zero.pageNumber, 'Page zero is page one.');
        System.assertEquals(3, zero.records.size(), 'Page one holds a full page.');
        System.assertEquals(1, overflowing.pageNumber, 'A page number that would overflow is clamped, not multiplied.');
        System.assertEquals(TOTAL_PAYMENTS, overflowing.records.size(), 'And it serves the only page there is.');
    }

    // ================================================================================
    // getTransactionKpis
    // ================================================================================

    @isTest
    static void getTransactionKpisCountsAndSumsEachHeadlineStatus() {
        Test.startTest();
        PayForceTransactionController.TransactionKpis kpis = PayForceTransactionController.getTransactionKpis();
        Test.stopTest();

        // Decimal amounts are compared with == rather than assertEquals: == compares Decimal values
        // and ignores scale, so an aggregate that comes back as 600.0 rather than 600.00 is still
        // the right answer and does not fail the test for a formatting difference.
        System.assertEquals(3, kpis.capturedCount, 'Three payments are Captured.');
        System.assert(
            kpis.capturedAmount == CAPTURED_SMALL + CAPTURED_MEDIUM + CAPTURED_PAYPAL,
            'Captured amount should be 600.00 but was ' + kpis.capturedAmount
        );
        System.assertEquals(3, kpis.authorizedCount, 'Three payments are Authorized.');
        System.assert(
            kpis.authorizedAmount == AUTHORIZED_SMALL + AUTHORIZED_MEDIUM + UNROUTABLE_AMOUNT,
            'Authorized amount should be 625.00 but was ' + kpis.authorizedAmount
        );
        System.assertEquals(1, kpis.failedCount, 'One payment Failed.');
        System.assert(
            kpis.failedAmount == FAILED_AMOUNT,
            'Failed amount should be 25.00 but was ' + kpis.failedAmount
        );
        System.assertEquals(1, kpis.refundedCount, 'One payment is Refunded.');
        System.assert(
            kpis.refundedAmount == REFUNDED_AMOUNT,
            'Refunded amount should be 10.00 but was ' + kpis.refundedAmount
        );
    }

    @isTest
    static void getTransactionKpisReportsZeroRatherThanNullForAnEmptyState() {
        delete [SELECT Id FROM Payment__c];

        Test.startTest();
        PayForceTransactionController.TransactionKpis kpis = PayForceTransactionController.getTransactionKpis();
        Test.stopTest();

        System.assertEquals(0, kpis.capturedCount, 'No rows means zero, never null.');
        System.assertEquals(0, kpis.authorizedCount, 'No rows means zero, never null.');
        System.assertEquals(0, kpis.failedCount, 'No rows means zero, never null.');
        System.assertEquals(0, kpis.refundedCount, 'No rows means zero, never null.');
        System.assert(kpis.capturedAmount == 0, 'Captured amount should be zero, not ' + kpis.capturedAmount);
        System.assert(kpis.authorizedAmount == 0, 'Authorized amount should be zero, not ' + kpis.authorizedAmount);
        System.assert(kpis.failedAmount == 0, 'Failed amount should be zero, not ' + kpis.failedAmount);
        System.assert(kpis.refundedAmount == 0, 'Refunded amount should be zero, not ' + kpis.refundedAmount);
    }

    // ================================================================================
    // captureAuthorizedPayment
    // ================================================================================

    @isTest
    static void captureAuthorizedPaymentSettlesAnAuthorizedPayment() {
        Payment__c authorized = paymentWithAmount(AUTHORIZED_SMALL);
        System.assertEquals(null, authorized.Processed_Date__c, 'An authorized payment has not settled yet.');

        PayForceGatewayMock mock = new PayForceGatewayMock(
            200,
            '{"captured":true,"transactionId":"txn_capture_9001","code":"succeeded"}'
        );
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceTransactionController.TransactionRow row = PayForceTransactionController.captureAuthorizedPayment(
            authorized.Id
        );
        Test.stopTest();

        System.assertEquals('Captured', row.status, 'The returned row shows the payment as Captured.');
        System.assertNotEquals(null, row.capturedDate, 'The returned row carries the new Processed_Date__c.');
        System.assertEquals(authorized.Id, row.id, 'The returned row is the payment that was captured.');

        Payment__c reloaded = [SELECT Status__c, Processed_Date__c FROM Payment__c WHERE Id = :authorized.Id];
        System.assertEquals('Captured', reloaded.Status__c, 'The payment was written as Captured.');
        System.assertNotEquals(null, reloaded.Processed_Date__c, 'Processed_Date__c was stamped.');

        String auditedRecordId = String.valueOf(authorized.Id);
        List<Audit_Log__c> audits = [
            SELECT Detail__c, Affected_Record__c
            FROM Audit_Log__c
            WHERE Event_Type__c = 'Payment Processed' AND Affected_Record__c = :auditedRecordId
        ];
        System.assertEquals(1, audits.size(), 'A capture writes exactly one audit row.');
        System.assert(
            audits[0].Detail__c.contains(authorized.Gateway_Transaction_Token__c),
            'The audit trail records the opaque gateway token.'
        );

        // The security negative: only the opaque token travelled.
        String sent = mock.lastRequestBody();
        System.assertEquals(1, mock.callCount, 'Exactly one callout was made.');
        System.assert(sent.contains(authorized.Gateway_Transaction_Token__c), 'The capture addresses the held token.');
        System.assert(!sent.containsIgnoreCase('cvv'), 'No CVV may reach the wire. Body: ' + sent);
        System.assert(!sent.containsIgnoreCase('cvc'), 'No CVC may reach the wire. Body: ' + sent);
        System.assert(!sent.containsIgnoreCase('cardnumber'), 'No card number may reach the wire. Body: ' + sent);
        System.assert(!sent.containsIgnoreCase('secret'), 'No gateway secret may reach the wire. Body: ' + sent);
    }

    @isTest
    static void captureAuthorizedPaymentRefusesAPaymentThatIsNotAuthorized() {
        Payment__c alreadyCaptured = paymentWithAmount(CAPTURED_SMALL);

        Test.startTest();
        try {
            PayForceTransactionController.captureAuthorizedPayment(alreadyCaptured.Id);
            System.assert(false, 'A payment that is already Captured cannot be captured again.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'Only an Authorized payment can be captured. This payment is Captured.',
                e.getMessage(),
                'The refusal names the status the payment is actually in.'
            );
        }
        Test.stopTest();
    }

    @isTest
    static void captureAuthorizedPaymentRejectsANullPaymentId() {
        Test.startTest();
        try {
            PayForceTransactionController.captureAuthorizedPayment(null);
            System.assert(false, 'A null payment id cannot be captured.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'Select a payment before capturing it.',
                e.getMessage(),
                'A null id is reported as a missing selection, not as a system failure.'
            );
        }
        Test.stopTest();
    }

    @isTest
    static void captureAuthorizedPaymentRejectsAPaymentThatDoesNotExist() {
        // A syntactically valid Payment__c Id that was never inserted.
        Id missing = Id.valueOf(Payment__c.SObjectType.getDescribe().getKeyPrefix() + '000000000000');

        Test.startTest();
        try {
            PayForceTransactionController.captureAuthorizedPayment(missing);
            System.assert(false, 'A payment that does not exist cannot be captured.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'That payment no longer exists, or you do not have access to it.',
                e.getMessage(),
                'A missing record and a hidden record give the same answer, so neither discloses the other.'
            );
        }
        Test.stopTest();
    }

    @isTest
    static void captureAuthorizedPaymentSurfacesAMerchantWithNoActiveGateway() {
        Payment__c unroutable = paymentWithAmount(UNROUTABLE_AMOUNT);
        System.assertEquals('Authorized', unroutable.Status__c, 'The fixture is Authorized, so the status gate passes.');

        Test.startTest();
        try {
            PayForceTransactionController.captureAuthorizedPayment(unroutable.Id);
            System.assert(false, 'A merchant with no active gateway connection cannot capture.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'No active gateway connection is configured for this merchant.',
                e.getMessage(),
                'The GatewayException message reaches the user unchanged - it is already written for one.'
            );
        }
        Test.stopTest();

        Payment__c reloaded = [SELECT Status__c FROM Payment__c WHERE Id = :unroutable.Id];
        System.assertEquals('Authorized', reloaded.Status__c, 'Nothing was written for a capture that never happened.');
    }

    @isTest
    static void captureAuthorizedPaymentSurfacesAGatewayDecline() {
        Payment__c authorized = paymentWithAmount(AUTHORIZED_MEDIUM);
        Test.setMock(
            HttpCalloutMock.class,
            new PayForceGatewayMock(402, '{"code":"card_declined","message":"The issuer declined the capture."}')
        );

        Test.startTest();
        try {
            PayForceTransactionController.captureAuthorizedPayment(authorized.Id);
            System.assert(false, 'A declined capture must not be reported as a success.');
        } catch (AuraHandledException e) {
            System.assert(
                e.getMessage().startsWith('The gateway did not capture this payment:'),
                'The decline is reported as a decline. Got: ' + e.getMessage()
            );
            System.assert(
                e.getMessage().contains('declined'),
                'The gateway reason is passed through. Got: ' + e.getMessage()
            );
        }
        Test.stopTest();

        Payment__c reloaded = [SELECT Status__c, Processed_Date__c FROM Payment__c WHERE Id = :authorized.Id];
        System.assertEquals('Authorized', reloaded.Status__c, 'A declined capture leaves the payment Authorized.');
        System.assertEquals(null, reloaded.Processed_Date__c, 'A declined capture stamps no settlement date.');
    }

    @isTest
    static void captureAuthorizedPaymentTreatsATwoHundredThatCarriesADeclineAsADecline() {
        Payment__c authorized = paymentWithAmount(AUTHORIZED_MEDIUM);
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, '{"success":false,"code":"do_not_honor"}'));

        Test.startTest();
        try {
            PayForceTransactionController.captureAuthorizedPayment(authorized.Id);
            System.assert(false, 'A 200 carrying a decline is still a decline.');
        } catch (AuraHandledException e) {
            System.assert(
                e.getMessage().startsWith('The gateway did not capture this payment:'),
                'The decline is reported as a decline. Got: ' + e.getMessage()
            );
        }
        Test.stopTest();

        Payment__c reloaded = [SELECT Status__c FROM Payment__c WHERE Id = :authorized.Id];
        System.assertEquals('Authorized', reloaded.Status__c, 'A declined capture leaves the payment Authorized.');
    }

    @isTest
    static void captureAuthorizedPaymentRefusesAPaymentWithNoGatewayToken() {
        Payment__c authorized = paymentWithAmount(AUTHORIZED_SMALL);
        // A payment that never got a token back from the gateway cannot be captured: there is
        // nothing to address the capture to. The guard lives in PayForceGatewayService.
        update new Payment__c(Id = authorized.Id, Gateway_Transaction_Token__c = null);

        Test.startTest();
        try {
            PayForceTransactionController.captureAuthorizedPayment(authorized.Id);
            System.assert(false, 'A payment with no gateway token cannot be captured.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'A gateway transaction token is required to capture a payment.',
                e.getMessage(),
                'The GatewayException message reaches the user unchanged.'
            );
        }
        Test.stopTest();
    }

    // ================================================================================
    // HELPERS
    // ================================================================================

    /** Re-reads a fixture by its unique amount, with the fields the assertions need. */
    private static Payment__c paymentWithAmount(Decimal amount) {
        return [
            SELECT Id, Name, Status__c, Amount__c, Gateway_Transaction_Token__c, Processed_Date__c, Merchant__c
            FROM Payment__c
            WHERE Amount__c = :amount
            LIMIT 1
        ];
    }

    /**
     * PayForcePage types `records` as List<Object> by contract, so every test that reads a row has to
     * cast. Doing it once here keeps the casts out of the assertions.
     */
    private static List<PayForceTransactionController.TransactionRow> rowsOf(PayForcePage page) {
        List<PayForceTransactionController.TransactionRow> rows = new List<PayForceTransactionController.TransactionRow>();
        for (Object record : page.records) {
            rows.add((PayForceTransactionController.TransactionRow) record);
        }
        return rows;
    }

    /** The row for a known fixture amount, or null when the page does not hold it. */
    private static PayForceTransactionController.TransactionRow rowForAmount(PayForcePage page, Decimal amount) {
        for (PayForceTransactionController.TransactionRow row : rowsOf(page)) {
            if (row.amount == amount) {
                return row;
            }
        }
        return null;
    }
}