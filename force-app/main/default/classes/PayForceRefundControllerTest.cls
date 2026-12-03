/**
 * PayForceRefundControllerTest
 * ----------------------------
 * Covers PayForceRefundController end to end.
 *
 * getRefunds: the unfiltered page, every column of the row wrapper, the approval-threshold formula,
 * the status filter and its case-insensitivity, the rejected-filter branch, each of the search
 * targets, the page-size clamp, paging through a result set, the page-number clamp, and the empty
 * page.
 *
 * THE REFUSALS ARE THE POINT OF THIS CLASS. Every one of them moves money if it fails open:
 *   - a payment that is not Captured cannot be refunded, and the payment is left untouched;
 *   - a null, zero, negative or rounds-to-zero amount is refused;
 *   - an amount over Amount__c - Total_Refunded__c is refused with the exact contract wording,
 *     including the case where a previously Processed refund has already consumed part of the
 *     balance;
 *   - approveRefund and denyRefund accept Submitted and nothing else;
 *   - processRefund accepts Approved and nothing else, which is what stops a refund being processed
 *     twice. `processRefundRefusesARefundThatIsAlreadyProcessed` proves the second call writes
 *     nothing at all, not merely that it complains.
 *
 * `getRefundsBindsTheSearchTermInsteadOfConcatenatingIt` fires three SOQL injection payloads at the
 * search box and proves each returns nothing while the same query with no search term returns every
 * row. If the WHERE clause were ever built by concatenation, the first payload would return the whole
 * table and that test would fail loudly.
 *
 * Every record comes from PayForceTestDataFactory. Where a fixture needs a value the factory does not
 * take as an argument - the merchant name the search test aims at - the factory-built record is
 * adjusted with a single-field update rather than hand-rolled or than widening a signature every
 * other GatewayForce unit shares.
 *
 * THE ROLL-UP IS REAL, NOT SIMULATED. Payment__c.Total_Refunded__c is a roll-up summary of
 * Refund__c.Refund_Amount__c filtered to Status__c = Processed, so the fixtures build it the only way
 * it can be built: by inserting a Processed refund and re-querying the parent. The balance tests
 * therefore exercise the platform's own arithmetic rather than a number this class made up.
 */
@isTest
private class PayForceRefundControllerTest {
    // ---------------------------------------------------------------- the landscape

    /** Payment amounts double as the lookup key for a fixture: every one of them is unique. */
    private static final Decimal FULL_PAYMENT = 500.00;
    private static final Decimal PARTLY_REFUNDED_PAYMENT = 1000.00;
    private static final Decimal LARGE_PAYMENT = 5000.00;
    private static final Decimal AUTHORIZED_PAYMENT = 200.00;

    /** Refund amounts, likewise unique, one per deployed status plus one over the approval threshold. */
    private static final Decimal SUBMITTED_REFUND = 25.00;
    private static final Decimal APPROVED_REFUND = 60.00;
    private static final Decimal DENIED_REFUND = 75.00;
    private static final Decimal PROCESSED_REFUND = 250.00;
    private static final Decimal OVER_THRESHOLD_REFUND = 1500.00;

    private static final Integer TOTAL_REFUNDS = 5;

    /** Balance left on each captured payment once the Processed refunds are taken off. */
    private static final Decimal FULL_PAYMENT_BALANCE = 500.00;
    private static final Decimal PARTLY_REFUNDED_BALANCE = 750.00;

    /** Typed Decimal, not an Integer literal, so an assertion against the roll-up compares like with like. */
    private static final Decimal NOTHING_REFUNDED = 0.00;

    private static final String SEARCHABLE_MERCHANT_NAME = 'Zephyr Coffee Roasters';

    /** The reason code PayForceTestDataFactory stamps on every refund it builds. */
    private static final String FACTORY_REASON_CODE = 'Customer Request';

    /** Alphabetical, the order the refusal lists them in. Refund Failed is a gateway outcome, not a human decision, but it is a filterable status like any other. */
    private static final String EVERY_REFUND_STATUS = 'Approved, Denied, Processed, Refund Failed, Submitted';
    private static final String EVERY_REASON_CODE = 'Customer Request, Duplicate Charge, Fraud, Other, Product Not Received, Product Unacceptable, Service Cancelled';

    /**
     * Three shapes of SOQL injection. Each one would widen or break the query if the search term were
     * concatenated into it; behind a bind variable each is nothing but text to match.
     */
    private static final List<String> INJECTION_PAYLOADS = new List<String>{
        '\' OR Name != null OR Name LIKE \'',
        '%\' OR Id != null OR Name LIKE \'%',
        'x\') OR (Name LIKE \'%'
    };

    @TestSetup
    static void createRefundLandscape() {
        /*
         * Requester__c and Approver__c are lookups to Platform_User__c, not to User, so a refund can
         * only record who raised it when the running user has a mirror row. Without one the
         * controller deliberately leaves the attribution empty rather than refusing the refund, and
         * an assertion that the button's presser is the requester would pass against null on both
         * sides while proving nothing.
         */
        insert new Platform_User__c(Name = 'Refund Test Runner', User__c = UserInfo.getUserId());

        Merchant__c searchable = PayForceTestDataFactory.merchant();
        // Stripe, not the factory's 'Other' default: processRefund now calls the real gateway,
        // and PayForceGatewayService.refund refuses anything that is not wired to Stripe.
        Gateway_Connection__c searchableGateway = PayForceTestDataFactory.gateway(searchable, true, 'Stripe');

        Merchant__c other = PayForceTestDataFactory.merchant();
        Gateway_Connection__c otherGateway = PayForceTestDataFactory.gateway(other, false);

        // The factory names every merchant "GatewayForce Test Merchant NNN", which makes the two
        // indistinguishable to a merchant-name search. This one - still a factory record - is renamed
        // with a single-field update so the search test has an unambiguous target.
        update new Merchant__c(Id = searchable.Id, Name = SEARCHABLE_MERCHANT_NAME);

        // Captured, nothing processed against it yet: the whole 500.00 is refundable.
        Payment__c fullyRefundable = PayForceTestDataFactory.capturedPayment(searchable, searchableGateway, FULL_PAYMENT);
        PayForceTestDataFactory.refund(fullyRefundable, SUBMITTED_REFUND, 'Submitted');
        PayForceTestDataFactory.refund(fullyRefundable, APPROVED_REFUND, 'Approved');
        PayForceTestDataFactory.refund(fullyRefundable, DENIED_REFUND, 'Denied');

        // Captured with 250.00 already Processed, so the roll-up leaves 750.00 refundable. This is the
        // fixture the balance rule is actually tested against.
        Payment__c partlyRefunded = PayForceTestDataFactory.capturedPayment(
            searchable,
            searchableGateway,
            PARTLY_REFUNDED_PAYMENT
        );
        PayForceTestDataFactory.refund(partlyRefunded, PROCESSED_REFUND, 'Processed');

        // Belongs to the other merchant, and its refund is over the 1000.00 approval threshold.
        Payment__c large = PayForceTestDataFactory.capturedPayment(other, otherGateway, LARGE_PAYMENT);
        PayForceTestDataFactory.refund(large, OVER_THRESHOLD_REFUND, 'Submitted');

        // Authorized, never captured: nothing may be refunded against it.
        PayForceTestDataFactory.payment(searchable, searchableGateway, AUTHORIZED_PAYMENT, 'Authorized');
    }

    // ================================================================================
    // getRefunds - the unfiltered page and the row shape
    // ================================================================================

