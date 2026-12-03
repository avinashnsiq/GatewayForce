/**
 * Tests for PayForceWebhookResourceGuest.
 *
 * The endpoint is open to the internet, so the tests that matter most are the ones proving what it
 * refuses: a forged body, a replayed delivery, an unknown merchant. The happy path is the easy part.
 */
@IsTest
private class PayForceWebhookResourceGuestTest {

    private static final String INTENT = 'pi_3Test123';
    private static final String EVENT_ID = 'evt_1Test123';

    // ------------------------------------------------------------------ fixtures

    private static Merchant__c merchant;
    private static Payment__c payment;

    private static void setUp() {
        merchant = new Merchant__c(Name = 'Webhook Test Co');
        insert merchant;

        insert new Gateway_Connection__c(
            Name = 'Stripe Sandbox',
            Merchant__c = merchant.Id,
            Gateway_Name__c = 'Stripe',
            Environment__c = 'Sandbox',
            Named_Credential_API_Name__c = 'GatewayForce_Stripe_Sandbox',
            Connection_Status__c = 'Tested',
            Is_Active__c = true
        );

        payment = new Payment__c(
            Merchant__c = merchant.Id,
            Amount__c = 12.34,
            Status__c = 'Authorized',
            Gateway_Transaction_Token__c = INTENT
        );
        insert payment;
    }

    private static String stripeEvent(String type, String extra) {
        return '{"id":"' + EVENT_ID + '","object":"event","type":"' + type +
            '","data":{"object":{"id":"' + INTENT + '","object":"payment_intent"' + extra + '}}}';
    }

    /** Points RestContext at the endpoint the way Stripe would. */
    private static void request(String merchantIdText, String body) {
        RestRequest req = new RestRequest();
        req.requestURI = '/services/apexrest/gatewayforce/webhook/stripe/' + merchantIdText;
        req.httpMethod = 'POST';
        req.requestBody = (body == null) ? null : Blob.valueOf(body);
        RestContext.request = req;
        RestContext.response = new RestResponse();
    }

    private static Integer status() {
        return RestContext.response.statusCode;
    }

    // ------------------------------------------------------------------ happy path

