/**
 * Tests for PayForceRecurringWebhookController.
 *
 * As with PayForceWebhookResourceTest, the endpoint is open to the internet, so the tests that matter
 * most are the ones proving what it refuses: an unverifiable event, a replayed delivery, an unknown
 * merchant. Every event this handler acts on is verified through PayForceStripeAdapter.fetchEvent, the
 * same callback-to-Stripe trust model PayForceWebhookResource already uses - see that class and this
 * controller's own header for why there is no Stripe-Signature/HMAC check to test here.
 */
@IsTest
private class PayForceRecurringWebhookControllerTest {

    private static final String EVENT_ID = 'evt_sub_Test123';
    private static final String SESSION_ID = 'cs_test_Webhook001';
    private static final String SUBSCRIPTION_ID = 'sub_test_Webhook001';
    private static final String INVOICE_ID = 'in_test_Webhook001';

    /**
     * Routes a mocked response by which Stripe endpoint was called. This webhook makes up to two
     * different kinds of callout in one transaction - fetchEvent's GET /v1/events/{id} and, only for
     * checkout.session.completed, PayForceStripeSubscriptionAdapter.retrieveSubscription's GET
     * /v1/subscriptions/{id} - which a single fixed-response PayForceGatewayMock cannot serve at once.
     */
    private class MultiEndpointMock implements HttpCalloutMock {
        String eventBody;
        String subscriptionBody;
        Integer eventCalls = 0;
        Integer subscriptionCalls = 0;

        public HttpResponse respond(HttpRequest request) {
            HttpResponse response = new HttpResponse();
            response.setHeader('Content-Type', 'application/json');
            if (request.getEndpoint().contains('/v1/events/')) {
                eventCalls++;
                response.setStatusCode(200);
                response.setBody(eventBody);
            } else if (request.getEndpoint().contains('/v1/subscriptions/')) {
                subscriptionCalls++;
                response.setStatusCode(200);
                response.setBody(subscriptionBody);
            } else {
                response.setStatusCode(404);
                response.setBody('{}');
            }
            return response;
        }
    }

    // ------------------------------------------------------------------ fixtures

    private static String eventEnvelope(String eventId, String type, String objectJson) {
        return '{"id":"' + eventId + '","object":"event","type":"' + type + '","data":{"object":' + objectJson + '}}';
    }

    private static String subscriptionJson() {
        return '{"id":"' + SUBSCRIPTION_ID + '","object":"subscription","status":"active",' +
            '"customer":"cus_test_Webhook","current_period_end":1735689600}';
    }

    /** Points RestContext at the endpoint the way Stripe would. */
    private static void request(String merchantIdText, String body) {
        RestRequest req = new RestRequest();
        req.requestURI = '/services/apexrest/gatewayforce/webhook/stripe/subscription/' + merchantIdText;
        req.httpMethod = 'POST';
        req.requestBody = (body == null) ? null : Blob.valueOf(body);
        RestContext.request = req;
        RestContext.response = new RestResponse();
    }

    private static Integer status() {
        return RestContext.response.statusCode;
    }