    @isTest
    static void getRefundsReturnsEveryRefundOnOneDefaultPage() {
        Test.startTest();
        PayForcePage page = PayForceRefundController.getRefunds(null, null, null, null);
        Test.stopTest();

        System.assertEquals(TOTAL_REFUNDS, page.totalCount, 'Every refund in the landscape should be counted.');
        System.assertEquals(TOTAL_REFUNDS, page.records.size(), 'Five rows fit inside the default page size.');
        System.assertEquals(1, page.pageNumber, 'A null page number is page one.');
        System.assertEquals(25, page.pageSize, 'A null page size is the documented default of 25.');
        System.assertEquals(false, page.hasNext, 'One page holds the whole result set.');
        System.assertEquals(false, page.hasPrevious, 'Page one has nothing before it.');
    }

    @isTest
    static void getRefundsMapsEveryColumnOfTheRow() {
        Payment__c parent = paymentWithAmount(PARTLY_REFUNDED_PAYMENT);
        Refund__c stored = refundWithAmount(PROCESSED_REFUND);

        Test.startTest();
        PayForcePage page = PayForceRefundController.getRefunds(null, null, null, null);
        Test.stopTest();

        PayForceRefundController.RefundRow row = rowForAmount(page, PROCESSED_REFUND);
        System.assertNotEquals(null, row, 'The processed refund should be on the page.');
        System.assertEquals(stored.Id, row.id, 'id is the refund record id.');
        System.assertEquals(stored.Name, row.name, 'name is the REF- autonumber.');
        System.assert(row.name.startsWith('REF-'), 'Refund__c uses the REF-{00000} autonumber. Got: ' + row.name);
        System.assertEquals(parent.Id, row.paymentId, 'paymentId is the master-detail parent.');
        System.assertEquals(parent.Name, row.paymentName, 'paymentName is the PAY- autonumber of the parent.');
        System.assertEquals(SEARCHABLE_MERCHANT_NAME, row.merchantName, 'merchantName comes through the parent payment.');
        System.assertEquals(PROCESSED_REFUND, row.refundAmount, 'refundAmount is Refund_Amount__c.');
        System.assertEquals(PARTLY_REFUNDED_PAYMENT, row.originalAmount, 'originalAmount is the parent Amount__c.');
        System.assertEquals(FACTORY_REASON_CODE, row.reasonCode, 'reasonCode is the deployed picklist value.');
        System.assertEquals('Processed', row.status, 'status is Refund__c.Status__c.');
        System.assertEquals(false, row.approvalRequired, '250.00 is under the 1000.00 approval threshold.');
        System.assertNotEquals(null, row.requestedDate, 'requestedDate is CreatedDate and is always populated.');
        System.assertNotEquals(null, row.processedDate, 'A Processed refund carries a processed date.');
    }

    @isTest
    static void getRefundsFlagsARefundOverTheApprovalThreshold() {
        Test.startTest();
        PayForcePage page = PayForceRefundController.getRefunds(null, null, null, null);
        Test.stopTest();

        System.assertEquals(
            true,
            rowForAmount(page, OVER_THRESHOLD_REFUND).approvalRequired,
            '1500.00 is over the deployed Approval_Threshold_Exceeded__c formula of 1000.'
        );
        System.assertEquals(
            false,
            rowForAmount(page, SUBMITTED_REFUND).approvalRequired,
            '25.00 is well under the threshold.'
        );
    }

    @isTest
    static void getRefundsPendingRowsCarryNoProcessedDate() {
        Test.startTest();
        PayForcePage page = PayForceRefundController.getRefunds(null, null, null, null);
        Test.stopTest();

        System.assertEquals(
            null,
            rowForAmount(page, SUBMITTED_REFUND).processedDate,
            'A Submitted refund has not been processed, so it has no processed date.'
        );
        System.assertEquals(
            null,
            rowForAmount(page, DENIED_REFUND).processedDate,
            'A Denied refund is never processed.'
        );
    }

    // ================================================================================
    // getRefunds - filtering
    // ================================================================================

    @isTest
    static void getRefundsFiltersByStatus() {
        Test.startTest();
        PayForcePage submitted = PayForceRefundController.getRefunds(null, 'Submitted', null, null);
        PayForcePage approved = PayForceRefundController.getRefunds(null, 'Approved', null, null);
        PayForcePage denied = PayForceRefundController.getRefunds(null, 'Denied', null, null);
        PayForcePage processed = PayForceRefundController.getRefunds(null, 'Processed', null, null);
        Test.stopTest();

        System.assertEquals(2, submitted.totalCount, 'Two refunds are waiting for a decision.');
        System.assertEquals(1, approved.totalCount, 'One refund is approved and not yet processed.');
        System.assertEquals(1, denied.totalCount, 'One refund was denied.');
        System.assertEquals(1, processed.totalCount, 'One refund has been processed.');
    }

    @isTest
    static void getRefundsMatchesAStatusFilterCaseInsensitively() {
        Test.startTest();
        PayForcePage page = PayForceRefundController.getRefunds(null, 'sUbMiTtEd', null, null);
        Test.stopTest();

        System.assertEquals(2, page.totalCount, 'The filter resolves to the deployed casing before it is bound.');
    }

    @isTest
    static void getRefundsRejectsAnUndeployedStatusFilter() {
        Test.startTest();
        try {
            PayForceRefundController.getRefunds(null, 'Escalated', null, null);
            System.assert(false, 'A status that is not on the deployed picklist must be refused.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'The value "Escalated" is not a valid refund status filter. Choose one of: ' + EVERY_REFUND_STATUS + '.',
                e.getMessage(),
                'The refusal names what is legal instead of returning a silently empty table.'
            );
        }
        Test.stopTest();
    }

    // ================================================================================
    // getRefunds - search
    // ================================================================================

    @isTest
    static void getRefundsMatchesTheRefundNumberCaseInsensitively() {
        Test.startTest();
        PayForcePage page = PayForceRefundController.getRefunds('ref-', null, null, null);
        Test.stopTest();

        System.assertEquals(
            TOTAL_REFUNDS,
            page.totalCount,
            'Every refund number starts with REF-, and SOQL LIKE is case-insensitive on text fields.'
        );
    }

    @isTest
    static void getRefundsMatchesThePaymentNumber() {
        Payment__c parent = paymentWithAmount(PARTLY_REFUNDED_PAYMENT);

        Test.startTest();
        PayForcePage page = PayForceRefundController.getRefunds(parent.Name, null, null, null);
        Test.stopTest();

        System.assertEquals(1, page.totalCount, 'Only the refund against that payment matches its number.');
        System.assertEquals(
            PROCESSED_REFUND,
            rowsOf(page)[0].refundAmount,
            'The one match is the refund raised against that payment.'
        );
    }

    @isTest
    static void getRefundsMatchesTheMerchantName() {
        Test.startTest();
        PayForcePage page = PayForceRefundController.getRefunds('zephyr', null, null, null);
        Test.stopTest();

        System.assertEquals(
            4,
            page.totalCount,
            'Four of the five refunds hang off payments belonging to the searchable merchant.'
        );
        System.assertEquals(
            null,
            rowForAmount(page, OVER_THRESHOLD_REFUND),
            'The other merchant\'s refund is excluded by the merchant-name search.'
        );
    }

