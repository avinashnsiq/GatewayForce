/**
 * Tests for the Razorpay webhook: PayForceRazorpayWebhookVerifier (the HMAC), PayForceRazorpayWebhookHandler (what a
 * verified event means) and PayForceRazorpayReconcileJob (recording a payment the payer's browser never reported).
 *
 * Every Razorpay call is answered by a mock, and every secret here is a throwaway string.
 */
@IsTest
private class PayForceRazorpayWebhookTest {

    private static final String KEY_ID = 'rzp_test_throwaway';
    private static final String KEY_SECRET = 'throwaway-key-secret';
    private static final String WEBHOOK_SECRET = 'throwaway-webhook-secret';
    private static final String ORDER_ID = 'order_WH123';
    private static final String PAYMENT_ID = 'pay_WH456';

    private class RouteMock implements HttpCalloutMock {
        Map<String, HttpResponse> routes = new Map<String, HttpResponse>();
        List<HttpRequest> requests = new List<HttpRequest>();

        RouteMock route(String methodAndPath, Integer status, String body) {
            HttpResponse response = new HttpResponse();
            response.setStatusCode(status);
            response.setBody(body);
            routes.put(methodAndPath, response);
            return this;
        }

        public HttpResponse respond(HttpRequest request) {
            requests.add(request);
            String path = request.getEndpoint().substringAfter('callout:').substringAfter('/');
            String key = request.getMethod() + ' /' + path;
            if (!routes.containsKey(key)) {
                HttpResponse missing = new HttpResponse();
                missing.setStatusCode(404);
                missing.setBody('{"error":{"description":"No route for ' + key + '"}}');
                return missing;
            }
            return routes.get(key);
        }
    }

    private class Fixture {
        Merchant__c merchant;
        Gateway_Connection__c gateway;
        Payment_Link__c link;
        String receipt;
    }

    private static Fixture fixture(Decimal amount, Boolean active) {
        Fixture f = new Fixture();
        f.merchant = PayForceTestDataFactory.merchant();
        f.gateway = PayForceTestDataFactory.gateway(f.merchant, active, 'Razorpay');
        f.gateway.Publishable_Key__c = KEY_ID;
        f.gateway.Razorpay_Key_Secret__c = KEY_SECRET;
        f.gateway.Razorpay_Webhook_Secret__c = WEBHOOK_SECRET;
        update f.gateway;
        Payment_Request__c request = PayForceTestDataFactory.request(f.merchant, amount);
        f.link = PayForceTestDataFactory.link(request, 'tok_rzp_wh_' + String.valueOf(Math.abs(Crypto.getRandomInteger())));
        f.receipt = [SELECT Name FROM Payment_Link__c WHERE Id = :f.link.Id].Name;
        return f;
    }

    private static String eventBody(String event, String paymentId, String orderId, String status, Long amount) {
        return '{"entity":"event","event":"' + event + '","created_at":1760000000,"payload":{"payment":{"entity":{' +
            '"id":"' + paymentId + '","order_id":"' + orderId + '","status":"' + status + '","amount":' + amount +
            ',"currency":"USD","method":"card","card":{"type":"debit"}}}}}';
    }

    private static RestRequest requestFor(String body, String secret) {
        RestRequest request = new RestRequest();
        request.headers.put('x-razorpay-signature', PayForceRazorpayWebhookVerifier.hmacHex(secret, body));
        request.headers.put('X-Razorpay-Event-Id', 'evt_' + PAYMENT_ID);
        request.requestBody = Blob.valueOf(body);
        return request;
    }

    private static PayForceWebhookEvent parsed(PayForceWebhookVerification verdict) {
        Webhook_Gateway__mdt cfg = new Webhook_Gateway__mdt(
            Event_Id_Path__c = 'notificationId', Event_Type_Path__c = 'eventType',
            Data_Path__c = 'payment', Merchant_Path__c = 'merchantId'
        );
        return PayForceWebhookEvent.parse('razorpay', verdict.body, cfg);
    }

