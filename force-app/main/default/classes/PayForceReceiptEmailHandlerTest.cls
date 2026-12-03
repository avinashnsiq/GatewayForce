/**
 * Tests for PayForceReceiptEmailHandler.
 *
 * sendReceipts (the actual query-and-send logic) is tested directly rather than through handle() or
 * a real enqueued PdfReceiptSender: a Queueable delivered synchronously by Test.stopTest() keeps its
 * own separate governor-limit scope, so Limits.getEmailInvocations() read back in the enclosing test
 * method cannot see what happened inside it - confirmed directly against this org, the same way
 * PayForceRecurringWebhookEventHandlerTest tests that handler's handle() directly rather than relying
 * on an async delivery. handle() itself is covered separately, by its enqueue behaviour alone.
 *
 * Apex tests cannot inspect the body/recipients/attachments of a Messaging.SingleEmailMessage after
 * the fact, so every "was an email attempted" assertion here reads the delta on
 * Limits.getEmailInvocations() (and, for the bulk test, Limits.getQueries()) taken entirely inside one
 * Test.startTest()/stopTest() block - Test.startTest() opens a fresh governor context, so a
 * before/after pair straddling that boundary compares two different counters and is not a valid delta.
 * The PDF attachment itself is not asserted on: PageReference.getContentAsPDF() is unsupported inside
 * a test context regardless of Queueable, so PayForceReceiptEmailHandler.receiptPdfAttachment always
 * returns null under Test.isRunningTest() - proven separately, live, against the real deployed
 * PdfReceiptSender (see the session's own verification, not repeatable here).
 */
@IsTest
private class PayForceReceiptEmailHandlerTest {