    @isTest
    static void getRefundsBindsTheSearchTermInsteadOfConcatenatingIt() {
        Test.startTest();
        PayForcePage control = PayForceRefundController.getRefunds(null, null, null, null);
        List<Integer> injectedCounts = new List<Integer>();
        for (String payload : INJECTION_PAYLOADS) {
            injectedCounts.add(PayForceRefundController.getRefunds(payload, null, null, null).totalCount);
        }
        Test.stopTest();

        System.assertEquals(TOTAL_REFUNDS, control.totalCount, 'The control query sees the whole landscape.');
        for (Integer index = 0; index < injectedCounts.size(); index++) {
            System.assertEquals(
                0,
                injectedCounts[index],
                'Injection payload ' +
                    index +
                    ' must be matched as literal text, not parsed as SOQL: ' +
                    INJECTION_PAYLOADS[index]
            );
        }
    }

    @isTest
    static void getRefundsTreatsALikeWildcardAsALiteralCharacter() {
        Test.startTest();
        PayForcePage percent = PayForceRefundController.getRefunds('%', null, null, null);
        PayForcePage underscore = PayForceRefundController.getRefunds('REF_', null, null, null);
        PayForcePage literal = PayForceRefundController.getRefunds('REF-', null, null, null);
        Test.stopTest();

        System.assertEquals(0, percent.totalCount, 'A typed percent sign is a character to find, not a wildcard.');
        System.assertEquals(0, underscore.totalCount, 'A typed underscore is a character to find, not a single-char wildcard.');
        System.assertEquals(TOTAL_REFUNDS, literal.totalCount, 'The literal REF- prefix still matches every refund.');
    }

    @isTest
    static void getRefundsReturnsAnEmptyPageWhenNothingMatches() {
        Test.startTest();
        PayForcePage page = PayForceRefundController.getRefunds('no-such-refund-anywhere', null, null, null);
        Test.stopTest();

        System.assertEquals(0, page.totalCount, 'Nothing matches that term.');
        System.assertEquals(0, page.records.size(), 'An empty result set is one empty page.');
        System.assertEquals(false, page.hasNext, 'There is nowhere to page forward to.');
        System.assertEquals(false, page.hasPrevious, 'There is nowhere to page back to.');
    }

    // ================================================================================
    // getRefunds - paging
    // ================================================================================

    @isTest
    static void getRefundsClampsThePageSize() {
        Test.startTest();
        PayForcePage huge = PayForceRefundController.getRefunds(null, null, 1, 5000);
        PayForcePage zero = PayForceRefundController.getRefunds(null, null, 1, 0);
        PayForcePage negative = PayForceRefundController.getRefunds(null, null, 1, -10);
        Test.stopTest();

        System.assertEquals(200, huge.pageSize, 'A page size over the ceiling is clamped to 200.');
        System.assertEquals(1, zero.pageSize, 'A page size of zero is clamped up to 1.');
        System.assertEquals(1, negative.pageSize, 'A negative page size is clamped up to 1.');
        System.assertEquals(1, zero.records.size(), 'A clamped page size of 1 returns exactly one row.');
    }

    @isTest
    static void getRefundsPagesThroughTheResultSet() {
        Test.startTest();
        PayForcePage first = PayForceRefundController.getRefunds(null, null, 1, 2);
        PayForcePage second = PayForceRefundController.getRefunds(null, null, 2, 2);
        PayForcePage third = PayForceRefundController.getRefunds(null, null, 3, 2);
        Test.stopTest();

        System.assertEquals(2, first.records.size(), 'Page one is full.');
        System.assertEquals(true, first.hasNext, 'Three rows sit after page one.');
        System.assertEquals(false, first.hasPrevious, 'Page one has nothing before it.');

        System.assertEquals(2, second.records.size(), 'Page two is full.');
        System.assertEquals(true, second.hasNext, 'One row sits after page two.');
        System.assertEquals(true, second.hasPrevious, 'Page two has page one before it.');

        System.assertEquals(1, third.records.size(), 'The last page is short.');
        System.assertEquals(false, third.hasNext, 'Nothing follows the last page.');
        System.assertEquals(true, third.hasPrevious, 'The last page has pages before it.');

        Set<Id> seen = new Set<Id>();
        for (PayForceRefundController.RefundRow row : rowsOf(first)) {
            seen.add(row.id);
        }
        for (PayForceRefundController.RefundRow row : rowsOf(second)) {
            seen.add(row.id);
        }
        for (PayForceRefundController.RefundRow row : rowsOf(third)) {
            seen.add(row.id);
        }
        System.assertEquals(TOTAL_REFUNDS, seen.size(), 'Paging visits every refund exactly once - no row is repeated or lost.');
    }

    @isTest
    static void getRefundsClampsAPageNumberPastTheLastPage() {
        Test.startTest();
        PayForcePage page = PayForceRefundController.getRefunds(null, null, 99, 2);
        PayForcePage zeroth = PayForceRefundController.getRefunds(null, null, 0, 2);
        Test.stopTest();

        System.assertEquals(3, page.pageNumber, 'Page 99 of a five-row result set is clamped to the last populated page.');
        System.assertEquals(1, page.records.size(), 'The clamped page carries the last row.');
        System.assertEquals(1, zeroth.pageNumber, 'Page zero is not a page - it is clamped up to page one.');
    }

    // ================================================================================
    // submitRefund - the happy path
    // ================================================================================

    @isTest
    static void submitRefundRaisesASubmittedRefund() {
        Payment__c payment = paymentWithAmount(FULL_PAYMENT);

        Test.startTest();
        PayForceRefundController.RefundRow row = PayForceRefundController.submitRefund(payment.Id, 100.00, 'Fraud');
        Test.stopTest();

        System.assertNotEquals(null, row.id, 'The refund was inserted, so it has an id.');
        System.assert(row.name.startsWith('REF-'), 'The autonumber is read back from the database. Got: ' + row.name);
        System.assertEquals('Submitted', row.status, 'A new refund starts at Submitted.');
        System.assertEquals(100.00, row.refundAmount, 'The requested amount is stored.');
        System.assertEquals('Fraud', row.reasonCode, 'The reason code is the deployed picklist value.');
        System.assertEquals(payment.Id, row.paymentId, 'The refund hangs off the payment it was raised against.');
        System.assertEquals(FULL_PAYMENT, row.originalAmount, 'originalAmount is the parent payment amount.');
        System.assertEquals(SEARCHABLE_MERCHANT_NAME, row.merchantName, 'The merchant travels through the parent.');
        System.assertEquals(false, row.approvalRequired, '100.00 is under the approval threshold.');
        System.assertEquals(null, row.processedDate, 'A refund that has only been submitted is not processed.');

        Refund__c stored = [
            SELECT Status__c, Refund_Amount__c, Reason_Code__c, Payment__c, Processed_Date__c, Gateway_Refund_Id__c
            FROM Refund__c
            WHERE Id = :row.id
        ];
        System.assertEquals('Submitted', stored.Status__c, 'The database agrees with the row that was returned.');
        System.assertEquals(100.00, stored.Refund_Amount__c, 'Refund_Amount__c holds the requested amount.');
        System.assertEquals(null, stored.Processed_Date__c, 'Nothing has been processed yet.');
        System.assertEquals(null, stored.Gateway_Refund_Id__c, 'No reference is minted until the refund is processed.');

        Payment__c parent = paymentWithAmount(FULL_PAYMENT);
        System.assertEquals('Captured', parent.Status__c, 'Submitting a refund does not move the payment.');
        System.assertEquals(
            NOTHING_REFUNDED,
            refundedTotalOf(parent),
            'The roll-up only counts Processed refunds, so a Submitted one leaves it untouched.'
        );

        List<Audit_Log__c> audits = auditRowsFor(row.id);
        System.assertEquals(1, audits.size(), 'Submitting a refund writes exactly one audit row.');
        System.assertEquals('Create', audits[0].Event_Type__c, 'A new refund is a Create in the audit trail.');
        System.assertEquals('Refund__c', audits[0].Affected_Object__c, 'The audit row names the object it describes.');
        System.assert(audits[0].Detail__c.contains(row.name), 'The audit detail names the refund. Got: ' + audits[0].Detail__c);
    }