    private static String reconcileBody(String orderId, Long amount, String receipt) {
        return '{"id":"' + orderId + '","amount":' + amount + ',"currency":"USD","receipt":"' + receipt + '"}';
    }

    private static String paymentJson(String status, Long amount, String orderId) {
        return '{"id":"' + PAYMENT_ID + '","order_id":"' + orderId + '","amount":' + amount +
            ',"currency":"USD","status":"' + status + '","method":"upi"}';
    }

    // ------------------------------------------------------------------ verifier

    @IsTest
    static void aDeliverySignedWithTheWebhookSecretIsTrustedAndRebuilt() {
        Fixture f = fixture(25, true);
        String body = eventBody('payment.captured', PAYMENT_ID, ORDER_ID, 'captured', 2500);

        Test.startTest();
        PayForceWebhookVerification verdict = new PayForceRazorpayWebhookVerifier().verify(null, requestFor(body, WEBHOOK_SECRET), body);
        Test.stopTest();

        Assert.isTrue(verdict.trusted, 'reason=' + verdict.reason);
        Map<String, Object> rebuilt = (Map<String, Object>) JSON.deserializeUntyped(verdict.body);
        Assert.areEqual('evt_' + PAYMENT_ID, rebuilt.get('notificationId'), 'Razorpay\'s own event id is the dedupe key (header read case-insensitively).');
        Assert.areEqual('payment.captured', rebuilt.get('eventType'));
        Assert.areEqual(String.valueOf(f.merchant.Id), rebuilt.get('merchantId'));
        Assert.areEqual(String.valueOf(f.gateway.Id), rebuilt.get('connectionId'));
        Map<String, Object> payment = (Map<String, Object>) rebuilt.get('payment');
        Assert.areEqual(PAYMENT_ID, payment.get('id'));
        Assert.areEqual(ORDER_ID, payment.get('orderId'));
        Assert.areEqual('debit', payment.get('cardType'));
    }

    @IsTest
    static void aDeliverySignedWithAnyOtherSecretIsRefused() {
        fixture(25, true);
        String body = eventBody('payment.captured', PAYMENT_ID, ORDER_ID, 'captured', 2500);

        Test.startTest();
        PayForceWebhookVerification wrongSecret = new PayForceRazorpayWebhookVerifier().verify(
            null, requestFor(body, 'someone-elses-secret'), body
        );
        // The right signature over a different body - a tampered amount.
        RestRequest tampered = requestFor(body, WEBHOOK_SECRET);
        String altered = body.replace('2500', '1');
        PayForceWebhookVerification tamperedVerdict = new PayForceRazorpayWebhookVerifier().verify(null, tampered, altered);
        PayForceWebhookVerification unsigned = new PayForceRazorpayWebhookVerifier().verify(null, new RestRequest(), body);
        Test.stopTest();

        Assert.isFalse(wrongSecret.trusted);
        Assert.isFalse(wrongSecret.acknowledge, 'A forged delivery is told so (401).');
        Assert.isFalse(tamperedVerdict.trusted, 'The signature covers the exact bytes.');
        Assert.isFalse(unsigned.trusted);
    }

    @IsTest
    static void aConnectionThatIsNoLongerActiveStillVerifiesItsDeliveries() {
        Fixture f = fixture(25, false);
        String body = eventBody('payment.captured', PAYMENT_ID, ORDER_ID, 'captured', 2500);

        Test.startTest();
        PayForceWebhookVerification verdict = new PayForceRazorpayWebhookVerifier().verify(null, requestFor(body, WEBHOOK_SECRET), body);
        Test.stopTest();

        Assert.isTrue(verdict.trusted, 'Razorpay keeps delivering after a gateway switch; those payments really happened.');
    }

