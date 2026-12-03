/**
 * Tests for PayForceRecurringWebhookEventHandler - what a confirmed subscription/billing event
 * actually does to Recurring_Payment__c, Payment__c and Payment_Link__c.
 *
 * Called directly, with hand-built PayForce_Recurring_Webhook__e records, rather than through
 * PayForceRecurringWebhookController's own publish - see that test class's own header for why:
 * EventBus.publish counts as uncommitted work for Apex's callout-after-DML rule, and that still
 * applies to a callout made inside a platform event trigger delivered synchronously at
 * Test.stopTest() within the same test transaction as an earlier publish. Calling the handler
 * directly is also just the more direct unit test - this is where the logic actually lives now.
 */
@IsTest
private class PayForceRecurringWebhookEventHandlerTest {

    private static final String EVENT_ID = 'evt_sub_Test123';
    private static final String SESSION_ID = 'cs_test_Webhook001';
    private static final String SUBSCRIPTION_ID = 'sub_test_Webhook001';
    private static final String INVOICE_ID = 'in_test_Webhook001';

    private static Merchant__c merchantWithStripe() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true, 'Stripe');
        return m;
    }

    private static PayForce_Recurring_Webhook__e eventOf(Id merchantId, String eventId, String type, String objectJson) {
        String payload = '{"id":"' + eventId + '","object":"event","type":"' + type + '","data":{"object":' + objectJson + '}}';
        return new PayForce_Recurring_Webhook__e(
            Merchant_Id__c = merchantId, Event_Id__c = eventId, Event_Type__c = type, Payload__c = payload
        );
    }

    private static String subscriptionJson() {
        return '{"id":"' + SUBSCRIPTION_ID + '","object":"subscription","status":"active",' +
            '"customer":"cus_test_Webhook","current_period_end":1735689600}';
    }

    // ------------------------------------------------------------------ checkout.session.completed

    @IsTest
    static void checkoutSessionCompletedActivatesTheSubscription() {
        Merchant__c m = merchantWithStripe();
        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = m.Id, Frequency__c = 'Monthly', Status__c = 'Pending Setup', Amount__c = 25,
            Currency__c = 'USD', Stripe_Checkout_Session_Id__c = SESSION_ID
        );
        insert recurring;

        String sessionObject = '{"id":"' + SESSION_ID + '","object":"checkout.session","subscription":"' +
            SUBSCRIPTION_ID + '","customer":"cus_test_Webhook"}';
        PayForceGatewayMock mock = new PayForceGatewayMock(200, subscriptionJson());
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>{
            eventOf(m.Id, EVENT_ID, 'checkout.session.completed', sessionObject)
        });
        Test.stopTest();

        Assert.areEqual(1, mock.callCount, 'The billing period is read back from the fresh Subscription.');

        Recurring_Payment__c after = [
            SELECT Status__c, Stripe_Subscription_Id__c, Stripe_Customer_Id__c, Start_Date__c, Next_Billing_Date__c
            FROM Recurring_Payment__c
            WHERE Id = :recurring.Id
        ];
        Assert.areEqual('Active', after.Status__c);
        Assert.areEqual(SUBSCRIPTION_ID, after.Stripe_Subscription_Id__c);
        Assert.areEqual('cus_test_Webhook', after.Stripe_Customer_Id__c);
        Assert.areEqual(Date.today(), after.Start_Date__c);
        Assert.isNotNull(after.Next_Billing_Date__c);

        Webhook_Event__c row = [SELECT Processing_Status__c, Signature_Valid__c FROM Webhook_Event__c WHERE External_Event_Id__c = :EVENT_ID];
        Assert.areEqual('Processed', row.Processing_Status__c);
        Assert.isTrue(row.Signature_Valid__c);
    }

    /**
     * The guard that replaced Recurring_Payment__c.Status__c for the payer.
     *
     * getRecurringCheckoutUrl used to refuse anything no longer Pending Setup, but a Community payer
     * cannot see that field - nothing shares Recurring_Payment__c to that licence - so it now reads
     * Payment_Link__c, and "already set up" has to be recorded there. Spending the link is what says
     * it: PayForceCheckoutController then refuses a second visit before the pay button renders.
     */
    @IsTest
    static void checkoutSessionCompletedSpendsThePayersLink() {
        Merchant__c m = merchantWithStripe();
        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = m.Id, Frequency__c = 'Monthly', Status__c = 'Pending Setup', Amount__c = 25,
            Currency__c = 'USD', Stripe_Checkout_Session_Id__c = SESSION_ID
        );
        insert recurring;
        Payment_Link__c link = PayForceTestDataFactory.link(PayForceTestDataFactory.request(m, 25), SESSION_ID);

        String sessionObject = '{"id":"' + SESSION_ID + '","object":"checkout.session","subscription":"' +
            SUBSCRIPTION_ID + '","customer":"cus_test_Webhook"}';
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, subscriptionJson()));

        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>{
            eventOf(m.Id, EVENT_ID, 'checkout.session.completed', sessionObject)
        });
        Test.stopTest();

        Payment_Link__c after = [
            SELECT Use_Count__c, Max_Allowed_Uses__c FROM Payment_Link__c WHERE Id = :link.Id
        ];
        Assert.areEqual(after.Max_Allowed_Uses__c, after.Use_Count__c,
            'Spent, so the checkout refuses a second visit with "already been used".');
    }

    /** A subscription with no link raised for it must not fail the event - see spendLinkFor. */
    @IsTest
    static void checkoutSessionCompletedWithNoLinkStillSucceeds() {
        Merchant__c m = merchantWithStripe();
        insert new Recurring_Payment__c(
            Merchant__c = m.Id, Frequency__c = 'Monthly', Status__c = 'Pending Setup', Amount__c = 25,
            Currency__c = 'USD', Stripe_Checkout_Session_Id__c = SESSION_ID
        );

        String sessionObject = '{"id":"' + SESSION_ID + '","object":"checkout.session","subscription":"' +
            SUBSCRIPTION_ID + '","customer":"cus_test_Webhook"}';
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, subscriptionJson()));

        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>{
            eventOf(m.Id, EVENT_ID, 'checkout.session.completed', sessionObject)
        });
        Test.stopTest();

        Assert.areEqual('Active', [SELECT Status__c FROM Recurring_Payment__c LIMIT 1].Status__c);
    }

    @IsTest
    static void checkoutSessionCompletedForAnUnknownSessionIsIgnoredNotFailed() {
        Merchant__c m = merchantWithStripe();
        // No Recurring_Payment__c carries this session id.
        String sessionObject = '{"id":"cs_unknown","object":"checkout.session","subscription":"' + SUBSCRIPTION_ID + '"}';
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, subscriptionJson()));

        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>{
            eventOf(m.Id, EVENT_ID, 'checkout.session.completed', sessionObject)
        });
        Test.stopTest();

        Assert.areEqual('Processed', [SELECT Processing_Status__c FROM Webhook_Event__c WHERE External_Event_Id__c = :EVENT_ID].Processing_Status__c);
    }

    // ------------------------------------------------------------------ customer.subscription.created

    /**
     * The on-page sibling of checkoutSessionCompletedActivatesTheSubscription, for a Community payer
     * who set up billing through PayForceRecurringCheckoutController instead of Stripe's hosted
     * Checkout - see applySubscriptionCreated's own header. Correlated by the Payment_Link__c token
     * carried in the event's own metadata, not by a Stripe Checkout Session id.
     */
    @IsTest
    static void subscriptionCreatedStampsTheSubscriptionAndSpendsTheLink() {
        Merchant__c m = merchantWithStripe();
        Payment_Request__c request = PayForceTestDataFactory.request(m, 25);
        Payment_Link__c link = PayForceTestDataFactory.link(request, 'pf_link_onpage_001');
        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = m.Id, Payment_Request__c = request.Id, Frequency__c = 'Monthly',
            Status__c = 'Pending Setup', Amount__c = 25, Currency__c = 'USD'
        );
        insert recurring;

        String subscriptionObject = '{"id":"' + SUBSCRIPTION_ID + '","object":"subscription","status":"incomplete",' +
            '"customer":"cus_test_OnPage","metadata":{"payment_link_token":"pf_link_onpage_001"}}';

        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>{
            eventOf(m.Id, EVENT_ID, 'customer.subscription.created', subscriptionObject)
        });
        Test.stopTest();

        Recurring_Payment__c after = [
            SELECT Status__c, Stripe_Subscription_Id__c, Stripe_Customer_Id__c
            FROM Recurring_Payment__c
            WHERE Id = :recurring.Id
        ];
        Assert.areEqual(SUBSCRIPTION_ID, after.Stripe_Subscription_Id__c);
        Assert.areEqual('cus_test_OnPage', after.Stripe_Customer_Id__c);
        Assert.areEqual('Pending Setup', after.Status__c,
            'Not yet Active - the first invoice may still need its own authentication step. invoice.paid decides that.');

        Payment_Link__c afterLink = [SELECT Use_Count__c, Max_Allowed_Uses__c FROM Payment_Link__c WHERE Id = :link.Id];
        Assert.areEqual(afterLink.Max_Allowed_Uses__c, afterLink.Use_Count__c);
    }

    /**
     * checkout.session.completed's own subscription (the hosted-Checkout path) also raises this
     * event, since Stripe fires it for every Subscription regardless of how it was created - but
     * PayForceStripeSubscriptionAdapter.createCheckoutSession never sets payment_link_token in its
     * metadata, so this must quietly do nothing and leave applyCheckoutCompleted as the only
     * handler that ever touches that subscription.
     */
    @IsTest
    static void subscriptionCreatedWithoutAPaymentLinkTokenIsIgnored() {
        Merchant__c m = merchantWithStripe();
        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = m.Id, Frequency__c = 'Monthly', Status__c = 'Pending Setup', Amount__c = 25,
            Currency__c = 'USD', Stripe_Checkout_Session_Id__c = SESSION_ID
        );
        insert recurring;

        String subscriptionObject = '{"id":"' + SUBSCRIPTION_ID + '","object":"subscription","status":"incomplete",' +
            '"customer":"cus_test_Hosted","metadata":{"recurring_payment_id":"' + recurring.Id + '"}}';

        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>{
            eventOf(m.Id, EVENT_ID, 'customer.subscription.created', subscriptionObject)
        });
        Test.stopTest();

        Recurring_Payment__c after = [SELECT Status__c, Stripe_Subscription_Id__c FROM Recurring_Payment__c WHERE Id = :recurring.Id];
        Assert.areEqual('Pending Setup', after.Status__c);
        Assert.isNull(after.Stripe_Subscription_Id__c, 'checkout.session.completed is the only handler for this path.');
    }

    @IsTest
    static void subscriptionCreatedForATokenWithNoLinkIsIgnoredNotFailed() {
        Merchant__c m = merchantWithStripe();
        String subscriptionObject = '{"id":"' + SUBSCRIPTION_ID + '","object":"subscription","status":"incomplete",' +
            '"customer":"cus_test_Orphan","metadata":{"payment_link_token":"pf_link_does_not_exist"}}';

        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>{
            eventOf(m.Id, EVENT_ID, 'customer.subscription.created', subscriptionObject)
        });
        Test.stopTest();

        Assert.areEqual('Processed', [SELECT Processing_Status__c FROM Webhook_Event__c WHERE External_Event_Id__c = :EVENT_ID].Processing_Status__c);
    }

    // ------------------------------------------------------------------ invoice.paid

    @IsTest
    static void invoicePaidCreatesAPaymentAndAdvancesTheBillingDate() {
        Merchant__c m = merchantWithStripe();
        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = m.Id, Frequency__c = 'Monthly', Status__c = 'Active', Amount__c = 25,
            Currency__c = 'USD', Stripe_Subscription_Id__c = SUBSCRIPTION_ID
        );
        insert recurring;

        String invoiceObject = '{"id":"' + INVOICE_ID + '","object":"invoice","subscription":"' + SUBSCRIPTION_ID +
            '","amount_paid":2500,"period_end":1738368000}';

        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>{
            eventOf(m.Id, EVENT_ID, 'invoice.paid', invoiceObject)
        });
        Test.stopTest();

        List<Payment__c> payments = [
            SELECT Amount__c, Currency__c, Status__c, Payment_Type__c, Payment_Method_Type__c,
                   Recurring_Payment__c, Related_Record_Id__c, Stripe_Invoice_Id__c,
                   Gateway_Transaction_Token__c, Merchant__c, Processed_Date__c, Capture_Type__c, Initiation_Channel__c
            FROM Payment__c
            WHERE Stripe_Invoice_Id__c = :INVOICE_ID
        ];
        Assert.areEqual(1, payments.size());
        Payment__c payment = payments[0];
        Assert.areEqual(25, payment.Amount__c, 'amount_paid of 2500 cents is 25.00.');
        Assert.areEqual('USD', payment.Currency__c);
        Assert.areEqual('Captured', payment.Status__c);
        Assert.areEqual('Recurring', payment.Payment_Type__c);
        Assert.areEqual('Recurring', payment.Payment_Method_Type__c,
            'Not a card/ACH choice made this moment - Stripe auto-billed an instrument authorised cycles ago.');
        Assert.areEqual('Auto', payment.Capture_Type__c);
        Assert.areEqual('Payment Link', payment.Initiation_Channel__c);
        Assert.areEqual(recurring.Id, payment.Recurring_Payment__c);
        Assert.isNull(payment.Related_Record_Id__c,
            'This subscription was raised with no Payment_Request__c at all, so there is nothing to carry over.');
        Assert.areEqual(m.Id, payment.Merchant__c);
        Assert.isNotNull(payment.Processed_Date__c);

        Recurring_Payment__c after = [SELECT Status__c, Next_Billing_Date__c FROM Recurring_Payment__c WHERE Id = :recurring.Id];
        Assert.areEqual('Active', after.Status__c);
        Assert.isNotNull(after.Next_Billing_Date__c);

        Webhook_Event__c row = [SELECT Payment__c FROM Webhook_Event__c WHERE External_Event_Id__c = :EVENT_ID];
        Assert.areEqual(payment.Id, row.Payment__c);
    }

    /**
     * Without Payment_Link__c set, a renewal is findable on the merchant's own Transactions list
     * (which does not need it) but invisible on the payer's own "My Payments" - proven against a
     * real second-month renewal that landed with this blank. PayForceMyPaymentsController.myPaymentIds
     * finds a payment only by walking Payment__c.Payment_Link__r.Payment_Request__r.Recipient_Email__c,
     * so every renewal needs the same link stamped on it that the subscription itself was set up from.
     */
    @IsTest
    static void invoicePaidStampsTheSameLinkTheSubscriptionWasSetUpFrom() {
        Merchant__c m = merchantWithStripe();
        Payment_Request__c request = PayForceTestDataFactory.request(m, 25);
        Payment_Link__c link = PayForceTestDataFactory.link(request, 'lnk_invoice_paid_test');
        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = m.Id, Frequency__c = 'Monthly', Status__c = 'Active', Amount__c = 25,
            Currency__c = 'USD', Stripe_Subscription_Id__c = SUBSCRIPTION_ID, Payment_Request__c = request.Id
        );
        insert recurring;

        String invoiceObject = '{"id":"' + INVOICE_ID + '","object":"invoice","subscription":"' + SUBSCRIPTION_ID +
            '","amount_paid":2500,"period_end":1738368000}';

        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>{
            eventOf(m.Id, EVENT_ID, 'invoice.paid', invoiceObject)
        });
        Test.stopTest();

        Payment__c payment = [SELECT Payment_Link__c FROM Payment__c WHERE Stripe_Invoice_Id__c = :INVOICE_ID];
        Assert.areEqual(link.Id, payment.Payment_Link__c,
            'The renewal must carry the same link the subscription itself was set up from.');
    }

    /**
     * A renewal must decrement a mapped record's amount field exactly as a one-time payment
     * already does - same trigger, same handler, nothing recurring-specific about it - which is
     * only possible if Related_Record_Id__c is carried onto the renewal's own Payment__c from the
     * Payment_Request__c the subscription was originally raised against. Before this, every
     * recurring Payment__c left Related_Record_Id__c blank, so PayForceMappingUpdateHandler's own
     * query (WHERE Related_Record_Id__c != null) skipped every renewal outright.
     */
    @IsTest
    static void invoicePaidCarriesTheSourceRecordThroughSoTheMappedAmountFieldDecrements() {
        PayForceObjectMappingService.saveMapping(null, 'Account', 'AnnualRevenue', null, true);
        Account target = new Account(Name = 'Recurring Mapping Test Account', AnnualRevenue = 100);
        insert target;

        Merchant__c m = merchantWithStripe();
        Payment_Request__c request = PayForceTestDataFactory.request(m, 25);
        update new Payment_Request__c(Id = request.Id, Related_Record_Id__c = target.Id);
        PayForceTestDataFactory.link(request, 'lnk_invoice_paid_mapping_test');
        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = m.Id, Frequency__c = 'Monthly', Status__c = 'Active', Amount__c = 25,
            Currency__c = 'USD', Stripe_Subscription_Id__c = SUBSCRIPTION_ID, Payment_Request__c = request.Id
        );
        insert recurring;

        String invoiceObject = '{"id":"' + INVOICE_ID + '","object":"invoice","subscription":"' + SUBSCRIPTION_ID +
            '","amount_paid":2500,"period_end":1738368000}';

        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>{
            eventOf(m.Id, EVENT_ID, 'invoice.paid', invoiceObject)
        });
        Test.stopTest();

        Payment__c payment = [SELECT Related_Record_Id__c FROM Payment__c WHERE Stripe_Invoice_Id__c = :INVOICE_ID];
        Assert.areEqual(String.valueOf(target.Id), payment.Related_Record_Id__c,
            'Carried over from the request, so the existing capture trigger can find a target to decrement.');

        Assert.areEqual(75, [SELECT AnnualRevenue FROM Account WHERE Id = :target.Id].AnnualRevenue,
            'The renewal decremented the mapped field by the 25.00 it paid, same as a one-time payment.');
    }

    /**
     * This account's current Stripe API version (2026-07-29.dahlia, confirmed off a real delivery)
     * never sends the flat `subscription` field this class used to read - only the nested
     * parent.subscription_details.subscription shape below. Without subscriptionIdFrom's fallback,
     * this event is indistinguishable from one with no subscription at all and is silently ignored:
     * exactly the live bug a real recurring payment hit, with the ledger row marked Processed and no
     * error, no Payment__c, and Recurring_Payment__c stuck at Pending Setup forever.
     */
    @IsTest
    static void invoicePaidReadsTheSubscriptionIdFromTheNestedParentShape() {
        Merchant__c m = merchantWithStripe();
        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = m.Id, Frequency__c = 'Monthly', Status__c = 'Active', Amount__c = 25,
            Currency__c = 'USD', Stripe_Subscription_Id__c = SUBSCRIPTION_ID
        );
        insert recurring;

        String invoiceObject = '{"id":"' + INVOICE_ID + '","object":"invoice",' +
            '"parent":{"type":"subscription_details","subscription_details":{"subscription":"' + SUBSCRIPTION_ID + '"}},' +
            '"amount_paid":2500,"period_end":1738368000}';

        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>{
            eventOf(m.Id, EVENT_ID, 'invoice.paid', invoiceObject)
        });
        Test.stopTest();

        Assert.areEqual(1, [SELECT COUNT() FROM Payment__c WHERE Stripe_Invoice_Id__c = :INVOICE_ID],
            'The nested shape must resolve to the same subscription as the flat one used to.');
        Assert.areEqual('Active', [SELECT Status__c FROM Recurring_Payment__c WHERE Id = :recurring.Id].Status__c);
    }

    /**
     * Two different Stripe event ids reporting the same invoice - the shape a genuine redelivery
     * under a fresh delivery id would take. The Webhook_Event__c ledger alone would not catch this
     * (the external event id differs each time), so Payment__c.Stripe_Invoice_Id__c's own uniqueness
     * is what stops the second one from minting a duplicate Payment__c.
     */
    @IsTest
    static void aSecondEventForTheSameInvoiceNeverDuplicatesThePayment() {
        Merchant__c m = merchantWithStripe();
        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = m.Id, Frequency__c = 'Monthly', Status__c = 'Active', Amount__c = 25,
            Currency__c = 'USD', Stripe_Subscription_Id__c = SUBSCRIPTION_ID
        );
        insert recurring;

        insert new Payment__c(
            Merchant__c = m.Id,
            Recurring_Payment__c = recurring.Id,
            Amount__c = 25,
            Currency__c = 'USD',
            Status__c = 'Captured',
            Payment_Type__c = 'Recurring',
            Capture_Type__c = 'Auto',
            Initiation_Channel__c = 'Payment Link',
            Processed_Date__c = System.now(),
            Stripe_Invoice_Id__c = INVOICE_ID,
            Gateway_Transaction_Token__c = SUBSCRIPTION_ID
        );

        String invoiceObject = '{"id":"' + INVOICE_ID + '","object":"invoice","subscription":"' + SUBSCRIPTION_ID +
            '","amount_paid":2500,"period_end":1738368000}';

        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>{
            eventOf(m.Id, 'evt_sub_Test124', 'invoice.paid', invoiceObject)
        });
        Test.stopTest();

        Assert.areEqual(1, [SELECT COUNT() FROM Payment__c WHERE Stripe_Invoice_Id__c = :INVOICE_ID],
            'The redelivery under a different event id must not create a second Payment__c.');
        Assert.areEqual(1, [SELECT COUNT() FROM Webhook_Event__c], 'This delivery is still recorded in the ledger.');
    }

    // ------------------------------------------------------------------ invoice.payment_failed

    @IsTest
    static void paymentFailedMarksTheSubscriptionPastDue() {
        Merchant__c m = merchantWithStripe();
        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = m.Id, Frequency__c = 'Monthly', Status__c = 'Active', Amount__c = 25,
            Currency__c = 'USD', Stripe_Subscription_Id__c = SUBSCRIPTION_ID
        );
        insert recurring;

        String invoiceObject = '{"id":"' + INVOICE_ID + '","object":"invoice","subscription":"' + SUBSCRIPTION_ID + '"}';

        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>{
            eventOf(m.Id, EVENT_ID, 'invoice.payment_failed', invoiceObject)
        });
        Test.stopTest();

        Assert.areEqual('Past Due', [SELECT Status__c FROM Recurring_Payment__c WHERE Id = :recurring.Id].Status__c);
    }

    /** Same nested-shape fallback as invoicePaidReadsTheSubscriptionIdFromTheNestedParentShape - the
     *  same Invoice object shape is delivered for both event types. */
    @IsTest
    static void paymentFailedReadsTheSubscriptionIdFromTheNestedParentShape() {
        Merchant__c m = merchantWithStripe();
        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = m.Id, Frequency__c = 'Monthly', Status__c = 'Active', Amount__c = 25,
            Currency__c = 'USD', Stripe_Subscription_Id__c = SUBSCRIPTION_ID
        );
        insert recurring;

        String invoiceObject = '{"id":"' + INVOICE_ID + '","object":"invoice",' +
            '"parent":{"type":"subscription_details","subscription_details":{"subscription":"' + SUBSCRIPTION_ID + '"}}}';

        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>{
            eventOf(m.Id, EVENT_ID, 'invoice.payment_failed', invoiceObject)
        });
        Test.stopTest();

        Assert.areEqual('Past Due', [SELECT Status__c FROM Recurring_Payment__c WHERE Id = :recurring.Id].Status__c);
    }

    // ------------------------------------------------------------------ customer.subscription.deleted

    @IsTest
    static void subscriptionDeletedCancelsTheRecord() {
        Merchant__c m = merchantWithStripe();
        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = m.Id, Frequency__c = 'Monthly', Status__c = 'Active', Amount__c = 25,
            Currency__c = 'USD', Stripe_Subscription_Id__c = SUBSCRIPTION_ID
        );
        insert recurring;

        String subscriptionObject = '{"id":"' + SUBSCRIPTION_ID + '","object":"subscription","status":"canceled"}';

        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>{
            eventOf(m.Id, EVENT_ID, 'customer.subscription.deleted', subscriptionObject)
        });
        Test.stopTest();

        Recurring_Payment__c after = [SELECT Status__c, Cancelled_Date__c FROM Recurring_Payment__c WHERE Id = :recurring.Id];
        Assert.areEqual('Cancelled', after.Status__c);
        Assert.areEqual(Date.today(), after.Cancelled_Date__c);
    }

    // ------------------------------------------------------------------ unrecognised event types

    @IsTest
    static void anUnrecognisedEventTypeIsAcknowledgedAndIgnored() {
        Merchant__c m = merchantWithStripe();
        String otherObject = '{"id":"whatever"}';

        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>{
            eventOf(m.Id, EVENT_ID, 'customer.updated', otherObject)
        });
        Test.stopTest();

        Assert.areEqual('Processed', [SELECT Processing_Status__c FROM Webhook_Event__c WHERE External_Event_Id__c = :EVENT_ID].Processing_Status__c);
    }

    // ------------------------------------------------------------------ idempotence

    @IsTest
    static void twoDeliveriesOfTheSameEventIdInOneBatchProduceOneLedgerRow() {
        Merchant__c m = merchantWithStripe();
        String subscriptionObject = '{"id":"' + SUBSCRIPTION_ID + '","object":"subscription","status":"canceled"}';

        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>{
            eventOf(m.Id, EVENT_ID, 'customer.subscription.deleted', subscriptionObject),
            eventOf(m.Id, EVENT_ID, 'customer.subscription.deleted', subscriptionObject)
        });
        Test.stopTest();

        Assert.areEqual(1, [SELECT COUNT() FROM Webhook_Event__c WHERE External_Event_Id__c = :EVENT_ID],
            'At-least-once delivery of the same event id in one batch must still leave exactly one row.');
    }

    @IsTest
    static void aSecondBatchForAnAlreadyLedgeredEventIdChangesNothing() {
        Merchant__c m = merchantWithStripe();
        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = m.Id, Frequency__c = 'Monthly', Status__c = 'Active', Amount__c = 25,
            Currency__c = 'USD', Stripe_Subscription_Id__c = SUBSCRIPTION_ID
        );
        insert recurring;
        insert new Webhook_Event__c(
            External_Event_Id__c = EVENT_ID, Event_Type__c = 'Other', Received_Date__c = System.now(),
            Signature_Valid__c = true, Processing_Status__c = 'Processed'
        );

        String subscriptionObject = '{"id":"' + SUBSCRIPTION_ID + '","object":"subscription","status":"canceled"}';

        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>{
            eventOf(m.Id, EVENT_ID, 'customer.subscription.deleted', subscriptionObject)
        });
        Test.stopTest();

        Assert.areEqual(1, [SELECT COUNT() FROM Webhook_Event__c WHERE External_Event_Id__c = :EVENT_ID]);
        Assert.areEqual('Active', [SELECT Status__c FROM Recurring_Payment__c WHERE Id = :recurring.Id].Status__c,
            'A redelivery already in the ledger must not be reapplied.');
    }

    @IsTest
    static void aBlankBatchIsANoOp() {
        Test.startTest();
        PayForceRecurringWebhookEventHandler.handle(new List<PayForce_Recurring_Webhook__e>());
        PayForceRecurringWebhookEventHandler.handle(null);
        Test.stopTest();

        Assert.areEqual(0, [SELECT COUNT() FROM Webhook_Event__c]);
    }
}