    private static Merchant__c merchantWithStripe() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true, 'Stripe');
        return m;
    }

    private static Payment__c capturedPayment(Merchant__c m, Id paymentLinkId, Id recurringPaymentId) {
        Payment__c p = new Payment__c(
            Merchant__c = m.Id,
            Amount__c = 25,
            Currency__c = 'USD',
            Status__c = 'Captured',
            Capture_Type__c = 'Auto',
            Payment_Method_Type__c = 'Credit Card',
            Initiation_Channel__c = 'Portal Checkout',
            Gateway_Transaction_Token__c = 'tok_receipt_test_' + String.valueOf(Datetime.now().getTime()),
            Processed_Date__c = System.now(),
            Payment_Link__c = paymentLinkId,
            Recurring_Payment__c = recurringPaymentId
        );
        insert p;
        return p;
    }

    // ------------------------------------------------------------------ link-based payments

    @IsTest
    static void sendReceiptsEmailsThePayerOfALinkBasedPayment() {
        Merchant__c m = merchantWithStripe();
        Payment_Request__c request = PayForceTestDataFactory.request(m, 25);
        update new Payment_Request__c(Id = request.Id, Recipient_Email__c = 'payer@example.com');
        Payment_Link__c link = PayForceTestDataFactory.link(request, 'lnk_receipt_test');
        Payment__c payment = capturedPayment(m, link.Id, null);

        Test.startTest();
        Integer before = Limits.getEmailInvocations();
        PayForceReceiptEmailHandler.sendReceipts(new Set<Id>{ payment.Id });
        Integer after = Limits.getEmailInvocations();
        Test.stopTest();

        Assert.areEqual(before + 1, after,
            'A payment reachable through Payment_Link__c -> Payment_Request__c must attempt exactly one send.');
    }

    // ------------------------------------------------------------------ recurring payments

    @IsTest
    static void sendReceiptsEmailsThePayerOfARecurringPayment() {
        Merchant__c m = merchantWithStripe();
        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = m.Id, Frequency__c = 'Monthly', Status__c = 'Active', Amount__c = 25,
            Currency__c = 'USD', Recipient_Email__c = 'subscriber@example.com'
        );
        insert recurring;
        Payment__c payment = capturedPayment(m, null, recurring.Id);

        Test.startTest();
        Integer before = Limits.getEmailInvocations();
        PayForceReceiptEmailHandler.sendReceipts(new Set<Id>{ payment.Id });
        Integer after = Limits.getEmailInvocations();
        Test.stopTest();

        Assert.areEqual(before + 1, after,
            'A payment reachable through Recurring_Payment__c must attempt exactly one send.');
    }

    // ------------------------------------------------------------------ recipient parsing (in memory)

    /**
     * Recipient_Email__c on both Payment_Request__c and Recurring_Payment__c is a genuine Email
     * field, and Salesforce refuses a semicolon-joined value on any real DML - confirmed directly
     * against this org (INVALID_EMAIL_ADDRESS on "a@example.com;b@example.com", with or without a
     * space). A real record can therefore never carry more than one address, but recipientsFor still
     * splits and filters defensively, matching PayForceMyPaymentsController.myPaymentIds and
     * PayForceLinkService.deliver's own handling of the same field elsewhere in this codebase - so
     * this is exercised the only way it validly can be, against an in-memory object graph that is
     * never inserted and so never hits that field-level validation.
     */
    @IsTest
    static void recipientsForSplitsAndFiltersASemicolonSeparatedValue() {
        Payment__c p = new Payment__c(
            Payment_Link__r = new Payment_Link__c(
                Payment_Request__r = new Payment_Request__c(
                    Recipient_Email__c = ' first@example.com ; second@example.com ; not-an-email ; '
                )
            )
        );

        List<String> addresses = PayForceReceiptEmailHandler.recipientsFor(p);

        Assert.areEqual(new List<String>{ 'first@example.com', 'second@example.com' }, addresses,
            'Blank and malformed entries are dropped; the two real addresses are trimmed and kept in order.');
    }

    @IsTest
    static void recipientsForPrefersTheRecurringPaymentAddressOverTheLink() {
        Payment__c p = new Payment__c(
            Recurring_Payment__r = new Recurring_Payment__c(Recipient_Email__c = 'recurring@example.com'),
            Payment_Link__r = new Payment_Link__c(
                Payment_Request__r = new Payment_Request__c(Recipient_Email__c = 'onetime@example.com')
            )
        );

        Assert.areEqual(new List<String>{ 'recurring@example.com' }, PayForceReceiptEmailHandler.recipientsFor(p),
            'A recurring payment reads its own Recipient_Email__c, never the link it happened to also carry.');
    }

    @IsTest
    static void recipientsForIsEmptyWithNeitherRelationshipPopulated() {
        Payment__c p = new Payment__c();
        Assert.areEqual(0, PayForceReceiptEmailHandler.recipientsFor(p).size());
    }

    // ------------------------------------------------------------------ nothing to send to

    @IsTest
    static void sendReceiptsSkipsAPaymentWithNoResolvableAddress() {
        // A cash-console payment: no Payment_Link__c, no Recurring_Payment__c - PayForceCashPaymentService
        // never collects a payer's email at all.
        Merchant__c m = merchantWithStripe();
        Payment__c payment = capturedPayment(m, null, null);

        Test.startTest();
        Integer before = Limits.getEmailInvocations();
        PayForceReceiptEmailHandler.sendReceipts(new Set<Id>{ payment.Id });
        Integer after = Limits.getEmailInvocations();
        Test.stopTest();

        Assert.areEqual(before, after, 'Nothing to send to, so nothing is sent.');
    }

    @IsTest
    static void sendReceiptsSkipsAPaymentWhoseRequestHasNoEmailSaved() {
        Merchant__c m = merchantWithStripe();
        Payment_Request__c request = PayForceTestDataFactory.request(m, 25); // Recipient_Email__c left blank.
        Payment_Link__c link = PayForceTestDataFactory.link(request, 'lnk_receipt_blank');
        Payment__c payment = capturedPayment(m, link.Id, null);

        Test.startTest();
        Integer before = Limits.getEmailInvocations();
        PayForceReceiptEmailHandler.sendReceipts(new Set<Id>{ payment.Id });
        Integer after = Limits.getEmailInvocations();
        Test.stopTest();

        Assert.areEqual(before, after, 'A blank Recipient_Email__c is nothing to send to.');
    }

    @IsTest
    static void sendReceiptsIsANoOpForAnEmptySet() {
        Test.startTest();
        PayForceReceiptEmailHandler.sendReceipts(new Set<Id>());
        Test.stopTest();
        // No exception, and no query is issued at all - the assertion is that this returns cleanly.
    }

    // ------------------------------------------------------------------ bulk

    @IsTest
    static void sendReceiptsHandlesABatchInOneQueryRegardlessOfHowManyPaymentsResolve() {
        Merchant__c m = merchantWithStripe();

        Payment_Request__c request = PayForceTestDataFactory.request(m, 25);
        update new Payment_Request__c(Id = request.Id, Recipient_Email__c = 'batch1@example.com');
        Payment_Link__c link = PayForceTestDataFactory.link(request, 'lnk_receipt_batch');
        Payment__c linked = capturedPayment(m, link.Id, null);

        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = m.Id, Frequency__c = 'Monthly', Status__c = 'Active', Amount__c = 40,
            Currency__c = 'USD', Recipient_Email__c = 'batch2@example.com'
        );
        insert recurring;
        Payment__c recurringPayment = capturedPayment(m, null, recurring.Id);

        Payment__c cashPayment = capturedPayment(m, null, null);

        Test.startTest();
        Integer emailsBefore = Limits.getEmailInvocations();
        Integer queriesBefore = Limits.getQueries();
        PayForceReceiptEmailHandler.sendReceipts(new Set<Id>{ linked.Id, recurringPayment.Id, cashPayment.Id });
        Integer emailsAfter = Limits.getEmailInvocations();
        Integer queriesAfter = Limits.getQueries();
        Test.stopTest();

        Assert.areEqual(emailsBefore + 2, emailsAfter,
            'Two of the three payments resolve an address; the cash one does not.');
        Assert.isTrue(queriesAfter - queriesBefore <= 1,
            'One bulk SOQL query for the whole batch, not one per payment id.');
    }

    // ------------------------------------------------------------------ handle() enqueues, nothing more

    @IsTest
    static void handleEnqueuesExactlyOneJobForABatchOfEvents() {
        Merchant__c m = merchantWithStripe();
        Payment__c payment = capturedPayment(m, null, null);

        Test.startTest();
        Integer jobsBefore = Limits.getQueueableJobs();
        PayForceReceiptEmailHandler.handle(new List<PayForce_Receipt_Email__e>{
            new PayForce_Receipt_Email__e(Payment_Id__c = payment.Id),
            new PayForce_Receipt_Email__e(Payment_Id__c = payment.Id) // a duplicate event in one batch
        });
        Integer jobsAfter = Limits.getQueueableJobs();
        // Stop here, before the enqueued job's own execute() would run - this test is only about
        // handle() itself doing the enqueue, not about what the job does once delivered (see
        // sendReceipts's own tests above for that, and this class's header for why).
        Test.stopTest();

        Assert.areEqual(jobsBefore + 1, jobsAfter,
            'One batch of events, however many, must enqueue exactly one PdfReceiptSender job.');
    }

    @IsTest
    static void handleIsANoOpForNullOrEmptyInput() {
        Test.startTest();
        Integer jobsBefore = Limits.getQueueableJobs();
        PayForceReceiptEmailHandler.handle(null);
        PayForceReceiptEmailHandler.handle(new List<PayForce_Receipt_Email__e>());
        PayForceReceiptEmailHandler.handle(new List<PayForce_Receipt_Email__e>{ new PayForce_Receipt_Email__e() });
        Integer jobsAfter = Limits.getQueueableJobs();
        Test.stopTest();

        Assert.areEqual(jobsBefore, jobsAfter,
            'Nothing with a usable Payment_Id__c means nothing worth enqueueing a job over.');
    }
}