    @IsTest
    static void aGenuineEventThatIsNotAPaymentEventIsAcknowledgedAndDropped() {
        fixture(25, true);
        String body = '{"event":"refund.processed","payload":{"refund":{"entity":{"id":"rfnd_1"}}}}';

        Test.startTest();
        PayForceWebhookVerification verdict = new PayForceRazorpayWebhookVerifier().verify(null, requestFor(body, WEBHOOK_SECRET), body);
        Test.stopTest();

        Assert.isFalse(verdict.trusted);
        Assert.isTrue(verdict.acknowledge, 'Not ours to act on, but genuine - answered 2xx so Razorpay stops retrying.');
    }

    // ------------------------------------------------------------------ handler

    private static Webhook_Route__mdt route() {
        return new Webhook_Route__mdt();
    }

    @IsTest
    static void aPaymentCheckoutAlreadyRecordedNeedsNothing() {
        Fixture f = fixture(25, true);
        Payment__c existing = PayForceTestDataFactory.capturedPayment(f.merchant, f.gateway, 25);
        update new Payment__c(Id = existing.Id, Gateway_Transaction_Token__c = PAYMENT_ID);
        String body = eventBody('payment.captured', PAYMENT_ID, ORDER_ID, 'captured', 2500);
        PayForceWebhookEvent event = parsed(new PayForceRazorpayWebhookVerifier().verify(null, requestFor(body, WEBHOOK_SECRET), body));

        Test.startTest();
        String note = new PayForceRazorpayWebhookHandler().handle(event, route());
        Test.stopTest();

        Assert.isTrue(note.contains('no change'), note);
        Assert.areEqual(0, [SELECT COUNT() FROM AsyncApexJob WHERE ApexClass.Name = 'PayForceRazorpayReconcileJob'],
            'Nothing is missing, so nothing is queued.');
    }

    @IsTest
    static void aPaymentNobodyRecordedIsQueuedForReconciliation() {
        Fixture f = fixture(25, true);
        String body = eventBody('payment.captured', PAYMENT_ID, ORDER_ID, 'captured', 2500);
        PayForceWebhookEvent event = parsed(new PayForceRazorpayWebhookVerifier().verify(null, requestFor(body, WEBHOOK_SECRET), body));
        // Test.stopTest() runs the queued job, which asks Razorpay. The order it gets back is not this app's (no
        // receipt names a link), so the job ends there instead of re-queueing itself, which a test may not do.
        Test.setMock(HttpCalloutMock.class, new RouteMock().route('GET /v1/orders/' + ORDER_ID, 200, reconcileBody(ORDER_ID, 2500, 'not-ours')));

        Test.startTest();
        String note = new PayForceRazorpayWebhookHandler().handle(event, route());
        Test.stopTest();

        Assert.isTrue(note.contains('reconciliation queued'), note);
        Assert.areEqual(1, [SELECT COUNT() FROM AsyncApexJob WHERE ApexClass.Name = 'PayForceRazorpayReconcileJob']);
    }

    @IsTest
    static void aPendingPaymentRazorpayCapturedIsMovedToCaptured() {
        Fixture f = fixture(25, true);
        Payment__c pending = PayForceTestDataFactory.payment(f.merchant, f.gateway, 25, 'Pending');
        update new Payment__c(Id = pending.Id, Gateway_Transaction_Token__c = PAYMENT_ID);
        String body = eventBody('payment.captured', PAYMENT_ID, ORDER_ID, 'captured', 2500);
        PayForceWebhookEvent event = parsed(new PayForceRazorpayWebhookVerifier().verify(null, requestFor(body, WEBHOOK_SECRET), body));

        Test.startTest();
        String note = new PayForceRazorpayWebhookHandler().handle(event, route());
        Test.stopTest();

        Assert.isTrue(note.contains('Queued Captured'), note);
        Assert.areEqual('Captured', [SELECT Status__c FROM Payment__c WHERE Id = :pending.Id].Status__c);
    }