    @isTest
    static void submitRefundAcceptsTheWholeRemainingBalance() {
        Payment__c payment = paymentWithAmount(PARTLY_REFUNDED_PAYMENT);
        System.assertEquals(
            PROCESSED_REFUND,
            refundedTotalOf(payment),
            'The fixture roll-up must already carry the processed refund, or this test proves nothing.'
        );

        Test.startTest();
        PayForceRefundController.RefundRow row = PayForceRefundController.submitRefund(
            payment.Id,
            PARTLY_REFUNDED_BALANCE,
            null
        );
        Test.stopTest();

        System.assertEquals(PARTLY_REFUNDED_BALANCE, row.refundAmount, 'Refunding the exact remaining balance is legal.');
        System.assertEquals(null, row.reasonCode, 'Reason_Code__c is optional, so a blank argument stores null.');
    }

    @isTest
    static void submitRefundMeasuresTheBalanceAgainstProcessedRefundsOnly() {
        // The documented rule, pinned: Total_Refunded__c is a roll-up filtered to Processed, so the
        // Submitted, Approved and Denied refunds already sitting on this payment reserve nothing.
        Payment__c payment = paymentWithAmount(FULL_PAYMENT);

        Test.startTest();
        PayForceRefundController.RefundRow row = PayForceRefundController.submitRefund(
            payment.Id,
            FULL_PAYMENT_BALANCE,
            'Duplicate Charge'
        );
        Test.stopTest();

        System.assertEquals(
            FULL_PAYMENT_BALANCE,
            row.refundAmount,
            'The whole amount is still refundable because none of the existing refunds are Processed.'
        );
    }

    @isTest
    static void submitRefundRoundsTheAmountToTheDeployedCurrencyScale() {
        Payment__c payment = paymentWithAmount(FULL_PAYMENT);

        Test.startTest();
        PayForceRefundController.RefundRow row = PayForceRefundController.submitRefund(payment.Id, 100.005, 'Other');
        Test.stopTest();

        System.assertEquals(
            100.01,
            row.refundAmount,
            'Refund_Amount__c is Currency(16,2), so the value is rounded HALF_UP before it is checked and stored.'
        );
    }

    // ================================================================================
    // submitRefund - the refusals
    // ================================================================================

    @isTest
    static void submitRefundRefusesAPaymentThatIsNotCaptured() {
        Payment__c authorized = paymentWithAmount(AUTHORIZED_PAYMENT);

        Test.startTest();
        try {
            PayForceRefundController.submitRefund(authorized.Id, 10.00, 'Customer Request');
            System.assert(false, 'Money that never settled cannot be returned.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'Only a Captured payment can be refunded. This payment is Authorized.',
                e.getMessage(),
                'The refusal names the status it found so the operator knows why.'
            );
        }
        Test.stopTest();

        System.assertEquals(
            0,
            [SELECT COUNT() FROM Refund__c WHERE Payment__c = :authorized.Id],
            'A refused refund writes nothing.'
        );
    }

    @isTest
    static void submitRefundRefusesAPaymentThatIsAlreadyFullyRefunded() {
        Payment__c payment = paymentWithAmount(FULL_PAYMENT);
        // A fully refunded payment is no longer Captured, so the status guard is what catches it.
        update new Payment__c(Id = payment.Id, Status__c = 'Refunded');

        Test.startTest();
        try {
            PayForceRefundController.submitRefund(payment.Id, 1.00, null);
            System.assert(false, 'A payment that has already been refunded cannot be refunded again.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'Only a Captured payment can be refunded. This payment is Refunded.',
                e.getMessage(),
                'The status guard catches the already-refunded case as well.'
            );
        }
        Test.stopTest();
    }

    @isTest
    static void submitRefundRefusesANullAmount() {
        Payment__c payment = paymentWithAmount(FULL_PAYMENT);

        Test.startTest();
        try {
            PayForceRefundController.submitRefund(payment.Id, null, null);
            System.assert(false, 'A refund with no amount is not a refund.');
        } catch (AuraHandledException e) {
            System.assertEquals('A refund amount greater than zero is required.', e.getMessage(), 'A null amount is refused.');
        }
        Test.stopTest();
    }

    @isTest
    static void submitRefundRefusesAZeroOrNegativeAmount() {
        Payment__c payment = paymentWithAmount(FULL_PAYMENT);
        List<String> messages = new List<String>();

        Test.startTest();
        for (Decimal amount : new List<Decimal>{ 0.00, -0.01, -25.00, 0.004 }) {
            try {
                PayForceRefundController.submitRefund(payment.Id, amount, null);
                System.assert(false, 'An amount of ' + amount + ' must be refused.');
            } catch (AuraHandledException e) {
                messages.add(e.getMessage());
            }
        }
        Test.stopTest();

        System.assertEquals(4, messages.size(), 'All four non-positive amounts are refused.');
        for (String message : messages) {
            System.assertEquals(
                'A refund amount greater than zero is required.',
                message,
                'Zero, negative and rounds-to-zero amounts all give the same answer.'
            );
        }
        System.assertEquals(
            3,
            [SELECT COUNT() FROM Refund__c WHERE Payment__c = :payment.Id],
            'Only the three fixture refunds exist - nothing was written by a refused submission.'
        );
    }

    @isTest
    static void submitRefundRefusesAnAmountOverTheRemainingBalance() {
        Payment__c payment = paymentWithAmount(FULL_PAYMENT);

        Test.startTest();
        try {
            PayForceRefundController.submitRefund(payment.Id, 500.01, 'Customer Request');
            System.assert(false, 'A refund cannot exceed the payment it is raised against.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'A refund cannot exceed the remaining refundable balance of USD 500.00.',
                e.getMessage(),
                'The contract fixes this wording exactly.'
            );
        }
        Test.stopTest();
    }

    @isTest
    static void submitRefundCountsProcessedRefundsAgainstTheRemainingBalance() {
        Payment__c payment = paymentWithAmount(PARTLY_REFUNDED_PAYMENT);
        System.assertEquals(
            PROCESSED_REFUND,
            refundedTotalOf(payment),
            'The roll-up carries the 250.00 already processed against this payment.'
        );

        Test.startTest();
        try {
            PayForceRefundController.submitRefund(payment.Id, 750.01, 'Customer Request');
            System.assert(false, 'The already-processed 250.00 has to come off the refundable balance.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'A refund cannot exceed the remaining refundable balance of USD 750.00.',
                e.getMessage(),
                'The balance is Amount__c minus Total_Refunded__c, not Amount__c.'
            );
        }
        Test.stopTest();
    }

    @isTest
    static void submitRefundRefusesANullPaymentId() {
        Test.startTest();
        try {
            PayForceRefundController.submitRefund(null, 10.00, null);
            System.assert(false, 'A refund needs a payment to hang off - Payment__c is Master-Detail.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'Select a payment before refunding it.',
                e.getMessage(),
                'A null id is reported as a missing selection, not as a system failure.'
            );
        }
        Test.stopTest();
    }