    @IsTest
    static void aRealEventMovesThePaymentAndIsRecorded() {
        setUp();
        // Stripe's own answer is what the handler acts on, so that is what the mock returns.
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, stripeEvent('payment_intent.succeeded', '')));
        request(merchant.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceWebhookResourceGuest.handle();
        Test.stopTest();

        Assert.areEqual(200, status(), 'A verified event is acknowledged.');

        Payment__c after = [SELECT Status__c, Processed_Date__c FROM Payment__c WHERE Id = :payment.Id];
        Assert.areEqual('Captured', after.Status__c, 'payment_intent.succeeded means the money was taken.');
        Assert.isNotNull(after.Processed_Date__c, 'A capture stamps when it happened.');

        Webhook_Event__c row = [
            SELECT External_Event_Id__c, Event_Type__c, Processing_Status__c, Signature_Valid__c, Payment__c
            FROM Webhook_Event__c
            WHERE External_Event_Id__c = :EVENT_ID
        ];
        Assert.areEqual('payment.captured', row.Event_Type__c, 'The Stripe type maps onto our picklist.');
        Assert.areEqual('Processed', row.Processing_Status__c, 'Nothing threw, so it processed.');
        Assert.isTrue(row.Signature_Valid__c, 'Verified against Stripe counts as valid.');
        Assert.areEqual(payment.Id, row.Payment__c, 'The event is linked to the payment it moved.');
    }

    /**
     * An ACH payment that sat at Pending (PayForceCheckoutController.pendingVerification - the
     * microdeposit-verification case) has never had its link spent or its request marked Paid,
     * unlike every other payment this class tests: those all start life Authorized, which is
     * already settled by the time any webhook runs. Captured arriving from Pending is the one
     * transition where PayForceWebhookEventHandler has to do that settlement itself.
     */
    @IsTest
    static void aVerifiedAchPaymentSettlesItsLinkOnlyOnceItIsActuallyCaptured() {
        Merchant__c pendingMerchant = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(pendingMerchant, true, 'Stripe');
        Payment_Request__c request = PayForceTestDataFactory.request(pendingMerchant, 75);
        Payment_Link__c link = PayForceTestDataFactory.link(request, 'ach_pending_settlement_token');

        Payment__c pendingPayment = new Payment__c(
            Merchant__c = pendingMerchant.Id,
            Amount__c = 75,
            Status__c = 'Pending',
            Gateway_Transaction_Token__c = INTENT,
            Payment_Link__c = link.Id
        );
        insert pendingPayment;

        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, stripeEvent('payment_intent.succeeded', '')));
        request(pendingMerchant.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceWebhookResourceGuest.handle();
        Test.stopTest();

        Assert.areEqual(200, status());
        Assert.areEqual('Captured', [SELECT Status__c FROM Payment__c WHERE Id = :pendingPayment.Id].Status__c);

        Payment_Link__c settledLink = [SELECT Use_Count__c FROM Payment_Link__c WHERE Id = :link.Id];
        Assert.areEqual(1, settledLink.Use_Count__c,
            'A verified ACH payment must spend its link, the same as any other completed payment.');
        Payment_Request__c settledRequest = [SELECT Status__c FROM Payment_Request__c WHERE Id = :request.Id];
        Assert.areEqual('Paid', settledRequest.Status__c);
    }

    @IsTest
    static void anAuthorizationEventMarksThePaymentAuthorized() {
        setUp();
        payment.Status__c = 'Pending';
        update payment;

        Test.setMock(
            HttpCalloutMock.class,
            new PayForceGatewayMock(200, stripeEvent('payment_intent.amount_capturable_updated', ''))
        );
        request(merchant.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceWebhookResourceGuest.handle();
        Test.stopTest();

        Assert.areEqual('Authorized', [SELECT Status__c FROM Payment__c WHERE Id = :payment.Id].Status__c,
            'A capturable intent is an authorization.');
    }

    @IsTest
    static void aFailedIntentMarksThePaymentFailed() {
        setUp();
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, stripeEvent('payment_intent.payment_failed', '')));
        request(merchant.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceWebhookResourceGuest.handle();
        Test.stopTest();

        Assert.areEqual('Failed', [SELECT Status__c FROM Payment__c WHERE Id = :payment.Id].Status__c,
            'A failed intent must not leave the payment looking authorized.');
    }

    @IsTest
    static void aDisputeMarksThePaymentDisputed() {
        setUp();
        String disputeEvent = '{"id":"' + EVENT_ID + '","type":"charge.dispute.created",' +
            '"data":{"object":{"id":"dp_1","object":"dispute","payment_intent":"' + INTENT + '"}}}';
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, disputeEvent));
        request(merchant.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceWebhookResourceGuest.handle();
        Test.stopTest();

        Assert.areEqual('Disputed', [SELECT Status__c FROM Payment__c WHERE Id = :payment.Id].Status__c,
            'A dispute object points at its intent rather than being one.');
    }

    // ------------------------------------------------------------------ partial vs whole refunds

    @IsTest
    static void aPartRefundIsNotReportedAsAWholeOne() {
        setUp();
        String charge = '{"id":"' + EVENT_ID + '","type":"charge.refunded","data":{"object":' +
            '{"id":"ch_1","object":"charge","payment_intent":"' + INTENT + '","amount":1234,"amount_refunded":500}}}';
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, charge));
        request(merchant.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceWebhookResourceGuest.handle();
        Test.stopTest();

        Assert.areEqual('Partially Refunded', [SELECT Status__c FROM Payment__c WHERE Id = :payment.Id].Status__c,
            'Only part of the money went back.');
    }

    @IsTest
    static void afullRefundIsReportedAsRefunded() {
        setUp();
        String charge = '{"id":"' + EVENT_ID + '","type":"charge.refunded","data":{"object":' +
            '{"id":"ch_1","object":"charge","payment_intent":"' + INTENT + '","amount":1234,"amount_refunded":1234}}}';
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, charge));
        request(merchant.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceWebhookResourceGuest.handle();
        Test.stopTest();

        Assert.areEqual('Refunded', [SELECT Status__c FROM Payment__c WHERE Id = :payment.Id].Status__c,
            'Every cent went back.');
    }

    // ------------------------------------------------------------------ what it refuses

    @IsTest
    static void aForgedBodyIsRejectedBecauseStripeHasNeverHeardOfIt() {
        setUp();
        // The attacker posts a perfectly formed payload claiming a capture. Stripe says no such event.
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(404, '{"error":{"message":"No such event"}}'));
        request(merchant.Id, '{"id":"evt_forged","type":"payment_intent.succeeded"}');

        Test.startTest();
        PayForceWebhookResourceGuest.handle();
        Test.stopTest();

        Assert.areEqual(401, status(), 'An event Stripe cannot confirm is refused.');
        Assert.areEqual('Authorized', [SELECT Status__c FROM Payment__c WHERE Id = :payment.Id].Status__c,
            'The forged capture must not have moved the payment.');
        Assert.areEqual(0, [SELECT COUNT() FROM Webhook_Event__c], 'Nothing unverified is recorded.');
    }

    @IsTest
    static void aReplayedDeliveryIsAcknowledgedWithoutBeingAppliedTwice() {
        setUp();
        insert new Webhook_Event__c(
            External_Event_Id__c = EVENT_ID,
            Event_Type__c = 'payment.captured',
            Processing_Status__c = 'Processed',
            Received_Date__c = System.now()
        );
        // The endpoint cannot read the ledger as a guest, so a replay is confirmed like any other
        // event and it is the handler that recognises it.
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, stripeEvent('payment_intent.succeeded', '')));
        request(merchant.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceWebhookResourceGuest.handle();
        Test.stopTest();

        Assert.areEqual(200, status(), 'Stripe must get a 2xx or it keeps retrying forever.');
        Assert.areEqual(1, [SELECT COUNT() FROM Webhook_Event__c], 'The replay adds no second row.');
        Assert.areEqual('Authorized', [SELECT Status__c FROM Payment__c WHERE Id = :payment.Id].Status__c,
            'A replay is dropped by the handler before it can touch anything.');
    }

    @IsTest
    static void aBodyWithNoEventIdIsRejected() {
        setUp();
        request(merchant.Id, '{"nothing":"useful"}');

        Test.startTest();
        PayForceWebhookResourceGuest.handle();
        Test.stopTest();

        Assert.areEqual(400, status(), 'Without an id there is nothing to verify.');
    }

    @IsTest
    static void anEmptyBodyIsRejected() {
        setUp();
        request(merchant.Id, null);

        Test.startTest();
        PayForceWebhookResourceGuest.handle();
        Test.stopTest();

        Assert.areEqual(400, status(), 'An empty post is not an event.');
    }

    @IsTest
    static void aUrlWithoutAMerchantIdIsRejected() {
        setUp();
        request('not-an-id', '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceWebhookResourceGuest.handle();
        Test.stopTest();

        Assert.areEqual(400, status(), 'The merchant is named in the URL and has to be real.');
    }

    @IsTest
    static void aMerchantWithNoActiveGatewayIsRejected() {
        Merchant__c orphan = new Merchant__c(Name = 'No Gateway Co');
        insert orphan;
        request(orphan.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceWebhookResourceGuest.handle();
        Test.stopTest();

        Assert.areEqual(404, status(), 'With no connection there is no key to verify the event with.');
    }

    // ------------------------------------------------------------------ tolerance

    @IsTest
    static void anEventForAnUnknownIntentIsStillRecorded() {
        setUp();
        String other = '{"id":"' + EVENT_ID + '","type":"payment_intent.succeeded",' +
            '"data":{"object":{"id":"pi_someone_elses","object":"payment_intent"}}}';
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, other));
        request(merchant.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceWebhookResourceGuest.handle();
        Test.stopTest();

        Assert.areEqual(200, status(), 'A real event we have no payment for is still a real event.');
        Webhook_Event__c row = [SELECT Processing_Status__c, Payment__c FROM Webhook_Event__c LIMIT 1];
        Assert.areEqual('Processed', row.Processing_Status__c, 'Nothing failed; there was simply nothing to move.');
        Assert.isNull(row.Payment__c, 'It links to no payment because none matched.');
    }

    @IsTest
    static void anUnmappedEventTypeIsFiledAsOther() {
        setUp();
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, stripeEvent('customer.created', '')));
        request(merchant.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceWebhookResourceGuest.handle();
        Test.stopTest();

        Assert.areEqual('Other', [SELECT Event_Type__c FROM Webhook_Event__c LIMIT 1].Event_Type__c,
            'An unrecognised type must not blow up the picklist.');
    }

    // ------------------------------------------------------------------ one URL, both kinds of event

    /**
     * The merchant is only ever given this one URL - see PayForceConfigController.getWebhookUrl and
     * PayForceWebhookResourceGuest's own header on why a second endpoint for recurring events was rejected.
     * A subscription event type has to reach PayForceRecurringWebhookEventHandler, not
     * PayForceWebhookEventHandler, from this same endpoint.
     */
    @IsTest
    static void aSubscriptionEventTypeRoutesToTheRecurringHandlerNotThePaymentOne() {
        setUp();
        String subscriptionId = 'sub_1Test123';
        Recurring_Payment__c recurring = new Recurring_Payment__c(
            Merchant__c = merchant.Id, Frequency__c = 'Monthly', Status__c = 'Active',
            Amount__c = 25, Currency__c = 'USD', Stripe_Subscription_Id__c = subscriptionId
        );
        insert recurring;

        String subscriptionEvent = '{"id":"' + EVENT_ID + '","type":"customer.subscription.deleted",' +
            '"data":{"object":{"id":"' + subscriptionId + '","object":"subscription","status":"canceled"}}}';
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, subscriptionEvent));
        request(merchant.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceWebhookResourceGuest.handle();
        Test.stopTest();

        Assert.areEqual(200, status(), 'A verified subscription event is acknowledged same as any other.');
        Assert.areEqual('Cancelled', [SELECT Status__c FROM Recurring_Payment__c WHERE Id = :recurring.Id].Status__c,
            'Reaching PayForceRecurringWebhookEventHandler is the only way this status changes.');
        Assert.areEqual('Authorized', [SELECT Status__c FROM Payment__c WHERE Id = :payment.Id].Status__c,
            'A subscription event must never be run through the one-time Payment__c path.');
    }

    @IsTest
    static void aOneTimeEventTypeStillGoesThroughThePaymentPath() {
        setUp();
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, stripeEvent('payment_intent.succeeded', '')));
        request(merchant.Id, '{"id":"' + EVENT_ID + '"}');

        Test.startTest();
        PayForceWebhookResourceGuest.handle();
        Test.stopTest();

        Assert.areEqual(0, [SELECT COUNT() FROM Recurring_Payment__c],
            'A one-time event must never create or touch a Recurring_Payment__c.');
        Assert.areEqual('Captured', [SELECT Status__c FROM Payment__c WHERE Id = :payment.Id].Status__c);
    }
}