    @IsTest
    static void aLateCapturedEventNeverPullsARefundedPaymentBack() {
        Fixture f = fixture(25, true);
        Payment__c refunded = PayForceTestDataFactory.payment(f.merchant, f.gateway, 25, 'Refunded');
        update new Payment__c(Id = refunded.Id, Gateway_Transaction_Token__c = PAYMENT_ID);
        String body = eventBody('payment.captured', PAYMENT_ID, ORDER_ID, 'captured', 2500);
        PayForceWebhookEvent event = parsed(new PayForceRazorpayWebhookVerifier().verify(null, requestFor(body, WEBHOOK_SECRET), body));

        Test.startTest();
        new PayForceRazorpayWebhookHandler().handle(event, route());
        Test.stopTest();

        Assert.areEqual('Refunded', [SELECT Status__c FROM Payment__c WHERE Id = :refunded.Id].Status__c);
    }

    @IsTest
    static void aFailedEventOnlyFailsAPaymentThatWasWaiting() {
        Fixture f = fixture(25, true);
        Payment__c pending = PayForceTestDataFactory.payment(f.merchant, f.gateway, 25, 'Pending');
        update new Payment__c(Id = pending.Id, Gateway_Transaction_Token__c = PAYMENT_ID);
        String body = eventBody('payment.failed', PAYMENT_ID, ORDER_ID, 'failed', 2500);
        PayForceWebhookEvent event = parsed(new PayForceRazorpayWebhookVerifier().verify(null, requestFor(body, WEBHOOK_SECRET), body));

        Test.startTest();
        new PayForceRazorpayWebhookHandler().handle(event, route());
        Test.stopTest();

        Assert.areEqual('Failed', [SELECT Status__c FROM Payment__c WHERE Id = :pending.Id].Status__c);
    }

    @IsTest
    static void aFailedPaymentNobodyRecordedIsLeftAloneBecauseThePayerMayRetry() {
        fixture(25, true);
        String body = eventBody('payment.failed', 'pay_NEVER_RECORDED', ORDER_ID, 'failed', 2500);
        PayForceWebhookEvent event = parsed(new PayForceRazorpayWebhookVerifier().verify(null, requestFor(body, WEBHOOK_SECRET), body));

        Test.startTest();
        String note = new PayForceRazorpayWebhookHandler().handle(event, route());
        Test.stopTest();

        Assert.isTrue(note.contains('nothing to correct'), note);
        Assert.areEqual(0, [SELECT COUNT() FROM Payment__c]);
        Assert.areEqual(0, [SELECT COUNT() FROM AsyncApexJob WHERE ApexClass.Name = 'PayForceRazorpayReconcileJob']);
    }

    // ------------------------------------------------------------------ reconcile

    @IsTest
    static void aPaymentTheBrowserNeverReportedIsRecordedFromRazorpaysOwnRecords() {
        Fixture f = fixture(25.5, true);
        RouteMock mock = new RouteMock()
            .route('GET /v1/orders/' + ORDER_ID, 200, reconcileBody(ORDER_ID, 2550, f.receipt))
            .route('GET /v1/payments/' + PAYMENT_ID, 200, paymentJson('captured', 2550, ORDER_ID));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        String outcome = PayForceRazorpayReconcileJob.reconcile(f.merchant.Id, f.gateway.Id, ORDER_ID, PAYMENT_ID);
        Test.stopTest();

        Assert.areEqual(PayForceRazorpayReconcileJob.RECORDED, outcome);
        Payment__c stored = [
            SELECT Status__c, Amount__c, Payment_Method_Type__c, Gateway_Transaction_Token__c, Payment_Link__c,
                   Gateway_Connection__c
            FROM Payment__c WHERE Gateway_Transaction_Token__c = :PAYMENT_ID
        ];
        Assert.areEqual('Captured', stored.Status__c);
        Assert.areEqual(25.5, stored.Amount__c.setScale(1), 'The amount is the link\'s, not the webhook\'s.');
        Assert.areEqual('UPI', stored.Payment_Method_Type__c);
        Assert.areEqual(f.link.Id, stored.Payment_Link__c);
        Assert.areEqual(f.gateway.Id, stored.Gateway_Connection__c);
        Assert.areEqual(1, Integer.valueOf([SELECT Use_Count__c FROM Payment_Link__c WHERE Id = :f.link.Id].Use_Count__c),
            'The link is spent, once.');
    }