    @isTest
    static void submitRefundRefusesAPaymentThatDoesNotExist() {
        // A syntactically valid Payment__c Id that was never inserted.
        Id missing = Id.valueOf(Payment__c.SObjectType.getDescribe().getKeyPrefix() + '000000000000');

        Test.startTest();
        try {
            PayForceRefundController.submitRefund(missing, 10.00, null);
            System.assert(false, 'A payment that does not exist cannot be refunded.');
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
    static void submitRefundRejectsAnUndeployedReasonCode() {
        Payment__c payment = paymentWithAmount(FULL_PAYMENT);

        Test.startTest();
        try {
            PayForceRefundController.submitRefund(payment.Id, 10.00, 'Chargeback');
            System.assert(false, 'Reason_Code__c is a restricted picklist - an unlisted value must be refused here.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'The value "Chargeback" is not a valid refund reason code. Choose one of: ' + EVERY_REASON_CODE + '.',
                e.getMessage(),
                'The refusal names the deployed values instead of letting the platform throw INVALID_OR_NULL_FOR_RESTRICTED_PICKLIST.'
            );
        }
        Test.stopTest();
    }

    @isTest
    static void submitRefundAcceptsAReasonCodeInAnyCasing() {
        Payment__c payment = paymentWithAmount(FULL_PAYMENT);

        Test.startTest();
        PayForceRefundController.RefundRow row = PayForceRefundController.submitRefund(payment.Id, 10.00, 'fraud');
        Test.stopTest();

        System.assertEquals('Fraud', row.reasonCode, 'The value is resolved to the deployed casing before it is stored.');
    }

    // ================================================================================
    // approveRefund
    // ================================================================================

    @isTest
    static void approveRefundMovesASubmittedRefundToApproved() {
        Refund__c submitted = refundWithAmount(SUBMITTED_REFUND);

        Test.startTest();
        PayForceRefundController.RefundRow row = PayForceRefundController.approveRefund(submitted.Id);
        Test.stopTest();

        System.assertEquals('Approved', row.status, 'The returned row carries the status that was written.');
        System.assertEquals(
            'Approved',
            [SELECT Status__c FROM Refund__c WHERE Id = :submitted.Id].Status__c,
            'The database agrees.'
        );

        List<Audit_Log__c> audits = auditRowsFor(submitted.Id);
        System.assertEquals(1, audits.size(), 'An approval writes exactly one audit row.');
        System.assertEquals(
            'Refund Approval',
            audits[0].Event_Type__c,
            'The contract names Refund Approval as the event type for a refund decision.'
        );
        System.assert(
            audits[0].Detail__c.contains('approved'),
            'The audit detail records which way the decision went. Got: ' + audits[0].Detail__c
        );
    }

    @isTest
    static void approveRefundRefusesAnythingThatIsNotSubmitted() {
        Map<Decimal, String> statusByAmount = new Map<Decimal, String>{
            APPROVED_REFUND => 'Approved',
            DENIED_REFUND => 'Denied',
            PROCESSED_REFUND => 'Processed'
        };

        Test.startTest();
        for (Decimal amount : statusByAmount.keySet()) {
            Refund__c refund = refundWithAmount(amount);
            try {
                PayForceRefundController.approveRefund(refund.Id);
                System.assert(false, 'A ' + statusByAmount.get(amount) + ' refund cannot be approved.');
            } catch (AuraHandledException e) {
                System.assertEquals(
                    'Only a Submitted refund can be approved. This refund is ' + statusByAmount.get(amount) + '.',
                    e.getMessage(),
                    'The refusal names the status it found.'
                );
            }
        }
        Test.stopTest();

        System.assertEquals(
            'Denied',
            [SELECT Status__c FROM Refund__c WHERE Refund_Amount__c = :DENIED_REFUND].Status__c,
            'A refused approval writes nothing.'
        );
    }

    @isTest
    static void approveRefundRefusesANullId() {
        Test.startTest();
        try {
            PayForceRefundController.approveRefund(null);
            System.assert(false, 'There is nothing to approve.');
        } catch (AuraHandledException e) {
            System.assertEquals('Select a refund first.', e.getMessage(), 'A null id is a missing selection.');
        }
        Test.stopTest();
    }

    @isTest
    static void approveRefundRefusesARefundThatDoesNotExist() {
        Id missing = Id.valueOf(Refund__c.SObjectType.getDescribe().getKeyPrefix() + '000000000000');

        Test.startTest();
        try {
            PayForceRefundController.approveRefund(missing);
            System.assert(false, 'A refund that does not exist cannot be approved.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'That refund no longer exists, or you do not have access to it.',
                e.getMessage(),
                'A missing record and a hidden record give the same answer.'
            );
        }
        Test.stopTest();
    }

    // ================================================================================
    // denyRefund
    // ================================================================================

    @isTest
    static void denyRefundMovesASubmittedRefundToDeniedAndRecordsTheReason() {
        Refund__c submitted = refundWithAmount(SUBMITTED_REFUND);

        Test.startTest();
        PayForceRefundController.RefundRow row = PayForceRefundController.denyRefund(
            submitted.Id,
            'Proof of delivery was supplied by the merchant.'
        );
        Test.stopTest();

        System.assertEquals('Denied', row.status, 'The returned row carries the status that was written.');
        System.assertEquals(
            FACTORY_REASON_CODE,
            [SELECT Reason_Code__c FROM Refund__c WHERE Id = :submitted.Id].Reason_Code__c,
            'Reason_Code__c is why the refund was asked for - a denial must not overwrite it.'
        );

        List<Audit_Log__c> audits = auditRowsFor(submitted.Id);
        System.assertEquals(1, audits.size(), 'A denial writes exactly one audit row.');
        System.assertEquals('Refund Approval', audits[0].Event_Type__c, 'Both halves of the decision share one event type.');
        System.assert(
            audits[0].Detail__c.contains('Proof of delivery was supplied by the merchant.'),
            'Refund__c has no field for the denial reason, so the audit trail is where it lives. Got: ' +
                audits[0].Detail__c
        );
    }

    @isTest
    static void denyRefundAcceptsABlankReason() {
        Refund__c submitted = refundWithAmount(SUBMITTED_REFUND);

        Test.startTest();
        PayForceRefundController.RefundRow row = PayForceRefundController.denyRefund(submitted.Id, '   ');
        Test.stopTest();

        System.assertEquals('Denied', row.status, 'A blank reason is not one of the four refusals the contract names.');
        System.assert(
            auditRowsFor(submitted.Id)[0].Detail__c.contains('No reason given.'),
            'The audit trail says plainly that no reason was recorded.'
        );
    }

    @isTest
    static void denyRefundRefusesAnythingThatIsNotSubmitted() {
        Refund__c processed = refundWithAmount(PROCESSED_REFUND);

        Test.startTest();
        try {
            PayForceRefundController.denyRefund(processed.Id, 'Too late.');
            System.assert(false, 'A refund that has already been processed cannot be denied.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'Only a Submitted refund can be denied. This refund is Processed.',
                e.getMessage(),
                'The refusal names the status it found.'
            );
        }
        Test.stopTest();

        System.assertEquals(
            'Processed',
            [SELECT Status__c FROM Refund__c WHERE Id = :processed.Id].Status__c,
            'A refused denial writes nothing.'
        );
    }

    @isTest
    static void denyRefundRefusesANullId() {
        Test.startTest();
        try {
            PayForceRefundController.denyRefund(null, 'No reason.');
            System.assert(false, 'There is nothing to deny.');
        } catch (AuraHandledException e) {
            System.assertEquals('Select a refund first.', e.getMessage(), 'A null id is a missing selection.');
        }
        Test.stopTest();
    }

    // ================================================================================
    // processRefund
    // ================================================================================

    @isTest
    static void processRefundPartiallyRefundsThePayment() {
        Refund__c approved = refundWithAmount(APPROVED_REFUND);
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, stripeRefundSucceededBody('re_partial_test')));

        Test.startTest();
        PayForceRefundController.RefundRow row = PayForceRefundController.processRefund(approved.Id);
        Test.stopTest();

        System.assertEquals('Processed', row.status, 'The returned row carries the status that was written.');
        System.assertNotEquals(null, row.processedDate, 'Processing stamps Processed_Date__c.');

        Refund__c stored = [
            SELECT Status__c, Processed_Date__c, Gateway_Refund_Id__c, Name
            FROM Refund__c
            WHERE Id = :approved.Id
        ];
        System.assertEquals('Processed', stored.Status__c, 'The database agrees.');
        System.assertNotEquals(null, stored.Processed_Date__c, 'Processed_Date__c is stamped on the record too.');
        System.assertEquals(
            're_partial_test',
            stored.Gateway_Refund_Id__c,
            'The gateway is now really called, so the id stored is the one Stripe returned.'
        );

        Payment__c parent = paymentWithAmount(FULL_PAYMENT);
        System.assertEquals(
            'Partially Refunded',
            parent.Status__c,
            '60.00 of 500.00 is a partial refund, not a full one.'
        );
        System.assertEquals(
            APPROVED_REFUND,
            refundedTotalOf(parent),
            'The roll-up now counts the refund that was just processed.'
        );
    }