    private static Merchant__c merchantWithStripe() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true, 'Stripe');
        return m;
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
        MultiEndpointMock mock = new MultiEndpointMock();
        mock.eventBody = eventEnvelope(EVENT_ID, 'checkout.session.completed', sessionObject);
        mock.subscriptionBody = subscriptionJson();
        Test.setMock(HttpCalloutMock.class, mock);

        request(m.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceRecurringWebhookController.handle();
        Test.stopTest();

        Assert.areEqual(200, status());
        Assert.areEqual(1, mock.eventCalls);
        Assert.areEqual(1, mock.subscriptionCalls, 'The billing period is read back from the fresh Subscription.');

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
        MultiEndpointMock mock = new MultiEndpointMock();
        mock.eventBody = eventEnvelope(EVENT_ID, 'checkout.session.completed', sessionObject);
        mock.subscriptionBody = subscriptionJson();
        Test.setMock(HttpCalloutMock.class, mock);

        request(m.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceRecurringWebhookController.handle();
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
        MultiEndpointMock mock = new MultiEndpointMock();
        mock.eventBody = eventEnvelope(EVENT_ID, 'checkout.session.completed', sessionObject);
        mock.subscriptionBody = subscriptionJson();
        Test.setMock(HttpCalloutMock.class, mock);

        request(m.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceRecurringWebhookController.handle();
        Test.stopTest();

        Assert.areEqual(200, status());
        Assert.areEqual('Active', [SELECT Status__c FROM Recurring_Payment__c LIMIT 1].Status__c);
    }

    @IsTest
    static void checkoutSessionCompletedForAnUnknownSessionIsIgnoredNotFailed() {
        Merchant__c m = merchantWithStripe();
        // No Recurring_Payment__c carries this session id.
        String sessionObject = '{"id":"cs_unknown","object":"checkout.session","subscription":"' + SUBSCRIPTION_ID + '"}';
        MultiEndpointMock mock = new MultiEndpointMock();
        mock.eventBody = eventEnvelope(EVENT_ID, 'checkout.session.completed', sessionObject);
        mock.subscriptionBody = subscriptionJson();
        Test.setMock(HttpCalloutMock.class, mock);

        request(m.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceRecurringWebhookController.handle();
        Test.stopTest();

        Assert.areEqual(200, status());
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
        MultiEndpointMock mock = new MultiEndpointMock();
        mock.eventBody = eventEnvelope(EVENT_ID, 'invoice.paid', invoiceObject);
        Test.setMock(HttpCalloutMock.class, mock);

        request(m.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceRecurringWebhookController.handle();
        Test.stopTest();

        Assert.areEqual(200, status());

        List<Payment__c> payments = [
            SELECT Amount__c, Currency__c, Status__c, Payment_Type__c, Recurring_Payment__c, Stripe_Invoice_Id__c,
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
        Assert.areEqual('Auto', payment.Capture_Type__c);
        Assert.areEqual('Payment Link', payment.Initiation_Channel__c);
        Assert.areEqual(recurring.Id, payment.Recurring_Payment__c);
        Assert.areEqual(m.Id, payment.Merchant__c);
        Assert.isNotNull(payment.Processed_Date__c);

        Recurring_Payment__c after = [SELECT Status__c, Next_Billing_Date__c FROM Recurring_Payment__c WHERE Id = :recurring.Id];
        Assert.areEqual('Active', after.Status__c);
        Assert.isNotNull(after.Next_Billing_Date__c);

        Webhook_Event__c row = [SELECT Payment__c FROM Webhook_Event__c WHERE External_Event_Id__c = :EVENT_ID];
        Assert.areEqual(payment.Id, row.Payment__c);
    }

    /**
     * Two different Stripe event ids reporting the same invoice - the shape a genuine redelivery
     * under a fresh delivery id would take. The Webhook_Event__c ledger alone would not catch this
     * (the external event id differs each time), so Payment__c.Stripe_Invoice_Id__c's own uniqueness
     * is what stops the second one from minting a duplicate Payment__c.
     */
    @IsTest
    static void aSecondEventForTheSameInvoiceNeverDuplicatesThePayment() {
        /*
         * A real second delivery arrives as its own HTTP request - its own Apex transaction - so its
         * callout is never blocked by DML the first delivery already committed. Two direct handle()
         * calls in one test method do not have that luxury: both share this method's single,
         * still-open transaction, so the second call's fetchEvent callout would trip Apex's "you have
         * uncommitted work pending" rule on the first call's own inserts and fail before it ever
         * reaches the idempotency check this test means to exercise. Simulating "the first delivery
         * already landed" by inserting the Payment__c it would have created - rather than actually
         * driving handle() twice - tests the same applyInvoicePaid early-return without that artifact.
         */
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
        MultiEndpointMock mock = new MultiEndpointMock();
        mock.eventBody = eventEnvelope('evt_sub_Test124', 'invoice.paid', invoiceObject);
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        request(m.Id, '{"id":"evt_sub_Test124"}');
        PayForceRecurringWebhookController.handle();
        Test.stopTest();

        Assert.areEqual(200, status());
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
        MultiEndpointMock mock = new MultiEndpointMock();
        mock.eventBody = eventEnvelope(EVENT_ID, 'invoice.payment_failed', invoiceObject);
        Test.setMock(HttpCalloutMock.class, mock);

        request(m.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceRecurringWebhookController.handle();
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
        MultiEndpointMock mock = new MultiEndpointMock();
        mock.eventBody = eventEnvelope(EVENT_ID, 'customer.subscription.deleted', subscriptionObject);
        Test.setMock(HttpCalloutMock.class, mock);

        request(m.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceRecurringWebhookController.handle();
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
        MultiEndpointMock mock = new MultiEndpointMock();
        mock.eventBody = eventEnvelope(EVENT_ID, 'customer.updated', otherObject);
        Test.setMock(HttpCalloutMock.class, mock);

        request(m.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceRecurringWebhookController.handle();
        Test.stopTest();

        Assert.areEqual(200, status(), 'An unrecognised type is still acknowledged, never a failure.');
        Assert.areEqual('Processed', [SELECT Processing_Status__c FROM Webhook_Event__c WHERE External_Event_Id__c = :EVENT_ID].Processing_Status__c);
    }

    // ------------------------------------------------------------------ rejections

    @IsTest
    static void aRedeliveredEventIsAcknowledgedWithoutACallout() {
        Merchant__c m = merchantWithStripe();
        String subscriptionObject = '{"id":"' + SUBSCRIPTION_ID + '","object":"subscription"}';
        MultiEndpointMock mock = new MultiEndpointMock();
        mock.eventBody = eventEnvelope(EVENT_ID, 'customer.subscription.deleted', subscriptionObject);
        Test.setMock(HttpCalloutMock.class, mock);

        request(m.Id, '{"id":"' + EVENT_ID + '"}');
        Test.startTest();
        PayForceRecurringWebhookController.handle();

        request(m.Id, '{"id":"' + EVENT_ID + '"}');
        PayForceRecurringWebhookController.handle();
        Test.stopTest();

        Assert.areEqual(200, status());
        Assert.areEqual(1, mock.eventCalls, 'A redelivery must never re-verify with Stripe.');
        Assert.areEqual(1, [SELECT COUNT() FROM Webhook_Event__c WHERE External_Event_Id__c = :EVENT_ID]);
    }

    @IsTest
    static void aMalformedMerchantIdIsRejected() {
        request('not-a-real-id', '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceRecurringWebhookController.handle();
        Test.stopTest();

        Assert.areEqual(400, status());
    }

    @IsTest
    static void aBodyWithNoEventIdIsRejected() {
        Merchant__c m = merchantWithStripe();
        request(m.Id, '{"not":"an event"}');

        Test.startTest();
        PayForceRecurringWebhookController.handle();
        Test.stopTest();

        Assert.areEqual(400, status());
    }

    @IsTest
    static void aMerchantWithNoActiveGatewayIsRejected() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        request(m.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceRecurringWebhookController.handle();
        Test.stopTest();

        Assert.areEqual(404, status());
    }

    @IsTest
    static void anEventStripeDoesNotRecogniseIsRejected() {
        Merchant__c m = merchantWithStripe();
        Test.setMock(HttpCalloutMock.class, new NotFoundMock());

        request(m.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceRecurringWebhookController.handle();
        Test.stopTest();

        Assert.areEqual(401, status());
        Assert.isTrue([SELECT COUNT() FROM Webhook_Event__c] == 0, 'An unverifiable event is never recorded.');
    }

    /** Stripe returning a 404 for the claimed event id - the shape a forged event id takes. */
    private class NotFoundMock implements HttpCalloutMock {
        public HttpResponse respond(HttpRequest request) {
            HttpResponse response = new HttpResponse();
            response.setStatusCode(404);
            response.setBody('{"error":{"message":"No such event."}}');
            return response;
        }
    }
}