    @IsTest
    static void aPaymentRazorpayOnlyHeldIsCapturedAndThenRecorded() {
        Fixture f = fixture(25.5, true);
        RouteMock mock = new RouteMock()
            .route('GET /v1/orders/' + ORDER_ID, 200, reconcileBody(ORDER_ID, 2550, f.receipt))
            .route('GET /v1/payments/' + PAYMENT_ID, 200, paymentJson('authorized', 2550, ORDER_ID))
            .route('POST /v1/payments/' + PAYMENT_ID + '/capture', 200, paymentJson('captured', 2550, ORDER_ID));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        String outcome = PayForceRazorpayReconcileJob.reconcile(f.merchant.Id, f.gateway.Id, ORDER_ID, PAYMENT_ID);
        Test.stopTest();

        Assert.areEqual(PayForceRazorpayReconcileJob.RECORDED, outcome);
    }

    @IsTest
    static void aSecondPassFindsItAlreadyRecordedAndWritesNothing() {
        Fixture f = fixture(25.5, true);
        RouteMock mock = new RouteMock()
            .route('GET /v1/orders/' + ORDER_ID, 200, reconcileBody(ORDER_ID, 2550, f.receipt))
            .route('GET /v1/payments/' + PAYMENT_ID, 200, paymentJson('captured', 2550, ORDER_ID));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceRazorpayReconcileJob.reconcile(f.merchant.Id, f.gateway.Id, ORDER_ID, PAYMENT_ID);
        Integer callsAfterFirst = mock.requests.size();
        String second = PayForceRazorpayReconcileJob.reconcile(f.merchant.Id, f.gateway.Id, ORDER_ID, PAYMENT_ID);
        Test.stopTest();

        Assert.areEqual(PayForceRazorpayReconcileJob.ALREADY_RECORDED, second);
        Assert.areEqual(callsAfterFirst, mock.requests.size(), 'No second round of callouts for something already held.');
        Assert.areEqual(1, [SELECT COUNT() FROM Payment__c WHERE Gateway_Transaction_Token__c = :PAYMENT_ID]);
    }

    @IsTest
    static void anOrderThisAppNeverOpenedIsLeftAlone() {
        Fixture f = fixture(25.5, true);
        RouteMock mock = new RouteMock()
            .route('GET /v1/orders/' + ORDER_ID, 200, reconcileBody(ORDER_ID, 2550, 'some-dashboard-receipt'))
            .route('GET /v1/payments/' + PAYMENT_ID, 200, paymentJson('captured', 2550, ORDER_ID));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        String outcome = PayForceRazorpayReconcileJob.reconcile(f.merchant.Id, f.gateway.Id, ORDER_ID, PAYMENT_ID);
        Test.stopTest();

        Assert.areEqual(PayForceRazorpayReconcileJob.NOT_OURS, outcome);
        Assert.areEqual(0, [SELECT COUNT() FROM Payment__c]);
    }

    @IsTest
    static void aPaymentForTheWrongAmountIsNotRecorded() {
        Fixture f = fixture(25.5, true);
        RouteMock mock = new RouteMock()
            .route('GET /v1/orders/' + ORDER_ID, 200, reconcileBody(ORDER_ID, 100, f.receipt))
            .route('GET /v1/payments/' + PAYMENT_ID, 200, paymentJson('captured', 100, ORDER_ID));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        String outcome = PayForceRazorpayReconcileJob.reconcile(f.merchant.Id, f.gateway.Id, ORDER_ID, PAYMENT_ID);
        Test.stopTest();

        Assert.areEqual(PayForceRazorpayReconcileJob.NOT_OURS, outcome, 'A $1.00 order cannot settle a $25.50 link.');
        Assert.areEqual(0, [SELECT COUNT() FROM Payment__c]);
    }