    @isTest
    static void processRefundFullyRefundsThePaymentWhenTheWholeBalanceIsReturned() {
        Payment__c payment = paymentWithAmount(FULL_PAYMENT);
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, stripeRefundSucceededBody('re_full_test')));

        /*
         * Submitting and approving are pure DML, and Apex refuses a callout while DML is pending in
         * the same transaction. Kept inside Test.startTest() they would fail the gateway call below
         * with "You have uncommitted work pending" and land the refund on Refund Failed - an
         * artifact of packing three steps into one transaction, not anything the code does wrong.
         * DML performed before Test.startTest() does not gate a callout made after it, and the real
         * console flow is three separate requests anyway, so this is the arrangement that tests the
         * lifecycle as it is actually run.
         */
        PayForceRefundController.RefundRow submitted = PayForceRefundController.submitRefund(
            payment.Id,
            FULL_PAYMENT_BALANCE,
            'Service Cancelled'
        );
        PayForceRefundController.RefundRow approved = PayForceRefundController.approveRefund(submitted.id);

        Test.startTest();
        PayForceRefundController.RefundRow processed = PayForceRefundController.processRefund(approved.id);
        Test.stopTest();

        System.assertEquals('Submitted', submitted.status, 'The lifecycle starts at Submitted.');
        System.assertEquals('Approved', approved.status, 'Then Approved.');
        System.assertEquals('Processed', processed.status, 'Then Processed.');

        Payment__c parent = paymentWithAmount(FULL_PAYMENT);
        System.assertEquals(
            'Refunded',
            parent.Status__c,
            'The whole amount is back, so the payment is Refunded rather than Partially Refunded.'
        );
        System.assertEquals(FULL_PAYMENT, refundedTotalOf(parent), 'The roll-up equals the payment amount.');

        List<Audit_Log__c> audits = auditRowsFor(processed.id);
        System.assertEquals(3, audits.size(), 'Each of the three steps audits once.');
        Set<String> eventTypes = new Set<String>();
        for (Audit_Log__c audit : audits) {
            eventTypes.add(audit.Event_Type__c);
        }
        System.assertEquals(
            new Set<String>{ 'Create', 'Refund Approval', 'Payment Processed' },
            eventTypes,
            'Submit audits as Create, the decision as Refund Approval, and the processing as Payment Processed.'
        );
    }

    @isTest
    static void processRefundRecordsTheGatewayReferenceInTheAuditTrail() {
        Refund__c approved = refundWithAmount(APPROVED_REFUND);
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, stripeRefundSucceededBody('re_audit_test')));

        Test.startTest();
        PayForceRefundController.processRefund(approved.Id);
        Test.stopTest();

        List<Audit_Log__c> audits = auditRowsFor(approved.Id);
        System.assertEquals(1, audits.size(), 'Processing writes exactly one audit row.');
        System.assertEquals('Payment Processed', audits[0].Event_Type__c, 'Money moving on the payment is a Payment Processed event.');
        System.assert(
            audits[0].Detail__c.contains('re_audit_test'),
            'The audit trail records the gateway\'s own refund id. Got: ' + audits[0].Detail__c
        );
    }

    @isTest
    static void processRefundRecordsRefundFailedWhenTheGatewayDeclines() {
        Refund__c approved = refundWithAmount(APPROVED_REFUND);
        Test.setMock(
            HttpCalloutMock.class,
            new PayForceGatewayMock(402, stripeRefundDeclinedBody('The refund could not be processed at this time.'))
        );

        Test.startTest();
        PayForceRefundController.RefundRow row = PayForceRefundController.processRefund(approved.Id);
        Test.stopTest();

        // A decline is a normal outcome, not an exception - see the class header.
        System.assertEquals('Refund Failed', row.status, 'A declined gateway call is reported, not thrown.');
        System.assertEquals(null, row.processedDate, 'Nothing was processed, so no Processed_Date__c is stamped.');

        Payment__c parent = paymentWithAmount(FULL_PAYMENT);
        System.assertEquals(
            'Captured',
            parent.Status__c,
            'The money never moved, so the payment is left exactly where it was.'
        );
        System.assertEquals(
            NOTHING_REFUNDED,
            refundedTotalOf(parent),
            'A Refund Failed row does not count toward the roll-up, so the balance is unchanged and can be tried again.'
        );

        List<Audit_Log__c> audits = auditRowsFor(approved.Id);
        System.assertEquals(1, audits.size(), 'A failed attempt is audited too, not silently dropped.');
        System.assert(
            audits[0].Detail__c.contains('The refund could not be processed at this time.'),
            'The gateway\'s own explanation reaches the audit trail. Got: ' + audits[0].Detail__c
        );
    }

    @isTest
    static void processRefundRefusesARefundThatIsNotApproved() {
        Map<Decimal, String> statusByAmount = new Map<Decimal, String>{
            SUBMITTED_REFUND => 'Submitted',
            DENIED_REFUND => 'Denied'
        };

        Test.startTest();
        for (Decimal amount : statusByAmount.keySet()) {
            Refund__c refund = refundWithAmount(amount);
            try {
                PayForceRefundController.processRefund(refund.Id);
                System.assert(false, 'A ' + statusByAmount.get(amount) + ' refund cannot be processed.');
            } catch (AuraHandledException e) {
                System.assertEquals(
                    'Only an Approved refund can be processed. This refund is ' + statusByAmount.get(amount) + '.',
                    e.getMessage(),
                    'Processing is only reachable from Approved.'
                );
            }
        }
        Test.stopTest();

        Payment__c parent = paymentWithAmount(FULL_PAYMENT);
        System.assertEquals('Captured', parent.Status__c, 'A refused processing leaves the payment where it was.');
        System.assertEquals(
            NOTHING_REFUNDED,
            refundedTotalOf(parent),
            'Nothing was processed, so the roll-up is still empty.'
        );
    }

    @isTest
    static void processRefundRefusesARefundThatIsAlreadyProcessed() {
        Refund__c processed = refundWithAmount(PROCESSED_REFUND);
        System.assertEquals(
            null,
            processed.Gateway_Refund_Id__c,
            'The fixture leaves the reference null, so a second reference would be visible.'
        );

        Test.startTest();
        try {
            PayForceRefundController.processRefund(processed.Id);
            System.assert(false, 'Processing a refund twice would return the money twice.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'Only an Approved refund can be processed. This refund is Processed.',
                e.getMessage(),
                'The status guard is the double-processing guard.'
            );
        }
        Test.stopTest();

        Refund__c reloaded = [
            SELECT Status__c, Gateway_Refund_Id__c, Processed_Date__c
            FROM Refund__c
            WHERE Id = :processed.Id
        ];
        System.assertEquals('Processed', reloaded.Status__c, 'The refund is untouched.');
        System.assertEquals(null, reloaded.Gateway_Refund_Id__c, 'No second reference was minted.');
        System.assertEquals(
            'Captured',
            paymentWithAmount(PARTLY_REFUNDED_PAYMENT).Status__c,
            'The parent payment was not touched either.'
        );
    }

    @isTest
    static void processRefundRefusesANullId() {
        Test.startTest();
        try {
            PayForceRefundController.processRefund(null);
            System.assert(false, 'There is nothing to process.');
        } catch (AuraHandledException e) {
            System.assertEquals('Select a refund first.', e.getMessage(), 'A null id is a missing selection.');
        }
        Test.stopTest();
    }

    @isTest
    static void processRefundRefusesARefundThatDoesNotExist() {
        Id missing = Id.valueOf(Refund__c.SObjectType.getDescribe().getKeyPrefix() + '000000000000');

        Test.startTest();
        try {
            PayForceRefundController.processRefund(missing);
            System.assert(false, 'A refund that does not exist cannot be processed.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'That refund no longer exists, or you do not have access to it.',
                e.getMessage(),
                'A missing record and a hidden record give the same answer.'
            );
        }
        Test.stopTest();
    }

    // ================================================================================
    // refundPayment - the one-click Refund button
    // ================================================================================

    @isTest
    static void refundPaymentSubmitsApprovesAndProcessesInOneCall() {
        Payment__c payment = paymentWithAmount(FULL_PAYMENT);
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, stripeRefundSucceededBody('re_oneclick_partial')));

        Test.startTest();
        PayForceRefundController.RefundRow row =
            PayForceRefundController.refundPayment(payment.Id, APPROVED_REFUND, 'Customer Request');
        Test.stopTest();

        System.assertEquals('Processed', row.status, 'One click takes the refund straight to Processed.');
        System.assertNotEquals(null, row.processedDate, 'Processing stamps Processed_Date__c.');

        Refund__c stored = [
            SELECT Status__c, Gateway_Refund_Id__c, Requester__c, Approver__c
            FROM Refund__c
            WHERE Payment__c = :payment.Id AND Refund_Amount__c = :APPROVED_REFUND AND Status__c = 'Processed'
        ];
        System.assertEquals('re_oneclick_partial', stored.Gateway_Refund_Id__c, 'The real gateway id is stored.');
        System.assertNotEquals(null, stored.Requester__c, 'Whoever pressed the button is the requester.');
        System.assertEquals(
            stored.Requester__c,
            stored.Approver__c,
            'The one-click button is its own approval, by the same person.'
        );

        Payment__c parent = paymentWithAmount(FULL_PAYMENT);
        System.assertEquals('Partially Refunded', parent.Status__c, '60.00 of 500.00 is a partial refund.');

        List<Audit_Log__c> audits = auditRowsFor(stored.Id);
        System.assertEquals(
            1,
            audits.size(),
            'One user action, one audit row - not the three the four-step console flow would write.'
        );
        System.assertEquals('Payment Processed', audits[0].Event_Type__c, 'Money moved, so this is a Payment Processed event.');
    }

    @isTest
    static void refundPaymentFullyRefundsWhenTheWholeBalanceIsReturned() {
        Payment__c payment = paymentWithAmount(FULL_PAYMENT);
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, stripeRefundSucceededBody('re_oneclick_full')));

        Test.startTest();
        PayForceRefundController.RefundRow row =
            PayForceRefundController.refundPayment(payment.Id, FULL_PAYMENT_BALANCE, null);
        Test.stopTest();

        System.assertEquals('Processed', row.status, 'The whole balance is returned in one call.');
        Payment__c parent = paymentWithAmount(FULL_PAYMENT);
        System.assertEquals('Refunded', parent.Status__c, 'The whole amount is back, so the payment is Refunded.');
        System.assertEquals(FULL_PAYMENT, refundedTotalOf(parent), 'The roll-up equals the payment amount.');
    }

    @isTest
    static void refundPaymentBypassesTheApprovalThresholdRegardlessOfAmount() {
        // A fresh, larger fixture: the shared landscape has nothing Captured with more than 1000.00
        // refundable under an active Stripe gateway, and this test needs to cross that threshold by
        // a wide margin to prove the point.
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true, 'Stripe');
        Payment__c bigPayment = PayForceTestDataFactory.capturedPayment(merchant, gateway, 5000.00);
        Decimal overThreshold = 1500.00;
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, stripeRefundSucceededBody('re_oneclick_large')));

        Test.startTest();
        PayForceRefundController.RefundRow row =
            PayForceRefundController.refundPayment(bigPayment.Id, overThreshold, 'Fraud');
        Test.stopTest();

        // Approval_Threshold_Exceeded__c would be true here on the console flow, and would leave a
        // refund sitting in Submitted until someone approved it. refundPayment does not consult it.
        System.assertEquals(
            'Processed',
            row.status,
            'A refund over the 1,000.00 threshold still goes straight through from this button, by design.'
        );

        List<Refund__c> rows = [SELECT Status__c FROM Refund__c WHERE Payment__c = :bigPayment.Id];
        System.assertEquals(1, rows.size(), 'Exactly one refund record exists - it was never staged as Submitted.');
        System.assertEquals('Processed', rows[0].Status__c, 'And it went straight to Processed.');
    }

    @isTest
    static void refundPaymentRecordsRefundFailedWhenTheGatewayDeclines() {
        Payment__c payment = paymentWithAmount(FULL_PAYMENT);
        Test.setMock(
            HttpCalloutMock.class,
            new PayForceGatewayMock(402, stripeRefundDeclinedBody('Your card issuer declined this refund.'))
        );

        Test.startTest();
        PayForceRefundController.RefundRow row =
            PayForceRefundController.refundPayment(payment.Id, APPROVED_REFUND, 'Other');
        Test.stopTest();

        System.assertEquals('Refund Failed', row.status, 'A decline is reported, not thrown.');
        System.assertEquals(null, row.processedDate, 'Nothing was processed.');

        Payment__c parent = paymentWithAmount(FULL_PAYMENT);
        System.assertEquals('Captured', parent.Status__c, 'The payment is untouched.');
        System.assertEquals(
            NOTHING_REFUNDED,
            refundedTotalOf(parent),
            'A Refund Failed row does not count toward the roll-up, so the full balance can be retried.'
        );
    }

    @isTest
    static void refundPaymentRefusesAPaymentWithNoGatewayTransactionToRefundAgainst() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true, 'Stripe');
        Payment__c payment = PayForceTestDataFactory.capturedPayment(merchant, gateway, 300.00);
        // What a payment captured before this org ever recorded a token would look like.
        update new Payment__c(Id = payment.Id, Gateway_Transaction_Token__c = null);

        Test.startTest();
        PayForceRefundController.RefundRow row = PayForceRefundController.refundPayment(payment.Id, 100.00, null);
        Test.stopTest();

        // Refused as a normal Refund Failed outcome, the same as any other gateway-side refusal -
        // never an exception, and never a callout attempted with nothing to refund against.
        System.assertEquals('Refund Failed', row.status, 'With no transaction to point at, there is nothing to refund.');
        System.assertEquals('Captured', [SELECT Status__c FROM Payment__c WHERE Id = :payment.Id].Status__c);
    }

    @isTest
    static void aBraintreeRefundMustBeTheWholeRemainingBalance() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true, 'Braintree');
        Payment__c payment = PayForceTestDataFactory.capturedPayment(merchant, gateway, 300.00);

        Test.startTest();
        try {
            PayForceRefundController.refundPayment(payment.Id, 100.00, null);
            System.assert(false, 'Braintree can only return the whole payment, so a partial amount is refused.');
        } catch (AuraHandledException e) {
            System.assert(e.getMessage().startsWith('Braintree refunds are for the full amount only.'), e.getMessage());
        }
        Test.stopTest();

        System.assertEquals(0, [SELECT COUNT() FROM Refund__c WHERE Payment__c = :payment.Id], 'Nothing is raised for a refused amount.');
    }

    @isTest
    static void refundPaymentSharesSubmitRefundsRefusals() {
        Payment__c authorized = [SELECT Id FROM Payment__c WHERE Amount__c = :AUTHORIZED_PAYMENT LIMIT 1];
        Payment__c capturedPayment = paymentWithAmount(FULL_PAYMENT);
        Decimal overBalance = FULL_PAYMENT_BALANCE + 1;

        Test.startTest();
        try {
            PayForceRefundController.refundPayment(authorized.Id, 10.00, null);
            System.assert(false, 'An Authorized payment was never Captured, so nothing can be returned.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'Only a Captured payment can be refunded. This payment is Authorized.',
                e.getMessage(),
                'The same status guard submitRefund uses.'
            );
        }

        try {
            PayForceRefundController.refundPayment(capturedPayment.Id, overBalance, null);
            System.assert(false, 'One cent over the balance must still be refused.');
        } catch (AuraHandledException e) {
            System.assertEquals(
                'A refund cannot exceed the remaining refundable balance of USD ' + FULL_PAYMENT_BALANCE.setScale(2) + '.',
                e.getMessage(),
                'The exact contract wording, shared with submitRefund.'
            );
        }
        Test.stopTest();

        // Neither refusal reached the gateway or wrote anything.
        List<Decimal> attemptedAmounts = new List<Decimal>{ 10.00, overBalance };
        System.assertEquals(
            0,
            [SELECT COUNT() FROM Refund__c WHERE Payment__c IN (:authorized.Id, :capturedPayment.Id)
             AND Refund_Amount__c IN :attemptedAmounts],
            'A refusal must never reach the gateway or write a row.'
        );
    }

    // ================================================================================
    // The list view sees the lifecycle
    // ================================================================================

    @isTest
    static void getRefundsReflectsARefundThatHasJustBeenProcessed() {
        Refund__c approved = refundWithAmount(APPROVED_REFUND);
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, stripeRefundSucceededBody('re_listview_test')));

        Test.startTest();
        PayForceRefundController.processRefund(approved.Id);
        PayForcePage page = PayForceRefundController.getRefunds(null, 'Processed', null, null);
        Test.stopTest();

        System.assertEquals(2, page.totalCount, 'The newly processed refund joins the one the fixture processed.');
        PayForceRefundController.RefundRow row = rowForAmount(page, APPROVED_REFUND);
        System.assertNotEquals(null, row, 'The refund that was just processed is on the Processed page.');
        System.assertNotEquals(null, row.processedDate, 'And it carries the processed date that was stamped.');
    }

    // ================================================================================
    // HELPERS
    // ================================================================================

    /** A Stripe /v1/refunds success body. PayForceStripeAdapter reads id and status off exactly this shape. */
    private static String stripeRefundSucceededBody(String refundId) {
        return '{"id":"' + refundId + '","object":"refund","status":"succeeded",' +
            '"amount":12345,"currency":"usd","payment_intent":"pi_test_fixture"}';
    }

    /** A Stripe error body, the shape PayForceStripeAdapter.interpret() reads before it looks at status code. */
    private static String stripeRefundDeclinedBody(String message) {
        return '{"error":{"type":"api_error","code":"refund_failed","message":"' + message + '"}}';
    }


    /** Re-reads a payment fixture by its unique amount, with the fields the assertions need. */
    private static Payment__c paymentWithAmount(Decimal amount) {
        return [
            SELECT Id, Name, Status__c, Amount__c, Currency__c, Total_Refunded__c, Net_Amount__c, Merchant__c
            FROM Payment__c
            WHERE Amount__c = :amount
            LIMIT 1
        ];
    }

    /** Re-reads a refund fixture by its unique amount, with the fields the assertions need. */
    private static Refund__c refundWithAmount(Decimal amount) {
        return [
            SELECT Id, Name, Status__c, Refund_Amount__c, Reason_Code__c, Processed_Date__c, Gateway_Refund_Id__c, Payment__c
            FROM Refund__c
            WHERE Refund_Amount__c = :amount
            LIMIT 1
        ];
    }

    /**
     * The processed-refund roll-up as a number the assertions can compare against.
     *
     * Total_Refunded__c is a roll-up summary, and a payment with no Processed children reads back as
     * either null or zero depending on how the platform materialises an empty SUM. Both mean the same
     * thing - nothing has been refunded - so the tests assert on the meaning rather than on which of
     * the two representations came back. PayForceRefundController normalises the same way before it
     * computes a refundable balance.
     */
    private static Decimal refundedTotalOf(Payment__c payment) {
        Decimal total = (payment.Total_Refunded__c == null) ? 0 : payment.Total_Refunded__c;
        // Returned at the deployed currency scale so every assertion compares two Decimals of the
        // same shape, whatever scale the roll-up happens to come back with.
        return total.setScale(2, System.RoundingMode.HALF_UP);
    }

    /** Every audit row written against one record, newest first. */
    private static List<Audit_Log__c> auditRowsFor(Id recordId) {
        return [
            SELECT Event_Type__c, Affected_Record__c, Affected_Object__c, Detail__c, Actor_User__c
            FROM Audit_Log__c
            WHERE Affected_Record__c = :String.valueOf(recordId)
            ORDER BY Timestamp__c DESC
        ];
    }

    /**
     * PayForcePage types `records` as List<Object> by contract, so every test that reads a row has to
     * cast. Doing it once here keeps the casts out of the assertions.
     */
    private static List<PayForceRefundController.RefundRow> rowsOf(PayForcePage page) {
        List<PayForceRefundController.RefundRow> rows = new List<PayForceRefundController.RefundRow>();
        for (Object record : page.records) {
            rows.add((PayForceRefundController.RefundRow) record);
        }
        return rows;
    }

    /** The row for a known fixture amount, or null when the page does not hold it. */
    private static PayForceRefundController.RefundRow rowForAmount(PayForcePage page, Decimal amount) {
        for (PayForceRefundController.RefundRow row : rowsOf(page)) {
            if (row.refundAmount == amount) {
                return row;
            }
        }
        return null;
    }
}