    @IsTest
    static void aLinkOfAnotherMerchantIsNeverMatched() {
        Fixture f = fixture(25.5, true);
        Fixture other = fixture(25.5, true);
        RouteMock mock = new RouteMock()
            .route('GET /v1/orders/' + ORDER_ID, 200, reconcileBody(ORDER_ID, 2550, other.receipt))
            .route('GET /v1/payments/' + PAYMENT_ID, 200, paymentJson('captured', 2550, ORDER_ID));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        String outcome = PayForceRazorpayReconcileJob.reconcile(f.merchant.Id, f.gateway.Id, ORDER_ID, PAYMENT_ID);
        Test.stopTest();

        Assert.areEqual(PayForceRazorpayReconcileJob.NOT_OURS, outcome, 'The receipt names a link, but not one of this merchant.');
        Assert.areEqual(0, [SELECT COUNT() FROM Payment__c]);
    }

    @IsTest
    static void aPaymentRazorpayFailedIsNotRecorded() {
        Fixture f = fixture(25.5, true);
        RouteMock mock = new RouteMock()
            .route('GET /v1/orders/' + ORDER_ID, 200, reconcileBody(ORDER_ID, 2550, f.receipt))
            .route('GET /v1/payments/' + PAYMENT_ID, 200, paymentJson('failed', 2550, ORDER_ID));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        String outcome = PayForceRazorpayReconcileJob.reconcile(f.merchant.Id, f.gateway.Id, ORDER_ID, PAYMENT_ID);
        Test.stopTest();

        Assert.areEqual(PayForceRazorpayReconcileJob.NOT_PAID, outcome);
        Assert.areEqual(0, [SELECT COUNT() FROM Payment__c]);
    }

    @IsTest
    static void razorpayBeingUnreachableIsRetriedNotGivenUpOn() {
        Fixture f = fixture(25.5, true);
        Test.setMock(HttpCalloutMock.class, new RouteMock().route('GET /v1/orders/' + ORDER_ID, 500, '{}'));

        Test.startTest();
        String outcome = PayForceRazorpayReconcileJob.reconcile(f.merchant.Id, f.gateway.Id, ORDER_ID, PAYMENT_ID);
        Test.stopTest();

        Assert.areEqual(PayForceRazorpayReconcileJob.RETRY, outcome);
    }

    @IsTest
    static void aSpentLinkStillRecordsTheMoneyButIsNotSpentAgain() {
        Fixture f = fixture(25.5, true);
        update new Payment_Link__c(Id = f.link.Id, Use_Count__c = 1);
        RouteMock mock = new RouteMock()
            .route('GET /v1/orders/' + ORDER_ID, 200, reconcileBody(ORDER_ID, 2550, f.receipt))
            .route('GET /v1/payments/' + PAYMENT_ID, 200, paymentJson('captured', 2550, ORDER_ID));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        String outcome = PayForceRazorpayReconcileJob.reconcile(f.merchant.Id, f.gateway.Id, ORDER_ID, PAYMENT_ID);
        Test.stopTest();

        Assert.areEqual(PayForceRazorpayReconcileJob.RECORDED, outcome, 'The payer paid; that is recorded whatever the link says.');
        Assert.areEqual(1, Integer.valueOf([SELECT Use_Count__c FROM Payment_Link__c WHERE Id = :f.link.Id].Use_Count__c),
            'A second payment must not push a spent link past its limit.');
    }

    // ------------------------------------------------------------------ the admin's side

    @IsTest
    static void configHubOffersARazorpayWebhookUrl() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Site_Configuration__c sc = PayForceTestDataFactory.siteConfig(m);
        update new Site_Configuration__c(Id = sc.Id, Site_URL__c = 'example.my.site.com');

        Test.startTest();
        String url = PayForceConfigController.getWebhookUrl(m.Id, 'Razorpay');
        Test.stopTest();

        Assert.areEqual('https://example.my.site.com/services/apexrest/GatewayForce/gatewayforce/webhook/v2/razorpay', url);
    }
}
